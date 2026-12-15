# Remote Nix builder on this host for dev machines (nixBuildServeEnable). VPS_PROD: DESK/X13 send the
# builds of an UNCOMMITTED change here instead of compiling locally (install.sh / sync-user.sh,
# scripts/remote-build-preflight.sh). DESK_A (AINF-663): X13 runs that opt in through /etc/nix/machines-extra
# (kvm / nixos-test; by policy public repos only, never dotfiles trees: not enforced here). Nothing is published: the farm only indexes origin/main
# revs it built itself and dev outputs are not GC-rooted (gone at the next nix-gc).
# trusted = true is root-equivalent on this store (an untrusted ssh-ng user gets "not privileged
# to build input-addressed derivations"); accepted because those clients' root can push to main
# anyway. Keys carry from="<tailnet IP>" so a leaked key is useless off that host.
{ lib, systemSettings, ... }:
let
  s = systemSettings;
in
lib.mkIf (s.nixBuildServeEnable or false) {
  nix.sshServe = {
    enable = true;
    protocol = "ssh-ng";
    write = true;
    trusted = true;
    keys = s.nixBuildServeKeys or [ ];
  };
  services.openssh.settings.AllowUsers = [ "nix-ssh" ];

  # One budget for farm + dev builds (the 50 % rule of scripts/rbuild): the client forwards its
  # own `cores`, so the cap has to live here. LUKS disk does ~70 sync IOPS → idle IO class.
  # mkDefault + memory only without nixDaemonBackgroundEnable: a workstation builder (DESK_A, AINF-663) keeps
  # system/hardware/performance.nix's CPUWeight 10 / % memory caps / nixDaemonCpuIdle, which would otherwise conflict.
  nix.daemonCPUSchedPolicy = lib.mkDefault "batch";
  nix.daemonIOSchedClass = lib.mkDefault "idle";
  systemd.services.nix-daemon.serviceConfig = lib.mkIf ((s.nixDaemonCpuQuota or null) != null) ({
    CPUQuota = s.nixDaemonCpuQuota;
  } // lib.optionalAttrs (!(s.nixDaemonBackgroundEnable or false)) {
    MemoryHigh = s.nixBuildServeMemoryHigh or "12G"; # own key: nixDaemonMemoryHigh is the workstation % default
    MemoryMax = s.nixBuildServeMemoryMax or "16G";
  });
}
