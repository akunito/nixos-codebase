# Build on the VPS instead of locally while developing (nixRemoteBuildEnable). Only install.sh
# and sync-user.sh turn it on, per run, through NIX_CONFIG (scripts/remote-build-preflight.sh);
# distributedBuilds stays false so an ad-hoc `nix build` of another project (src = ./. with its
# .env) never lands in the harmonia-served VPS store. nix-daemon runs as root, so the key is
# root's own, generated here outside the store; its .pub goes into each builder's nixBuildServeKeys.
#
# nixRemoteBuildExtraMachines (AINF-663, e.g. DESK_A for kvm/nixos-test) go to /etc/nix/machines-extra, NOT
# nix.buildMachines: install.sh/sync-user.sh pass `builders = @/etc/nix/machines` and dotfiles-deploy-root's allowlist
# pins that exact line (system/security/agent-sudo.nix), so /etc/nix/machines stays the VPS alone and decrypted dotfiles
# trees never reach another machine's store. A run opts in with NIX_CONFIG `builders = @/etc/nix/machines-extra`
# (only honoured for a trusted caller: an untrusted one's `builders` is dropped by the daemon).
{ lib, pkgs, systemSettings, ... }:
let
  s = systemSettings;
  keyFile = "/var/lib/nix-remote-build/id_ed25519";
  extra = s.nixRemoteBuildExtraMachines or [ ];
  # HostKeyAlias = bare alias (no [host]:port form), so knownHosts matches whatever the port.
  hostBlock = m: ''
    Host ${m.name}
      HostName ${m.host}
      Port ${toString (m.port or 22)}
      HostKeyAlias ${m.name}
      ControlMaster auto
      ControlPath /run/nix-remote-build/%C
      ControlPersist 120
      Compression ${if m.compression or false then "yes" else "no"}
      ConnectTimeout 5
  '';
  csv = l: if l == [ ] then "-" else lib.concatStringsSep "," l;
  machineLine = m: lib.concatStringsSep " " [
    "ssh-ng://nix-ssh@${m.name}" "x86_64-linux" keyFile (toString (m.maxJobs or 1)) (toString (m.speedFactor or 1))
    (csv (m.features or [ ])) "-" "-"
  ];
in
lib.mkIf (s.nixRemoteBuildEnable or false) {
  assertions = map (m: {
    assertion = m ? name && m ? host && (m.hostKey or "") != "" && m.name != "vps-builder";
    message = "nixRemoteBuildExtraMachines: every entry needs name, host and hostKey, and a name other than vps-builder.";
  }) extra;

  systemd.services.nix-remote-build-init = {
    description = "nix remote build: client key";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
    path = [ pkgs.openssh pkgs.coreutils ];
    script = ''
      install -d -m 700 /var/lib/nix-remote-build
      [ -f ${keyFile} ] || ssh-keygen -q -t ed25519 -N "" -C "nix-remote-build@${s.hostname}" -f ${keyFile}
      chmod 400 ${keyFile}
    '';
  };
  systemd.tmpfiles.rules = [ "d /run/nix-remote-build 0700 root root -" ];

  # The VPS has NO /dev/kvm (measured 2026-12-14: `ls /dev/kvm` → no such file): advertising kvm/nixos-test there sent
  # VM tests to a TCG-only qemu. Since then a kvm drv in an install.sh run (max-jobs 0, VPS only) fails instead of crawling.
  nix.buildMachines = [{
    hostName = "vps-builder";
    protocol = "ssh-ng";
    sshUser = "nix-ssh";
    sshKey = keyFile;
    systems = [ "x86_64-linux" ];
    maxJobs = s.nixRemoteBuildMaxJobs or 2;
    speedFactor = 10;
    supportedFeatures = s.nixRemoteBuildFeatures or [ "big-parallel" "benchmark" ];
  }];
  nix.distributedBuilds = false;

  environment.etc."nix/machines-extra" = lib.mkIf (extra != [ ]) {
    text = lib.concatMapStrings (m: machineLine m + "\n") extra;
  };

  # Hundreds of tiny drvs go remote under max-jobs 0 (preferLocalBuild too): one ssh per drv at
  # 27 ms RTT without the master connection.
  programs.ssh.extraConfig = hostBlock {
    name = "vps-builder";
    host = s.nixRemoteBuildHost or "100.64.0.6";
    port = s.nixRemoteBuildPort or 56777;
    compression = true;
  } + lib.concatMapStrings hostBlock extra;
  programs.ssh.knownHosts = {
    vps-builder = {
      hostNames = [ "vps-builder" ];
      publicKey = s.nixRemoteBuildHostKey or "";
    };
  } // lib.listToAttrs (map (m: lib.nameValuePair m.name { hostNames = [ m.name ]; publicKey = m.hostKey; }) extra);
}
