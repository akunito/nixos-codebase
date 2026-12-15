# VM test of Daneel R1b (a tab of this tmux that shows a pane of another machine), with two machines, sshd and the tmux.conf that the flag makes.
# b has only the agent, as the home-manager module would install it (`daneel open` cannot stream it: its ssh holds the terminal). Run from the repo root:
#   nix build --impure -L -f tests/daneel-r1b.nix
let
  repo = toString ../.;
  flake = builtins.getFlake "git+file://${repo}";
  pkgs = import flake.inputs.nixpkgs-stable { system = "x86_64-linux"; };
  inherit (pkgs) lib;
  # The key pair that nixpkgs publishes for its own tests: no secret, and only these machines know it.
  snakeOil = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  bar = import ./tmux-daneel.nix { inherit repo; };
  user = "alice";
  machine = extra: lib.recursiveUpdate {
    users.users.${user} = { isNormalUser = true; uid = 1000; };
    environment.systemPackages = [ pkgs.tmux pkgs.jq ];
    services.openssh.enable = true;
    virtualisation.memorySize = 1024;
    # with one core a tab's format sometimes ran past tmux 3.7b's 100 ms limit (format.c FORMAT_TIME_LIMIT) and came back cut (measured, 1 in 3 runs)
    virtualisation.cores = 2;
  } extra;
  key = snakeOil.snakeOilPrivateKey;
  # the Daneel that user/app/daneel/daneel.nix pins, for its agent
  pin = builtins.head (builtins.match ".*\"(git[+]ssh://[^\"]*rev=[0-9a-f]{40})\".*" (builtins.readFile ../user/app/daneel/daneel.nix));
  agent = pkgs.runCommand "daneel-agent" { } "install -Dm755 ${builtins.getFlake pin}/agent/daneel-agent $out/bin/daneel-agent";
in
pkgs.testers.runNixOSTest {
  name = "daneel-r1b";
  nodes.a = machine {
    environment.etc."daneel-test/tmux.conf".source = "${bar}/on.conf";
    environment.etc."daneel-test/config.json".text = builtins.toJSON {
      self.name = "a";
      hosts.b.ssh = "b";
      ssh.identity = "/home/${user}/.config/daneel/key";
    };
    # Daneel wants the host key known beforehand (docs/configuration.md of Daneel): b's, below
    programs.ssh.knownHosts.b = { hostNames = [ "b" ]; publicKey = snakeOil.snakeOilEd25519PublicKey; };
    # a view logs in as the user does (ssh.identity is only for ls, doctor and the service)
    programs.ssh.extraConfig = "Host b\n  IdentityFile /home/${user}/.config/daneel/key\n  BatchMode yes";
    systemd.tmpfiles.rules = [
      "d /home/${user}/.config 0700 ${user} users -"
      "d /home/${user}/.config/daneel 0700 ${user} users -"
      "C /home/${user}/.config/daneel/key 0600 ${user} users - ${key}"
      "C /home/${user}/.config/daneel/config.json 0600 ${user} users - /etc/daneel-test/config.json"
    ];
  };
  nodes.b = machine {
    users.users.${user}.openssh.authorizedKeys.keys = [ snakeOil.snakeOilPublicKey ];
    environment.systemPackages = [ pkgs.tmux pkgs.jq agent ];
    # nixpkgs' published ed25519 pair as its host key, so that a can know it before it connects
    services.openssh.hostKeys = [ { type = "ed25519"; path = "/etc/daneel-test/host_ed25519"; } ];
    systemd.tmpfiles.rules = [ "C /etc/daneel-test/host_ed25519 0600 root root - ${snakeOil.snakeOilEd25519PrivateKey}" ];
  };
  testScript = builtins.readFile ./daneel-r1b.py;
}
