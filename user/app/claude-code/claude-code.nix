{
  config,
  pkgs,
  pkgs-unstable,
  lib,
  systemSettings,
  userSettings,
  ...
}:

let
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  isDesktop = (systemSettings.developmentToolsEnable or false) || (systemSettings.developmentToolsMinimalEnable or false);
  # Standalone mode: claudeCodeEnable without full developmentToolsEnable (for VPS/headless)
  isStandalone = (systemSettings.claudeCodeEnable or false) && !isDesktop;
  # AINF-613: claude.ai connectors (account-wide Gmail/Calendar/Docs) never loaded. Read in 2.1.329's bundle:
  # process.env.ENABLE_CLAUDEAI_MCP_SERVERS in ["0","false","no","off"] -> "[claudeai-mcp] Disabled via env_var".
  connectorsOff = systemSettings.claudeAiConnectorsDisable or false;
  voiceEnable = systemSettings.claudeCodeVoiceEnable or false;
  dotfilesPath = systemSettings.dotfilesPath or "/home/${userSettings.username}/.dotfiles";
  # brave-claude (AINF-646, claude-browser.nix): the `brave` server of .mcp.json; machines without the flag reject it
  # through disabledMcpjsonServers, which Claude Code 2.1.332 checks before enableAllProjectMcpServers (bundle fn Tlt).
  browserEnable = systemSettings.claudeBrowserEnable or false;
  # .mcp.json names whose disabledMcpjsonServers entry the activation merge owns (added/removed from base)
  managedDisabledMcpjson = [ "brave" ];

  # Cross-machine state sync (memory/skills/sessions ↔ VPS hub); hooks below, rest in claude-sync.nix
  cs = import ./claude-sync-pkg.nix { inherit pkgs pkgs-unstable lib systemSettings userSettings; };
  claudeSyncBin = "${cs.package}/bin/claude-sync";

  # Claude config Nextcloud backup
  claudeBackupToNextcloudEnable = systemSettings.claudeBackupToNextcloudEnable or false;
  nextcloudFolder = systemSettings.nextcloudSyncFolder or "/home/${userSettings.username}/Nextcloud";

  # Notification command: notify-send on desktop, no-op on headless
  notificationCommand =
    if isDarwin then
      "osascript -e 'display notification \"Needs your attention\" with title \"Claude Code\"'"
    else if isDesktop && (systemSettings.gpuType or "none") != "none" then
      "notify-send -u normal -t 10000 -i dialog-information 'Claude Code' 'Needs your attention'"
    else
      "true"; # no-op on headless/VPS

  # Jellyseerr MCP credentials (media search/request)
  jellyseerrApiKey = systemSettings.jellyseerrApiKey or "";
  jellyseerrUrl = systemSettings.jellyseerrUrl or "http://100.64.0.1:5055";

  # Claude Code read-only mode (deny edit/write tools)
  claudeCodeReadOnly = systemSettings.claudeCodeReadOnly or false;

  # Plane MCP credentials
  planeApiToken = systemSettings.planeApiToken or "";
  planeApiUrl = systemSettings.planeApiUrl or "";
  planeWorkspaceSlug = systemSettings.planeWorkspaceSlug or "";

  # Grafana MCP credentials
  grafanaMcpToken = systemSettings.grafanaMcpToken or "";
  grafanaMcpUrl = systemSettings.grafanaMcpUrl or "";

  # n8n MCP credentials
  n8nMcpApiKey = systemSettings.n8nMcpApiKey or "";
  n8nMcpUrl = systemSettings.n8nMcpUrl or "";

  # jl-onboard MCP credentials (hosted HTTP transport — only bearer token needed)
  jlOnboardAccessToken = systemSettings.jlOnboardAccessToken or "";

  # Build the settings.json structure
  # NOTE: MCP servers are NOT configured here — Claude Code reads them from
  # .mcp.json (project-scoped) or ~/.claude.json (user-scoped), NOT settings.json.
  # Every server there runs `claude-mcp <server>` (mcp-launcher.nix), which reads ~/.claude/mcp-env itself.
  settingsJson = lib.optionalAttrs cs.enable {
    # transcripts kept this long on every synced machine (hub ages out one day earlier)
    cleanupPeriodDays = systemSettings.claudeSyncRetentionDays or 90;
  } // lib.optionalAttrs (systemSettings.claudeCodeTuiFullscreen or false) {
    tui = "fullscreen";
  } // lib.optionalAttrs voiceEnable {
    voice = { enabled = true; mode = "hold"; }; # hold Space; inserts without submitting (tap submits on the 2nd tap, unreviewed)
  } // lib.optionalAttrs ((systemSettings.claudeCodeLanguage or "") != "") {
    language = systemSettings.claudeCodeLanguage;
  } // lib.optionalAttrs (!browserEnable) {
    disabledMcpjsonServers = [ "brave" ];
  } // lib.optionalAttrs (userSettings.daneelEnable or false) {
    # tells Daneel's bar how much of the context is used, and shows it as Claude's status line: with tui=fullscreen any status line takes its row,
    # even an empty one (measured on 2.1.337), so it says something there (the activation merge never replaces a status line of one's own)
    statusLine = { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-ctx.sh"; };
  } // {
    # auto-mode classifier rules (allow / soft_deny / environment): one file for every machine, force-synced on
    # activation like hooks — they used to live only in DESK's settings.json, so X13/DESK_W11 kept blocking deploys
    autoMode = builtins.fromJSON (builtins.readFile ./auto-mode.json);
    # user-level, so it applies to every repo; force-synced key by key on activation
    env = {
      CLAUDE_CODE_MAX_WEB_SEARCHES_PER_SESSION = "600";
    } // lib.optionalAttrs connectorsOff {
      # force-synced like the key above, but never removed: turning the flag off needs a hand edit of settings.json
      ENABLE_CLAUDEAI_MCP_SERVERS = "false";
    };
    permissions = {
      allow = [
        # Read-only tools (always safe)
        "Read"
        "Glob"
        "Grep"
        "WebFetch"
        "WebSearch"

        # MCP tools — Plane project management
        "mcp__plane__*"

        # MCP tools — Infrastructure monitoring & automation
        "mcp__grafana__*"
        "mcp__n8n__*"

        # MCP tools — jl-onboard (JL Engine)
        "mcp__jl-onboard__*"

        # MCP tools — Jellyseerr media (read-only auto-allowed; request_media
        # is intentionally omitted so queuing a download always prompts)
        "mcp__jellyseerr__search_media"
        "mcp__jellyseerr__get_requests"
        "mcp__jellyseerr__get_request"
        "mcp__jellyseerr__get_media"
        "mcp__jellyseerr__get_trending"
        "mcp__jellyseerr__get_discover"
        "mcp__jellyseerr__get_watch_history"
        "mcp__jellyseerr__get_library_recent"

        # Safe Bash patterns — read-only system inspection
        "Bash(ls *)"
        "Bash(cat *)"
        "Bash(head *)"
        "Bash(tail *)"
        "Bash(wc *)"
        "Bash(file *)"
        "Bash(which *)"
        "Bash(echo *)"
        "Bash(env)"
        "Bash(printenv *)"
        "Bash(pwd)"
        "Bash(whoami)"
        "Bash(hostname)"
        "Bash(uname *)"
        "Bash(df *)"
        "Bash(du *)"
        "Bash(free *)"
        "Bash(uptime)"
        "Bash(ps *)"
        "Bash(top -bn1*)"

        # Git (read-only)
        "Bash(git status*)"
        "Bash(git log*)"
        "Bash(git diff*)"
        "Bash(git branch*)"
        "Bash(git show*)"
        "Bash(git remote*)"
        "Bash(git tag*)"
        "Bash(git rev-parse*)"
        "Bash(git config --get*)"
        "Bash(git config --list*)"
        "Bash(git stash list*)"

        # Nix (read-only)
        "Bash(nix eval:*)"
        "Bash(nix flake show*)"
        "Bash(nix flake metadata*)"
        "Bash(nix flake info*)"
        "Bash(nix-instantiate --eval*)"
        "Bash(nixos-option *)"

        # Systemd inspection
        "Bash(systemctl status *)"
        "Bash(systemctl --user status *)"
        "Bash(systemctl list-units*)"
        "Bash(systemctl list-timers*)"
        "Bash(systemctl is-active*)"
        "Bash(systemctl is-enabled*)"
        "Bash(journalctl *)"

        # Docker inspection
        "Bash(docker ps*)"
        "Bash(docker logs*)"
        "Bash(docker images*)"
        "Bash(docker network ls*)"
        "Bash(docker network inspect*)"
        "Bash(docker volume ls*)"
        "Bash(docker inspect*)"

        # Network inspection
        "Bash(ip addr*)"
        "Bash(ip link*)"
        "Bash(ip route*)"
        "Bash(ss -*)"
        "Bash(ping *)"
        "Bash(curl -s *)"
        "Bash(curl --silent *)"
        "Bash(dig *)"
        "Bash(nslookup *)"

        # GitHub CLI (read-only)
        "Bash(gh pr list*)"
        "Bash(gh pr view*)"
        "Bash(gh pr status*)"
        "Bash(gh issue list*)"
        "Bash(gh issue view*)"
        "Bash(gh api *)"
        "Bash(gh repo view*)"

        # Search tools
        "Bash(tree *)"
        "Bash(find *)"
        "Bash(rg *)"
        "Bash(grep *)"

        # VPN inspection
        "Bash(tailscale status*)"
        "Bash(wg show*)"

        # === VPS_PROD remote administration (over Tailscale) ===
        # Deliberately broad: the entire remote command is a single argument to
        # ssh, so a prefix rule cannot tell `docker ps` from `docker volume rm`.
        # This grants Claude arbitrary command execution on VPS_PROD as akunito
        # (and therefore sudo too, via pam_ssh_agent_auth with a forwarded key).
        #
        # Still constrained by the deny list below, which takes precedence:
        # `Bash(ssh*nixos-rebuild*)` keeps install.sh the only deploy path.
        #
        # Added 2026-08-13 so container/stack maintenance on VPS_PROD does not
        # stall on the auto-mode classifier mid-operation, which had already
        # left the UniFi stack stopped partway through a migration.
        "Bash(ssh -A -p 56777*akunito@100.64.0.6*)"
        "Bash(ssh -tA -p 56777*akunito@100.64.0.6*)"
        "Bash(scp -P 56777*akunito@100.64.0.6*)"
      ];

      deny = [
        # brave (AINF-646): arbitrary Playwright/Node code inside the MCP server; browser_evaluate covers in-page JS
        "mcp__brave__browser_run_code_unsafe"

        # === nixos-rebuild protection (existing) ===
        "Bash(*nixos-rebuild switch*)"
        "Bash(*nixos-rebuild switch --flake*)"
        "Bash(*sudo nixos-rebuild*)"
        "Bash(ssh*nixos-rebuild*)"
        "Bash(ssh*nixos-rebuild switch*)"

        # === SSH key and credential protection ===
        "Read(~/.ssh/id_*)"
        "Read(~/.ssh/*.pem)"
        "Read(~/.ssh/*.key)"
        "Read(~/.ssh/authorized_keys)"
        # Edit(...) covers all file-editing tools (Write/Edit/NotebookEdit);
        # a Write(path) rule is never matched by permission checks.
        "Edit(~/.ssh/**)"

        # === System credential files ===
        "Read(//etc/shadow)"
        "Read(//etc/gshadow)"

        # === GPG keyring ===
        "Read(~/.gnupg/**)"
        "Edit(~/.gnupg/**)"

        # === Cloud and service credentials ===
        "Read(~/.aws/credentials)"
        "Read(~/.kube/config)"
        "Read(~/.docker/config.json)"
        "Read(~/.git-crypt/**)"
        "Read(~/.claude/.credentials.json)"
        # gh keeps its GitHub token in plain text here. Claude uses the `gh`
        # COMMAND, which reads the file itself; it never needs to see it.
        "Read(~/.config/gh/hosts.yml)"

        # === Bash variants for credential files ===
        "Bash(cat ~/.ssh/id_*)"
        "Bash(*cat /etc/shadow*)"
        "Bash(*cat /etc/gshadow*)"
        "Bash(cat ~/.gnupg/*)"
        "Bash(cat ~/.aws/credentials*)"
        "Bash(cat ~/.git-crypt/*)"
        "Bash(cat ~/.claude/.credentials.json*)"
        "Bash(cat ~/.config/gh/hosts.yml*)"
        "Bash(gh auth token*)"
        "Bash(*base64*~/.ssh/*)"

        # === Destructive git operations ===
        "Bash(git push --force*)"
        "Bash(git push -f *)"

        # === Destructive filesystem operations ===
        "Bash(rm -rf /*)"
        "Bash(rm -rf ~/*)"
      ]
      # Add read-only deny rules if claudeCodeReadOnly is enabled
      ++ lib.optionals claudeCodeReadOnly [
        "Edit(**)"
      ];
    };

    hooks = {
      PreToolUse = [
        {
          matcher = "Bash";
          hooks = [
            {
              type = "command";
              command = "${dotfilesPath}/.claude/hooks/block-nixos-rebuild.sh";
              timeout = 5;
            }
            {
              type = "command";
              command = "${dotfilesPath}/.claude/hooks/block-sensitive-files.sh";
              timeout = 5;
            }
          ];
        }
        {
          matcher = "Read|Edit|Write|Grep|Glob";
          hooks = [
            {
              type = "command";
              command = "${dotfilesPath}/.claude/hooks/block-sensitive-files.sh";
              timeout = 5;
            }
          ];
        }
        { matcher = "AskUserQuestion"; hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh ask"; timeout = 3; } ]; }
      ];

      PostToolUse = [
        # tmux tab icon (tmux-claude-state.sh): busy again after a tool ran, e.g. once a permission prompt is answered
        { matcher = ""; hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh busy"; timeout = 3; } ]; }
        {
          matcher = "WebFetch";
          hooks = [
            {
              type = "command";
              command = "${dotfilesPath}/.claude/hooks/scan-web-content.sh";
              timeout = 10;
            }
          ];
        }
        {
          matcher = "Write|Edit";
          hooks = [
            {
              type = "command";
              command = "${dotfilesPath}/.claude/hooks/doc-update-reminder.sh";
              timeout = 3;
            }
          ];
        }
      ];

      Notification = [
        {
          matcher = "";
          hooks = [
            {
              type = "command";
              command = notificationCommand;
            }
          ];
        }
        # tmux tab icon: red ! while a permission prompt or a question waits for Diego, bell for the idle reminder
        { matcher = "permission_prompt|elicitation_dialog"; hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh ask"; timeout = 3; } ]; }
        { matcher = "idle_prompt"; hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh wait"; timeout = 3; } ]; }
      ];

      UserPromptSubmit = [ { matcher = ""; hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh busy"; timeout = 3; } ]; } ];

      # Order matters: claude-sync pulls the hub first so the lint sees current memory.
      # memory-lint prints MEMORY-LINT WARN lines (index caps, orphans, dead links, project
      # memories in the wrong directory) into the session context; silent when healthy.
      # profile-context prints the per-machine rules of .claude/context/*.md for $ENV_PROFILE into
      # every project's session (rootless docker on DESK/X13, rbuild on DESK_W11);
      # it runs again on compact because the injected text does not survive compaction.
      SessionStart = [
        {
          matcher = "startup|resume|clear|fork";
          hooks =
            lib.optionals cs.enable [ { type = "command"; command = "${claudeSyncBin} hook-start"; timeout = 60; } ]
            ++ [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/memory-lint.sh"; timeout = 10; }
                 { type = "command"; command = "${dotfilesPath}/.claude/hooks/profile-context.sh"; timeout = 5; }
                 { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh start"; timeout = 3; } ];
        }
        {
          matcher = "compact";
          hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/profile-context.sh"; timeout = 5; } ];
        }
      ];
      # claude-sync: push after every turn; flag unpushed code on exit (hook-start is in SessionStart above)
      # handback-guard blocks a final message that hands a test to Diego (rule + measured precision in the script)
      Stop = [
        {
          matcher = "";
          hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh done"; timeout = 3; }
                    { type = "command"; command = "${dotfilesPath}/.claude/hooks/handback-guard.sh"; timeout = 5; } ]
            ++ lib.optionals cs.enable [ { type = "command"; command = "${claudeSyncBin} hook-stop"; timeout = 10; } ];
        }
      ];
      SessionEnd = [
        {
          matcher = "";
          hooks = [ { type = "command"; command = "${dotfilesPath}/.claude/hooks/tmux-claude-state.sh clear"; timeout = 3; } ]
            ++ lib.optionals cs.enable [ { type = "command"; command = "${claudeSyncBin} hook-end"; timeout = 1; } ];
        }
      ];
    };
  };

  # MCP credentials live only in ~/.claude/mcp-env, read by `claude-mcp` (mcp-launcher.nix); never in the
  # shell or GUI session env. AINF-504: with the flag, that file is /etc/secrets/claude-mcp.env (not the store).
  mcpFromSecrets = systemSettings.claudeMcpEnvFromSecrets or false;
  mcpSecretFile = "/etc/secrets/claude-mcp.env";
  mcpLauncher = import ./mcp-launcher.nix {
    inherit pkgs pkgs-unstable;
    claudeBrowserPort = if browserEnable then systemSettings.claudeBrowserCdpPort or 9233 else null;
  };

in
{
  imports = [
    ./claude-sync.nix # package, `claude` wrapper, 15-min timer (flag claudeSyncEnable)
    ./projects-workspace.nix # ~/Projects router + settings + .mcp.json (flag claudeProjectsWorkspaceEnable)
    ../rea/rea.nix # REA sandbox launchers (flag reaSandboxEnable; AINF-408)
    ./claude-browser.nix # brave-claude: own Brave profile on its workspace, CDP for the `brave` MCP server (flag claudeBrowserEnable; AINF-646)
    ./local-backend.nix # `nas-ask` + `opencode-nas` on the NAS 3090 llama-server (flag claudeCodeLocalBackendUrl; claude-nas retired 2026-10-16)
  ];

  # the same way rea.nix starts its sessions; settings.json env above is the second layer (any launcher)
  home.sessionVariables.ENABLE_CLAUDEAI_MCP_SERVERS = lib.mkIf connectorsOff "false";
  systemd.user.sessionVariables.ENABLE_CLAUDEAI_MCP_SERVERS = lib.mkIf connectorsOff "false";

  # Standalone mode: install claude-code + nodejs (for npx/MCP) without full dev IDEs
  home.packages = [ mcpLauncher ] ++ lib.optionals isStandalone [
    cs.claudeCode              # Claude Code CLI, pkgs-unstable minus the alsa LD_LIBRARY_PATH prefix (AINF-447)
    pkgs.nodejs_22                 # Node.js for npx (the MCP servers get their own copy through claude-mcp)
    pkgs-unstable.uv               # Python package runner (uvx; the MCP servers get their own copy through claude-mcp)
    pkgs-unstable.git-crypt        # Transparent file encryption in git (unstable to dedupe across modules)
    # Reading a CI failure needs auth: unauthenticated api.github.com allows 60
    # requests an hour, artifacts need a token even on a public repo, and job
    # logs need admin rights. Diagnosing one windows-only test failure burned
    # the whole hourly budget (2026-09-21).
    pkgs.gh
  ] ++ lib.optional (voiceEnable && pkgs.stdenv.hostPlatform.isLinux) pkgs.alsa-utils; # `arecord` fallback for dictation (claudeCodeVoiceEnable in lib/defaults.nix)

  # Generate settings JSON as a base reference file (for the activation script to copy from)
  # This is NOT the actual settings.json — it's a template stored in ~/.config/
  xdg.configFile."claude-settings-base.json" = {
    text = builtins.toJSON settingsJson;
  };

  # AINF-636: `language` also tells Claude to use it "for all explanations, comments, and communications" (2.1.329
  # prompt), so machines that set it get a user-level rule keeping repo writing in the repo's language. Regular file,
  # not an HM symlink: the docs (memory.md, 2026-12-01) don't say whether a symlinked ~/.claude/rules file loads.
  # Removed again (marker-checked) when the flag is unset.
  home.activation.claudeWrittenLanguageRule = lib.hm.dag.entryAfter [ "linkGeneration" ] (let
    rule = "$HOME/.claude/rules/written-language.md";
    marker = "<!-- managed by claude-code.nix (claudeCodeLanguage, AINF-636) -->";
    lang = systemSettings.claudeCodeLanguage or "";
    text = ''
      ${marker}
      # Written language

      The `language` setting sets only the chat language and voice dictation. It never sets what is written into a repository: documents, notes, code comments, commit messages, Plane tickets and memory files follow that repository's `CLAUDE.md` language rule (including the translated copies it asks for), and English where it has none.
    '';
  in if lang != "" then ''
    mkdir -p "$HOME/.claude/rules"
    printf '%s' ${lib.escapeShellArg text} > "${rule}.tmp" && mv "${rule}.tmp" "${rule}"
  '' else ''
    if [ -f "${rule}" ] && head -n1 "${rule}" | grep -qF ${lib.escapeShellArg marker}; then rm -f "${rule}"; fi
  '');

  # Claude in Chrome: Claude Code writes ~/.claude/chrome/chrome-native-host pinned
  # to its own /nix/store path. After an update + nix GC that path is gone and the
  # browser extension silently loses its native host (LAPTOP_YOGA 2026-10-01: the
  # wrapper exec'd claude-code-2.1.283's .claude-wrapped). Re-point it at the
  # profile's stable `claude` on every switch; only touches an existing wrapper.
  home.activation.claudeChromeNativeHost = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    host="$HOME/.claude/chrome/chrome-native-host"
    if [ -f "$host" ]; then
      for c in "$HOME/.nix-profile/bin/claude" "/etc/profiles/per-user/$USER/bin/claude"; do
        if [ -x "$c" ]; then
          printf '#!/bin/sh\n# Chrome native host wrapper, re-pointed by home-manager at the profile path (survives nix GC)\nexec %s --chrome-native-host\n' "$c" > "$host.tmp"
          chmod 755 "$host.tmp" && mv "$host.tmp" "$host"
          break
        fi
      done
    fi
  '';

  # Copy settings.json as a writable file (not a symlink) so Claude Code can modify it
  # (e.g., "don't ask again" permissions). Only writes on first setup or migration from symlink.
  # To force-regenerate: rm ~/.claude/settings.json && sync-user.sh
  home.activation.claudeCodeSettings = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
    settings_file="$HOME/.claude/settings.json"
    base_file="$HOME/.config/claude-settings-base.json"

    if [ -L "$settings_file" ]; then
      # Migration: replace Nix store symlink with a writable copy
      echo "Claude Code: Migrating settings.json from symlink to writable file"
      cp -L "$settings_file" "$settings_file.bak"
      rm "$settings_file"
      cp "$base_file" "$settings_file"
      chmod 644 "$settings_file"
      echo "Claude Code: Backup saved to settings.json.bak"
    elif [ ! -f "$settings_file" ]; then
      # First-time setup: create from base
      mkdir -p "$HOME/.claude"
      cp "$base_file" "$settings_file"
      chmod 644 "$settings_file"
      echo "Claude Code: Generated writable settings.json"
    else
      # Already a regular file: merge hooks from base (preserve user's other changes)
      if command -v ${pkgs.python3}/bin/python3 &>/dev/null; then
        ${pkgs.python3}/bin/python3 -c "
import json, sys
try:
    with open('$base_file') as f:
        base = json.load(f)
    with open('$settings_file') as f:
        current = json.load(f)
    # Always sync hooks from base (security-critical)
    changed = False
    for key in ['hooks', 'cleanupPeriodDays', 'autoMode']:
        if key not in base:
            continue
        if base.get(key) != current.get(key):
            current[key] = base[key]
            changed = True

    # statusLine: Daneel's (tmux-claude-ctx.sh) comes and goes with the flag; one of the user's own is never touched.
    ours = lambda s: isinstance(s, dict) and str(s.get('command', '-')).endswith('/tmux-claude-ctx.sh')
    cur_sl = current.get('statusLine')
    if cur_sl is None or ours(cur_sl):
        if 'statusLine' in base and cur_sl != base['statusLine']:
            current['statusLine'] = base['statusLine']
            changed = True
        elif 'statusLine' not in base and cur_sl is not None:
            current.pop('statusLine')
            changed = True

    # Always sync permissions.deny from base (security-critical).
    # Historically this loop only covered 'hooks', so a settings.json that had
    # lost its 'permissions' block never got the deny rules back and Claude Code
    # ran with an empty deny list. Deny is force-synced from base; the user's own
    # allow/ask entries (and any extra deny entries they added) are preserved.
    base_perms = base.get('permissions', {})
    if base_perms:
        cur_perms = current.setdefault('permissions', {})
        base_deny = base_perms.get('deny', [])
        cur_deny = cur_perms.get('deny', [])
        # base rules first, then user-added ones we don't own, order-stable
        merged_deny = base_deny + [d for d in cur_deny if d not in base_deny]
        if merged_deny != cur_deny:
            cur_perms['deny'] = merged_deny
            changed = True
        # seed allow/ask only when absent — never clobber user edits
        for key in ('allow', 'ask'):
            if key not in cur_perms and key in base_perms:
                cur_perms[key] = base_perms[key]
                changed = True

    # env: base keys win, env vars the user added by hand are kept
    base_env = base.get('env', {})
    if base_env:
        cur_env = current.setdefault('env', {})
        for k, v in base_env.items():
            if cur_env.get(k) != v:
                cur_env[k] = v
                changed = True

    # disabledMcpjsonServers: only the names in 'managed' follow base (added when base lists them, removed when it
    # does not); every other entry is the user's and stays. An empty list is dropped.
    managed = [${lib.concatMapStringsSep ", " (n: "'${n}'") managedDisabledMcpjson}]
    base_dis = base.get('disabledMcpjsonServers', [])
    cur_dis = current.get('disabledMcpjsonServers', [])
    # a null/string value would raise or iterate characters, and any exception skips the whole sync (deny rules too)
    if not isinstance(cur_dis, list):
        cur_dis = []
    new_dis = [n for n in cur_dis if n not in managed or n in base_dis] + [n for n in base_dis if n not in cur_dis]
    if new_dis != cur_dis:
        if new_dis:
            current['disabledMcpjsonServers'] = new_dis
        else:
            current.pop('disabledMcpjsonServers', None)
        changed = True

    # seeded only when absent: /tui, /voice and /config language are the user's to change afterwards
    for key in ('tui', 'voice', 'language'):
        if key in base and key not in current:
            current[key] = base[key]
            changed = True

    if changed:
        with open('$settings_file', 'w') as f:
            json.dump(current, f, indent=2)
        print('Claude Code: hooks + deny rules synced from base settings')
    else:
        print('Claude Code: settings.json up to date')
except Exception as e:
    print(f'Claude Code: hooks/deny sync failed: {e}', file=sys.stderr)
"
      else
        echo "Claude Code: settings.json exists (preserving user changes, python3 unavailable for hooks sync)"
      fi
    fi
  '';

  # The credentials file `claude-mcp` reads (KEY=value lines). The shell and GUI session no longer export these
  # (2026-11-13): the old environment.d/50-claude-mcp.conf and plasma env script are gone with the flag
  # claudeCodeGuiEnvEnable; .mcp.json servers call `claude-mcp <server>` / headersHelper instead of ${VAR}s.
  home.file.".claude/mcp-env" = (if mcpFromSecrets
    then { source = config.lib.file.mkOutOfStoreSymlink mcpSecretFile; }
    else {
    text = lib.concatStringsSep "\n" (
      lib.optional (jellyseerrApiKey != "") "JELLYSEERR_URL=${jellyseerrUrl}"
      ++ lib.optional (jellyseerrApiKey != "") "JELLYSEERR_API_KEY=${jellyseerrApiKey}"
      ++ lib.optional (planeApiToken != "") "PLANE_API_KEY=${planeApiToken}"
      ++ lib.optional (planeApiUrl != "") "PLANE_BASE_URL=${planeApiUrl}"
      ++ lib.optional (planeWorkspaceSlug != "") "PLANE_WORKSPACE_SLUG=${planeWorkspaceSlug}"
      ++ lib.optional (grafanaMcpToken != "") "GRAFANA_URL=${grafanaMcpUrl}"
      ++ lib.optional (grafanaMcpToken != "") "GRAFANA_API_KEY=${grafanaMcpToken}"
      ++ lib.optional (n8nMcpApiKey != "") "N8N_MCP_API_KEY=${n8nMcpApiKey}"
      ++ lib.optional (n8nMcpUrl != "") "N8N_MCP_BASE_URL=${n8nMcpUrl}"
      ++ lib.optional (jlOnboardAccessToken != "") "JL_ENGINE_TOKEN=${jlOnboardAccessToken}"
    ) + "\n";
    }) // {
    force = true;
  };

  # Nextcloud backup: daily compressed archive of ~/.claude/ (excludes ephemeral + credentials)
  systemd.user.services."claude-nextcloud-backup" = lib.mkIf claudeBackupToNextcloudEnable {
    Unit = {
      Description = "Backup Claude Code config to Nextcloud";
    };
    Service = {
      Type = "oneshot";
      ExecStart = let
        backupScript = pkgs.writeShellScript "claude-nextcloud-backup" ''
          set -euo pipefail
          DEST="${nextcloudFolder}/backups"
          mkdir -p "$DEST"
          # ~/.claude is live while a session runs: tar exits 1 ("file changed as we
          # read it", lock files removed mid-read) and the unit failed on 2026-10-14.
          # Exit 1 = archive complete but some members differ; only >1 is an error.
          set +e
          ${pkgs.gnutar}/bin/tar \
            --create \
            --zstd \
            --warning=no-file-changed \
            --warning=no-file-removed \
            --file "$DEST/claude-backup.tar.zst.tmp" \
            --directory="$HOME" \
            --exclude='.claude/debug' \
            --exclude='.claude/telemetry' \
            --exclude='.claude/.credentials.json' \
            --exclude='.claude/settings.json.bak' \
            --exclude='.claude/mcp-env' \
            --exclude='.claude/.oauth_refresh.lock*' \
            --exclude='.claude/*.lock' \
            .claude/
          rc=$?
          set -e
          if [ "$rc" -gt 1 ]; then rm -f "$DEST/claude-backup.tar.zst.tmp"; exit "$rc"; fi
          mv "$DEST/claude-backup.tar.zst.tmp" "$DEST/claude-backup.tar.zst"
        '';
      in "${backupScript}";
    };
  };

  systemd.user.timers."claude-nextcloud-backup" = lib.mkIf claudeBackupToNextcloudEnable {
    Unit = {
      Description = "Daily Claude Code backup to Nextcloud";
    };
    Timer = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
    Install = {
      WantedBy = [ "timers.target" ];
    };
  };
}
