# What user/app/terminal/tmux.nix makes with and without Daneel, for scripts/tests/tmux-daneel-test.sh.
#   base: a git revision to compare with (its tmux.nix); daneelFlake: another Daneel (default: the pinned one).
{ repo, base ? "", daneelFlake ? "" }:
let
  flake = builtins.getFlake ("git+file://${repo}" + (if base == "" then "" else "?rev=${base}"));
  inherit (flake.inputs) home-manager-stable nixpkgs-stable;
  pkgs = nixpkgs-stable.legacyPackages.x86_64-linux;
  make = tmuxNix: daneelEnable:
    let
      hm = home-manager-stable.lib.homeManagerConfiguration {
        inherit pkgs;
        modules = [ tmuxNix { home = { username = "alice"; homeDirectory = "/home/alice"; stateVersion = "25.11"; }; } ];
        extraSpecialArgs = {
          systemSettings.stylixEnable = false;
          userSettings = {
            wm = "plasma6"; theme = "ashes"; terminalThemePlasmaEnable = true; tmuxPersistenceEnable = true;
            inherit daneelEnable;
            daneelSettings.self.name = "host-a";
          } // (if daneelFlake == "" then { } else { inherit daneelFlake; });
        };
      };
      # what a deploy would refuse (home-manager checks them in its activation package, which this does not build)
      failed = builtins.filter (a: !a.assertion) hm.config.assertions;
    in if failed != [ ] then throw (pkgs.lib.concatMapStringsSep "\n" (a: a.message) failed) else {
      conf = hm.config.xdg.configFile."tmux/tmux.conf".source;
      live = pkgs.writeText "live" (hm.config.home.activation.tmuxDaneelLines.data or "");
    };
  off = make "${if base == "" then repo else flake}/user/app/terminal/tmux.nix" false;
  on = make "${if base == "" then repo else flake}/user/app/terminal/tmux.nix" true;
in
pkgs.linkFarm "tmux-daneel" (
  [ { name = "off.conf"; path = off.conf; } { name = "off.live"; path = off.live; } ]
  ++ (if base != "" then [ ] else [ { name = "on.conf"; path = on.conf; } { name = "on.live"; path = on.live; } ])
)
