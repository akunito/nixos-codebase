# AINF-675: system/security/nix-access-token.nix hands root nothing of the user's, and the token still gets to both nix.conf, also at boot.
#   nice nix build --impure --no-link -L -f tests/nix-access-token.nix [--argstr old <full commit from before>: there the attacks work]
{ old ? "" }:
let
  tree = if old == "" then ../. else (builtins.fetchGit { url = "file://${toString ../.}"; rev = old; }).outPath;
  lock = (builtins.fromJSON (builtins.readFile ../flake.lock)).nodes;
  pkgs = import (builtins.fetchTree lock.${lock.root.inputs.nixpkgs-stable}.locked) { system = "x86_64-linux"; config = { }; };
in
pkgs.testers.runNixOSTest {
  name = "nix-access-token";
  nodes.machine = {
    imports = [ (tree + "/system/security/nix-access-token.nix") ];
    _module.args = {
      systemSettings.githubAccessToken = "set";
      userSettings = { username = "alice"; dotfilesDir = "/home/alice/.dotfiles"; };
    };
    users.users.alice.isNormalUser = true;
    nix.settings.experimental-features = [ "nix-command" "flakes" ];
  };
  testScript = "OLD = ${if old == "" then "False" else "True"}\n" + builtins.readFile ./nix-access-token.py;
}
