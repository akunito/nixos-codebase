{
  description = "A NixOS desktop with Sway: showcase of one sample machine";

  outputs = inputs@{ self, ... }:
    let
      mkUnified = import ./lib/flake-unified.nix;
      unified = mkUnified {
        inherit inputs self;
        profiles.aurora = ./profiles/aurora-config.nix;
      };
    in
      unified;

  inputs = {
    nixpkgs.url = "nixpkgs/nixos-unstable";
    nixpkgs-stable.url = "nixpkgs/nixos-26.11";

    home-manager-unstable.url = "github:nix-community/home-manager/master";
    home-manager-unstable.inputs.nixpkgs.follows = "nixpkgs";

    home-manager-stable.url = "github:nix-community/home-manager/release-26.11";
    home-manager-stable.inputs.nixpkgs.follows = "nixpkgs-stable";

    stylix = {
      url = "github:danth/stylix/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs-stable";
    };

    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake/f4df68259f265513ade93948c1e44b99947a1b13";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    sine-web-panels = {
      url = "github:akunito/sine-web-panels/645fef86402aad55d50d8897a54a79cb65989f67";
      flake = false;
    };

  };
}
