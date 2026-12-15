{ lib, userSettings, systemSettings, authorizedKeys ? [], ... }:

let
  harden = systemSettings.sshHardenEnable or false;
  # extraLoginUsers.*.sshKeys (AINF-714): key-only ssh login for that account (AllowUsers; the keys go to
  # /etc/ssh/authorized_keys.d/<name>, and sshd still reads that user's ~/.ssh/authorized_keys too).
  sshLoginUsers = builtins.filter (u: (u.sshKeys or [ ]) != [ ]) (systemSettings.extraLoginUsers or [ ]);
  pwUnlockNames = map (s: s.name) (systemSettings.sshPasswordUnlockUsers or [ ]);
in
{
  # Enable incoming ssh
  services.openssh = {
    enable = true;
    openFirewall = !(systemSettings.sshVpnOnly or false);
    ports = [ (systemSettings.sshPort or 22) ];
    settings = {
      PasswordAuthentication = false;
      # AINF-468: PasswordAuthentication alone leaves the PAM password prompt open through
      # keyboard-interactive (sshd -T showed kbdinteractiveauthentication yes on VPS/NAS/DESK, account has a password).
      # UsePAM stays on (NixOS default): session setup; sudo's pam_ssh_agent_auth is sudo's PAM stack, not sshd's.
      KbdInteractiveAuthentication = false;
      AuthenticationMethods = "publickey";
      PermitRootLogin = "no";
      AllowUsers = [ userSettings.username ] ++ map (u: u.name) sshLoginUsers;
      X11Forwarding = false;
    }
    # SSH hardening (SEC-SSH-001): stricter timeouts and auth limits
    // lib.optionalAttrs harden {
      MaxAuthTries = systemSettings.sshMaxAuthTries or 3;
      LoginGraceTime = systemSettings.sshLoginGraceTime or 30;
      ClientAliveInterval = systemSettings.sshClientAliveInterval or 300;
      ClientAliveCountMax = systemSettings.sshClientAliveCountMax or 3;
    }
    # SSH cipher hardening (SEC-SSH-002): modern algorithms only
    // lib.optionalAttrs harden {
      Ciphers = [ "chacha20-poly1305@openssh.com" "aes256-gcm@openssh.com" ];
      KexAlgorithms = [ "sntrup761x25519-sha512@openssh.com" "curve25519-sha256" "curve25519-sha256@libssh.org" ];
      Macs = [ "hmac-sha2-512-etm@openssh.com" "hmac-sha2-256-etm@openssh.com" ];
    };
    extraConfig = ''
      # sshd.nix -> services.openssh.extraConfig
      # Accept TERM and COLORTERM from SSH clients for proper color/cursor support
      AcceptEnv LANG LC_* TERM COLORTERM
    '';
  };

  # /etc/ssh/ssh_config
  programs.ssh.extraConfig = userSettings.sshExtraConfig;
  # Host keys this machine trusts without asking (AINF-669): whatever runs with no terminal cannot say yes to a new one.
  programs.ssh.knownHosts = systemSettings.sshKnownHosts or { };

  # Permissions should be like
  # chmod 755 /etc/ssh/authorized_keys.d
  # chmod 444 /etc/ssh/authorized_keys.d/user
  # shallow `//`: an entry named like userSettings.username would replace its authorizedKeys (assertion below)
  users.users = { ${userSettings.username}.openssh.authorizedKeys.keys = authorizedKeys; }
    // lib.listToAttrs (map (u: lib.nameValuePair u.name { openssh.authorizedKeys.keys = u.sshKeys; }) sshLoginUsers);

  # A key alone never unlocks an fscrypt home (pam_fscrypt needs the login password): an encrypted home logs in over ssh
  # through sshPasswordUnlockUsers (key + password) instead. AINF-628 phase B (akunito's home encrypted) moves him there.
  assertions = lib.concatMap (u: [
    { assertion = u.name != userSettings.username; message = "extraLoginUsers ${u.name}: sshKeys on the main user would replace its authorizedKeys: use authorizedKeys"; }
    { assertion = !(u.encryptedHome or false); message = "extraLoginUsers ${u.name}: sshKeys (key-only ssh) cannot unlock encryptedHome: use sshPasswordUnlockUsers"; }
    { assertion = !(lib.elem u.name pwUnlockNames); message = "extraLoginUsers ${u.name}: sshKeys and sshPasswordUnlockUsers both set: pick one"; }
  ]) sshLoginUsers;
}
