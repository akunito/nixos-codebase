# brave-claude (AINF-646): a Brave profile of its own that Claude drives over CDP through the `brave` MCP server
# (`claude-mcp brave` = playwright-mcp, mcp-launcher.nix): a separate, watchable profile next to Claude in Chrome. Plan + tests:
# docs/akunito/plans/claude-browser-cdp.md.
#
# XWayland, not Wayland (measured DESK 2026-12-07, Brave 1.100 / Chromium 158, page with a rAF counter, workspace hidden):
#   - native Wayland: rAF frozen (1 frame in 2 s): sway sends no frame callbacks to a hidden surface, so Playwright's
#     "element stable" check never passes and every click times out (5 s). --disable-gpu-vsync,
#     --disable-renderer-backgrounding, --disable-backgrounding-occluded-windows, --disable-background-timer-throttling
#     and a viewport override (browser_resize) changed nothing.
#   - --ozone-platform=x11 alone: ~26/s at first, ~2/s after 30 s hidden (Xwayland's Present throttles a window that
#     gets no frame callbacks); screenshot 4-5 s. + --disable-backgrounding-occluded-windows: same.
#   - --ozone-platform=x11 --disable-gpu-vsync: ~60/s still after 30 s hidden, screenshot 0.1 s; 0 % CPU over 10 s on a
#     static page, 163 MiB (browser + renderers). This is what runs. Focus never moved (CDP Input.dispatch* goes to the
#     renderer, not through the seat); navigator.webdriver=false.
# X11 window: sway matches it by class (--class sets WM_CLASS), app_id is empty.
#
# Lifecycle: nothing runs until the first CDP connection. .mcp.json servers start with every Claude session and
# playwright-mcp connects lazily, so the socket (not the launcher) starts Brave: socket :port -> proxyd -> Brave :port+1.
# ExecStartPost holds brave-claude.service in "activating" until CDP answers, so the proxy (After=) never forwards the
# first connection to a closed port. Closing the window stops Brave and the proxy; the socket stays.
#
# Singleton (measured DESK 2026-12-14, Brave 1.101 on 26.11): the unit's main process is upstream's
# opt/brave.com/brave/brave-browser, a bash script that runs the browser WITHOUT exec (`"$HERE/brave" "$@" || true`),
# and the browser moves itself into a transient app-org.chromium.Chromium-<pid>.scope. So KillMode's SIGTERM hits bash,
# the final SIGKILL misses the scope, and the browser outlives every stop (parent becomes systemd --user). After one
# `brave-claude stop` every CDP connection started the unit again, `brave` handed the start to the live instance as
# "open a new window" and exited in ~165 ms, the unit went inactive, the BindsTo proxy dropped the connection,
# playwright-mcp retried: 12 blank windows in a minute. Hence: launch attaches to a running browser of this profile
# (waits on its pid) instead of starting a second one, and every stop path ends the browser by pid (stopBrowser):
# ExecStop, ExecStopPost for a failed start (systemd skips ExecStop then) and the CLI's stop (a stop of an already
# inactive unit runs nothing). Do NOT drop these on the theory that KillMode reaches the browser: it does not.
{ lib, pkgs, pkgs-stable, pkgs-unstable, systemSettings, ... }:
let
  enabled = systemSettings.claudeBrowserEnable or false;
  ws = systemSettings.claudeBrowserWorkspace or null;
  port = systemSettings.claudeBrowserCdpPort or 9233;
  bravePort = port + 1;
  appId = "brave-claude";
  # Same derivation as user-basic-pkgs.nix: no second Brave in the closure, and the cookie key comes from the same
  # Secret Service item (application=brave), so a fresh profile here needs no keyring setup.
  brave = if systemSettings.systemStable or false then pkgs-stable.brave else pkgs-unstable.brave;

  # pid of this profile's browser process (not a renderer/zygote/utility: those carry --type=), wherever its cgroup is.
  # Chromium rewrites its cmdline into one space-separated string (setproctitle), so match "--user-data-dir=<dir> ".
  browserPid = pkgs.writeShellScript "brave-claude-pid" ''
    udd="$HOME/.local/share/${appId}"
    for p in $(${pkgs.procps}/bin/pgrep -u "$(${pkgs.coreutils}/bin/id -u)" -f -- "--user-data-dir=$udd"); do
      c=$({ ${pkgs.coreutils}/bin/tr '\0' ' ' < "/proc/$p/cmdline"; echo " "; } 2>/dev/null) || continue
      case "$c" in *" --type="*) continue ;; esac
      case "$c" in *"--user-data-dir=$udd "*) ;; *) continue ;; esac
      case "$(${pkgs.coreutils}/bin/readlink "/proc/$p/exe" 2>/dev/null)" in */brave) echo "$p"; exit 0 ;; esac
      # a browser-process cmdline whose exe is not */brave: a Brave/nixpkgs bump renamed it and the singleton guard is off
      case "$c" in *"/brave "*) echo "brave-claude-pid: pid $p looks like this profile's browser but its exe is $(${pkgs.coreutils}/bin/readlink "/proc/$p/exe" 2>/dev/null)" >&2 ;; esac
    done
  '';

  waitCdp = pkgs.writeShellScript "brave-claude-wait-cdp" ''
    for _ in $(${pkgs.coreutils}/bin/seq 1 150); do
      if ${pkgs.curl}/bin/curl -sf -m 1 -o /dev/null http://127.0.0.1:${toString bravePort}/json/version; then
        # ours, not another browser started with the same port: the listener's command line carries this profile
        # (the profile lock keeps any other Brave off it). Not a cgroup check: Brave moves its browser process into a
        # transient app-org.chromium.Chromium-<pid>.scope of its own (measured 2026-12-07 and 12-14), out of this unit's cgroup.
        lp=$(${pkgs.iproute2}/bin/ss -Hltnp 'sport = :${toString bravePort}' | ${pkgs.gnugrep}/bin/grep -o 'pid=[0-9]*' | ${pkgs.coreutils}/bin/head -n1)
        lp=''${lp#pid=}
        # Chromium rewrites its cmdline (setproctitle): one space-separated string, so match "--user-data-dir=<dir> ".
        if [ -n "$lp" ] && { ${pkgs.coreutils}/bin/tr '\0' ' ' < "/proc/$lp/cmdline"; echo " "; } | ${pkgs.gnugrep}/bin/grep -qF -- "--user-data-dir=$HOME/.local/share/${appId} "; then exit 0; fi
        echo "brave-claude: 127.0.0.1:${toString bravePort} answers but is not this profile's Brave (listener pid ''${lp:-none})" >&2
        exit 1
      fi
      # Brave already gone: fail now (systemd still runs ExecStartPost after the main process died: a fault cost 31 s
      # per connection attempt, measured 2026-12-07)
      if [ -n "''${MAINPID:-}" ] && ! kill -0 "$MAINPID" 2>/dev/null; then
        echo "brave-claude: Brave exited during start" >&2
        exit 1
      fi
      ${pkgs.coreutils}/bin/sleep 0.2
    done
    echo "brave-claude: CDP on 127.0.0.1:${toString bravePort} not up after 30 s" >&2
    exit 1
  '';

  # --ozone-platform=x11 needs the session's Xwayland display. sway-session.env has no DISPLAY and the user manager's
  # copy can be stale (session-env.nix: it kept :0 under Sway), so ask sway which X socket it listens on (it holds
  # /tmp/.X11-unix/X<n> even while Xwayland is stopped: Xwayland runs with -terminate and sway restarts it on demand).
  launch = pkgs.writeShellApplication {
    name = "brave-claude-launch";
    runtimeInputs = [ pkgs.procps pkgs.iproute2 pkgs.gnugrep pkgs.coreutils ];
    text = ''
      sp=$(pgrep -u "$(id -u)" -x sway | head -n1 || true)
      x=""
      [ -n "$sp" ] && x=$(ss -xlpH 2>/dev/null | grep "pid=$sp," | grep -o '/tmp/.X11-unix/X[0-9]*' | head -n1 || true)
      if [ -n "$x" ]; then export DISPLAY=":''${x##*/X}"; fi
      p=$(${browserPid})
      if [ -n "$p" ]; then
        # never run `brave` while one runs on this profile: it opens a window in it and exits (header)
        echo "brave-claude: attaching to the running Brave of this profile (pid $p)" >&2
        exec tail --pid="$p" -f /dev/null
      fi
      if [ -z "''${DISPLAY:-}" ]; then echo "brave-claude: no Xwayland display found (is sway running?)" >&2; exit 1; fi
      # marks the running browser as started by this unit: ExecStopPost ends only such a browser (stopBrowserOwned)
      : > "''${XDG_RUNTIME_DIR:?}/${appId}.launched"
      exec ${brave}/bin/brave "$@"
    '';
  };

  # SIGTERM to the browser itself (never reached it before 2026-12-14, see header), SIGKILL after 15 s
  stopBrowser = pkgs.writeShellScript "brave-claude-stop-browser" ''
    ${pkgs.coreutils}/bin/rm -f "''${XDG_RUNTIME_DIR:-/run/user/$(${pkgs.coreutils}/bin/id -u)}/${appId}.launched"
    p=$(${browserPid})
    [ -n "$p" ] || exit 0
    kill -TERM "$p" 2>/dev/null || exit 0
    for _ in $(${pkgs.coreutils}/bin/seq 1 75); do kill -0 "$p" 2>/dev/null || exit 0; ${pkgs.coreutils}/bin/sleep 0.2; done
    kill -KILL "$p" 2>/dev/null || true
  '';
  # ExecStopPost: after a failed start (ExecStop skipped) end the browser only if this unit launched it, so a Brave of
  # this profile that Diego opened some other way (attach path, no flag written) survives a failed attach
  stopBrowserOwned = pkgs.writeShellScript "brave-claude-stop-owned" ''
    [ -e "''${XDG_RUNTIME_DIR:?}/${appId}.launched" ] || exit 0
    exec ${stopBrowser}
  '';

  cli = pkgs.writeShellApplication {
    name = "brave-claude";
    runtimeInputs = [ pkgs.systemd pkgs.sway ];
    text = ''
      case "''${1:-start}" in
        start) systemctl --user start ${appId}.service ;;
        show)
          systemctl --user start ${appId}.service
          ${lib.optionalString (ws != null) "swaymsg -q workspace number ${toString ws}"}
          ;;
        # the unit may already be inactive with the browser alive (header): end it by pid as well
        stop) systemctl --user stop ${appId}-cdp.service ${appId}.service; ${stopBrowser} ;;
        status) systemctl --user --no-pager status ${appId}-cdp.socket ${appId}-cdp.service ${appId}.service ;;
        *) echo "usage: brave-claude [start|show|stop|status]" >&2; exit 2 ;;
      esac
    '';
  };

  # Same wiring as session-systemd.nix `swayBound` (AINF-441).
  unitBase = {
    BindsTo = [ "sway-session.target" ];
    After = [ "sway-session.target" ];
    StartLimitIntervalSec = 60;
    StartLimitBurst = 5;
  };
in
lib.mkIf enabled {
  home.packages = [ cli ];

  wayland.windowManager.sway.extraConfig = lib.optionalString (ws != null) ''
    # brave-claude (claude-browser.nix, AINF-646): its own workspace; no_focus also covers its popups (OAuth windows).
    # An XWayland window: class, not app_id (an app_id rule let it land on the focused workspace, 2026-12-07).
    assign [class="^${appId}$"] workspace number ${toString ws}
    no_focus [class="^${appId}$"]
  '';

  systemd.user.sockets."${appId}-cdp" = {
    Unit = {
      Description = "brave-claude CDP endpoint (starts Brave on the first connection)";
      PartOf = [ "sway-session.target" ];
      After = [ "sway-session.target" ];
    };
    Socket = {
      ListenStream = "127.0.0.1:${toString port}";
      # A failed Brave start must reject the queued connection: with the default (no) it stays in the backlog and
      # re-triggers until StartLimit, then TriggerLimit (20/2 s) leaves the socket failed for good (systemd.socket(5)).
      FlushPending = true;
    };
    Install.WantedBy = [ "sway-session.target" ];
  };

  systemd.user.services."${appId}-cdp" = {
    Unit = {
      Description = "brave-claude CDP proxy to 127.0.0.1:${toString bravePort}";
      Requires = [ "${appId}-cdp.socket" "${appId}.service" ];
      BindsTo = [ "${appId}.service" ];
      After = [ "${appId}-cdp.socket" "${appId}.service" ];
    };
    Service.ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString bravePort}";
  };

  systemd.user.services.${appId} = {
    Unit = unitBase // { Description = "brave-claude: Brave profile driven by Claude over CDP"; };
    Service = {
      EnvironmentFile = [ "-%t/sway-session.env" ]; # no DISPLAY in it: brave-claude-launch finds the display
      ExecStart = lib.concatStringsSep " " [
        "${launch}/bin/brave-claude-launch"
        "--user-data-dir=%h/.local/share/${appId}"
        "--class=${appId}"
        "--remote-debugging-address=127.0.0.1"
        "--remote-debugging-port=${toString bravePort}"
        "--no-first-run"
        "--no-default-browser-check"
        # both needed to keep rendering while its workspace is hidden: see the header
        "--ozone-platform=x11"
        "--disable-gpu-vsync"
      ];
      ExecStartPost = "${waitCdp}";
      ExecStop = "${stopBrowser}";
      ExecStopPost = "${stopBrowserOwned}";
      TimeoutStartSec = 45;
      # Diego closing the window is a stop, not a crash.
      Restart = "no";
      # mixed = SIGTERM to the main pid (upstream's bash wrapper, or tail when attached; never the browser: header), SIGKILL to the rest
      KillMode = "mixed";
    };
  };
}
