# Daneel's second real host for its two-machine runs (AINF-663): a lab account, `daneelLabUser`, on a machine of someone else's. Nothing
# secret is in it, so the machine's root reading it costs nothing; what matters is what the account can reach, which is little:
# - not in wheel nor in `users` (its own group, outside the polkit rules for `users`), a pinned uid;
# - only the keys given here, built into whole lines: the poller's forced to daneel-agent (hello and snapshot, nothing else), a view key
#   `restrict,pty`; sshd reads no file of its home for keys, forwarding off for it whatever a key says;
# - shell /bin/sh: bash built by nixpkgs sources ~/.bashrc for any ssh command (-DSSH_SOURCE_BASHRC, pkgs/shells/bash/5.nix), but not
#   when it runs as sh, so nothing the account can write runs before the forced command;
# - daneel-agent with its own PATH (tmux, coreutils): neither the forced command nor a view depends on the PATH sshd gives;
# - out of /mnt and of the nix daemon, by an ACL entry each; no network but loopback and replies (iptables owner match; the kernel's NFS is not the user);
# - memory, CPU and tasks capped on its user slice; linger, so its tmux server lives without a login.
{ lib, pkgs, systemSettings, ... }:
let
  enabled = systemSettings.daneelLabEnable or false;
  name = systemSettings.daneelLabUser or "daneellab";
  uid = systemSettings.daneelLabUid or 1663;
  # The agent is one file of the public mirror at a fixed rev, by hash: fetched when built (so the farm's cache serves it and an
  # evaluation needs no network), with this machine's own nixpkgs. Bump rev and hash together, when a run needs a newer agent.
  rev = "8c9b8bb8c02789b5de414b7fac04f0fde191db53";
  src = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/akunito/daneel/${rev}/agent/daneel-agent";
    hash = "sha256-M87uHvJvz92zQmnFpKMb8oz3AUnFs4ObFu8m6T+gBUE=";
  };
  # The file says 0.0.0; Daneel's own package puts its revision in (0.0.0-<short rev>, `-` as the wire's version is a token of `._-`), and
  # so does this, so a hand check can tell which agent the lab runs.
  versioned = pkgs.runCommand "daneel-agent-src" { } ''
    substitute ${src} $out --replace-fail 'DANEEL_AGENT_VERSION=0.0.0' 'DANEEL_AGENT_VERSION=0.0.0-${builtins.substring 0 7 rev}'
  '';
  agent = pkgs.writeShellScriptBin "daneel-agent" ''
    PATH=${lib.makeBinPath [ pkgs.tmux pkgs.coreutils ]}
    export PATH
    exec ${pkgs.bash}/bin/sh ${versioned} "$@"
  '';
  pollerKeys = systemSettings.daneelLabPollerKeys or [ ];
  viewKeys = systemSettings.daneelLabViewKeys or [ ];
  # The lab's tmux server, kept with no session (exit-empty off) until someone kills it. Measured, tmux 3.7b: `tmux -D` without a terminal
  # exits 1 ("open terminal failed: not a terminal"), so the server is a daemon of a oneshot and this is safe to run again.
  start = pkgs.writeShellScript "daneel-lab-tmux" ''
    ${pkgs.tmux}/bin/tmux has-session -t lab 2>/dev/null || ${pkgs.tmux}/bin/tmux new-session -d -s lab
    exec ${pkgs.tmux}/bin/tmux set-option -g exit-empty off
  '';
  out = "daneel-lab-out";
  rules = ''
    ip46tables -N ${out} 2>/dev/null || true
    ip46tables -F ${out}
    ip46tables -A ${out} -o lo -j RETURN
    # replies only (--ctdir REPLY): a connection the account opened itself never passes as ESTABLISHED
    ip46tables -A ${out} -m conntrack --ctstate ESTABLISHED,RELATED --ctdir REPLY -j RETURN
    ip46tables -A ${out} -j REJECT
    ip46tables -D OUTPUT -m owner --uid-owner ${toString uid} -j ${out} 2>/dev/null || true
    ip46tables -I OUTPUT -m owner --uid-owner ${toString uid} -j ${out}
  '';
in
lib.mkIf enabled {
  assertions = [
    { assertion = pollerKeys ++ viewKeys != [ ]; message = "daneel-lab.nix: no daneelLabPollerKeys nor daneelLabViewKeys: nobody could reach ${name}"; }
    {
      # whole lines would carry options of their own: only "type base64 [comment]" here, the options are this module's
      assertion = lib.all (k: builtins.match "(ssh-ed25519|ecdsa-sha2-nistp[0-9]+|ssh-rsa) [A-Za-z0-9+/=]+( [^\"\n]*)?" k != null) (pollerKeys ++ viewKeys);
      message = "daneel-lab.nix: each key is `type base64 comment`, without options";
    }
  ];
  users.groups.${name}.gid = uid;
  users.users.${name} = {
    inherit uid;
    isNormalUser = true;
    group = name;
    description = "Daneel lab (no secrets)";
    extraGroups = [ ];
    shell = "/bin/sh";
    linger = true;
    packages = [ pkgs.tmux agent ];
    openssh.authorizedKeys.keys =
      map (k: ''restrict,command="${agent}/bin/daneel-agent forced" ${k}'') pollerKeys
      ++ map (k: "restrict,pty ${k}") viewKeys;
  };
  services.openssh.settings.AllowUsers = [ name ];
  # A Match block runs to the next Match: after everything else, as fscrypt-home.nix's.
  services.openssh.extraConfig = lib.mkAfter ''
    Match User ${name}
      AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u
      DisableForwarding yes
      PermitTunnel no
      PermitUserRC no
  '';
  # `a+` skips a path that is not there yet (the daemon's directory comes with its socket, at boot): make each first, as it is.
  systemd.tmpfiles.rules = [
    "d /mnt 0755 root root -"
    "a+ /mnt - - - - u:${name}:---"
    "d /nix/var/nix/daemon-socket 0755 root root -"
    "a+ /nix/var/nix/daemon-socket - - - - u:${name}:---"
  ];
  # No extraStopCommands, so no window: a reload runs the stop part first, and a connection opened then outlived the rules' return
  # (measured in tests/daneel-lab.py: with the rules back every packet of the process was rejected, but once it exited, its orphaned
  # socket sent the rest and the FIN, which no --uid-owner matches). NixOS's stop never touches OUTPUT and the lines above can run again,
  # so the rules stay through a stop and a reload; turning the flag off leaves them until the next boot.
  networking.firewall.extraCommands = rules;
  systemd.slices."user-${toString uid}" = {
    overrideStrategy = "asDropin";
    sliceConfig = { MemoryMax = "4G"; CPUQuota = "200%"; TasksMax = 512; };
  };
  systemd.user.services.daneel-lab-tmux = {
    description = "the lab's tmux server, with a session for Daneel's runs";
    wantedBy = [ "default.target" ];
    unitConfig.ConditionUser = name;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${start}";
      ExecStop = "${pkgs.tmux}/bin/tmux kill-server";
    };
  };
}
