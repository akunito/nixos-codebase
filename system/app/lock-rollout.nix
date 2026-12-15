# `lock-rollout` (AINF-637, docs/akunito/plans/lock-rollout.md §4): forced flake.lock rollout DESK → NAS_PROD → VPS_PROD.
# The script is copied into the store as one file (not the repo): install.sh fast-forwards the checkout during the run, and
# bash reads a script as it goes. The user's PATH stays first (ssh agent, sudo askpass, git config); the tools are appended.
{ lib, pkgs, systemSettings, ... }:
lib.mkIf (systemSettings.lockRolloutEnable or false) {
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "lock-rollout" ''
      export PATH="$PATH:${lib.makeBinPath [ pkgs.git pkgs.curl pkgs.python3 pkgs.openssh pkgs.util-linux pkgs.coreutils pkgs.gnused ]}"
      exec ${pkgs.bash}/bin/bash ${../../scripts/lock-rollout} "$@"
    '')
  ];
}
