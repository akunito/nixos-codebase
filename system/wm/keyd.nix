{ config, pkgs, lib, userSettings, systemSettings, ... }:
let
  # Keypad profiles (SWAY-18): every profile is an immutable /etc/keypad/<device>/<profile>
  # built here; /etc/keyd/<device>.conf only includes /etc/keyd/<device>-active, a plain root
  # file the activation script and `keypad-profile set` copy the chosen profile into (then
  # keyd reload). Switching never takes arbitrary content: keyd's command() runs as root,
  # so a user-writable include would be a root shell.
  keydOn = (userSettings.wm == "sway" || 
    systemSettings.enableSwayForDESK == true ||
    userSettings.wm == "plasma6");

  # Caps Lock per user (AINF-610). Off (default): Caps = overload(hyper, esc) for everyone, in the file.
  # On: the file leaves Caps alone and the hyper layer stays defined; keyd-caps binds Caps -> Hyper/Esc over
  # keyd's root-only socket while a keydCapsHyperUsers user owns seat0's active session (greeter and other
  # users: normal Caps; default at boot), and keydCapsToggleUsers may flip it for their own session through
  # a polkit-allowed root unit (keyd-caps@on/off). keyd 2.6.0 daemon.c IPC_BIND evaluates the binding in
  # every loaded config (the man page's "most recently active keyboard" is stale), and every device matching
  # "*" shares default.conf's one keyboard state: one bind covers every keyboard, also ones plugged in later.
  # Keypad configs have no hyper layer, so the bind fails there and leaves them alone.
  # Dynamic binds die with `keyd reload` and a keyd restart: both are followed by `keyd-caps restore`.
  capsPerSession = systemSettings.keydCapsPerSession or false;
  hyperUsers = systemSettings.keydCapsHyperUsers or [ ];
  toggleUsers = systemSettings.keydCapsToggleUsers or [ ];
  capsDynamic = keydOn && capsPerSession && (hyperUsers != [ ] || toggleUsers != [ ]);
  capsBind = "capslock = overload(hyper, esc)";
  keydCapsOwner = pkgs.writeShellScript "keyd-caps-owner" ''
    # keyd-caps-owner USER: exit 0 only if seat0's active session belongs to USER (polkit rule below).
    s=$(${pkgs.systemd}/bin/loginctl show-seat seat0 -p ActiveSession --value 2>/dev/null) || exit 1
    [ -n "$s" ] || exit 1
    [ "$(${pkgs.systemd}/bin/loginctl show-session "$s" -p Name --value 2>/dev/null)" = "$1" ]
  '';
  keydCaps = pkgs.writeShellScript "keyd-caps" ''
    # keyd-caps on|off|restore|session. State: "<on|off|error> <seat0 active session id>", world-readable (panel
    # widget); "error" = keyd did not take the bind, so the next restore/session event decides again.
    set -u
    PATH=${lib.makeBinPath [ config.services.keyd.package pkgs.systemd pkgs.util-linux pkgs.coreutils ]}
    dir=/run/keyd-caps state=/run/keyd-caps/state
    users=" ${lib.concatStringsSep " " hyperUsers} "
    # Bounded waits: a keyd wedged in D state (AINF-551) must not hang the deploy activation or the watcher.
    mkdir -p "$dir"; exec 9>"$dir/lock"; flock -w 15 9 || { echo "keyd-caps: lock busy" >&2; exit 1; }
    active() { loginctl show-seat seat0 -p ActiveSession --value 2>/dev/null; }
    bindmode() { # keyd's socket appears a moment after its start: retry for 5 s (at most ~7 s with the timeout)
      local expr=(reset) stop=$((SECONDS + 5)); [ "$1" = on ] && expr+=(${lib.escapeShellArg capsBind})
      while [ "$SECONDS" -lt "$stop" ]; do timeout 2 keyd bind "''${expr[@]}" >/dev/null 2>&1 && return 0; sleep 0.1; done
      echo "keyd-caps: keyd bind failed" >&2; return 1
    }
    write() { printf '%s %s\n' "$1" "$2" > "$state.tmp" && chmod 644 "$state.tmp" && mv -f "$state.tmp" "$state"; }
    set_mode() { if bindmode "$1"; then write "$1" "$2"; else write error "$2"; return 1; fi; }
    decide() { # $1 = session id
      local u=""; [ -n "$1" ] && u=$(loginctl show-session "$1" -p Name --value 2>/dev/null)
      case "$users" in *" $u "*) [ -n "$u" ] && { set_mode on "$1"; return; } ;; esac
      set_mode off "$1"
    }
    m="" s=""; [ -r "$state" ] && read -r m s < "$state"
    case "$m" in on|off) ;; *) m="" ;; esac
    cur=$(active)
    case "''${1:-}" in
      on|off) set_mode "$1" "$cur" ;;
      # keyd lost its dynamic binds: same session keeps its mode (a manual toggle survives), else decide.
      restore) if [ -n "$m" ] && [ "$s" = "$cur" ]; then bindmode "$m"; else decide "$cur"; fi ;;
      # seat0 PropertiesChanged also fires for IdleHint etc.: act only when the active session changed.
      session) [ "$s" = "$cur" ] && [ -n "$m" ] || decide "$cur" ;;
      *) echo "usage: keyd-caps on|off|restore|session" >&2; exit 2 ;;
    esac
  '';
  # No startup race: dbus-monitor's own NameAcquired/NameLost lines (printed once monitoring is live) are
  # `signal` lines too, so `session` runs after the restore with the monitor already listening.
  keydCapsWatch = pkgs.writeShellScript "keyd-caps-watch" ''
    set -u
    exec 3< <(${pkgs.dbus}/bin/dbus-monitor --system "type='signal',path='/org/freedesktop/login1/seat/seat0',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'")
    ${keydCaps} restore
    while IFS= read -r line <&3; do
      case "$line" in signal*) ${keydCaps} session ;; esac
    done
    exit 1
  '';
  keypads = (builtins.fromJSON (builtins.readFile ../../user/wm/sway/apps/keyd-devices.json)).devices;
  profilesOf = d: d.profiles or { default = { name = "Default"; main = d.main or { }; }; };
  defaultOf = d: d.default_profile or (builtins.head (builtins.attrNames (profilesOf d)));
  # command() runs as root inside keyd: refused here too, not only in the GUI.
  iniOf = p: assert lib.assertMsg (!(lib.hasInfix "command(" (builtins.toJSON p))) "keyd-devices.json: command() is not allowed in keypad profiles"; "[main]\n" + lib.concatStrings (lib.mapAttrsToList (k: v: "${k} = ${v}\n") (p.main or { }))
    + lib.concatStrings (lib.mapAttrsToList (layer: binds: "\n[${layer}]\n"
        + lib.concatStrings (lib.mapAttrsToList (k: v: "${k} = ${v}\n") binds)) (p.layers or { }));
  keypadBoards = lib.mapAttrs (n: _: { ids = keypads.${n}.ids; extraConfig = "include ${n}-active"; }) keypads;
  # The activation copies /etc/keypad/<device>/<default>: a default the GUI deleted would fail every deploy.
  keypadChecked = lib.mapAttrs (n: d: assert lib.assertMsg (builtins.hasAttr (defaultOf d) (profilesOf d))
    "keyd-devices.json: ${n}'s default profile ${defaultOf d} does not exist"; d) keypads;
  keypadEtc = lib.listToAttrs (lib.concatLists (lib.mapAttrsToList (n: d: lib.mapAttrsToList (pid: p:
    lib.nameValuePair "keypad/${n}/${pid}" { text = iniOf p; mode = "0644"; }) (profilesOf d)) keypads));
  keypadProfile = pkgs.writeShellScriptBin "keypad-profile" ''
    # keypad-profile set|get|list DEVICE [PROFILE] - switch a keypad to a profile built by Nix.
    set -eu
    cmd=''${1:-}; dev=''${2:-}; pid=''${3:-}
    case "$dev" in ""|*[!a-z0-9_]*) echo "bad device" >&2; exit 2;; esac
    case "$cmd" in
      list) ls /etc/keypad/"$dev" ;;
      get) cat /var/lib/keypad/"$dev".profile 2>/dev/null || echo "${"$"}{dev}: none" ;;
      set)
        case "$pid" in ""|*[!a-z0-9_-]*) echo "bad profile" >&2; exit 2;; esac
        [ -f /etc/keypad/"$dev"/"$pid" ] || { echo "no profile $pid for $dev (deploy it first)" >&2; exit 2; }
        ${pkgs.coreutils}/bin/install -D -m 0644 /etc/keypad/"$dev"/"$pid" /etc/keyd/"$dev"-active
        ${pkgs.coreutils}/bin/mkdir -p /var/lib/keypad
        echo "$pid" > /var/lib/keypad/"$dev".profile
        ${pkgs.keyd}/bin/keyd reload >/dev/null${lib.optionalString capsDynamic "\n        ${keydCaps} restore || true"}
        echo "$dev -> $pid" ;;
      *) echo "usage: keypad-profile set|get|list DEVICE [PROFILE]" >&2; exit 2 ;;
    esac
  '';
in

{
  # Enable keyd service for keyboard remapping
  # Keyd works at the kernel input level, so it works in Sway, Plasma, Hyprland, console, TTY, and login screens
  # Enable for all GUI environments: Sway, Plasma 6, Hyprland
  # This covers personal, desk, laptops, and work computers that use GUI
  services.keyd = lib.mkIf keydOn {
    enable = true;
    
    keyboards = keypadBoards // {
    default = {
      # "-5341:0001": sway-apps input's uinput keyboard (SWAY-17) stays out of keyd, so sway
      # groups it with keyd's virtual keyboard (Diego's keymap, one modifier state) instead of
      # it sharing keyd's layer state and phantom-Ctrl modifier guard with Diego's keyboards.
      ids = [ "*" "-5341:0001" ];  # Apply to all keyboards (and keyboards with mouse buttons)
      settings = {
        main = {
          # Map CapsLock to Ctrl+Alt+Meta (Super) - this equals Hyper key (Mod4+Control+Mod1)
          # This disables normal Caps Lock functionality (no uppercase toggle)
          # Using overload: Caps Lock acts as Hyper when held, Escape when tapped
          # Note: Keychron keyboards with firmware remapping already send C-A-M directly,
          # so this remapping only affects keyboards that send standard Caps Lock keycodes
          capslock = lib.mkIf (!capsPerSession) "overload(hyper, esc)";
        };
        # Use single letter M for Meta in the suffix
        "hyper:C-A-M" = {
          # This layer is active when capslock is held
          # The ":C-A-M" suffix automatically sends Control+Alt+Meta modifiers as held modifiers
          # All keys work normally, but with the Hyper modifiers active
          # Dummy entry to prevent Nix from optimizing away the empty set
          noop = "noop";
        };
      };
    };

    # Keypads (Razer Tartarus V2, the mouse, …) come from user/wm/sway/apps/keyd-devices.json, edited in
    # the sway-apps GUI "Keypad" page (SWAY-18): one keyd keyboard per device, its key ->
    # action map as [main] plus [layers]. An explicit id entry replaces the "*" config for that device, so
    # e.g. the Tartarus' key 11 is a plain shift, not the capslock hyper overload. Mice need their
    # explicit id there: keyd's "*" wildcard only matches keyboards.
    #
    # Mouse (SWAY-25, Zowie FK1-DW since 2026-11-25; was the razer_mouse block here):
    # keyd 2.6.0 timing gotchas (source, Opus audit 2026-11-12): timeout() keeps ONE global timer in daemon.c's
    # event_handler and fires it only for the last active keyboard, so a Keychron key during a hold delays it
    # to the release and the wheel cancels it; macro2(0, 0, …) fires twice, because a single-key macro has
    # execution time 0 and the repeat check runs right after the timeout (the manual's "0 disables repeat" is
    # not what the code does).
    # The spare DeathAdder V3's rear side button reaches us as Space, held while held (Razer on-board remap;
    # `keyd monitor` 2026-11-13 showed a 2.3 s space on keyd's virtual keyboard matching Diego's 2.3 s hold,
    # attributed by timing because keyd had grabbed the mouse).
    # Its front button's firmware sends Hyper+M (shared with W11, where it is AkuWM's mic toggle); here Hyper+M
    # is Mission Center, so the profiles' composite [control+alt+meta] layer turns only this device's Hyper+M
    # into Hyper+Shift+F12 (sway-apps: mic-toggle); a composite layer drops the held C-A-M and emits exactly the
    # sequence bound there. The Zowie has no on-board remap: mouse1 (rear) / mouse2 (front) are mapped directly.
    };
  };

  # keyd holds no state. A keyd stuck in D state on a wedged USB controller (DESK 2026-11-16, AINF-551) cost
  # 4 x 90 s at reboot: it was the last job on the shutdown's critical path.
  systemd.services.keyd.serviceConfig.TimeoutStopSec = lib.mkIf keydOn "10s";

  environment.etc = lib.mkIf keydOn keypadEtc;
  environment.systemPackages = lib.mkIf keydOn [ keypadProfile ];
  # The GUI's profile switch: exactly `keypad-profile set`, which only copies a Nix-built profile.
  security.sudo.extraRules = lib.mkIf keydOn [{
    users = [ userSettings.username ];
    commands = [{ command = "/run/current-system/sw/bin/keypad-profile set *"; options = [ "NOPASSWD" ]; }];
  }];
  # Re-apply each keypad's chosen profile (its content may have changed with this deploy);
  # a profile that no longer exists falls back to the device's default_profile.
  system.activationScripts.keypad = lib.mkIf keydOn {
    deps = [ "etc" ];
    text = lib.concatStrings (lib.mapAttrsToList (n: d: ''
      mkdir -p /var/lib/keypad
      sel=$(cat /var/lib/keypad/${n}.profile 2>/dev/null || true)
      if [ -z "$sel" ] || [ ! -f /etc/keypad/${n}/"$sel" ]; then sel=${defaultOf d}; fi
      ${pkgs.coreutils}/bin/install -D -m 0644 /etc/keypad/${n}/"$sel" /etc/keyd/${n}-active
      echo "$sel" > /var/lib/keypad/${n}.profile
    '') keypadChecked) + ''
      # At boot this runs in stage-2-init before systemd exists: systemctl printed "Failed to connect to
      # system scope bus … Host is down" on every boot (X13, 2026-10-23). keyd reads the files on start anyway.
      if [ -d /run/systemd/system ] && ${pkgs.systemd}/bin/systemctl -q is-active keyd; then ${pkgs.keyd}/bin/keyd reload >/dev/null 2>&1 || true;${lib.optionalString capsDynamic " ${keydCaps} restore || true;"} fi
    '';
  };

  systemd.tmpfiles.rules = lib.mkIf capsDynamic [ "d /run/keyd-caps 0755 root root -" ];
  systemd.services.keyd-caps-session = lib.mkIf capsDynamic {
    description = "Caps Lock = Hyper/Esc for the active seat0 session's user (keydCapsHyperUsers)";
    after = [ "keyd.service" "systemd-logind.service" ];
    partOf = [ "keyd.service" ]; # a keyd restart drops dynamic binds: restart with it (start = restore)
    wantedBy = [ "keyd.service" ];
    startLimitIntervalSec = 0; # Restart=always must never hit the start limit and leave Caps unmanaged
    serviceConfig = { ExecStart = keydCapsWatch; Restart = "always"; RestartSec = 2; };
  };
  systemd.services."keyd-caps@" = lib.mkIf (capsDynamic && toggleUsers != [ ]) {
    description = "Caps Lock %i for the current seat0 session (panel toggle)";
    after = [ "keyd.service" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${keydCaps} %i"; };
  };
  # Only these two units, only "start", only a listed user whose session is seat0's active one.
  # plasmashell runs in user@.service, outside the session scope: polkit 127 then falls back to the user's
  # display session for local/active but leaves subject.seat and subject.session null (measured DESK_A
  # 2026-11-30: `seat=null session=null system_unit='user@1002.service' local=true active=true`), so a
  # `subject.seat == "seat0"` test refused every panel click. The seat check is done by keyd-caps-owner instead
  # (exit 0 only when seat0's active session belongs to that user; polkit.spawn throws on any other exit).
  # polkitd runs with --no-debug, so polkit.log never reaches the journal: its refusals go through logger.
  security.polkit.extraConfig = lib.mkIf (capsDynamic && toggleUsers != [ ]) ''
    polkit.addRule(function (action, subject) {
      if (action.id != "org.freedesktop.systemd1.manage-units") return polkit.Result.NOT_HANDLED;
      var unit = action.lookup("unit");
      if (unit != "keyd-caps@on.service" && unit != "keyd-caps@off.service") return polkit.Result.NOT_HANDLED;
      var owner = false;
      if (action.lookup("verb") == "start" && subject.local && subject.active &&
          ${builtins.toJSON toggleUsers}.indexOf(subject.user) >= 0) {
        try { polkit.spawn(["${keydCapsOwner}", subject.user]); owner = true; } catch (e) { }
      }
      if (owner) return polkit.Result.YES;
      // Only listed users are logged: anyone may send this request, and a log line per request would let them flood
      // polkit's journal rate limit. NOT_HANDLED: the default (admin) authorization may still grant it afterwards.
      if (${builtins.toJSON toggleUsers}.indexOf(subject.user) >= 0) try {
        polkit.spawn(["${pkgs.util-linux}/bin/logger", "-t", "keyd-caps", "not allowed by the keyd-caps rule: user=" + subject.user +
          " local=" + subject.local + " active=" + subject.active + " verb=" + action.lookup("verb") + " unit=" + unit]);
      } catch (e) { }
      return polkit.Result.NOT_HANDLED;
    });
  '';
}
