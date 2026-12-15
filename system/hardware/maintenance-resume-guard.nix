# Heavy maintenance waits for a quiet desktop after resume/boot (AINF-548). Flag maintenanceResumeGuardEnable.
#
# Measured on DESK 2026-11-16 (57 h suspend): every weekly timer missed during sleep fired in the resume second —
# nix-gc (4.5 GB read / 5.5 GB written, Nice 0, best-effort IO), nix-optimise (2.2 GB read for 101 MiB freed),
# user nix-gc, both docker reapers, claude-nextcloud-backup (3.4 GiB peak) — on the NVMe that also holds the
# swap; PSI io full reached ~57 % and every app faulting its pages back stalled.
# Persistent=false/RandomizedDelaySec do NOT prevent this: a timer stays active across suspend and fires its
# missed elapse on resume (hourly logrotate.timer, no Persistent, started in the same second); the random delay
# was already spent before the missed time. So the units themselves wait, in ExecStartPre: until the last
# resume/boot is >= N s ago AND io PSI "some" avg60 < 10 %, polling every 30 s, then a random 0-119 s and one
# re-check (N differs per unit, but when PSI is what holds them they would all pass in the same poll).
# At most 2 h of AWAKE time (polls are counted, not wall clock: a suspend during the wait must not use up the
# budget and release everything at the next resume — audit 2026-11-16), then they run anyway: delay, never skip,
# a box that always sleeps at the calendar time must still collect garbage.
# A wall-clock jump > 90 s between two polls is a resume the stamp may not show yet: it restarts the quiet time.
# Plain boot (no stamp yet, no jump): quiet capped at 120 s. Nothing is swapped out after a boot, and the timer
# counts the week's run as done when it TRIGGERS (stamp-*.timer mtime = trigger time, DESK 2026-11-16), so a
# 10-18 min wait would lose the run on machines used in short sessions — Aga's laptops have no other GC
# (autoSystemDeploy never collects) and LAPTOP_A has filled its disk with /nix before. The PSI gate still holds.
# TimeoutStartSec=infinity: ExecStartPre counts against the start timeout (90 s default for Type=simple, which
# nix-optimise is). restartIfChanged=false everywhere (nixpkgs already does it for nix-gc/nix-optimise): a switch
# would otherwise restart a waiting oneshot and block on its start job for up to the whole wait.
{ lib, pkgs, config, systemSettings, userSettings, ... }:
let
  stamp = "/run/maintenance-resume-stamp";
  sleepTargets = [ "suspend.target" "hibernate.target" "hybrid-sleep.target" "suspend-then-hibernate.target" ];

  # The 60 s grace first: the caught-up timers fire ~120 ms BEFORE the sleep targets finish (DESK journal
  # 2026-11-16), so the first check could still read the previous stamp.
  guard = pkgs.writeShellScript "maintenance-resume-guard" ''
    quiet=$1 label=$2 maxpolls=240 psimax=10 bootquiet=120
    ${pkgs.coreutils}/bin/sleep 60
    polls=0 logged=0 jittered=0 jump=0
    printf -v prev '%(%s)T' -1
    while :; do
      printf -v now '%(%s)T' -1
      [ $((now - prev)) -gt 90 ] && jump=$now
      prev=$now
      read -r up _ < /proc/uptime; since=''${up%.*}
      if [ -r ${stamp} ]; then
        read -r r < ${stamp}
        [ $((now - r)) -lt "$since" ] && since=$((now - r))
      fi
      [ "$jump" -gt 0 ] && [ $((now - jump)) -lt "$since" ] && since=$((now - jump))
      need=$quiet
      [ ! -e ${stamp} ] && [ "$jump" = 0 ] && [ "$quiet" -gt $bootquiet ] && need=$bootquiet
      io=0
      if [ -r /proc/pressure/io ]; then read -r _ _ a60 _ < /proc/pressure/io; io=''${a60#avg60=}; io=''${io%.*}; fi
      if [ "$since" -ge "$need" ] && [ "''${io:-0}" -lt $psimax ]; then
        if [ $jittered = 0 ]; then
          jittered=1
          ${pkgs.coreutils}/bin/sleep $((RANDOM % 120))
          printf -v prev '%(%s)T' -1 # the jitter itself is not a resume
          continue
        fi
        [ $logged = 1 ] && echo "$label: starting after $polls polls (resume/boot $since s ago, io some avg60 $io %)"
        exit 0
      fi
      jittered=0
      if [ $polls -ge $maxpolls ]; then
        echo "$label: $polls polls (~2 h awake), starting anyway (resume/boot $since s ago, io some avg60 $io %)"
        exit 0
      fi
      if [ $logged = 0 ]; then
        echo "$label: waiting (resume/boot $since s ago, needs $need s; io some avg60 $io %, needs < $psimax %)"
        logged=1
      fi
      polls=$((polls + 1))
      ${pkgs.coreutils}/bin/sleep 30
    done
  '';
  pre = quiet: label: { ExecStartPre = "${guard} ${toString quiet} ${label}"; TimeoutStartSec = "infinity"; };
  # User units defined by Home Manager live in ~/.config/systemd/user; a NixOS drop-in in /etc/systemd/user/X.d
  # still applies to them (systemd merges drop-ins from every search path), and switch-to-configuration never
  # restarts them (it skips user units whose base file is not in /etc). Harmless if the unit is absent.
  userDropin = quiet: label: {
    overrideStrategy = "asDropin";
    text = ''
      [Service]
      ExecStartPre=${guard} ${toString quiet} ${label}
      TimeoutStartSec=infinity
    '';
  };
in
{
  systemd.services.maintenance-resume-stamp = {
    description = "Record the resume time for the maintenance guard (AINF-548)";
    wantedBy = sleepTargets;
    after = sleepTargets;
    serviceConfig.Type = "oneshot";
    script = ''
      printf '%(%s)T\n' -1 > ${stamp}.tmp
      mv ${stamp}.tmp ${stamp}
    '';
  };

  systemd.services.nix-gc = lib.mkIf config.nix.gc.automatic {
    serviceConfig = pre 600 "nix-gc" // {
      # Idle IO keeps its synchronous reads behind the desktop's; its btrfs writeback/commit writes do not
      # inherit the class, so the guard's delay is the main protection. CPU batch, not idle: builds hand their
      # temp roots to the running GC, and a CPU-starved GC would stall a deploy's builds (audit 2026-11-16,
      # not measured). Idle IO still stretches the time the GC lock is held.
      Nice = 19;
      CPUSchedulingPolicy = "batch";
      IOSchedulingClass = "idle";
    };
  };

  # Both walk the whole store; serialised when caught up together. Monthly: on DESK a weekly run read 2.2 GB to
  # hard-link 101.7 MiB (2026-11-16). nixpkgs keeps ConditionACPower, checked BEFORE the wait: a laptop on
  # battery when it comes due skips it until the next month — accepted, optimise only saves space.
  nix.optimise.dates = [ "monthly" ];
  systemd.services.nix-optimise = lib.mkIf config.nix.optimise.automatic {
    after = [ "nix-gc.service" ];
    serviceConfig = pre 720 "nix-optimise";
  };

  systemd.services.docker-image-prune = lib.mkIf (userSettings.dockerEnable or false) {
    restartIfChanged = false;
    serviceConfig = pre 840 "docker-image-prune";
  };

  # docker-prune is a NixOS user unit (docker-rootless-maintenance.nix) — merge, do not drop-in: a second
  # definition of the same unit name would collide.
  systemd.user.services.docker-prune = lib.mkIf (userSettings.dockerRootlessEnable or false) {
    restartIfChanged = false;
    serviceConfig = pre 1080 "docker-prune";
  };
  systemd.user.units."nix-gc.service" = lib.mkIf (userSettings.userNixGcEnable or false) (userDropin 960 "user-nix-gc");
  systemd.user.units."claude-nextcloud-backup.service" =
    lib.mkIf (systemSettings.claudeBackupToNextcloudEnable or false) (userDropin 480 "claude-nextcloud-backup");
}
