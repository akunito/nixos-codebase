# AINF-663: Daneel's lab account (system/app/daneel-lab.nix) in a VM, with the real sshd.nix: what each key can do, what the account can
# reach (network, /mnt, the nix daemon, its own keys file, a start file before the forced command), its tmux server, its slice.
#   nice nix build --impure --no-link -L -f tests/daneel-lab.nix
let
  flake = builtins.getFlake "git+file://${toString ../.}";
  pkgs = flake.inputs.nixpkgs-stable.legacyPackages.x86_64-linux;
  inherit (pkgs) lib;
  names = [ "poller" "view" "owner" "extra" ];
  keys = pkgs.runCommand "test-keys" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir $out
    for k in ${toString names}; do ssh-keygen -q -t ed25519 -N "" -C $k -f $out/$k; done
  '';
  public = k: lib.trim (builtins.readFile "${keys}/${k}.pub");
  lab = {
    daneelLabEnable = true;
    daneelLabPollerKeys = [ (public "poller") ];
    daneelLabViewKeys = [ (public "view") ];
  };
  # What must not build: options inside a key, or no key at all.
  failed = change:
    let c = (pkgs.nixos { imports = [ ../system/app/daneel-lab.nix ]; _module.args.systemSettings = lab // change; }).config; in
    map (a: a.message) (lib.filter (a: !a.assertion && lib.hasPrefix "daneel-lab.nix" a.message) c.assertions);
  guards =
    failed { } == [ ]
    && failed { daneelLabPollerKeys = [ ''command="x" ${public "poller"}'' ]; } != [ ]
    && failed { daneelLabViewKeys = [ "no-pty ${public "view"}" ]; } != [ ]
    # a second line, without options, in the comment
    && failed { daneelLabViewKeys = [ "${public "view"}\n${public "owner"}" ]; } != [ ]
    && failed { daneelLabPollerKeys = [ ]; daneelLabViewKeys = [ ]; } != [ ];
  # DESK_A's own values, from its profile (the file alone: the whole host needs secrets that are not readable here)
  desk = (import ../profiles/DESK_A-config.nix).systemSettings;
  deskOk = desk.daneelLabEnable && lib.length desk.daneelLabPollerKeys == 1 && lib.length desk.daneelLabViewKeys == 1
    && (failed { inherit (desk) daneelLabPollerKeys daneelLabViewKeys; }) == [ ];
in
assert lib.assertMsg guards "a list of keys that must not build does, or the other way round";
assert lib.assertMsg deskOk "DESK_A's lab keys";
pkgs.testers.runNixOSTest {
  name = "daneel-lab";
  nodes.host = { lib, ... }: {
    imports = [
      ../system/app/daneel-lab.nix
      (import ../system/security/sshd.nix {
        inherit lib;
        userSettings = { username = "owner"; sshExtraConfig = ""; };
        systemSettings = { };
        authorizedKeys = [ (public "owner") ];
      })
    ];
    _module.args.systemSettings = lab;
    users.users.owner = { isNormalUser = true; extraGroups = [ "wheel" ]; uid = 1000; };
    # a world-writable directory under /mnt the lab account must not reach
    systemd.tmpfiles.rules = [ "d /mnt/backups 0777 owner users -" ];
    nix.settings.experimental-features = [ "nix-command" ];
  };
  nodes.client = { lib, pkgs, ... }: {
    systemd.tmpfiles.rules = lib.concatMap (k: [ "C /root/${k} 0600 root root - ${keys}/${k}" "C /root/${k}.pub 0644 root root - ${keys}/${k}.pub" ]) names;
    services.openssh.enable = true; # a port to reach from the host
  };
  testScript = builtins.readFile ./daneel-lab.py;
}
