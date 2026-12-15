# Suspend when the lid stays closed at the login screen (no user session).
#
# Plasma laptops (LAPTOP_A, LAPTOP_YOGA) set logind HandleLidSwitch*=ignore so PowerDevil owns the lid
# inside the session. PowerDevil only runs inside a user session, so at the SDDM greeter nobody handled the
# lid and the laptop stayed on with the lid closed until the battery died (reported 2026-10-28 on YOGA).
#
# logind's LidClosed property does not emit PropertiesChanged, so this polls /proc/acpi/button/lid (one
# read + one `sleep` fork every pollSec; loginctl only runs while the lid is closed). It does nothing while:
#   - a local or remote user session is active/online (PowerDevil or an ssh user owns the machine);
#     "closing" sessions (leftover processes after logout) do not count,
#   - logind reports Docked (external display, matches lidSwitchDocked = ignore),
#   - a deploy/update/backup unit is running (suspending mid-switch leaves a half-applied generation).
#     They are Type=oneshot: while running they are "activating" and `systemctl is-active` returns 3
#     (measured systemd 260.5), so the check reads ActiveState instead.
# Plain `systemctl suspend`, NOT --check-inhibitors=yes: in systemd 260 that client-side check refuses
# whenever another uid has an x11/wayland/tty session in ANY state, so a "closing" leftover session after
# logout blocked the suspend forever. Without a tty systemd >=257 logind still honours block inhibitors.

{ lib, pkgs, systemSettings, ... }:

let
  delay = toString (systemSettings.greeterLidSuspendDelaySec or 60);
  poll = toString (systemSettings.greeterLidSuspendPollSec or 10);
  action = systemSettings.greeterLidSuspendAction or "suspend";
  busyUnits = lib.concatStringsSep " " (systemSettings.greeterLidSuspendBusyUnits or [ ]);
  script = pkgs.writeShellScript "greeter-lid-suspend" ''
    PATH=${lib.makeBinPath [ pkgs.systemd pkgs.coreutils pkgs.gnugrep ]}
    shopt -s nullglob
    lids=(/proc/acpi/button/lid/*/state)
    if [ ''${#lids[@]} -eq 0 ]; then echo "no ACPI lid, exiting"; exit 0; fi
    lid=''${lids[0]}
    closed_since=

    blocked() {
      local s cls st _
      while read -r s _ _ _ _ cls _; do
        [ "$cls" = user ] || continue
        st=$(loginctl show-session "$s" -p State --value 2>/dev/null)
        if [ "$st" = active ] || [ "$st" = online ]; then
          why="user session $s ($st)"; return 0
        fi
      done < <(loginctl list-sessions --no-legend)
      if [ "$(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager Docked 2>/dev/null)" = "b true" ]; then
        why=docked; return 0
      fi
      ${lib.optionalString (busyUnits != "") ''
        if systemctl show -p ActiveState --value ${busyUnits} | grep -qxE 'active|activating|deactivating|reloading'; then
          why="busy unit running"; return 0
        fi
      ''}
      return 1
    }

    while sleep ${poll}; do
      read -r _ state < "$lid" || continue
      if [ "$state" != closed ]; then closed_since=; continue; fi
      if blocked; then
        [ -n "$closed_since" ] && echo "lid closed but $why, timer reset"
        closed_since=; continue
      fi
      if [ -z "$closed_since" ]; then closed_since=$SECONDS; echo "lid closed at the login screen, suspending in ${delay}s"; continue; fi
      if [ $((SECONDS - closed_since)) -ge ${delay} ]; then
        echo "lid closed ${delay}s with no user session: ${action}"
        systemctl ${action} || echo "suspend refused (inhibitor?)"
        closed_since=
      fi
    done
  '';
in
lib.mkIf (systemSettings.greeterLidSuspendEnable or false) {
  systemd.services.greeter-lid-suspend = {
    description = "Suspend when the lid stays closed with no user session (login screen)";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-logind.service" ];
    serviceConfig = {
      Type = "simple";
      ExecStart = script;
      Restart = "on-failure"; # exits 0 on machines without an ACPI lid
      RestartSec = "10s";
      Nice = 10;
    };
  };
}
