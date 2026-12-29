# { NAME = ./profiles/NAME-config.nix; } -> nixosConfigurations.NAME and homeConfigurations.NAME
{ inputs, self, profiles }:
let
  lib = inputs.nixpkgs.lib;
  all = lib.mapAttrs (_: file: import ./flake-base.nix { inherit inputs self; profileConfig = import file; }) profiles;
in
{
  nixosConfigurations = lib.mapAttrs (_: p: p.nixos) all;
  homeConfigurations = lib.mapAttrs (_: p: p.hm) all;
}
