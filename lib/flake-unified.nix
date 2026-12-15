# Unified Flake Builder
# Generates nixosConfigurations/homeConfigurations for all profiles
# from a single flake.nix with all inputs as a superset
#
# Usage in flake.nix:
#   outputs = inputs@{ self, ... }:
#     let
#       mkUnified = import ./lib/flake-unified.nix;
#     in
#       mkUnified {
#         inherit inputs self;
#         profiles = {
#           DESK = ./profiles/DESK-config.nix;
#           LAPTOP_X13 = ./profiles/LAPTOP_X13-config.nix;
#           # ...
#         };
#       };

{ inputs, self, profiles }:

let
  lib = inputs.nixpkgs.lib;

  # Import flake-base.nix for building individual profile outputs
  mkProfile = import ./flake-base.nix;

  # Build outputs for a single profile
  # Returns: { nixosConfigurations.PROFILENAME = ...; homeConfigurations.PROFILENAME = ...; ... }
  buildProfile = name: configPath:
    let
      profileConfig = import configPath;
      baseOutputs = mkProfile { inherit inputs self profileConfig; };

      # Rename "system" -> profile name in nixosConfigurations
      nixosConfigs = if baseOutputs ? nixosConfigurations.system
        then { ${name} = baseOutputs.nixosConfigurations.system; }
        else {};

      # Rename "user" -> profile name in homeConfigurations
      homeConfigs = if baseOutputs ? homeConfigurations.user
        then { ${name} = baseOutputs.homeConfigurations.user; }
        else {};
    in {
      nixosConfigurations = nixosConfigs;
      homeConfigurations = homeConfigs;
    };

  # Build all profiles and merge their outputs
  allProfileOutputs = lib.mapAttrs buildProfile profiles;

  # Merge all nixosConfigurations from all profiles
  mergedNixosConfigurations = lib.foldl' (acc: profileOutputs:
    acc // profileOutputs.nixosConfigurations
  ) {} (lib.attrValues allProfileOutputs);

  # Merge all homeConfigurations from all profiles
  mergedHomeConfigurations = lib.foldl' (acc: profileOutputs:
    acc // profileOutputs.homeConfigurations
  ) {} (lib.attrValues allProfileOutputs);

  # Read active profile for backward compatibility with #system alias
  # Falls back to "DESK" if .active-profile doesn't exist
  activeProfileFile = self + "/.active-profile";
  activeProfile =
    if builtins.pathExists activeProfileFile
    then lib.strings.trim (builtins.readFile activeProfileFile)
    else "DESK";  # Default fallback

  # Add "system" alias pointing to active profile (backward compat)
  nixosConfigsWithAlias = mergedNixosConfigurations // (
    if mergedNixosConfigurations ? ${activeProfile}
    then { system = mergedNixosConfigurations.${activeProfile}; }
    else {}
  );

  homeConfigsWithAlias = mergedHomeConfigurations // (
    if mergedHomeConfigurations ? ${activeProfile}
    then { user = mergedHomeConfigurations.${activeProfile}; }
    else {}
  );

  # Systems that can run packages/apps
  supportedSystems = [ "aarch64-linux" "i686-linux" "x86_64-linux" ];

  forAllSystems = lib.genAttrs supportedSystems;
  # AINF-445 2026-10-22: legacyPackages instead of a second `import` of the same set (install drvPath unchanged).
  nixpkgsFor = forAllSystems (system: inputs.nixpkgs.legacyPackages.${system});

in {
  # All NixOS configurations (DESK, LAPTOP_X13, LXC_monitoring, etc. + "system" alias)
  nixosConfigurations = nixosConfigsWithAlias;

  # All Home Manager configurations (DESK, LAPTOP_X13, etc. + "user" alias)
  homeConfigurations = homeConfigsWithAlias;

  # Packages (install script)
  packages = forAllSystems (system:
    let pkgs = nixpkgsFor.${system};
    in {
      default = self.packages.${system}.install;

      install = pkgs.writeShellApplication {
        name = "install";
        runtimeInputs = with pkgs; [ git ];
        text = ''${self}/install.sh "$@"'';
      };
    });

  apps = forAllSystems (system: {
    default = self.apps.${system}.install;

    install = {
      type = "app";
      program = "${self.packages.${system}.install}/bin/install";
    };
  });
}
