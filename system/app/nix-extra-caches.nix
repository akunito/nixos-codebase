# Upstream binary caches for flake inputs that publish one (AINF-445, 2026-10-21): without
# them pwndbg and the nix-community builds (stylix, nixvim) compiled locally on every bump.
# extra-* appends, so cache.nixos.org and the local DESK cache (nix-binary-cache-client.nix) stay.
{ lib, systemSettings, ... }:
{
  config = lib.mkIf (systemSettings.nixExtraCachesEnable or false) {
    nix.settings = {
      extra-substituters = [
        "https://pwndbg.cachix.org"
        "https://nix-community.cachix.org"
      ];
      extra-trusted-public-keys = [
        "pwndbg.cachix.org-1:HhtIpP7j73SnuzLgobqqa8LVTng5Qi36sQtNt79cD3k="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      ];
    };
  };
}
