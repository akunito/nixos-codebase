{ pkgs, lib, userSettings, systemSettings, ... }:

# sway-apps "always connected" monitors: force a DRM connector's status so a
# monitor switched OFF (DisplayPort drops HPD exactly like an unplugged cable)
# does not make sway destroy the output and evacuate its workspaces. Writing
# /sys/class/drm/<connector>/status needs root; this is the only privileged
# thing sway-apps does, through a tiny validating helper the user may run with
# sudo and no password. Measured on DESK 2026-09-07: with the connector forced
# on, powering the Samsung off/on moved nothing.
let
  swayEnabled = userSettings.wm == "sway" || systemSettings.enableSwayForDESK == true;
  enabled = swayEnabled && (systemSettings.swayAppsEnable or false);
  helper = pkgs.writeShellApplication {
    name = "sway-connector-force";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # usage: sway-connector-force <cardN-CONNECTOR> <on|detect|off>
      conn="''${1:-}"; mode="''${2:-}"
      case "$conn" in
        card[0-9]*-[A-Za-z]*-[0-9]*) ;;
        *) echo "bad connector name: $conn" >&2; exit 2 ;;
      esac
      case "$mode" in on|detect|off) ;; *) echo "mode must be on|detect|off" >&2; exit 2 ;; esac
      f="/sys/class/drm/$conn/status"
      [ -f "$f" ] || { echo "no such connector: $conn" >&2; exit 3; }
      printf '%s\n' "$mode" > "$f"
      echo "$conn: $(cat "$f") (force=$mode)"
    '';
  };
  # NFS mount control. Only mountpoints backed by an nfs/nfs4 systemd mount
  # unit are accepted, so the sudo rule cannot be turned into a generic mount.
  # AINF-444 (2026-10-22): read-only DRM diagnostics for the outputguard's err-28 flood snapshot.
  # `snapshot` dumps amdgpu's dtn_log/state from debugfs (root-only); `pulse N` raises drm.debug to
  # 0x14 for N<=60 s and restores the old mask itself (trap), so a dying daemon cannot leave it on.
  # A plain sudo rule on `tee /sys/module/drm/parameters/debug` would allow any value: hence the helper.
  drmdiag = pkgs.writeShellApplication {
    name = "sway-apps-drmdiag";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      # usage: sway-apps-drmdiag snapshot | pulse <seconds 1..60>
      p=/sys/module/drm/parameters/debug
      case "''${1:-}" in
        snapshot)
          for d in /sys/kernel/debug/dri/*/; do
            for f in amdgpu_dm_dtn_log state; do
              [ -r "$d$f" ] || continue
              echo "=== $d$f"; timeout 5 cat "$d$f" || echo "# read failed"
            done
          done ;;
        pulse)
          s="''${2:-}"
          case "$s" in [1-9]|[1-5][0-9]|60) ;; *) echo "seconds must be 1..60" >&2; exit 2 ;; esac
          old="$(cat "$p")"
          trap 'printf "%s\n" "$old" > "$p"' EXIT
          trap 'exit 0' INT TERM HUP
          printf '0x14\n' > "$p"
          sleep "$s" ;;
        *) echo "usage: sway-apps-drmdiag snapshot | pulse <seconds>" >&2; exit 2 ;;
      esac
    '';
  };
  mountctl = pkgs.writeShellApplication {
    name = "sway-apps-mountctl";
    runtimeInputs = [ pkgs.systemd pkgs.util-linux pkgs.coreutils ];
    text = ''
      # usage: sway-apps-mountctl <mount|umount|umount-force|umount-lazy|remount|automount-on|automount-off> <mountpoint>
      what="''${1:-}"; where="''${2:-}"
      case "$where" in /*) ;; *) echo "mountpoint must be absolute" >&2; exit 2 ;; esac
      unit="$(systemd-escape --path --suffix=mount "$where")"
      type="$(systemctl show "$unit" -p Type --value 2>/dev/null || true)"
      case "$type" in nfs|nfs4) ;; *) echo "$where is not an NFS mount unit (type: ''${type:-none})" >&2; exit 3 ;; esac
      auto="''${unit%.mount}.automount"
      case "$what" in
        mount)         systemctl start "$unit" ;;
        umount)        systemctl stop "$unit" ;;
        umount-force)  umount -f "$where" ;;
        umount-lazy)   umount -l "$where" ;;
        remount)       mount -o remount "$where" ;;
        automount-on)
          # systemd refuses to arm an automount on a path that is already mounted
          if systemctl is-active --quiet "$unit"; then
            systemctl stop "$unit"; systemctl start "$auto"; systemctl start "$unit"
          else
            systemctl start "$auto"
          fi ;;
        automount-off) systemctl stop "$auto" ;;
        *) echo "unknown action $what" >&2; exit 2 ;;
      esac
      echo "$what $where: $(systemctl show "$unit" -p ActiveState,SubState --value | tr '\n' ' ')"
    '';
  };
in
{
  config = lib.mkIf enabled {
    environment.systemPackages = [ helper mountctl drmdiag ];
    security.sudo.extraRules = [
      {
        users = [ userSettings.username ];
        commands = [
          { command = "/run/current-system/sw/bin/sway-connector-force"; options = [ "NOPASSWD" ]; }
          { command = "/run/current-system/sw/bin/sway-apps-mountctl"; options = [ "NOPASSWD" ]; }
          { command = "/run/current-system/sw/bin/sway-apps-drmdiag"; options = [ "NOPASSWD" ]; }
        ];
      }
    ];
  };
}
