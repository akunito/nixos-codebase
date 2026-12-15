{ config, pkgs, systemSettings, lib, ... }:

let
  # `reap`: drop what is dead, restore what this script parked and is back.
  # `park`: before sleep — park every active trigger and unmount, unconditionally.
  reaper = pkgs.writeShellScript "nfs-reaper" (''
    set -u
    mode=''${1:-reap}
    S=${pkgs.systemd}/bin/systemctl
    parkdir=/run/nfs-automount-parked
    # park (sleep.target) and reap (timer/NM dispatcher/resume) ran concurrently at the
    # X13 2026-10-27 suspend, both parking the same shares.
    exec 9>/run/nfs-reaper.lock
    # Bounded for park: a reap on X13 takes ~4 s (2 s probe per dead server) plus up to ~4 s
    # per share it parks; a double park after that is harmless (idempotent, SIGKILL-bounded).
    if [ "$mode" = park ]; then
      ${pkgs.util-linux}/bin/flock -w 10 9 || echo "reaper holds the lock >10 s, parking anyway"
    else
      ${pkgs.util-linux}/bin/flock 9
    fi
    # A reap queued behind the park (timer, resume retry, dispatcher, lan-toggle) would restore
    # the triggers the park just removed.
    if [ "$mode" = reap ] && [ "$(${pkgs.systemd}/bin/busctl --timeout=2 get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager PreparingForSleep 2>/dev/null)" = "b true" ]; then
      echo "preparing for sleep — park owns it"; exit 0
    fi
    park() { # $1 unit $2 where
      wasactive=
      if [ -n "$1" ] && $S is-active -q "$1"; then
        wasactive=1; ${pkgs.coreutils}/bin/mkdir -p "$parkdir"; : > "$parkdir/$1"
      fi
      if ${pkgs.util-linux}/bin/findmnt -C -t nfs,nfs4 -M "$2" >/dev/null 2>&1; then
        # The detach must happen in THIS process, before the trigger stops: whoever drops
        # the last reference runs the NFSv4 session teardown. Against a DEAD v4 server that
        # blocks ~120 s (measured 120295 ms), and any other umount/path walk of it waits too,
        # so a transient unit does not help. Stopping an automount makes PID 1 detach the
        # mount stacked on it; in the old stop-then-umount order PID 1 won (X13 2026-10-27:
        # PID 1 silent 121 s at suspend, fprintd activation timed out in swaylock, systemctl
        # ENOTCONN, tailscaled watchdog exit).
        # MNT_DETACH unhooks the tree at once, then the teardown runs in the umount process
        # (task_work): stop the trigger as soon as the mountpoint is gone, keeping the
        # re-trigger window at ms (LAPTOP_YOGA 2026-10-01 10:32:00 lost 15 s to a portal
        # re-mounting between umount and stop), then wait. RPC waits are TASK_KILLABLE: SIGKILL
        # bounds the teardown (measured 3086 ms with the NAS dropped, PID 1 answering ≤41 ms).
        # Waited synchronously: a teardown left behind can sit in a non-freezable wait and
        # abort the suspend. 9>&-: the lock must not outlive the script in a stuck umount.
        # -i -c: plain umount2(MNT_DETACH) — no umount.nfs helper, no path canonicalisation.
        # -n: no utab update. libmount creates /run/mount/utab.act before the syscall and removes it after;
        # the SIGKILL above skipped the removal (DESK 2026-11-22 22:53:59), and while that file exists every
        # GLib mount monitor drops kernel mount events (libmount 2.42 monitor_mountinfo.c, mnt_monitor_veil_kernel
        # used by GLib 2.88): file choosers and gvfs went blind to mounts until the next successful mount.
        ${pkgs.coreutils}/bin/timeout -s KILL 3 ${pkgs.util-linux}/bin/umount -n -l -i -c "$2" 9>&- &
        upid=$!
        gone=
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          ${pkgs.util-linux}/bin/findmnt -C -t nfs,nfs4 -M "$2" >/dev/null 2>&1 || { gone=1; break; }
          ${pkgs.coreutils}/bin/sleep 0.05
        done
        [ -n "$gone" ] && [ -n "$wasactive" ] && { $S stop --no-block "$1" || true; }
        wait "$upid" || true
        if [ -z "$gone" ]; then
          if ${pkgs.util-linux}/bin/findmnt -C -t nfs,nfs4 -M "$2" >/dev/null 2>&1; then
            echo "$2 still mounted after umount; trigger left armed (PID 1 would run the teardown)"
          elif [ -n "$wasactive" ]; then
            $S stop --no-block "$1" || true
          fi
        fi
      elif [ -n "$wasactive" ]; then
        $S stop --no-block "$1" || true
      fi
    }
    # AINF-440 2026-10-21: one probe per SERVER, cached, not one per export. Was
    # `timeout 4` per export: DESK's 3 exports on the sleeping NAS cost up to 12 s
    # (6.4 s at boot). Now worst case 2 s per dead server; 2 s, not 1, leaves room
    # for a laptop reaching the NAS over a relayed tailnet path.
    declare -A UP
    up() {
      if [ -z "''${UP[$1]:-}" ]; then
        if ${pkgs.coreutils}/bin/timeout 2 ${pkgs.bash}/bin/bash -c "exec 3<>/dev/tcp/$1/2049" 2>/dev/null; then UP[$1]=1; else UP[$1]=0; fi
      fi
      [ "''${UP[$1]}" = 1 ]
    }
  '' + (lib.concatMapStringsSep "\n" (entry:
    let
      host = builtins.head (lib.splitString ":" entry.what);
      where = lib.escapeShellArg entry.where;
      hasAuto = builtins.any (a: a.where == entry.where) systemSettings.nfsAutoMounts;
    in ''
      unit=${if hasAuto then "$(${pkgs.systemd}/bin/systemd-escape -p --suffix=automount ${where})" else "\"\""}
      if [ "$mode" = park ]; then
        park "$unit" ${where}
      elif up ${host}; then
        # Up: restore only what this script parked — an automount switched off
        # by hand (sway-apps "Automount off", systemctl stop) must stay off.
        if [ -n "$unit" ] && [ -e "$parkdir/$unit" ]; then
          $S is-active -q "$unit" || { echo "${host} is back — restoring $unit"; $S start "$unit" || true; }
          ${pkgs.coreutils}/bin/rm -f "$parkdir/$unit"
        fi
      else
        # findmnt -t nfs,nfs4 rather than `mountpoint`: the autofs trigger is
        # itself a mountpoint, so `mountpoint` is true with nothing mounted.
        if { [ -n "$unit" ] && $S is-active -q "$unit"; } || ${pkgs.util-linux}/bin/findmnt -C -t nfs,nfs4 -M ${where} >/dev/null 2>&1; then
          echo "${host} is not answering on 2049 — parking ${entry.where}"
          park "$unit" ${where}
        fi
      fi
    '') systemSettings.nfsMounts));
in
{
  # You need to install pkgs.nfs-utils
  services.rpcbind.enable = lib.mkIf (systemSettings.nfsClientEnable == true) true; # needed for NFS

  systemd.mounts = lib.mkIf (systemSettings.nfsClientEnable == true)
    (map (entry: entry // {
      # retry=0 is load-bearing: mount.nfs otherwise retries internally for 2 minutes,
      # so TimeoutSec kills it mid-retry with SIGTERM. A SIGTERMed mount never returns an
      # error to autofs, leaving every process that touched the mountpoint stuck in
      # uninterruptible D state (autofs_wait) forever while autofs re-triggers in a loop.
      # With retry=0 the mount fails in ~3s and callers get a clean error instead.
      options = entry.options
        + (lib.optionalString (!(lib.hasInfix "retry=" entry.options)) ",retry=0")
        # gvfsd-trash rescans every NFS trash dir it knows on each trash:/// query (gvfs 1.60: nfs/nfs4/cifs =
        # TRASH_WATCHER_WATCH). On DESK it kept knowing /mnt/NFS_downloads after it was unmounted (a stale utab.act
        # hid the unmount from GLib, see the reaper's -n) and re-triggered the automount every ~4 s while the NAS
        # slept: 197 "Failed to mount" this boot (AINF-574, 2026-11-23). x-gvfs-notrash keeps the mount out of
        # gvfs's list. Userspace option: mount(8) strips x-* before mount.nfs and records it in utab.
        # Costs: GIO apps (GTK, Electron, the portal, `gio trash`) cannot trash on these shares and offer a permanent
        # delete; Dolphin uses KIO's trash, unaffected. Opt out per entry with x-gvfs-trash.
        + (lib.optionalString (!(lib.hasInfix "x-gvfs-trash" entry.options) && !(lib.hasInfix "x-gvfs-notrash" entry.options)) ",x-gvfs-notrash");

      # Backstop in case a mount attempt still wedges (e.g. server reachable but not serving)
      mountConfig = (entry.mountConfig or {}) // {
        TimeoutSec = "15";
      };

      # Shares on tailnet IPs (100.64.0.x: the NAS, DESK) need it; harmless for LAN ones. Without it a reboot stops tailscaled in its
      # first second, before the unmount: YOGA 2026-11-22 14:07:54 → 14:10:55, a restic run on the share hung
      # 90 s to SIGKILL, then the unmount sat out "nfs: server 100.64.0.1 not responding" (84 s). After= here
      # = unmounted BEFORE tailscaled stops. Ordering only, no dependency.
      after = (entry.after or [ ]) ++ lib.optional config.services.tailscale.enable "tailscaled.service";
    }) systemSettings.nfsMounts);

  systemd.automounts = lib.mkIf (systemSettings.nfsClientEnable == true)
    (map (entry: entry // {
      # Start on boot — automount is lightweight (just a kernel trigger, no network needed)
      wantedBy = [ "multi-user.target" ];
    }) systemSettings.nfsAutoMounts);

  # ---------------------------------------------------------------------------
  # Stale-mount reaper
  #
  # retry=0 above fixes MOUNTING while the server is asleep. It does nothing for
  # the opposite order: a share mounted while the NAS was awake, which then goes
  # stale when the NAS sleeps (it does, 23:00-16:00). Every process that so much
  # as stats the mountpoint then blocks in `rpc_wait_bit_killable` for as long as
  # `timeo`/`retrans` allow. On LAPTOP_A that froze Gwenview hard enough for KWin
  # to offer to kill it, and inflated the load average with D-state tasks while
  # the CPU sat idle.
  #
  # TimeoutIdleSec cannot save you here: the expiry umount returns EBUSY
  # ("umount.nfs4: /mnt/NFS_Backups: device is busy", status=16), so systemd
  # gives up and the mount survives. LAPTOP_A's had been up for seven days.
  #
  # A LAZY umount detaches the tree without talking to the dead server and works
  # where the normal one fails. Afterwards the automount trigger is still in
  # place, so the next access re-mounts if the NAS is back — and if it is not,
  # retry=0 makes that attempt fail in ~3s instead of blocking.
  #
  # Unconditional for every NFS client: it is a safety net, not a feature. The
  # check is one 2s TCP probe per server every 5 min, so it is free where the
  # server is always up, and load-bearing where it sleeps. (Now every 2 min, and
  # it also removes/restores the autofs trigger itself — see the script.) Making it opt-in was
  # itself the bug — DESK and DESK_A both mount the sleeping NAS and neither had
  # opted in, so a plain file delete in Dolphin hung forever (kio_trash scans
  # every mountpoint for .Trash-$uid).
  # ---------------------------------------------------------------------------
  systemd.services.nfs-unmount-unreachable = lib.mkIf
    (systemSettings.nfsClientEnable == true)
    {
      description = "Drop NFS mounts and automount triggers whose server has gone away";
      # AINF-440 2026-10-21: the NM dispatcher fires it once per interface event (bond slaves,
      # bond0, vlan, tailscale0) and the run now takes <1 s, so 5 starts in 5 s hit systemd's
      # default rate limit at boot ("Start request repeated too quickly"). A oneshot reaper has
      # nothing to protect against: no limit.
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "60s";
        ExecStart = "${reaper} reap";
      };
    };

  systemd.timers.nfs-unmount-unreachable = lib.mkIf
    (systemSettings.nfsClientEnable == true)
    {
      description = "Check for stale NFS mounts every few minutes";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "20s";
        OnUnitActiveSec = "2min";
        AccuracySec = "15s";
      };
    };

  # Suspend/resume. Measured on LAPTOP_YOGA 2026-10-01: it suspended at 20:09
  # with NFS_Backups MOUNTED, the NAS slept at 23:00, and on resume at 10:30
  # the dead mount sat in /mnt for 96 s until the 2-min timer caught up — the
  # portal file chooser froze inside that window. So: park everything before
  # sleeping (nothing to hang on after resume), and re-check on resume and
  # whenever NetworkManager brings a link up, so the share comes back as soon
  # as the server answers instead of up to 2 min later.
  systemd.services.nfs-park-before-sleep = lib.mkIf
    (systemSettings.nfsClientEnable == true)
    {
      description = "Unmount NFS shares and park their automount triggers before sleep";
      before = [ "sleep.target" ];
      wantedBy = [ "sleep.target" ];
      serviceConfig = {
        Type = "oneshot";
        # Oneshots have no start timeout: an umount stuck in an unkillable wait would hang
        # the suspend forever. Only wantedBy sleep.target, so a timeout does not block sleep.
        TimeoutStartSec = "20s";
        ExecStart = "${reaper} park";
      };
    };

  systemd.services.nfs-reap-after-resume = lib.mkIf
    (systemSettings.nfsClientEnable == true)
    {
      description = "Re-check NFS shares after resume";
      after = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
      wantedBy = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = [
          "${pkgs.systemd}/bin/systemctl start --no-block nfs-unmount-unreachable.service"
          "${pkgs.systemd}/bin/systemctl restart nfs-reap-retry.timer"
        ];
      };
    };

  # The first reaps after resume run before Wi-Fi + tailnet are back (X13 2026-10-27: reaps at
  # 19:55:24 and :29, DERP up :33, nothing re-triggered until the 2-min timer at 19:57:32).
  # A timer, not a looping oneshot: a oneshot still activating when the next suspend starts
  # absorbs that suspend's start job, so the following resume got no fresh retries.
  systemd.timers.nfs-reap-retry = lib.mkIf
    (systemSettings.nfsClientEnable == true)
    {
      description = "Retry the NFS reap while the network comes back after resume";
      timerConfig = {
        OnActiveSec = [ "6s" "12s" "20s" "30s" "45s" "60s" ];
        AccuracySec = "1s";
        Unit = "nfs-unmount-unreachable.service";
      };
    };

  networking.networkmanager.dispatcherScripts = lib.mkIf
    ((systemSettings.nfsClientEnable == true) && (systemSettings.networkManager or false))
    [{
      type = "basic";
      source = pkgs.writeShellScript "nfs-reap-dispatch" ''
        # NM's own link teardown at PrepareForSleep fires connectivity-change; park owns that.
        [ "$(${pkgs.systemd}/bin/busctl --timeout=2 get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager PreparingForSleep 2>/dev/null)" = "b true" ] && exit 0
        case "$2" in
          up|connectivity-change)
            ${pkgs.systemd}/bin/systemctl start --no-block nfs-unmount-unreachable.service ;;
        esac
      '';
    }];
}
