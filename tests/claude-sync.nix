# VM test of claude-sync (AINF-664..667): two clients and the hub, with the real packages, sshd, tmux and a real shutdown. The shell paths, with every
# fault, are in scripts/tests/claude-sync-test.sh (seconds). Run from the repo root:
#   nix build --impure -L -f tests/claude-sync.nix
# With --argstr without-order 1 user@ does not stop before the network: the shutdown subtest must then fail.
{ without-order ? "" }:
let
  flake = builtins.getFlake "git+file://${toString ../.}";
  system = "x86_64-linux";
  pkgs = import flake.inputs.nixpkgs-stable { inherit system; };
  inherit (pkgs) lib;
  # The key pair that nixpkgs publishes for its own tests: no secret, and only these machines know it.
  snakeOil = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;
  user = "alice";

  # Stands in for claude: runs the hooks as Claude Code does, adds a line to the transcript per line it is given, and ends on EOF, HUP or TERM.
  fakeClaude = pkgs.writeTextFile {
    name = "fake-claude";
    destination = "/bin/claude";
    executable = true;
    text = ''
      #!${pkgs.bash}/bin/bash
      printf '%s\n' "$*" >>"$HOME/started"
      u=''${CLAUDE_ID:-}
      for a; do [[ $a =~ ^[0-9a-f]{8}-[0-9a-f-]{27}$ ]] && u=$a; done
      old=$u
      for a; do [ "$a" = --fork-session ] && u=$(cat /proc/sys/kernel/random/uuid); done
      [ -n "$u" ] || u=$(cat /proc/sys/kernel/random/uuid)
      dir=$HOME/.claude/projects/''${PWD//[^A-Za-z0-9]/-}; mkdir -p "$dir"
      j=$dir/$u.jsonl
      [ "$u" = "$old" ] || [ ! -f "$dir/$old.jsonl" ] || sed "s/$old/$u/g" "$dir/$old.jsonl" >"$j"
      json="{\"session_id\":\"$u\",\"source\":\"resume\",\"transcript_path\":\"$j\",\"cwd\":\"$PWD\"}"
      hook() { printf '%s' "$json" | claude-sync "$1" >>"$HOME/context" 2>&1; }
      end() { trap "" HUP TERM; hook hook-end; exit 0; }
      trap end HUP TERM
      hook hook-start
      echo "$u" >>"$HOME/opened"
      while :; do
        read -r -t 1 line; rc=$?
        [ $rc -gt 128 ] && continue
        [ $rc = 0 ] || end
        echo "{\"turn\":\"$(hostname) $line\",\"sessionId\":\"$u\"}" >>"$j"
        hook hook-stop
      done
    '';
  };

  # The worker that types `claude --resume` into the panes restored at boot, as Home Manager installs it.
  tmuxConf = (import ../user/app/terminal/tmux.nix {
    config = { };
    inherit pkgs lib;
    systemSettings.stylixEnable = false;
    userSettings = { wm = "sway"; theme = "none"; tmuxPersistenceEnable = true; };
  }).programs.tmux.extraConfig;
  restoreWorker =
    let mark = "@resurrect-hook-post-restore-all '"; line = lib.findFirst (lib.hasInfix mark) (throw "no restore hook in tmux.nix") (lib.splitString "\n" tmuxConf);
    in lib.removeSuffix "'" (lib.last (lib.splitString mark line));

  common = {
    systemSettings = {
      claudeSyncEnable = true;
      claudeSyncHubUser = user;
      claudeSyncHubHost = "hub";
      claudeSyncHubPort = 22;
      claudeSyncLeaseTtlSecs = 1200;
      claudeSyncSameHardware = [ [ "A" "A_W11" ] ];
      claudeSyncHubKeys = [ (lib.trim snakeOil.snakeOilPublicKey) ];
    };
    userSettings.username = user;
  };

  client =
    machine:
    { ... }:
    let
      cs = import ../user/app/claude-code/claude-sync-pkg.nix {
        inherit pkgs lib;
        pkgs-unstable = pkgs // { claude-code = fakeClaude; };
        systemSettings = common.systemSettings // { envProfile = machine; };
        inherit (common) userSettings;
      };
    in
    {
      imports = lib.optional (without-order == "") ../system/app/claude-sync-client.nix;
      _module.args = { inherit (common) userSettings systemSettings; };
      # The network of the real machines: wpa_supplicant and NetworkManager, before network.target, and tailscaled after it. It ends when they stop.
      systemd.services.network-addresses-eth1.before = [ "network.target" ];
      systemd.services.wpa_supplicant = {
        wantedBy = [ "multi-user.target" ];
        before = [ "network.target" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/true"; ExecStop = "${pkgs.iproute2}/bin/ip link set eth1 down"; };
      };
      environment.etc."restore-worker".source = restoreWorker;
      users.users.${user} = { isNormalUser = true; uid = 1000; linger = true; };
      environment.systemPackages = [ cs.package cs.wrapper pkgs.tmux pkgs.jq ];
      virtualisation.memorySize = 1024;
      systemd.tmpfiles.rules = [
        "d /home/${user}/.config 0700 ${user} users -"
        "d /home/${user}/.config/claude-sync 0700 ${user} users -"
        "C /home/${user}/.config/claude-sync/key 0600 ${user} users - ${snakeOil.snakeOilPrivateKey}"
        "C /home/${user}/.config/claude-sync/key.pub 0644 ${user} users - ${pkgs.writeText "key.pub" snakeOil.snakeOilPublicKey}"
      ];
    };
in
pkgs.testers.runNixOSTest {
  name = "claude-sync";
  nodes.hub = { ... }: {
    imports = [ ../system/app/claude-sync-hub.nix ];
    _module.args = { inherit (common) userSettings; systemSettings = common.systemSettings // { claudeSyncHubEnable = true; }; };
    users.users.${user} = { isNormalUser = true; uid = 1000; };
    services.openssh.enable = true;
  };
  nodes.a = client "A";
  nodes.b = client "B";
  testScript = builtins.readFile ./claude-sync.py;
}
