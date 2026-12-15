# vps-ssh-gate (AINF-511): what VPS_PROD may do on the NAS over ssh. Both VPS keys used to log in as the primary user with a
# full shell, and that user reaches root through the docker group: owning the VPS meant owning every backup on the NAS.
#   nasVpsBackupKeys  restic sftp, the rsync pulls and the freshness probe, unchanged on the VPS side, inside a bubblewrap
#                     sandbox: no network, home, docker socket, sudo (no_new_privs) or other store paths.
#   nasVpsBotKeys     akucraft-bot.py / infra-bot.py: exact command grammar, see vps-ssh-gate/bot_gate.py + its test.
# Entries start with from="<tailnet IP>". Refusals: journalctl -t vps-ssh-gate.
{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  backupKeys = systemSettings.nasVpsBackupKeys or [ ];
  botKeys = systemSettings.nasVpsBotKeys or [ ];
  user = userSettings.username;

  tools = with pkgs; [ coreutils findutils gnugrep gawk rsync bash ];
  # Only the closure, not /nix/store.
  closure = pkgs.closureInfo { rootPaths = tools ++ [ config.services.openssh.package ]; };

  sandbox = pkgs.writeShellScript "vps-backup-sandbox" ''
    [ -n "''${SSH_ORIGINAL_COMMAND:-}" ] || { echo "vps-ssh-gate: no shell" >&2; exit 1; }
    binds=()
    while IFS= read -r p; do binds+=(--ro-bind "$p" "$p"); done < ${closure}/store-paths
    exec ${pkgs.bubblewrap}/bin/bwrap --unshare-all --die-with-parent --new-session --cap-drop ALL --clearenv \
      "''${binds[@]}" --ro-bind /etc/passwd /etc/passwd --ro-bind /etc/group /etc/group \
      --proc /proc --dev /dev --tmpfs /tmp \
      ${lib.concatMapStringsSep " " (p: "--ro-bind-try ${p} ${p}") systemSettings.nasVpsBackupReadPaths} \
      ${lib.concatMapStringsSep " " (p: "--bind-try ${p} ${p}") systemSettings.nasVpsBackupWritePaths} \
      --setenv HOME /tmp --setenv PATH ${lib.makeBinPath tools} \
      --chdir /tmp -- ${pkgs.bash}/bin/bash -c "$SSH_ORIGINAL_COMMAND"
  '';

  gateConfig = pkgs.writeText "vps-bot-gate.json" (builtins.toJSON {
    docker_host = "unix:///run/user/1000/docker.sock";
    docker = "/run/current-system/sw/bin/docker";
    sudo = "/run/wrappers/bin/sudo";
    sw = "/run/current-system/sw/bin";
    logger = "${pkgs.util-linux}/bin/logger";
    containers = systemSettings.nasVpsBotContainers;
    dirs = map (p: "/mnt/ssdpool/docker/compose/${p}") (lib.filter (lib.hasPrefix "gameservers/") (systemSettings.nasOnDemandDockerProjects or [ ]));
  });
  botGate = pkgs.writeShellScript "vps-bot-gate" "exec ${pkgs.python3Minimal}/bin/python3 -I ${./vps-ssh-gate/bot_gate.py} ${gateConfig}";
in
lib.mkIf (backupKeys != [ ] || botKeys != [ ]) {
  assertions = map (k: { assertion = lib.hasPrefix "from=" k; message = "nasVps*Keys entries must start with from=\"<tailnet IP>\""; }) (backupKeys ++ botKeys);

  users.users.${user}.openssh.authorizedKeys.keys =
    map (k: "restrict,command=\"${sandbox}\",${k}") backupKeys
    ++ map (k: "restrict,command=\"${botGate}\",${k}") botKeys;
}
