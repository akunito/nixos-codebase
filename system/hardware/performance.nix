{ systemSettings, lib, pkgs, ... }:

# Consolidated performance optimizations for all profile types
# Uses lib.mkMerge to combine global defaults with profile-specific settings
lib.mkMerge [
  # Global defaults - benefits all profiles without negative side effects
  {
    boot.kernel.sysctl = {
      # TCP BBR congestion control - benefits all profiles (gaming/development/server)
      "net.core.default_qdisc" = "fq";
      "net.ipv4.tcp_congestion_control" = "bbr";
    };

    # NFS slot tables as sunrpc module options, not sysctls: systemd-sysctl runs before
    # sunrpc is loaded and logged "Couldn't write to sunrpc/…" every boot (AINF-442, 2026-10-22).
    boot.extraModprobeConfig = ''
      options sunrpc tcp_max_slot_table_entries=128 udp_slot_table_entries=128
    '';
  }

  # Desktop optimizations (enabled via enableDesktopPerformance flag)
  # Aggressive settings for maximum performance on desktop systems
  (lib.mkIf systemSettings.enableDesktopPerformance {
    boot.kernel.sysctl = {
      # VM settings (desktop-optimized)
      "vm.swappiness" = 10;  # Reduce swap usage (desktop system)
      "vm.dirty_ratio" = 15;  # Reduce dirty page ratio
      "vm.dirty_background_ratio" = 5;

      # Network optimizations (aggressive - maximum performance)
      "net.core.rmem_max" = 16777216;  # 16MB
      "net.core.wmem_max" = 16777216;  # 16MB
      "net.ipv4.tcp_rmem" = "4096 87380 16777216";
      "net.ipv4.tcp_wmem" = "4096 65536 16777216";
      "net.core.netdev_max_backlog" = 5000;
      "net.ipv4.tcp_fastopen" = 3;  # Enable TCP Fast Open
    };

    # Ananicy - Auto Nice Daemon for desktop
    # System-wide automatic process priority management
    # Prevents lag without reducing performance for ALL applications
    # OFF since the 26.11 bump (2026-12-14): pkgs.ananicy is a throw there; the python ananicy was near no-op here (game/DE/audio/browser types empty, live node at nice 0), while ananicy-cpp + CachyOS rules would renice steam (16, IO idle, inherited by games), node/nix-daemon (SCHED_IDLE, fights AINF-527), sway/pipewire (-12): unreviewed change on a gaming desktop.
    services.ananicy.enable = false;

    # Ananicy automatically detects and adjusts priority for:
    # - Indexers (cursor-agent, rg, ripgrep, etc.)
    # - Compilers (gcc, clang, rustc, etc.)
    # - Language servers (node, typescript-server, etc.)
    # - Build tools (make, ninja, cargo, etc.)
    # - Background tasks (backups, sync, etc.)
    # - Any CPU-intensive background process
    #
    # How it works:
    # - Sets background processes to low priority (Nice=19) automatically
    # - Allows 100% CPU usage when system is idle (fast operations)
    # - Instantly yields CPU when user interacts (mouse, keyboard, GUI)
    # - Zero lag, maximum performance for all applications
    #
    # Benefits:
    # - Cursor IDE: No lag during indexing
    # - Development: Compilers don't freeze the system
    # - Gaming: Background tasks don't affect frame rates
    # - General: System remains responsive during any background work
  })

  # Laptop optimizations (enabled via enableLaptopPerformance flag)
  # Conservative settings for battery life while maintaining responsiveness
  (lib.mkIf systemSettings.enableLaptopPerformance {
    boot.kernel.sysctl = {
      # VM settings (battery-focused)
      "vm.swappiness" = 20;  # Moderate swap usage (balance between performance and battery)
      "vm.dirty_ratio" = 20;  # Balanced dirty page ratio
      "vm.dirty_background_ratio" = 10;

      # Network optimizations (conservative - save power)
      "net.core.rmem_max" = 8388608;  # 8MB (smaller than desktop to save power)
      "net.core.wmem_max" = 8388608;  # 8MB
      "net.ipv4.tcp_rmem" = "4096 65536 8388608";
      "net.ipv4.tcp_wmem" = "4096 32768 8388608";
      "net.core.netdev_max_backlog" = 3000;
      "net.ipv4.tcp_fastopen" = 3;  # Enable TCP Fast Open
    };

    # Ananicy for laptop (prevents lag, doesn't hurt battery)
    # Same benefits as desktop, but with power-conscious settings above
    # OFF since the 26.11 bump (2026-12-14): same reason as the desktop block above.
    services.ananicy.enable = false;
  })

  # nix-daemon in the background (AINF-527, measured on DESK 2026-11-04): local builds share the CPU
  # with Sway at equal cgroup weight, so a 4x8 build stalled the session cgroup 9-15 % (wakeup p99
  # 5 ms, max 43 ms). CPUWeight 10 halved it; a scheduling policy alone did NOTHING across cgroups
  # (nix-daemon in system.slice vs Sway in user.slice) and IOWeight is ignored by mq-deadline —
  # only the IO class (idle) counts. MemoryHigh throttles before the desktop gets squeezed.
  (lib.mkIf (systemSettings.nixDaemonBackgroundEnable or false) (let s = systemSettings; in {
    nix.daemonIOSchedClass = "idle";
    # nixDaemonCpuIdle: SCHED_IDLE (builds/substitutions run only on otherwise idle CPU time) for machines where a build
    # must never compete with a call (2026-12-07). Expected gain is small: the cgroup weight above is what measured, and
    # Home Manager's evaluation runs in the CLIENT `nix` process, not here. Cost: under sustained load (a game) local
    # builds and substitutions can starve — the deploy waits, nothing breaks.
    nix.daemonCPUSchedPolicy = if s.nixDaemonCpuIdle or false then "idle" else "batch";
    systemd.services.nix-daemon.serviceConfig = {
      CPUWeight = 10; # work-conserving: an idle machine still gives builds 100 %
      MemoryHigh = s.nixDaemonMemoryHigh; # % of physical RAM (systemd.resource-control)
      MemoryMax = s.nixDaemonMemoryMax;
    };
    # Generic thread budget (Diego 2026-11-04: one rule for every workstation, not per-host numbers).
    # The eval does not know the hardware, so nix-build-limits writes max-jobs/cores from nproc at
    # boot; the CLIENT sends its own max-jobs/cores to the daemon, so the file must exist before the
    # first client reads /etc/nix/nix.conf. `!include` (last line, wins) skips a missing file → 2x2.
    nix.settings.max-jobs = lib.mkDefault 2;
    nix.settings.cores = lib.mkDefault 2;
    nix.extraOptions = "!include /run/nix/build-limits.conf";
    systemd.services.nix-build-limits = {
      description = "Nix max-jobs/cores from nproc (AINF-527)";
      unitConfig.DefaultDependencies = false;
      before = [ "nix-daemon.socket" "nix-daemon.service" "sysinit.target" ];
      wantedBy = [ "sysinit.target" "nix-daemon.socket" "nix-daemon.service" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      path = [ pkgs.coreutils ];
      # budget = nproc minus a desktop reserve of max(nixBuildReserveMin, nixBuildReservePercent % of
      # nproc); cores = min(maxPerJob, budget/2). Measured 2026-11-04 with the same 4-min load:
      # 16 thr → 3x4: X13 0.04 frame misses/600, DESK 0.1; 8 thr (Yoga i5-8250U) → 2x3 = 2.7 misses
      # (max 30) and 40 % CPU pressure, 2x2 = 0 misses / 3-8 %. A flat 75 % starved 8-thread laptops.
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
    assertions = [{
      assertion = !(s.resourceLimitsEnable or false);
      message = "nixDaemonBackgroundEnable and resourceLimitsEnable both set nix-daemon MemoryHigh — enable one.";
    }];
  }))

  # Server optimizations (homelab profile)
  # Throughput-focused settings for 24/7 server operation
  (lib.mkIf (systemSettings.profile == "homelab") {
    boot.kernel.sysctl = {
      # VM settings (throughput-focused, 24/7 operation)
      "vm.swappiness" = 60;  # Higher swap usage (servers can benefit from swap for caching)
      "vm.dirty_ratio" = 30;  # Higher dirty page ratio (better for server workloads)
      "vm.dirty_background_ratio" = 15;

      # Network optimizations (large buffers for server workloads)
      "net.core.rmem_max" = 33554432;  # 32MB (large buffers for NFS/server operations)
      "net.core.wmem_max" = 33554432;  # 32MB
      "net.ipv4.tcp_rmem" = "4096 131072 33554432";
      "net.ipv4.tcp_wmem" = "4096 131072 33554432";
      "net.core.netdev_max_backlog" = 10000;
      "net.ipv4.tcp_fastopen" = 3;  # Enable TCP Fast Open
    };

    # NO Ananicy for servers (not needed for non-interactive systems)
    # Servers don't have interactive users, so process priority management is unnecessary
  })
]
