{ systemSettings, lib, pkgs, ... }:

lib.mkMerge [
  {
    boot.kernel.sysctl = {
      "net.core.default_qdisc" = "fq";
      "net.ipv4.tcp_congestion_control" = "bbr";
    };
  }

  (lib.mkIf systemSettings.enableDesktopPerformance (let dirtyMB = systemSettings.desktopDirtyMB or null; in {
    boot.kernel.sysctl = {
      "vm.swappiness" = 10;
      "vm.dirty_ratio" = if dirtyMB == null then 15 else null;
      "vm.dirty_background_ratio" = if dirtyMB == null then 5 else null;
      "vm.dirty_bytes" = if dirtyMB == null then null else dirtyMB * 1048576;
      "vm.dirty_background_bytes" = if dirtyMB == null then null else dirtyMB * 262144;

      "net.core.rmem_max" = 16777216;
      "net.core.wmem_max" = 16777216;
      "net.ipv4.tcp_rmem" = "4096 87380 16777216";
      "net.ipv4.tcp_wmem" = "4096 65536 16777216";
      "net.core.netdev_max_backlog" = 5000;
      "net.ipv4.tcp_fastopen" = 3;
    };

    services.ananicy.enable = false;

  }))

  (lib.mkIf systemSettings.enableLaptopPerformance {
    boot.kernel.sysctl = {
      "vm.swappiness" = 20;
      "vm.dirty_ratio" = 20;
      "vm.dirty_background_ratio" = 10;

      "net.core.rmem_max" = 8388608;
      "net.core.wmem_max" = 8388608;
      "net.ipv4.tcp_rmem" = "4096 65536 8388608";
      "net.ipv4.tcp_wmem" = "4096 32768 8388608";
      "net.core.netdev_max_backlog" = 3000;
      "net.ipv4.tcp_fastopen" = 3;
    };

    services.ananicy.enable = false;
  })

  (lib.mkIf ((systemSettings.desktopMemoryMinMB or null) != null) (let
    session = systemSettings.desktopMemoryMinMB;
    browser = systemSettings.browserMemoryMinMB;
    dropin = section: mb: { overrideStrategy = "asDropin"; text = "[${section}]\nMemoryMin=${toString mb}M\n"; };
  in {
    systemd.slices.user.sliceConfig.MemoryMin = "${toString (session + browser)}M";
    systemd.units."user-.slice" = dropin "Slice" (session + browser);
    systemd.units."session-.scope" = dropin "Scope" session;
    systemd.services."user@".serviceConfig.MemoryMin = "${toString browser}M";
    systemd.user.units."app.slice" = dropin "Slice" browser;
    systemd.user.units."app-org.chromium.Chromium-.scope" = dropin "Scope" browser;
  }))

  (lib.mkIf (systemSettings.nixDaemonBackgroundEnable or false) (let s = systemSettings; in {
    nix.daemonIOSchedClass = "idle";
    nix.daemonCPUSchedPolicy = if s.nixDaemonCpuIdle or false then "idle" else "batch";
    systemd.services.nix-daemon.serviceConfig = {
      CPUWeight = 10;
      MemoryHigh = s.nixDaemonMemoryHigh;
      MemoryMax = s.nixDaemonMemoryMax;
    };
    nix.settings.max-jobs = lib.mkDefault 2;
    nix.settings.cores = lib.mkDefault 2;
    nix.extraOptions = "!include /run/nix/build-limits.conf";
    systemd.services.nix-build-limits = {
      description = "Nix max-jobs/cores from nproc";
      unitConfig.DefaultDependencies = false;
      before = [ "nix-daemon.socket" "nix-daemon.service" "sysinit.target" ];
      wantedBy = [ "sysinit.target" "nix-daemon.socket" "nix-daemon.service" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      path = [ pkgs.coreutils ];
      script = ''
        n=$(nproc); r=$(( n * ${toString s.nixBuildReservePercent} / 100 )); [ $r -ge ${toString s.nixBuildReserveMin} ] || r=${toString s.nixBuildReserveMin}
        b=$(( n - r )); [ $b -ge 1 ] || b=1
        c=$(( b / 2 )); [ $c -le ${toString s.nixBuildMaxCoresPerJob} ] || c=${toString s.nixBuildMaxCoresPerJob}; [ $c -ge 1 ] || c=1
        j=$(( b / c )); [ $j -ge 1 ] || j=1
        mkdir -p /run/nix
        printf 'max-jobs = %s\ncores = %s\n' "$j" "$c" > /run/nix/build-limits.conf.tmp
        chmod 0644 /run/nix/build-limits.conf.tmp
        mv /run/nix/build-limits.conf.tmp /run/nix/build-limits.conf
      '';
    };
  }))
]
