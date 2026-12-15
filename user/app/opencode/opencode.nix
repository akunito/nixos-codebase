# OpenCode — terminal coding agent: DESK's local GPU (ollama, when openCodeModels is set), the NAS 3090, DeepSeek via the launchers.
#
# WHY OPENCODE AND NOT DEEPSEEK HARNESS (`dsh`), evaluated 2026-09-01:
#   dsh is the newer and louder option — DeepSeek open-sourced it on 2026-08-13
#   under MIT, everything-is-a-plugin, 155k GitHub stars in five days — and it
#   does support local models through `~/.dsh/settings.yaml` with an
#   openai-completions provider. Two things rule it out as the thing to INSTALL
#   here rather than as something to try:
#     1. Its own README says "developer preview" and "THERE WILL BE
#        COMPATIBILITY-BREAKING CHANGES". That is a poor fit for a tool wired
#        into a declarative system that is rebuilt from a flake.
#     2. It is not in nixpkgs. Installing it means npm/npx writing outside the
#        store, against this repo's first invariant.
#   OpenCode is in nixpkgs, MIT, provider-agnostic, and mature. If dsh settles
#   down and gets packaged, swapping is a one-line change — the model endpoint
#   below is the same for both.
#
# ENDPOINT: DESK's own Ollama on 127.0.0.1:8090, NOT the LiteLLM gateway on the
# VPS. The gateway exists to hold provider API keys and to fail over to DeepSeek;
# neither is wanted here, and the gateway rewrites reasoning_effort (1.75.5 swallowed it; since
# 1.108 a client value overrides the extra_body default — see profiles/VPS_PROD-config.nix).
# Local coding wants the raw endpoint.
#
# ‼️ The gaming lock stops Ollama outright, so OpenCode cannot reach a model
# while a game is running. That is deliberate, not a bug — see
# system/app/ollama-server.nix. `llama-status` says which state you are in.
{ config, lib, pkgs, pkgs-unstable, userSettings, systemSettings, ... }:
let
  cs = import ../claude-code/claude-sync-pkg.nix { inherit pkgs pkgs-unstable lib systemSettings userSettings; };
  enabled = userSettings.openCodeEnable or false;
  host = systemSettings.openCodeOllamaUrl or "http://127.0.0.1:8090/v1";
  # Each entry needs id, contextLimit and outputLimit — see modelAttrs below for
  # why a partial `limit` makes OpenCode refuse to start at all.
  models = systemSettings.openCodeModels or [ ];

  # OpenCode wants an object keyed by the EXACT model id the backend serves —
  # `curl <host>/v1/models` is the authority. A name that does not match is not
  # an error at startup, it is a 404 on the first request.
  #
  # `limit` needs BOTH keys. OpenCode validates its config against a schema and
  # refuses to start on a partial one, with the model never being reached:
  #   Configuration is invalid at ~/.config/opencode/opencode.json
  #   ↳ Missing key provider.ollama.models.qwen3.8-agent.limit.output
  # context = the window the server will actually honour (Modelfile num_ctx, or
  # OLLAMA_CONTEXT_LENGTH); output = the ceiling on a single reply, which has to
  # leave room for the prompt inside that same window.
  mkModels = ms: lib.listToAttrs (map (m: {
    name = m.id;
    value = {
      name = m.label or m.id;
      limit = {
        context = m.contextLimit;
        output = m.outputLimit;
      };
    } // lib.optionalAttrs (m ? vision) {
      # Without modalities OpenCode 2.4.1 assumes image input and sends pasted/read images: llama-server without
      # --mmproj answers 400 "image input is not supported" on every later turn of that session (2026-12-09). With
      # input = [ "text" ] it swaps each image, history included, for an "ERROR: Cannot read …" text part
      # (packages/core/src/session/model-request.ts unsupportedMedia; v1 config migrate.ts maps modalities -> capabilities).
      # Verified 2026-12-09 against a fake server: old config sent image_url, new one the ERROR text. Only applies to
      # entries that set `vision` (true/false); the NAS provider derives it from "--mmproj" in the preset's extra.
      modalities = { input = [ "text" ] ++ lib.optional m.vision "image"; output = [ "text" ]; };
      tool_call = true;   # = OpenCode's default today; explicit in case a later mergeCapabilities stops falling back
    };
  }) ms);
  modelAttrs = mkModels models;

  # Remote OpenAI-compatible endpoints (the NAS 3090's llama-server, 2026-10-14).
  # llama-server answers to ANY model name (verified: "qwen-reasoner" was served
  # by the only loaded GGUF), so the id here is what `-a` on the server
  # advertises, not something the request must prove. Same two-key `limit`
  # rule as above.
  extraProviders = systemSettings.openCodeExtraProviders or [ ];
  extraProviderAttrs = lib.listToAttrs (map (p: {
    name = p.id;
    value = {
      npm = "@ai-sdk/openai-compatible";
      name = p.name or p.id;
      # timeout: a 120k-token prefill on the NAS takes ~150 s and a reasoning turn
      # can run minutes; the SDK default (300 s) sits too close.
      options = { baseURL = p.baseURL; } // lib.optionalAttrs (p ? timeout) { inherit (p) timeout; };
      models = mkModels (p.models or [ ]);
    };
  }) extraProviders);

  # Which model a bare `opencode` starts on. Without it OpenCode asks on every
  # session and `opencode run` needs an explicit --model every time.
  defaultModel = systemSettings.openCodeDefaultModel or "";
  runtimeConfig = "${config.home.homeDirectory}/${systemSettings.openCodeRuntimeConfigRel or ".local/state/opencode/model.json"}";

  instructions = map (i: if lib.hasPrefix "~/" i then "${config.home.homeDirectory}/${lib.removePrefix "~/" i}" else i)
    (systemSettings.openCodeInstructions or [ ]);

  # Infra steps that need Diego's yes (a plugin can only block, this can ask). Everything else keeps
  # OpenCode's default; no read/secret rules (private local model, Diego 2026-10-16). Hard rules
  # (nixos-rebuild, push-before-deploy, ssh -A, commit by path…) are plugins/deploy-guard.js.
  # Diego 2026-10-16: behave like Claude Code's auto mode without its classifier — every tool and
  # command runs; only destructive ones ask. Nix sorts these keys and "*" sorts first; OpenCode
  # lets the last matching rule win, so the specific patterns below override it (verified with
  # `opencode run`: an ask rule still prompts with "*" = allow present).
  permission.edit = "allow";
  permission.webfetch = "allow";
  permission.external_directory = "allow";
  permission.bash = {
    "*" = "allow";
    # destructive: deletions, wipes, history rewrites, recursive ownership/mode changes
    "*rm -r*" = "ask";
    "*rm -f*" = "ask";
    "*rm --recursive*" = "ask";
    "*rmdir*" = "ask";
    "*find *-delete*" = "ask";
    "*shred *" = "ask";
    "*wipefs*" = "ask";
    "*mkfs*" = "ask";
    "* dd *" = "ask";
    "dd *" = "ask";
    "*truncate *" = "ask";
    "*git clean -*" = "ask";
    "*git checkout -- *" = "ask";
    "*git restore *" = "ask";
    "*git stash drop*" = "ask";
    "*git branch -D*" = "ask";
    "*docker system prune*" = "ask";
    "*docker volume rm*" = "ask";
    "*docker volume prune*" = "ask";
    "*chmod -R*" = "ask";
    "*chown -R*" = "ask";
    "*install.sh* -u*" = "ask";              # -u re-locks flake.lock: only when an update is the intent
    "*install.sh* -f*" = "ask";
    "*git push --force*" = "deny";
    "*git push -f*" = "deny";
    "*plane-deploy*--yes*" = "ask";          # prod
    "*plane-deploy*--rollback*" = "ask";
    "*tailscale down*" = "ask";              # can cut the only path to a remote node
    "*tailscale up*" = "ask";
    "*tailscale logout*" = "ask";
    "*tailscale set*" = "ask";
    "*headscale*delete*" = "ask";
    "*headscale*expire*" = "ask";
    "*systemctl*tailscaled*" = "ask";
    "*reboot*" = "ask";
    "*poweroff*" = "ask";
    "*shutdown*" = "ask";
    "*systemctl suspend*" = "ask";
    "*rtcwake*" = "ask";
    "*zpool destroy*" = "ask";
    "*zpool export*" = "ask";
    "*zpool offline*" = "ask";
    "*zpool detach*" = "ask";
    "*zfs destroy*" = "ask";
  };

  # Cloud providers (2026-10-23, Diego): only through `opencode-external`, never plain `opencode`, whose
  # permissions above assume a private model (reads everything, no secret rules). enabled_providers keeps
  # models.dev's auto-loaded providers (anything with a key in auth.json or a *_API_KEY env) out of it.
  # ollama only where local models are declared (X13 has no local server: a provider without one is a dead picker entry).
  localProviders = lib.optional (models != [ ]) "ollama" ++ map (p: p.id) extraProviders;
  externalProviders = systemSettings.openCodeExternalProviders or [ ];
  externalDefaultModel = systemSettings.openCodeExternalDefaultModel or "";

  # OpenCode 2.x (2026-11-05, measured on 2.2.1): enabled_providers becomes `policies` (deny * + allow X) and
  # the policies of every source are merged; with the global opencode.json (allow ollama/nas) also loaded,
  # the sandbox only saw nas/ollama and a restored session failed with "deepseek/deepseek-flash is not
  # available in this session's location". So the sandbox gets this complete file bound over the global
  # one (same permissions and instructions, cloud providers only) and the same JSON through
  # OPENCODE_CONFIG_CONTENT, above the project's opencode.json, which could re-enable a provider.
  externalConfigAttrs = (removeAttrs opencodeConfig [ "provider" "model" ]) // {
    enabled_providers = externalProviders;
    # A cloud model asks before touching paths outside the project.
    permission = permission // { external_directory = "ask"; };
    instructions = instructions ++ [ "${./external-instructions.md}" ];
  } // lib.optionalAttrs (externalDefaultModel != "") { model = externalDefaultModel; };
  externalConfig = builtins.toJSON externalConfigAttrs;

  # opencode-external v2 (2026-11-17): ALLOWLIST sandbox, the deepseek-worker design (below) for an interactive TUI.
  # v1 masked a denylist (mkSandbox); the Opus audits of 2026-11-16 found ~30 credentials still readable (claude-sync
  # hub key, ~/.zsh/.zsh_history, gitea-token, wireguard), ~/Nextcloud, /dev/uinput writable, host network (loopback
  # services, X11 abstract socket, tmux socket = commands outside), and two places where plain `opencode` later runs
  # what the sandbox wrote (~/.config/opencode/node_modules, ~/.cache/opencode). Differences from the worker:
  # - the repo is read-write; ignored paths are hidden EXCEPT dependency/build dirs (oeKeep, matched on every path
  #   component: git lists .pytest_cache/ AND each file in it); env/key-named files are masked anywhere outside
  #   node_modules/venvs, ignored ones too (the git listings skip ignored files inside kept dirs, Opus audit).
  # - main checkouts only (a worktree's .git file is refused); .git is visible but READ-ONLY (log/show/status work, add/commit do not; in git-crypt repos
  #   status lists every encrypted file as modified and a bare `git diff` dies on the missing key, `git diff -- path` works) minus .git/git-crypt (the repo key:
  #   git-crypt's textconv/smudge decrypt on demand, `git log -p` printed plaintext with every worktree file masked,
  #   Fable audit 2026-10-23). Opus audit 2026-11-17, reproduced: with .git writable, .git/commondir pointing at a dir
  #   with core.fsmonitor in its config, or a planted sub/.git + gitlink in the index, made the next host `git status`
  #   run a command; a commit would hide changes from `git diff`. Hook symlinks resolving into the repo
  #   (dotfiles: pre-commit -> scripts/git-hooks/pre-commit) and an in-repo core.hooksPath are read-only too. Nested
  #   repos' .git hidden. Git history of a repo without git-crypt can hold plaintext a later commit removed: readable.
  # - files that make the host run code later (oeGuard: .claude, .mcp.json, .envrc, CLAUDE*.md, AGENTS.md, .opencode,
  #   opencode.json(c), .husky, .githooks, .vscode) are read-only at any depth if they exist; one created during the
  #   session, or any new .git / HEAD (a planted gitdir or bare repo), is reported on exit. safe.bareRepository =
  #   explicit was tried and dropped: it does not cover dirs named .git and broke sway-apps' test_gitsync (git -C
  #   origin.git). Repo paths the host's system/HM config runs from the working tree are read-only (rel/relre below),
  #   and every parent of a protected path is self-bound (see anc). ~/.dotfiles is mounted read-only (see rw).
  #   Cost, measured 2026-11-17 on leftyworkout (1.3 GB node_modules): start find 0.9 s + host-reference grep 0.4 s,
  #   exit report 0.55 s; ~2-4 s wall for a TUI start.
  # - network: HTTPS to any PUBLIC host (webfetch, provider APIs, claude -p, npm for provider packages); the handler
  #   resolves on the host, refuses loopback/RFC1918/CGNAT (tailnet)/link-local/multicast and this home's public IP
  #   (hairpin NAT reached the Funbox admin TLS listener, Opus audit), and connects to the address it checked.
  # - no --new-session: it would drop the controlling tty (no SIGWINCH = no resize). TIOCSTI is off kernel-wide
  #   (dev.tty.legacy_tiocsti = 0, measured on DESK 2026-11-17); where it is not, --new-session is added.
  # - OpenCode data/state/cache per repo (~/.local/share/opencode-external/per-repo/<hash>): a session cannot read
  #   other repos' sessions, nor write the credential row the unsandboxed launchers' dsKey reads from data/opencode.db
  #   (only `opencode-external auth …` mounts that DB). The DeepSeek key enters on fd 3 as DEEPSEEK_API_KEY (argv of
  #   bwrap is world-readable). ~/.config/opencode = the external config + read-only plugin/deps.
  # - `claude` inside = the real binary (the claude-sync wrapper would talk to the hub), claude.ai login read-write
  #   (Diego 2026-10-29: opencode delegates with `claude -p`; an OAuth refresh rotates the token, a copy would leave
  #   the host with a dead refresh token; 2.1.316 writes via rename and falls back to in-place on EBUSY, so the bind
  #   works — but a host refresh renames a new inode in and the sandbox keeps the old token until restart), its own
  #   ~/.claude.json, filtered settings.json (deny rules + hooks).
  # Lost on purpose: tmux tab icons (tmux socket), Wayland clipboard (wl-paste reads the host clipboard), git commit,
  # sudo, ssh, docker, nix builds. `auth`/`models`/--help/--version run without a repo. Not covered: OSC 52 and other
  # escape sequences the TUI's model output could write to the terminal.
  # Root of both allowlist sandboxes: each top-level dir read-only on its own instead of `--ro-bind / /`. The
  # recursive bind remounts every submount read-only and aborted the launch ("remount /newroot/mnt/NFS_downloads:
  # No such device") while the NAS was asleep and the NFS automount had just failed (measured on DESK 2026-11-17,
  # intermittent). /mnt /media /run /tmp /var /home are replaced or rebuilt anyway; /boot and /root are not needed.
  sbRoot = ''
    for d in /*; do
      case "$d" in /mnt|/media|/run|/tmp|/var|/home|/proc|/dev|/boot|/root|/lost+found) continue ;; esac
      if [ -L "$d" ]; then args+=(--symlink "$(readlink "$d")" "$d"); elif [ -d "$d" ]; then args+=(--ro-bind "$d" "$d"); fi
    done
  '';
  oeKeep = "node_modules|dist|build|target|out|.next|.nuxt|.svelte-kit|.turbo|.parcel-cache|.vite|.venv|venv|__pycache__|.pytest_cache|.mypy_cache|.ruff_cache|.gradle|.dart_tool|coverage|bin|obj";
  oeGuard = [ ".claude" ".mcp.json" ".envrc" "CLAUDE.md" "CLAUDE.local.md" "AGENTS.md" ".opencode" "opencode.json" "opencode.jsonc" ".husky" ".githooks" ".vscode" ".pre-commit-config.yaml" "lefthook.yml" "lefthook.yaml" ".lefthook.yml" ".zed" ".idea" ".cursor" ];
  oeGuardFind = lib.concatMapStringsSep " -o " (n: "-name ${lib.escapeShellArg n}") oeGuard;
  oeConnect = pkgs.writeShellScript "opencode-external-connect" ''
    no() { printf 'HTTP/1.1 403 Forbidden\r\n\r\n'; exit 0; }
    IFS= read -r -t 10 -n 1024 line || exit 0
    line=''${line%$'\r'}
    re='^CONNECT ([A-Za-z0-9.-]{1,253}):443 HTTP/1\.[01]$'
    [[ $line =~ $re ]] || no
    h=''${BASH_REMATCH[1]}
    n=0
    while IFS= read -r -t 10 -n 4096 x; do x=''${x%$'\r'}; [ -z "$x" ] && break; n=$((n + 1)); [ "$n" -lt 64 ] || exit 0; done
    ip=$(${pkgs.getent}/bin/getent ahostsv4 "$h" 2>/dev/null | ${pkgs.gawk}/bin/awk 'NR == 1 { print $1 }') || true
    [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || no
    [ "$ip" != "''${OE_DENY_IP:-}" ] || no
    a=$((10#''${BASH_REMATCH[1]})); b=$((10#''${BASH_REMATCH[2]}))
    if [ "$a" -eq 0 ] || [ "$a" -eq 10 ] || [ "$a" -eq 127 ] || [ "$a" -ge 224 ] \
      || { [ "$a" -eq 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ]; } || { [ "$a" -eq 169 ] && [ "$b" -eq 254 ]; } \
      || { [ "$a" -eq 172 ] && [ "$b" -ge 16 ] && [ "$b" -le 31 ]; } || { [ "$a" -eq 192 ] && [ "$b" -eq 168 ]; } \
      || { [ "$a" -eq 192 ] && [ "$b" -eq 0 ]; } || { [ "$a" -eq 198 ] && [ "$b" -ge 18 ] && [ "$b" -le 19 ]; }; then no; fi
    printf 'HTTP/1.1 200 Connection established\r\n\r\n'
    exec ${pkgs.socat}/bin/socat STDIO TCP4:"$ip":443
  '';
  # OpenCode 2.x clients attach to one background service on 127.0.0.1:49374 (loopback is shared with the
  # host): a sandboxed client could drive an unsandboxed server, a plain `opencode` the sandboxed one.
  # --standalone = private server, dies with this process.
  sandboxedOpencode = "${pkgs-unstable.opencode}/bin/opencode --standalone";
  oeInner = pkgs.writeShellScript "opencode-external-inner" ''
    ${pkgs.socat}/bin/socat TCP-LISTEN:8443,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:/tmp/.oe/p.sock 2>/dev/null &
    for _ in $(seq 100); do grep -q '0100007F:20FB' /proc/net/tcp && break; sleep 0.05; done
    IFS= read -r t <&3 || true
    exec 3<&-
    [ -n "$t" ] && export DEEPSEEK_API_KEY="$t"
    unset t
    exec ${sandboxedOpencode} "$@"
  '';
  externalWrapper = let cfgFile = pkgs.writeText "opencode-external.json" externalConfig; in
    pkgs.writeShellScriptBin "opencode-external" ''
    set -euo pipefail
    H="$HOME"; u=$(id -u)
    ext="$H/.local/share/opencode-external"
    mkdir -p "$ext/data" "$ext/state"
    r=""; k=""
    case "''${1:-}" in
      auth|models|-v|--version|-h|--help)
        od="$ext/data"; os="$ext/state"; oc="$ext/cache"; cj="$ext/claude.json" ;;
      *)
        r=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "opencode-external: run it inside a git repository under ~/Projects or ~/.dotfiles (it sees only that repo)" >&2; exit 1; }
        r=$(readlink -f "$r")
        case "$r" in *$'\n'*) echo "opencode-external: repo path contains a newline" >&2; exit 1 ;; esac
        case "$r" in "$H/.dotfiles"|"$H/Projects/"?*) ;; *) echo "opencode-external: only repos under ~/Projects or ~/.dotfiles, not $r" >&2; exit 1 ;; esac
        # A worktree/submodule's .git is a FILE: writable, it could point at a planted gitdir whose core.fsmonitor the
        # next host `git status` runs (Opus re-audit 2026-11-17, reproduced); git inside could not reach the gitdir anyway.
        [ -d "$r/.git" ] && [ ! -L "$r/.git" ] || { echo "opencode-external: $r/.git is not a directory (worktree or submodule); start it in the main checkout" >&2; exit 1; }
        ${dsKey}
        pr="$ext/per-repo/$(printf '%s' "$r" | sha256sum | cut -c1-16)"
        od="$pr/data"; os="$pr/state"; oc="$pr/cache"; cj="$pr/claude.json" ;;
    esac
    mkdir -p "$od" "$os" "$oc"
    # Per repo too: a shared one let a session add a user-scope stdio MCP server that the next repo's claude -p starts.
    [ -f "$cj" ] || (umask 077; printf '{}' > "$cj")
    ${pkgs.jq}/bin/jq 'del(.env, .apiKeyHelper, .statusLine, .awsAuthRefresh, .awsCredentialExport, .otelHeadersHelper)
      | (.hooks // {}) |= with_entries(.value |= (map(.hooks |= map(select(.type == "command" and ((.command // "") | test("claude-sync|tmux-claude-state|memory-lint|notify-send") | not))))
      | map(select(.hooks | length > 0))))' "$H/.claude/settings.json" > "$ext/claude-settings.json" \
      || { echo "opencode-external: cannot filter ~/.claude/settings.json" >&2; exit 1; }
    # --disable-userns: `unshare -Urm` worked inside (mounts stayed locked, measured); cheap depth (Opus audit 4).
    args=(--unshare-all --unshare-user --disable-userns --die-with-parent)
    ${sbRoot}
    args+=(--dev /dev --proc /proc
          --tmpfs /run --symlink "$(readlink -f /run/current-system)" /run/current-system --perms 0700 --dir "/run/user/$u"
          --tmpfs /tmp --tmpfs /var --symlink ../run /var/run --tmpfs "$H" --tmpfs /nix/store/.links)
    [ "$(cat /proc/sys/dev/tty/legacy_tiocsti 2>/dev/null || echo 1)" = 0 ] || args+=(--new-session)
    for d in /mnt /media /etc/secrets /nix/var/nix/daemon-socket; do [ -d "$d" ] && args+=(--tmpfs "$d"); done
    [ -d "$H/.local/state/nix" ] && args+=(--ro-bind "$H/.local/state/nix" "$H/.local/state/nix")
    [ -L "$H/.nix-profile" ] && args+=(--symlink "$(readlink "$H/.nix-profile")" "$H/.nix-profile")
    for p in "$H/.config/git" "$H/.gitconfig"; do [ -e "$p" ] && args+=(--ro-bind "$p" "$p"); done
    c="$H/.config/opencode"
    args+=(--bind "$od" "$H/.local/share/opencode" --bind "$os" "$H/.local/state/opencode"
           --bind "$oc" "$H/.cache/opencode" --ro-bind ${cfgFile} "$c/opencode.json")
    for p in "$c/plugin" "$c/package.json" "$c/bun.lock" "$c/node_modules"; do [ -e "$p" ] && args+=(--ro-bind "$p" "$p"); done
    args+=(--dir "$H/.claude" --ro-bind "$ext/claude-settings.json" "$H/.claude/settings.json" --bind "$cj" "$H/.claude.json")
    [ -f "$H/.claude/CLAUDE.md" ] && args+=(--ro-bind "$H/.claude/CLAUDE.md" "$H/.claude/CLAUDE.md")
    cr="$H/.claude/.credentials.json"
    [ -f "$cr" ] && args+=(--bind "$cr" "$cr")
    # Mask a path. Skipped under an already hidden dir: bwrap cannot create a mount point in a 0555 tmpfs.
    # Repo mounts go to leaf=(); every parent dir between $r and a mounted path is self-bound first (anc): a bind
    # makes only its leaf a mount point, and `mv dir dir.old; mkdir dir` planted a hook at a read-only path whose
    # parent was a plain dir, and replaced a masked .env (Opus audit 3, 2026-11-17, reproduced). Renaming a mount
    # point fails with EBUSY. Not under .git (read-only as a whole; a rw self-bind there would reopen it).
    declare -A hid=() anc=()
    leaf=()
    up() { local d=$1; while d=''${d%/*}; [ "''${#d}" -gt "''${#r}" ]; do case "$d" in "$r/.git"|"$r/.git/"*) ;; *) anc[$d]=1 ;; esac; done; }
    m() {
      local p=$1 t d
      if [ -L "$p" ]; then t=$(readlink -f "$p") || return 0; case "$t" in "$r"/*) p=$t ;; *) return 0 ;; esac; fi
      d=$p; while d=''${d%/*}; [ "''${#d}" -gt "''${#r}" ]; do [ -z "''${hid[$d]:-}" ] || return 0; done
      if [ -d "$p" ]; then leaf+=(--perms 0555 --tmpfs "$p"); hid[$p]=1; up "$p"; elif [ -e "$p" ]; then leaf+=(--ro-bind /dev/null "$p"); up "$p"; fi
    }
    ro() {
      local p=$1 t
      # A symlinked guard (CLAUDE.md -> docs/x.md) protects its in-repo target; an outside target is not ours.
      if [ -L "$p" ]; then t=$(readlink -f "$p") || return 0; case "$t" in "$r"/*) p=$t ;; *) return 0 ;; esac; fi
      [ -e "$p" ] && { leaf+=(--ro-bind "$p" "$p"); up "$p"; }
      return 0
    }
    list=$(mktemp); tmp=$(mktemp); repos=$(mktemp); guards=$(mktemp); rd=""; relay=""
    trap 'rm -f "$list" "$tmp" "$repos" "$guards"; [ -n "$relay" ] && kill "$relay" 2>/dev/null; [ -n "$rd" ] && rm -rf "$rd"' EXIT
    fail() { echo "opencode-external: cannot list $1, refusing to start" >&2; exit 1; }
    rw=0
    if [ -n "$r" ]; then
      # ~/.dotfiles read-only: no list of host-consumed paths can be complete there (Opus audit 3): every module is
      # applied as root by the next deploy, the system `activate` evaluates secrets/domains.nix from the working tree
      # as root, the waybar click and `aku` run scripts by relative path. Edit dotfiles with claude-deepseek.
      if [ "$r" = "$H/.dotfiles" ]; then args+=(--ro-bind "$r" "$r"); else args+=(--bind "$r" "$r"); rw=1; fi
      args+=(--chdir "$(pwd -P)")
      # Read-only before the masks (a mask on top of a ro bind is fine, the reverse would re-expose).
      leaf+=(--ro-bind "$r/.git" "$r/.git")
      for h in "$r/.git/hooks"/*; do
        [ -L "$h" ] || continue
        t=$(readlink -f "$h") || continue
        case "$t" in "$r"/*) ro "$t" ;; esac
      done
      hp=$(git -C "$r" config --get core.hooksPath 2>/dev/null || true)
      if [ -n "$hp" ]; then case "$hp" in /*) ;; *) hp="$r/$hp" ;; esac; hp=$(readlink -f "$hp" 2>/dev/null || true); case "$hp" in "$r"/*) ro "$hp" ;; esac; fi
      # Hooks that are regular files run repo code too (family/*docs pre-push execs tools/crypt-guard.sh, the guard
      # against plaintext pushes; Opus audit 4, 2026-11-17): every repo script path a hook names becomes read-only.
      # Runners (husky -> lint-staged -> node_modules) cannot be pinned: node_modules stays writable, so say so.
      runner=0
      for h in "$r/.git/hooks"/* ''${hp:+"$hp"/*} "$r/.husky"/*; do
        [ -f "$h" ] && [ ! -L "$h" ] || continue
        case "$h" in *.sample) continue ;; esac
        while IFS= read -r x; do [ -e "$r/$x" ] && ro "$r/$x"; done \
          < <(grep -oE '[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+\.(sh|bash|py|js|mjs|cjs|ts|pl|rb)' "$h" 2>/dev/null | grep -v '^\.\.' | sort -u || true)
        grep -qE '(^|[^A-Za-z])(npx|pnpm|pnpx|yarn|bunx|npm|lint-staged|pre-commit|lefthook)([^A-Za-z]|$)' "$h" 2>/dev/null && runner=1
      done
      [ "$rw" = 0 ] || [ "$runner" = 0 ] || echo "opencode-external: this repo's git hooks run package tools (node_modules/pre-commit), which the session can change: review before your next git commit/push here" >&2
      # Repo paths the host's system/HM config uses from the working tree (dotfiles, measured 2026-11-17: the
      # home_backup timer runs scripts/backup-manager.sh as this user, sway execs workspace-startup-logger.sh at
      # login, opencode loads instructions.md; Opus re-audit). Recomputed each start (~80 ms), so new references are
      # covered; a helper such a script calls by relative path is not (none today).
      rel=''${r#"$H"/}
      relre=$(printf '%s' "$rel" | sed 's/[][\\.*^$+?(){}|/]/\\&/g')
      sys=$(readlink -f /run/current-system); hmg=$(readlink -f "$H/.local/state/nix/profiles/home-manager" 2>/dev/null || true)
      while IFS= read -r p; do
        p="$H/$rel/''${p#*"$rel"/}"; p=''${p%%[.:]}
        case "$p" in "$r/.git"|"$r/.git/"*|*/..|*/../*|*/.|*/./*|"$r/"|"$r") ;; *) ro "$p" ;; esac
      done < <(grep -RIhoaE "(/home/[^/]+|[$]HOME|[$][{]HOME[}]|~)/$relre/[A-Za-z0-9_./+-]+" /etc/static/ /etc/systemd/system \
                 "$sys/sw/share/applications" ''${hmg:+"$hmg/home-files"} "$H/.config/systemd/user" 2>/dev/null | sort -u || true)
      # One walk (node_modules and .git pruned; find's errors = dirs this user cannot read, unreadable inside too):
      # nested repos, existing guarded paths, env/key-named files (ignored ones included).
      find "$r" -mindepth 1 \( -name node_modules -o -name .venv -o -name venv \) -prune \
        -o -name .git -printf 'G%h\0' -prune \
        -o \( ${oeGuardFind} \) -printf 'P%p\0' \
        -o -type f \( -name '.env*' -o -name '*.env' -o -name '*.key' -o -name '*.pem' -o -name '*.p12' -o -name '*.pfx' \
           -o -name '*.jks' -o -name '*.keystore' -o -name '*.kdbx' -o -name '*.age' -o -name 'id_rsa*' -o -name 'id_ed25519*' \
           -o -name 'id_ecdsa*' -o -path '*/.gradle/gradle.properties' \) -printf 'S%p\0' > "$guards" 2>/dev/null || true
      # Newline-separated bookkeeping below ($repos): refuse a matched path with a newline instead of missing it.
      [ "$(tr -cd '\n' < "$guards" | wc -c)" = 0 ] || { echo "opencode-external: a path in the repo contains a newline, refusing to start" >&2; exit 1; }
      while IFS= read -r -d "" e; do case "$e" in P*) ro "''${e:1}" ;; esac; done < "$guards"
      { printf '%s\n' "$r"; while IFS= read -r -d "" e; do case "$e" in G*) [ "''${e:1}" != "$r" ] && printf '%s\n' "''${e:1}" ;; esac; done < "$guards"; } > "$repos"
      while IFS= read -r q; do
        [ -e "$q/.git" ] || continue
        # Ignored paths minus dependency/build dirs, git-crypt files, secret-looking names tracked or not.
        # 2>/dev/null: "could not open directory" for docker-owned dirs on every start; a failure still exits non-zero.
        git -C "$q" ls-files -z -o -i --exclude-standard --directory > "$tmp" 2>/dev/null || fail "$q"
        ${pkgs.gawk}/bin/awk -v RS='\0' -v ORS='\0' -v keep='${oeKeep}' \
          'BEGIN { n = split(keep, k, "|"); for (i = 1; i <= n; i++) K[k[i]] = 1 }
           { n = split($0, c, "/"); for (i = 1; i <= n; i++) if (c[i] in K) next; print }' "$tmp" > "$list" || fail "$q"
        git -C "$q" ls-files -z --cached --others --exclude-standard > "$tmp" 2>/dev/null || fail "$q"
        git -C "$q" check-attr -z --stdin filter < "$tmp" \
          | ${pkgs.gawk}/bin/awk -v RS='\0' -v ORS='\0' 'NR % 3 == 1 { f = $0 } NR % 3 == 0 && $0 == "git-crypt" { print f }' >> "$list" || fail "$q"
        { grep -zE '(^|/)(\.env[^/]*|[^/]*\.env|[^/]*\.(key|pem|p12|pfx|jks|keystore|kdbx|age|bundle)|[^/]*(secret|credential|token|passw)[^/]*|id_(rsa|ed25519|ecdsa)[^/]*)$' "$tmp" >> "$list" || [ $? = 1 ]; } || fail "$q"
        while IFS= read -r -d "" f; do m "$q/''${f%/}"; done < "$list"
        if [ "$q" = "$r" ]; then m "$q/.git/git-crypt"; else m "$q/.git"; fi
      done < "$repos"
      while IFS= read -r -d "" e; do case "$e" in S*) m "''${e:1}" ;; esac; done < "$guards"
      # Parents shallowest first: a later self-bind of an ancestor would cover a deeper one.
      if [ "$rw" = 1 ]; then
        while IFS= read -r -d "" d; do args+=(--bind "$d" "$d"); done \
          < <(for d in "''${!anc[@]}"; do printf '%s\t%s\0' "$(tr -cd / <<< "$d" | wc -c)" "$d"; done | sort -z -n | cut -z -f2-)
      fi
      args+=("''${leaf[@]}")
    else
      args+=(--chdir "$H")
    fi
    # After the repo: the kept hooks must stay read-only even when the repo is ~/.dotfiles.
    for p in "$H/.dotfiles/.claude/hooks" "$H/.dotfiles/.claude/context"; do [ -d "$p" ] && args+=(--ro-bind "$p" "$p"); done
    for s in /nix/store/*-source/secrets/domains.nix; do [ -e "$s" ] && args+=(--perms 0555 --tmpfs "''${s%/secrets/domains.nix}"); done
    args+=(--clearenv --setenv HOME "$H" --setenv SHELL ${pkgs.bash}/bin/bash --setenv XDG_RUNTIME_DIR "/run/user/$u"
           --setenv HTTPS_PROXY http://127.0.0.1:8443 --setenv https_proxy http://127.0.0.1:8443
           --setenv OPENCODE_CONFIG_CONTENT ${lib.escapeShellArg externalConfig} --setenv OPENCODE_LAUNCHER opencode-external)
    # nixpkgs' non-interactive bash has no compgen.
    while IFS= read -r -d "" kv; do
      v=''${kv%%=*}
      case "$v" in
        PATH) args+=(--setenv PATH "${cs.claudeCode}/bin:''${kv#*=}") ;;
        USER|LOGNAME|TERM|COLORTERM|TERMINFO|TERMINFO_DIRS|TERM_PROGRAM|TERM_PROGRAM_VERSION|NO_COLOR|LANG|LANGUAGE|LC_*|TZ|TZDIR|LOCALE_ARCHIVE*|NIX_PATH|NIX_PROFILES|NIX_SSL_CERT_FILE|SSL_CERT_FILE|XDG_CONFIG_DIRS|XDG_DATA_DIRS|EDITOR|VISUAL|PAGER|ENV_PROFILE)
          args+=(--setenv "$v" "''${kv#*=}") ;;
      esac
    done < <(env -0)
    # This home's public IP (hairpin NAT to the router). Lookup failure is reported on stderr.
    OE_DENY_IP=$(${pkgs.dnsutils}/bin/dig +short +time=2 +tries=1 myip.opendns.com A @resolver1.opendns.com 2>/dev/null | tail -1 || true)
    [[ $OE_DENY_IP =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { OE_DENY_IP=""; echo "opencode-external: public IP lookup failed, the router's WAN address stays reachable this session" >&2; }
    export OE_DENY_IP
    rd=$(mktemp -d "/run/user/$u/opencode-external.XXXXXX")
    ${pkgs.socat}/bin/socat UNIX-LISTEN:"$rd/p.sock",fork,max-children=32,mode=600 EXEC:${oeConnect} 2>/dev/null &
    relay=$!
    for _ in $(seq 100); do [ -S "$rd/p.sock" ] && break; sleep 0.05; done
    args+=(--bind "$rd/p.sock" /tmp/.oe/p.sock)
    rm -f "$list" "$tmp" "$repos"
    : > "$rd/start"
    rc=0
    ${pkgs.bubblewrap}/bin/bwrap "''${args[@]}" -- ${oeInner} "$@" 3< <(printf '%s' "$k") || rc=$?
    if [ "$rw" = 1 ]; then
      # Created during the session: guarded names, .git and HEAD at any depth, node_modules included (a
      # .claude/settings.local.json hook runs in the next plain claude session; a planted gitdir, named .git or a bare
      # repo under any name, runs its core.fsmonitor in the next git there). ctime: touch -d cannot fake it. Full list
      # in a file (40 decoys would push the real one out of view). Never let the report change the exit code.
      # Unreadable dirs too: `chmod 111 a` hid a planted a/b/.claude from this find while the host can still open it
      # (Opus audit 4). chmod sets ctime, so docker-owned dirs that were already unreadable do not show up.
      find "$r" -mindepth 1 -path "$r/.git" -prune -o \( ${oeGuardFind} -o -name .git -o -name HEAD -o \( -type d ! -readable \) \) \
        -cnewer "$rd/start" -print0 > "$rd/new" 2>/dev/null || true
      n=$(tr -cd '\0' < "$rd/new" | wc -c)
      if [ "$n" -gt 0 ]; then
        mkdir -p "$ext/reports"
        rep="$ext/reports/$(date +%Y%m%d-%H%M%S)-$(basename "$r").txt"
        ${pkgs.gawk}/bin/awk -v RS='\0' '{ gsub(/\n/, "\\n"); print }' "$rd/new" | cat -v > "$rep" || true
        { echo "opencode-external: $n agent/git paths created or changed during the session, review before the next claude/git/editor run there (full list: $rep):"
          head -40 "$rep" || true; } >&2 || true
      fi
    fi
    exit "$rc"
  '';

  # DeepSeek launchers (Diego 2026-11-09): NO sandbox, the same access as plain `claude` / `opencode` (memory,
  # skills, MCP tokens, ssh agent) — explicit ask after a first sandboxed version. Key = opencode-external's
  # DB credential (`opencode-external auth login deepseek`, see dsKey), one key for all. Model ids from api.deepseek.com/models
  # (2026-11-09: deepseek-flash, deepseek-v4-pro; deepseek-v4-flash also answers).
  deepseekEnable = (systemSettings.deepseekLaunchersEnable or false) && lib.elem "deepseek" externalProviders;
  dsMain = systemSettings.deepseekMainModel or "deepseek-v4-pro";
  dsSmall = systemSettings.deepseekSmallModel or "deepseek-flash";
  # OpenCode 2.x keeps credentials in its DB (table credential, value {"type":"key","key":…}) and never writes
  # auth.json; its first start imports a 1.x auth.json (migration 20260805200742_import_legacy_credentials). So
  # auth.json is read only when there is no DB yet: with a DB, no deepseek row = logged out, not "use the old
  # file". Order = OpenCode's own (login sets older rows active=0, logout deletes; DESK's migrated row has
  # active NULL, sorts last under DESC). .timeout: the CLI has no busy timeout and would give up at once
  # (Opus audit 2026-11-10).
  dsKey = ''
    ed="$HOME/.local/share/opencode-external/data"
    k=""
    if [ -e "$ed/opencode.db" ]; then
      k=$(${pkgs.sqlite}/bin/sqlite3 -readonly -cmd '.timeout 3000' "file:$ed/opencode.db?mode=ro" \
        "select value from credential where integration_id = 'deepseek' order by active desc, time_created desc, id desc limit 1" \
        | ${pkgs.jq}/bin/jq -r '.key // empty') \
        || { echo "$(basename "$0"): cannot read the DeepSeek key from $ed/opencode.db" >&2; exit 1; }
    else
      k=$(${pkgs.jq}/bin/jq -r '.deepseek.key // empty' "$ed/auth.json" 2>/dev/null || true)
    fi
    [ -n "$k" ] || { echo "$(basename "$0"): no DeepSeek key; run: opencode-external auth login deepseek" >&2; exit 1; }
  '';
  # Plain opencode + an OPENCODE_CONFIG overlay (same mechanism as opencode-<name>): model/small_model on
  # DeepSeek (allowed in the global enabled_providers below), plus the cwd's Claude memory index. Key via
  # DEEPSEEK_API_KEY (models.dev env for the deepseek provider).
  deepseekOpencode = pkgs.writeShellScriptBin "opencode-deepseek" ''
    set -euo pipefail
    ${dsKey}
    export DEEPSEEK_API_KEY="$k"
    # Private dir per start: a fixed path raced between two starts (wrong MEMORY.md) and sat in /tmp without XDG.
    # tmux.nix's restore still reads the launcher from the basename.
    d=$(mktemp -d "''${XDG_RUNTIME_DIR:-''${TMPDIR:-/tmp}}/opencode-deepseek.XXXXXX")
    ov="$d/opencode-deepseek.json"
    mem="$HOME/.claude/projects/$(printf '%s' "$PWD" | tr -c 'A-Za-z0-9' '-')/memory/MEMORY.md"
    inst='${builtins.toJSON instructions}'
    [ -f "$mem" ] && inst=$(${pkgs.jq}/bin/jq -c --arg m "$mem" '. + [$m]' <<<"$inst")
    ${pkgs.jq}/bin/jq -n --argjson i "$inst" \
      '{model: "deepseek/${dsMain}", small_model: "deepseek/${dsSmall}", instructions: $i}' > "$ov"
    export OPENCODE_CONFIG="$ov"
    exec opencode "$@"
  '';
  # Plain `claude` (the claude-sync wrapper, same ~/.claude, hooks, MCP, memory) on DeepSeek's Anthropic-compatible
  # endpoint. ANTHROPIC_AUTH_TOKEN overrides the claude.ai login for this process only; ANTHROPIC_MODEL outranks
  # settings.json `model`. Starts in auto mode unless a mode is given (not for subcommands: claude-sync's wrap
  # keys its no-pull list on $1). claude.ai connectors (Gmail, Calendar, Docs) are disabled while
  # ANTHROPIC_AUTH_TOKEN is set (Claude Code says so in `mcp list`); stdio MCP servers work. tmux restore
  # resumes these panes with claude-deepseek (tmux.nix reads ANTHROPIC_BASE_URL from the process env); a
  # manual `claude -r <id>` of a DeepSeek session goes to Anthropic.
  # Measured 2026-11-09 on 2.1.316: auto mode works (init permissionMode=auto), its classifier also runs on
  # DeepSeek; stderr prints `[claude-code:unrecognized_model]` per request, harmless; Claude Code assumes 200k
  # context for an unknown model (DeepSeek serves 1M), so auto-compact is early, never late.
  # ‼️ An in-session /model is persisted to ~/.claude/settings.json `model` and then applies to plain `claude` too.
  dsEnv = ''
    ${dsKey}
    ${dsExports}
  '';
  dsExports = ''
    unset ANTHROPIC_API_KEY
    export ANTHROPIC_AUTH_TOKEN="$k" ANTHROPIC_BASE_URL=https://api.deepseek.com/anthropic \
      ANTHROPIC_MODEL=${dsMain} ANTHROPIC_DEFAULT_OPUS_MODEL=${dsMain} ANTHROPIC_DEFAULT_SONNET_MODEL=${dsMain} \
      ANTHROPIC_DEFAULT_HAIKU_MODEL=${dsSmall} ANTHROPIC_DEFAULT_FABLE_MODEL=${dsMain} \
      ANTHROPIC_SMALL_FAST_MODEL=${dsSmall} CLAUDE_CODE_SUBAGENT_MODEL=${dsMain} \
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 API_TIMEOUT_MS=600000
  '';
  claudeDeepseek = pkgs.writeShellScriptBin "claude-deepseek" ''
    set -euo pipefail
    ${dsEnv}
    mode=(--permission-mode auto)
    case "''${1:-}" in --version|-v|--help|-h|mcp|plugin|config|doctor|update|install|agents|attach|logs|stop|kill|rm|setup-token|ultrareview|auth|login|logout) mode=() ;; esac
    for a in "$@"; do case "$a" in --permission-mode*) mode=() ;; esac; done
    exec claude "''${mode[@]}" "$@"
  '';
  # deepseek-worker (2026-11-16): `claude -p` on DeepSeek for delegation from a plain `claude` session (skill
  # ~/.claude/skills/deepseek). The interactive launchers above stay unsandboxed by Diego's choice; a worker greps
  # on its own and everything it reads goes to a third-party API, so it gets an ALLOWLIST sandbox. Two Opus audits
  # shaped it (both NO-GO, each finding verified): mkSandbox's denylist left ~30 credentials readable (claude-sync
  # hub key, ~/.zsh/.zsh_history, gitea-token, wireguard, .env files) and ~/Nextcloud; the first allowlist still
  # shared /dev (/dev/uinput writable = typing into the host terminal, /dev/input keylogger, camera), host network
  # (loopback redis/adb/postgres, X11 abstract socket, free exfiltration), /var (journal, coredumps), ignored files
  # (a plaintext secrets/domains.nix.bak-*), git history (plaintext blobs of files encrypted later) and accepted
  # cwd=~/.claude. Now:
  # - / read-only; $HOME, /run, /tmp, /var, /mnt, /media, /etc/secrets, /nix/store/.links (nix-optimise hardlinks
  #   would bypass the store-source masks), the nix-daemon socket (fixed-output builds have network) = empty tmpfs;
  #   fresh /dev; every namespace unshared (own net: only lo).
  # - Network: only CONNECT api.deepseek.com:443, via HTTPS_PROXY -> socat in the netns -> unix socket -> a
  #   handler outside that refuses any other target (measured: example.com and direct connections fail).
  # - Only repos under ~/Projects or ~/.dotfiles; bound read-only unless --write (then the EXISTING, non-symlink
  #   .claude/, .mcp.json, .envrc, CLAUDE*.md, .husky, .githooks stay read-only, and every path created or changed
  #   during the run is listed on stderr + ~/.local/share/deepseek-worker/reports/). .git of the repo and of nested repos hidden (history, hooks, git-crypt key), all ignored
  #   paths hidden, git-crypt files and secret-looking names (tracked too) read as /dev/null. Fail closed: a listing
  #   that fails aborts the launch.
  # - Env: --clearenv + allowlist; the API key comes in on fd 3 (never in argv: bwrap's /proc/<pid>/cmdline is
  #   world-readable).
  # - ~/.claude = global CLAUDE.md + host settings.json minus env/helpers and the session-bound hooks (claude-sync
  #   would sync a fake ~/.claude; tmux-claude-state would write the worker's id into the caller's pane) + its own
  #   transcripts/~/.claude.json in ~/.local/share/deepseek-worker (--resume works, never synced). The kept hooks
  #   need ~/.dotfiles/.claude/{hooks,context} (read-only). Missing hooks fail open (exit != 2 is non-blocking).
  # Inside: no sudo, ssh, docker, nix builds, MCP tokens, memory, skills, git. Known gaps: tracked unencrypted
  # files of the repo are readable by design; with --write it can plant code you later run (review the diff).
  # Runs on the host: bounded reads (line length, header count, 10 s) and socat max-children cap what a worker
  # can make it hold.
  dsConnect = pkgs.writeShellScript "deepseek-connect" ''
    IFS= read -r -t 10 -n 1024 line || exit 0
    line=''${line%$'\r'}
    case "$line" in "CONNECT api.deepseek.com:443 "*) ;; *) printf 'HTTP/1.1 403 Forbidden\r\n\r\n'; exit 0 ;; esac
    n=0
    while IFS= read -r -t 10 -n 4096 h; do h=''${h%$'\r'}; [ -z "$h" ] && break; n=$((n + 1)); [ "$n" -lt 64 ] || exit 0; done
    printf 'HTTP/1.1 200 Connection established\r\n\r\n'
    exec ${pkgs.socat}/bin/socat STDIO TCP:api.deepseek.com:443
  '';
  dsInner = pkgs.writeShellScript "deepseek-worker-inner" ''
    ${pkgs.socat}/bin/socat TCP-LISTEN:8443,bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:/tmp/.ds/p.sock 2>/dev/null &
    for _ in $(seq 100); do grep -q '0100007F:20FB' /proc/net/tcp && break; sleep 0.05; done
    IFS= read -r t <&3 || true
    exec 3<&-
    export ANTHROPIC_AUTH_TOKEN="$t"
    unset t
    # The Bash tool's children see the key (`env`). CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1 would hide it but, measured
    # on 2.1.316, forces permission mode to default (every tool call denied in -p) and its nested bwrap leaves
    # empty .env*/package.json/.npmrc… mount-point files in the repo. Accepted: it is DeepSeek's own key.
    export CLAUDE_CODE_DISABLE_AUTO_MEMORY=1
    exec ${cs.claudeCode}/bin/claude -p --permission-mode auto "$@"
  '';
  deepseekWorker = pkgs.writeShellScriptBin "deepseek-worker" ''
    set -euo pipefail
    H="$HOME"; u=$(id -u)
    write=0
    [ "''${1:-}" = --write ] && { write=1; shift; }
    r=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "deepseek-worker: run it inside a git repository (the worker sees only that repo)" >&2; exit 1; }
    r=$(readlink -f "$r")
    case "$r" in *$'\n'*) echo "deepseek-worker: repo path contains a newline" >&2; exit 1 ;; esac
    case "$r" in "$H/.dotfiles"|"$H/Projects/"?*) ;; *) echo "deepseek-worker: only repos under ~/Projects or ~/.dotfiles, not $r" >&2; exit 1 ;; esac
    ${dsKey}
    # Per-repo state: a shared projects dir let a worker in one repo read another repo's transcripts (Opus audit).
    # Host dirs are keyed by a hash of the path (the slug maps foo.bar, foo-bar and foo_bar to one name); inside,
    # the dir is mounted under the slug Claude Code looks for. --chdir "$r" below keeps the slug stable.
    wd="$H/.local/share/deepseek-worker"
    slug=$(printf '%s' "$r" | tr -c 'A-Za-z0-9' '-')
    id=$(printf '%s' "$r" | sha256sum | cut -c1-16)
    mkdir -p "$wd/projects/$id" "$wd/claude-json"
    cj="$wd/claude-json/$id.json"
    [ -f "$cj" ] || (umask 077; printf '{}' > "$cj")
    ${pkgs.jq}/bin/jq 'del(.env, .apiKeyHelper, .statusLine, .awsAuthRefresh, .awsCredentialExport, .otelHeadersHelper)
      | (.hooks // {}) |= with_entries(.value |= (map(.hooks |= map(select(.type == "command" and ((.command // "") | test("claude-sync|tmux-claude-state|memory-lint|notify-send") | not))))
      | map(select(.hooks | length > 0))))' "$H/.claude/settings.json" > "$wd/settings.json" \
      || { echo "deepseek-worker: cannot filter ~/.claude/settings.json" >&2; exit 1; }
    args=(--unshare-all --die-with-parent --new-session)
    ${sbRoot}
    args+=(--dev /dev --proc /proc
          --tmpfs /run --symlink "$(readlink -f /run/current-system)" /run/current-system --perms 0700 --dir "/run/user/$u"
          --tmpfs /tmp --tmpfs /var --symlink ../run /var/run --tmpfs "$H" --tmpfs /nix/store/.links)
    for d in /mnt /media /etc/secrets /nix/var/nix/daemon-socket; do [ -d "$d" ] && args+=(--tmpfs "$d"); done
    # Tools: HM packages live in /etc/profiles/per-user (outside $HOME); ~/.nix-profile is a symlink into this.
    [ -d "$H/.local/state/nix" ] && args+=(--ro-bind "$H/.local/state/nix" "$H/.local/state/nix")
    [ -L "$H/.nix-profile" ] && args+=(--symlink "$(readlink "$H/.nix-profile")" "$H/.nix-profile")
    for p in "$H/.config/git" "$H/.gitconfig"; do [ -e "$p" ] && args+=(--ro-bind "$p" "$p"); done
    args+=(--dir "$H/.claude" --ro-bind "$wd/settings.json" "$H/.claude/settings.json"
           --bind "$wd/projects/$id" "$H/.claude/projects/$slug" --bind "$cj" "$H/.claude.json" --chdir "$r")
    [ -f "$H/.claude/CLAUDE.md" ] && args+=(--ro-bind "$H/.claude/CLAUDE.md" "$H/.claude/CLAUDE.md")
    if [ "$write" = 1 ]; then
      args+=(--bind "$r" "$r")
      # Existing agent/shell config stays read-only; new files (e.g. a globally ignored .claude/settings.local.json
      # with a hook) are not in `git diff`, hence the ctime report after the run.
      for p in "$r/.claude" "$r/.mcp.json" "$r/.envrc" "$r/CLAUDE.md" "$r/CLAUDE.local.md" "$r/.husky" "$r/.githooks"; do
        # Not a symlink: binding one would expose its target outside the repo.
        [ -e "$p" ] && [ ! -L "$p" ] && args+=(--ro-bind "$p" "$p")
      done
    else
      args+=(--ro-bind "$r" "$r")
    fi
    for p in "$H/.dotfiles/.claude/hooks" "$H/.dotfiles/.claude/context"; do [ -d "$p" ] && args+=(--ro-bind "$p" "$p"); done
    m() {
      local p=$1 t
      if [ -L "$p" ]; then t=$(readlink -f "$p") || return 0; case "$t" in "$r"/*) p=$t ;; *) return 0 ;; esac; fi
      if [ -d "$p" ]; then args+=(--perms 0555 --tmpfs "$p"); hidden+="$p"$'\n'; elif [ -e "$p" ]; then args+=(--ro-bind /dev/null "$p"); fi
    }
    list=$(mktemp); tmp=$(mktemp); repos=$(mktemp); rd=""; relay=""
    trap 'rm -f "$list" "$tmp" "$repos"; [ -n "$relay" ] && kill "$relay" 2>/dev/null; [ -n "$rd" ] && rm -rf "$rd"' EXIT
    fail() { echo "deepseek-worker: cannot list $1, refusing to start" >&2; exit 1; }
    # find's errors are dirs this user cannot read (leftyworkout/data/db, docker-owned): unreadable inside too.
    find "$r" -mindepth 2 \( -name node_modules -o -name .git \) -prune -name .git -printf '%h\0' > "$repos" 2>/dev/null || true
    # Newline-separated bookkeeping below: refuse a nested repo whose path holds a newline instead of missing it.
    [ "$(tr -cd '\n' < "$repos" | wc -c)" = 0 ] || { echo "deepseek-worker: a nested repo path contains a newline, refusing to start" >&2; exit 1; }
    # A nested repo inside an already hidden dir is skipped: bwrap cannot create mount points in a 0555 tmpfs.
    hidden=""
    while IFS= read -r q; do
      [ -e "$q/.git" ] || continue
      skip=0; while IFS= read -r d; do [ -n "$d" ] && case "$q/" in "$d"/*) skip=1 ;; esac; done <<< "$hidden"
      [ "$skip" = 1 ] && continue
      # Ignored paths (dirs end in /), git-crypt files and secret-looking names, tracked or not (my_homelab
      # commits its .env files in plaintext).
      git -C "$q" ls-files -z -o -i --exclude-standard --directory > "$list" || fail "$q"
      git -C "$q" ls-files -z --cached --others --exclude-standard > "$tmp" || fail "$q"
      git -C "$q" check-attr -z --stdin filter < "$tmp" \
        | ${pkgs.gawk}/bin/awk -v RS='\0' -v ORS='\0' 'NR % 3 == 1 { f = $0 } NR % 3 == 0 && $0 == "git-crypt" { print f }' >> "$list" || fail "$q"
      { grep -zE '(^|/)(\.env[^/]*|[^/]*\.env|[^/]*\.(key|pem|p12|pfx|jks|keystore|kdbx|age|bundle)|[^/]*(secret|credential|token|passw)[^/]*|id_(rsa|ed25519|ecdsa)[^/]*)$' "$tmp" >> "$list" || [ $? = 1 ]; } || fail "$q"
      while IFS= read -r -d "" f; do m "$q/''${f%/}"; done < "$list"
      m "$q/.git"
    done < <(printf '%s\n' "$r"; tr '\0' '\n' < "$repos")
    for s in /nix/store/*-source/secrets/domains.nix; do [ -e "$s" ] && args+=(--perms 0555 --tmpfs "''${s%/secrets/domains.nix}"); done
    # Env: allowlist from the caller, a caller's ANTHROPIC_* dropped, then the DeepSeek settings (key excluded: fd 3).
    # (nixpkgs' non-interactive bash has no compgen)
    while IFS= read -r -d "" kv; do v=''${kv%%=*}; case "$v" in ANTHROPIC_*) unset "$v" 2>/dev/null || true ;; esac; done < <(env -0)
    ${dsExports}
    unset ANTHROPIC_AUTH_TOKEN
    args+=(--clearenv --setenv HOME "$H" --setenv SHELL ${pkgs.bash}/bin/bash --setenv XDG_RUNTIME_DIR "/run/user/$u"
           --setenv HTTPS_PROXY http://127.0.0.1:8443 --setenv https_proxy http://127.0.0.1:8443)
    while IFS= read -r -d "" kv; do
      v=''${kv%%=*}
      case "$v" in ANTHROPIC_AUTH_TOKEN) ;;
        PATH|USER|LOGNAME|TERM|COLORTERM|LANG|LANGUAGE|LC_*|TZ|TZDIR|LOCALE_ARCHIVE*|NIX_PATH|NIX_PROFILES|NIX_SSL_CERT_FILE|SSL_CERT_FILE|XDG_CONFIG_DIRS|XDG_DATA_DIRS|EDITOR|VISUAL|PAGER|ENV_PROFILE|ANTHROPIC_*|CLAUDE_CODE_SUBAGENT_MODEL|CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC|API_TIMEOUT_MS)
          args+=(--setenv "$v" "''${kv#*=}") ;;
      esac
    done < <(env -0)
    rd=$(mktemp -d "/run/user/$u/deepseek-worker.XXXXXX")
    ${pkgs.socat}/bin/socat UNIX-LISTEN:"$rd/p.sock",fork,max-children=16,mode=600 EXEC:${dsConnect} 2>/dev/null &
    relay=$!
    for _ in $(seq 100); do [ -S "$rd/p.sock" ] && break; sleep 0.05; done
    # The socket only: binding $rd let the worker write into /run/user/$UID.
    args+=(--bind "$rd/p.sock" /tmp/.ds/p.sock)
    rm -f "$list" "$tmp" "$repos"
    : > "$rd/start"
    rc=0
    ${pkgs.bubblewrap}/bin/bwrap "''${args[@]}" -- ${dsInner} "$@" 3< <(printf '%s' "$k") || rc=$?
    if [ "$write" = 1 ]; then
      # ctime, not mtime: touch -d cannot fake it. Never let the report abort the script (set -e + head's SIGPIPE
      # or one unreadable dir killed it before, Opus review): full list kept in a file, names through cat -v
      # (escape codes in a name could rewrite the terminal), find's errors shown (a dir chmod'ed unreadable hides
      # what is inside it).
      mkdir -p "$wd/reports"
      rep="$wd/reports/$id-$(date +%Y%m%d-%H%M%S).txt"
      find "$r" -path "$r/.git" -prune -o -cnewer "$rd/start" -print0 > "$rd/ch" 2> "$rd/ferr" || true
      n=$(tr -cd '\0' < "$rd/ch" | wc -c)
      ${pkgs.gawk}/bin/awk -v RS='\0' '{ gsub(/\n/, "\\n"); print }' "$rd/ch" | cat -v > "$rep" || true
      if [ "$n" -gt 0 ] || [ -s "$rd/ferr" ]; then
        { echo "deepseek-worker: $n paths created/changed during the run (review these, not only git diff; full list: $rep):"
          head -200 "$rep" || true
          [ "$n" -le 200 ] || echo "… $((n - 200)) more in $rep"
          [ -s "$rd/ferr" ] && { echo "deepseek-worker: unreadable during the check (inspect by hand):"; cat -v "$rd/ferr"; }
        } >&2 || true
      fi
    fi
    exit "$rc"
  '';

  # OpenCode 2.x clients attach to one background service by default; its config (OPENCODE_CONFIG, the rofi
  # and opencode-nas model overlays) and its env (TMUX_PANE for tmux-state.js) are those of whichever process
  # started it. --standalone restores 1.x's one server per TUI. Service/server management passes through.
  opencodeWrapper = pkgs.writeShellScriptBin "opencode" ''
    o=${pkgs-unstable.opencode}/bin/opencode
    case "''${1:-}" in serve|service|acp|pair|upgrade|update|uninstall|-h|--help|-v|--version|--completions) exec "$o" "$@" ;; esac
    for a in "$@"; do case "$a" in --standalone|--server|--server=*) exec "$o" "$@" ;; esac; done
    exec "$o" --standalone "$@"
  '';

  opencodeConfig = {
    "$schema" = "https://opencode.ai/config.json";
    # deepseek: usable only where DEEPSEEK_API_KEY is set (opencode-deepseek); a 2.x overlay cannot re-allow a
    # provider the global policies deny (measured 2026-11-09: "Model unavailable: deepseek/deepseek-v4-pro").
    enabled_providers = localProviders ++ lib.optional deepseekEnable "deepseek";
    permission = permission;
    # Tool output above this is saved to disk and truncated in context (default 51200 B);
    # the NAS 27B decodes at ~25 tok/s past 85k context, every 10k tokens counts.
    tool_output = { max_bytes = 32768; max_lines = 1000; };
    provider = lib.optionalAttrs (models != [ ]) {
      ollama = {
        npm = "@ai-sdk/openai-compatible";
        name = "Ollama (DESK GPU)";
        options.baseURL = host;
        models = modelAttrs;
      };
    } // extraProviderAttrs;
  } // lib.optionalAttrs (defaultModel != "") { model = defaultModel; }
    // lib.optionalAttrs (instructions != [ ]) { inherit instructions; };
in
{
  config = lib.mkIf enabled {
    assertions = [{
      assertion = models != [ ] || !(lib.hasPrefix "ollama/" defaultModel);
      message = "openCodeDefaultModel = ${defaultModel} but openCodeModels is empty: no ollama provider is generated";
    } {
      assertion = lib.all (p: p == "deepseek") externalProviders;
      message = "opencode-external passes only the DeepSeek key into its per-repo sandbox (fd 3 -> DEEPSEEK_API_KEY); add the key handling for ${toString externalProviders} first";
    }];
    home.packages = [ (lib.hiPrio opencodeWrapper) ] ++ lib.optional (externalProviders != [ ]) externalWrapper
      ++ lib.optionals deepseekEnable [ deepseekOpencode claudeDeepseek deepseekWorker ];

    # OpenCode MERGES its config sources rather than replacing them, and a path
    # given in OPENCODE_CONFIG outranks ~/.config/opencode/opencode.json. That is
    # what lets the store file below stay read-only and declarative while the
    # rofi menu still changes the default model: the overlay carries nothing but
    # `{"model": ...}`, and the providers keep coming from Nix.
    #
    # Verified: with the overlay present the provider survives and only `model`
    # changes; with the file ABSENT OpenCode falls back to the Nix default and
    # warns about nothing. So there is deliberately no activation step creating
    # it — a missing overlay is a valid state, not an error to paper over.
    home.sessionVariables.OPENCODE_CONFIG = runtimeConfig;

    # A store symlink is safe here: OpenCode keeps credentials and session state
    # in ~/.local/share/opencode, and only READS this file.
    home.file.".config/opencode/opencode.json".text =
      builtins.toJSON opencodeConfig;
    # Global plugins dir (loaded for every project): deploy/infra rules, the Claude Code hooks' equivalent.
    home.file.".config/opencode/plugin/deploy-guard.js".source = ./plugins/deploy-guard.js;
    # tmux tab-state icons, same script as Claude Code's hooks (user/app/terminal/tmux.nix pills).
    home.file.".config/opencode/plugin/tmux-state.js".source = ./plugins/tmux-state.js;
  };
}
