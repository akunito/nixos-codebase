# `claude-mcp <server>`: how every .mcp.json server starts (AINF-504 phase 2, 2026-11-13). It reads
# ~/.claude/mcp-env itself, so no MCP token is exported to shells, the GUI session or anything Claude runs
# (before: every Bash call, npx package and game launched from Claude inherited all of them; a umu debug log
# wrote GRAFANA_API_KEY into a transcript on 2026-10-16). Not a secrecy boundary against our own uid: the
# file is ours and the server's /proc/<pid>/environ is readable by any process of ours.
# Servers fetched from npm/PyPI run in bubblewrap inside a pasta network namespace:
#   - no $HOME, no /run (ssh-agent, docker socket), /etc/secrets and token-bearing store paths masked,
#     env = that server's variables only, cache in ~/.cache/claude-mcp/<server> (writable, persists);
#   - own netns: host loopback and abstract sockets are out of reach. Measured on DESK 2026-11-13 with
#     --share-net alone: adb :5037, postgres, redis and the Xwayland abstract socket @/tmp/.X11-unix/X1 (no
#     -auth) were all reachable from the sandbox. pasta -T/-U default to `auto` (forward the host's loopback
#     ports into the netns): they must stay `none`. Host services bound on LAN/tailnet addresses stay
#     reachable, as from any LAN peer. DNS goes through --dns-forward (measured with a LAN resolver; a
#     127.0.0.53 stub resolver on the host is not measured).
# Resolution is frozen at `pin`: uv --exclude-newer / npm --before skip every release published later, so a
# hijacked release (keyv/Mini Shai-Hulud 2026-08, wfx-loot 2026-11) never reaches a session until the pin
# moves (verified 2026-11-13: all 114 packages of the n8n tree predate the pin). After moving the pin or a
# version, delete ~/.cache/claude-mcp/<server>: npm's _npx cache is keyed by the package spec, not the date.
# claudeBrowserPort: the brave-claude CDP socket (claude-browser.nix, AINF-646); null = `brave` not enabled here.
{ pkgs, pkgs-unstable, claudeBrowserPort ? null }:
let
  pin = "2026-11-08T00:00:00Z";
  planeVersion = "0.3.5"; # PyPI 2026-10-22
  n8nVersion = "2.96.1"; # npm 2026-10-22
  mcpPyVersion = "1.30.0"; # jellyseerr's only dependency
  # Not sandboxed (needs the docker socket); rootless container, pinned by digest.
  grafanaImage = "mcp/grafana@sha256:9362bcf6aa0e44e61f645b905cec03fb346a946a34a4dafecd7f3e28d3724014";
  jellyseerrScript = ../../../templates/openclaw/jellyseerr-mcp.py;
  # Our own server (APLANE-65): the directory, so plane_inventory.py finds inventory_core.py beside it.
  inventoryMcp = ./mcp-servers;
  # babybuddy/babybuddy-mcp v1.1.0 (AINF-565): not on PyPI. Source pinned by rev + hash; its 82 dependencies come
  # from the repo's uv.lock (--frozen), so the date pin does not apply to them — bump rev, hash and review together.
  # pyproject lists ruff/mypy/pytest as runtime deps: they get installed into the cache venv, nothing runs them.
  # Two local patches (Opus review AINF-566): `next` pagination links were fetched as-is with the token as a client
  # default header (httpx ignores base_url for absolute URLs) -> follow only links under our base URL; and the notes
  # tools' `image_path` read any file the sandbox sees (/proc/self/environ holds the token) and uploaded it -> off
  # (nginx refuses multipart on /api/ anyway: Pillow 12.3.0 in the pinned image). --replace-fail breaks the build
  # if upstream changes these lines: re-check both on every bump.
  babybuddyMcpSrc = pkgs.applyPatches {
    name = "babybuddy-mcp-src";
    src = pkgs.fetchFromGitHub {
      owner = "babybuddy";
      repo = "babybuddy-mcp";
      rev = "9f32d446241c323602b23160d05e926161184d9f";
      hash = "sha256-3IG5YGVIiedh+D5OUzMsYrwnP2E9k5NhlLAaSrtWjzA=";
    };
    postPatch = ''
      substituteInPlace src/babybuddy_mcp/client.py --replace-fail \
        'url = data.get("next") or ""' \
        "$(printf '%s\n        %s' 'url = data.get("next") or ""' \
          'if url and not url.startswith(str(client.base_url).rstrip("/") + "/api/"): raise ValueError("refusing a pagination link outside BABYBUDDY_URL (AINF-566)")')"
      substituteInPlace src/babybuddy_mcp/tools/notes.py --replace-fail \
        '    path = Path(image_path)' \
        '    raise ValueError("image uploads are disabled in this deployment (AINF-566)")'
      # our tools for the fork's evolution/targets API (AINF-578 phase 5); launched through aku_main
      cp ${./babybuddy-mcp/aku_evolution.py} src/babybuddy_mcp/aku_evolution.py
      cp ${./babybuddy-mcp/aku_main.py} src/babybuddy_mcp/aku_main.py
    '';
  };
  # nixpkgs playwright-mcp (0.0.83 on 2026-12-07), not npm at runtime: no date pin applies, it moves with nixpkgs.
  # NOT its bin wrapper: that exports PLAYWRIGHT_MCP_ISOLATED=1 whenever PLAYWRIGHT_MCP_USER_DATA_DIR is unset, and
  # isolated over CDP = browser.newContext() (playwright-core coreBundle.js:74645/75785): a throwaway context without
  # the profile's cookies, which also disposes its tabs on exit (Opus audit AINF-646). Without it the default context
  # (contexts()[0]) is used: the logins Diego makes in that window. The wrapper's closure is also 2.3 GiB: only
  # playwright-test's bin/playwright references playwright-browsers (chromium/firefox/webkit); the JS we run is 19 MB,
  # copied here with the node_modules symlinks resolved so none of it is kept alive.
  playwrightMcp = pkgs.runCommand "playwright-mcp-cdp-${pkgs-unstable.playwright-mcp.version}" { } ''
    cp -rL --no-preserve=mode ${pkgs-unstable.playwright-mcp}/lib/node_modules/@playwright/mcp $out
    rm -rf $out/node_modules/.bin
    if grep -rlq -e playwright-browsers -e ${builtins.baseNameOf pkgs-unstable.playwright-mcp.outPath} $out; then
      echo "playwright-mcp-cdp: copy still references the browsers or the wrapper" >&2; exit 1
    fi
  '';
  playwrightNode = pkgs-unstable.nodejs_24;
  python = pkgs-unstable.python313;
  uv = pkgs-unstable.uv;
  node = pkgs.nodejs_22;
  dnsAddr = "169.254.1.53";
  resolvConf = pkgs.writeText "claude-mcp-resolv.conf" "nameserver ${dnsAddr}\n";
  # bash: npm exec runs the package bin through `sh -c`.
  boxPath = "${uv}/bin:${python}/bin:${node}/bin:${pkgs.bashNonInteractive}/bin:${pkgs.coreutils}/bin";
in
pkgs.writeShellApplication {
  name = "claude-mcp";
  runtimeInputs = [ pkgs.coreutils ];
  text = ''
    # Start over with an empty env: unset-by-name misses non-identifier names and exported functions, and a
    # caller-exported v1/cmd would keep its export flag. Only non-secret values go on argv here.
    if [ -z "''${CLAUDE_MCP_CLEAN:-}" ]; then
      exec ${pkgs.coreutils}/bin/env -i CLAUDE_MCP_CLEAN=1 HOME="$HOME" PATH="$PATH" \
        ''${XDG_CACHE_HOME:+"XDG_CACHE_HOME=$XDG_CACHE_HOME"} ''${DOCKER_HOST:+"DOCKER_HOST=$DOCKER_HOST"} \
        ''${XDG_RUNTIME_DIR:+"XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR"} "$0" "$@"
    fi
    unset CLAUDE_MCP_CLEAN

    srv=''${1:-}
    cache="''${XDG_CACHE_HOME:-$HOME/.cache}/claude-mcp/$srv"
    # where the cache appears inside the sandbox; per server below
    inner=/cache
    f="$HOME/.claude/mcp-env"
    # IRIN-39: secrets-free machines (Aga's LAPTOP_A/LAPTOP_YOGA cannot decrypt domains.nix) get per-person
    # tokens from a hand-placed ~/.secrets/claude-mcp.env instead of the store; it only fills keys mcp-env lacks,
    # and is ignored unless it is ours and not group/world-accessible.
    f2="$HOME/.secrets/claude-mcp.env"
    declare -A sec=()
    load() {
      local line k
      while IFS= read -r line || [ -n "$line" ]; do
        k=''${line%%=*}
        [[ $k =~ ^[A-Z][A-Z0-9_]*$ ]] && [ "$k" != "$line" ] && [ -z "''${sec[$k]:-}" ] && sec[$k]=''${line#*=}
      done < "$1"
      # The loop's status is the last line's test: a trailing comment/blank/duplicate key returned 1 and, as a
      # function, errexit killed every server silently (Opus audit IRIN-39, reproduced). Plain KEY=value lines only.
      return 0
    }
    [ -r "$f" ] && load "$f"
    if [ -r "$f2" ]; then
      if [ -O "$f2" ] && [ "$(stat -c %a "$f2")" -le 700 ] && [ $(( 0$(stat -c %a "$f2") & 077 )) -eq 0 ]; then
        load "$f2"
      else
        echo "claude-mcp: ignoring $f2 (must be a regular file owned by you, no group/other permissions)" >&2
      fi
    fi
    need() {
      local k
      for k in "$@"; do
        [ -n "''${sec[$k]:-}" ] || { echo "claude-mcp $srv: $k missing in $f (or $f2)" >&2; exit 1; }
      done
    }
    # Export one credential under the name the server expects (put NAME KEY_IN_FILE).
    put() { export "$1=''${sec[$2]}"; }
    uv_env() {
      export UV_CACHE_DIR=/cache/uv UV_TOOL_DIR=/cache/tools UV_PYTHON=${python}/bin/python3 \
        UV_PYTHON_DOWNLOADS=never UV_NO_PROGRESS=1 UV_EXCLUDE_NEWER=${pin}
    }

    case "$srv" in
      plane)
        need PLANE_API_KEY PLANE_BASE_URL PLANE_WORKSPACE_SLUG
        cmd=(uvx "plane-mcp-server==${planeVersion}" stdio)
        pre() {
          uv_env
          put PLANE_API_KEY PLANE_API_KEY; put PLANE_BASE_URL PLANE_BASE_URL
          put PLANE_WORKSPACE_SLUG PLANE_WORKSPACE_SLUG
        }
        ;;
      n8n)
        need N8N_MCP_API_KEY N8N_MCP_BASE_URL
        cmd=(npm exec --package="n8n-mcp@${n8nVersion}" -- n8n-mcp)
        pre() {
          put N8N_API_KEY N8N_MCP_API_KEY
          export N8N_API_URL="''${sec[N8N_MCP_BASE_URL]}/api/v1" WEBHOOK_SECURITY_MODE=permissive npm_config_cache=/cache/npm npm_config_before=${pin} \
            npm_config_yes=true npm_config_update_notifier=false npm_config_fund=false npm_config_audit=false \
            npm_config_ignore_scripts=true
        }
        ;;
      jellyseerr)
        need JELLYSEERR_URL JELLYSEERR_API_KEY
        cmd=(uv run --no-project --with "mcp==${mcpPyVersion}" python ${jellyseerrScript})
        # RATE_LIMIT_DIR: /tmp is a fresh tmpfs per start, the script's rate-limit state must outlive it.
        pre() {
          uv_env
          put JELLYSEERR_URL JELLYSEERR_URL; put JELLYSEERR_API_KEY JELLYSEERR_API_KEY
          export RATE_LIMIT_DIR=/cache
        }
        ;;
      plane-inventory)
        # Same key and workspace as the Plane MCP: inventory calls run as that key's user.
        need PLANE_API_KEY PLANE_BASE_URL PLANE_WORKSPACE_SLUG
        cmd=(uv run --no-project --with "mcp==${mcpPyVersion}" python ${inventoryMcp}/plane_inventory.py)
        pre() {
          uv_env
          put PLANE_API_KEY PLANE_API_KEY; put PLANE_BASE_URL PLANE_BASE_URL
          put PLANE_WORKSPACE_SLUG PLANE_WORKSPACE_SLUG
        }
        ;;
      babybuddy)
        # Runs as the person's Baby Buddy user, claude-akunito or claude-aga (IRIN-39; add/change/view, no delete, not superuser; change_* still lets it overwrite
        # anyone's entries). First start on a machine downloads ~82 locked packages (ruff, mypy included). The project itself is not
        # installed (no hatchling build): PYTHONPATH points at the store source, uv only syncs the locked deps.
        # uv 0.13.5 `run` has no --no-install-project, so sync first; its output goes to stderr (stdout is the MCP pipe).
        need BABYBUDDY_URL BABYBUDDY_TOKEN
        # --norc (measured 2026-11-30): Claude Code's stdin is a socketpair, and bash -c with a socket on stdin believes rshd/sshd
        # started it and sources /etc/bashrc → /etc/profile → set-environment, which resets PATH to the host's (not mounted here):
        # "uv: command not found", CONNECTION_CLOSED (seen on X13 and YOGA, Claude Code 2.1.329). A pipe (ssh, manual probes) does not trigger it.
        # shellcheck disable=SC2016 # $1 expands in the inner bash, on purpose
        cmd=(bash --norc -c 'uv sync --frozen --no-install-project --quiet --project "$1" >&2 && exec /cache/venv/bin/python -m babybuddy_mcp.aku_main' _ ${babybuddyMcpSrc})
        pre() {
          uv_env
          export UV_PROJECT_ENVIRONMENT=/cache/venv PYTHONPATH=${babybuddyMcpSrc}/src MCP_TRANSPORT=stdio
          # fastmcp's stdio banner asks pypi.org for a newer version on every start (Opus audit 2026-11-22);
          # PYTHONSAFEPATH: `python -m` would otherwise put the writable cwd (/cache) first on sys.path.
          export FASTMCP_CHECK_FOR_UPDATES=off FASTMCP_SHOW_SERVER_BANNER=false PYTHONSAFEPATH=1
          # cwd /tmp (fresh tmpfs): config.py and fastmcp read .env from the cwd, and /cache persists (AINF-566).
          workdir=/tmp
          put BABYBUDDY_URL BABYBUDDY_URL; put BABYBUDDY_TOKEN BABYBUDDY_TOKEN
        }
        ;;
      grafana)
        need GRAFANA_URL GRAFANA_API_KEY
        docker=$(command -v docker) || { echo "claude-mcp grafana: docker not found" >&2; exit 1; }
        # Fixed PATH so a first pull can still find docker-credential-* helpers.
        export PATH="/run/current-system/sw/bin:$HOME/.nix-profile/bin"
        put GRAFANA_URL GRAFANA_URL; put GRAFANA_SERVICE_ACCOUNT_TOKEN GRAFANA_API_KEY
        exec "$docker" run --rm -i -e GRAFANA_URL -e GRAFANA_SERVICE_ACCOUNT_TOKEN ${grafanaImage} -t stdio --disable-write
        ;;
      brave)
        ${if claudeBrowserPort == null then ''
        echo "claude-mcp brave: claudeBrowserEnable is off on this machine" >&2
        exit 1
        '' else ''
        # Connects lazily (first tool call); the socket unit starts Brave then. pasta forwards only this port from the
        # sandbox to the host loopback. The sandbox is NOT the boundary for this server: over CDP it drives a Brave that
        # runs on the host (file:// navigation, Browser.setDownloadBehavior to any path), so what holds is the
        # browser_run_code_unsafe deny (claude-code.nix, matched by the server name `brave` only) and playwright's own
        # URL/file checks (Opus audit AINF-646). --no-webmcp: otherwise any page can add tools, with descriptions it
        # writes, to Claude's tool list (playwright-core coreBundle.js 66211-66249, on by default). The cache sits at its host path inside, so the absolute snapshot/screenshot
        # paths the server prints can be read on the host.
        # --cdp-timeout 60 s: the first connection waits for Brave's start (brave-claude.service waits up to 30 s for CDP).
        cmd=(${playwrightNode}/bin/node ${playwrightMcp}/cli.js --cdp-endpoint http://127.0.0.1:${toString claudeBrowserPort}
          --cdp-timeout 60000 --output-dir "$cache/out" --file-paths absolute --output-max-size 268435456 --no-webmcp)
        inner=$cache
        tcpns=${toString claudeBrowserPort}
        pre() { :; }
        ''}
        ;;
      headers-jl-onboard)
        # headersHelper of the HTTP jl-onboard server: header JSON on stdout.
        need JL_ENGINE_TOKEN
        printf '{"Authorization":"Bearer %s"}\n' "''${sec[JL_ENGINE_TOKEN]}"
        exit 0
        ;;
      *)
        echo "usage: claude-mcp plane|plane-inventory|n8n|jellyseerr|babybuddy|grafana|brave|headers-jl-onboard" >&2
        exit 2
        ;;
    esac

    mkdir -p "$cache"
    args=(--unshare-all --share-net --die-with-parent --new-session
      --ro-bind /nix/store /nix/store --ro-bind /etc /etc --ro-bind ${resolvConf} /etc/resolv.conf
      --ro-bind /usr/bin/env /usr/bin/env --ro-bind /bin/sh /bin/sh
      --proc /proc --dev /dev --tmpfs /tmp --bind "$cache" "$inner")
    [ -d /etc/secrets ] && args+=(--tmpfs /etc/secrets)
    # Token-bearing store paths (pre-AINF-504 HM files and their .drv, old hm-session-vars.sh): world-readable
    # on the host, masked here so one server cannot read the others' tokens. Symlinks point into /etc/secrets.
    for p in /nix/store/*claudemcp* /nix/store/*-hm-session-vars.sh; do
      [ -L "$p" ] && continue
      if [ -d "$p" ]; then args+=(--tmpfs "$p")
      elif [ -f "$p" ]; then args+=(--ro-bind /dev/null "$p"); fi
    done
    unset DOCKER_HOST XDG_RUNTIME_DIR XDG_CACHE_HOME
    export HOME="$inner" XDG_CACHE_HOME="$inner" TMPDIR=/tmp LANG=C.UTF-8 PATH=${boxPath} \
      SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
    pre
    exec ${pkgs.passt}/bin/pasta --quiet --config-net --no-map-gw -t none -u none -T "''${tcpns:-none}" -U none \
      --dns-forward ${dnsAddr} -- ${pkgs.bubblewrap}/bin/bwrap "''${args[@]}" --chdir "''${workdir:-$inner}" -- "''${cmd[@]}"
  '';
}
