# Daneel: what the Claude sessions of every machine are doing, in the tmux bar and in a panel (`prefix g`). Plan: docs/akunito/plans/tmux-fleet/ (AINF-663).
# Imported by user/app/terminal/tmux.nix under userSettings.daneelEnable; the configuration is userSettings.daneelSettings.
# Pinned here and not as an input of flake.nix: an input would open a rollout record of the lock (nix-farm.sh keys them
# on the hash of flake.lock) with every bump, and `install.sh -u` updates the lock as root, which cannot reach this
# repository: it would fail silently. Bump: the rev, nothing else. It brings its own nixpkgs on purpose (no follows):
# what runs is what its tests ran on.
{ lib, userSettings, ... }:
let
  daneel = builtins.getFlake (userSettings.daneelFlake or "git+ssh://git@gitea.local.akunito.com:2223/akunito/daneel.git?ref=main&rev=8c9b8bb8c02789b5de414b7fac04f0fde191db53");
in
{
  imports = [ daneel.homeModules.default ];
  programs.daneel = {
    enable = true;
    settings = lib.recursiveUpdate { tmux.push = true; } userSettings.daneelSettings;
  };
}
