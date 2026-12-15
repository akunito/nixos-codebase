{ config, userSettings, systemSettings, pkgs, lib, ... }:

let
  agentSudo = systemSettings.sshAgentSudoEnable or false;
  ownKeys = systemSettings.sshAgentSudoOwnKeys or false;
  sudoKeys = systemSettings.sshAgentSudoKeys or null;
  sudoKeysFile = "/etc/ssh/sudo_authorized_keys.d/%u";
  # A key without its comment.
  keyOf = k: lib.concatStringsSep " " (lib.take 2 (lib.splitString " " k));
  lost = let have = map keyOf sudoKeys; in
    lib.filter (k: !lib.elem k have && lib.elem k (map keyOf (systemSettings.authorizedKeys or [ ]))) (map keyOf (lib.attrValues (import ../../lib/agent-sudo-keys.nix)));
in
{
  security.sudo = {
    enable = systemSettings.sudoEnable;
    wheelNeedsPassword = systemSettings.wheelNeedsPassword;
    extraRules = lib.mkIf (systemSettings.sudoNOPASSWD == true) [{
      users = [ "${userSettings.username}" ];
      # groups = [ "wheel" ];
      commands = systemSettings.sudoCommands;
    }];
    extraConfig = with pkgs; ''
      Defaults:picloud secure_path="${lib.makeBinPath [
        systemd
      ]}:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin"
    '' + lib.optionalString (systemSettings.sudoTimestampTimeoutMinutes != null) ''
      Defaults:${userSettings.username} timestamp_timeout=${toString systemSettings.sudoTimestampTimeoutMinutes}
      Defaults:${userSettings.username} timestamp_type=${systemSettings.sudoTimestampType or "global"}
    '';
  };

  # SSH agent authentication for sudo
  # Allows passwordless sudo when connected via SSH with agent forwarding (-A)
  # Local sessions without SSH agent still require password
  security.pam.sshAgentAuth = lib.mkIf agentSudo {
    enable = true;
    # a list that merges: one definition, or it is "the new file or the old one"
    authorizedKeysFiles = if ownKeys then [ sudoKeysFile ] else systemSettings.sshAgentSudoAuthorizedKeysFiles or [ "/etc/ssh/authorized_keys.d/%u" ];
  };
  # On every host with sudo by agent, also before its flag: a switch changes /etc/pam.d first and writes the files with a
  # mode last, and in between (or when it dies there) sudo by agent would be gone.
  # mode: a plain link ends in /nix/store, that is group-writable, and pam_ssh_agent_auth refuses the file.
  environment.etc."ssh/sudo_authorized_keys.d/${userSettings.username}" = lib.mkIf (agentSudo && sudoKeys != null) {
    mode = "0444";
    text = lib.concatMapStrings (k: k + "\n") sudoKeys;
  };
  # for post-deploy-check.sh: PAM should read the new file
  environment.etc."ssh/sudo-own-keys" = lib.mkIf ownKeys { text = ""; };
  assertions = lib.optional (agentSudo && sudoKeys != null) {
    assertion = lost == [ ];
    message = "sshAgentSudoKeys leaves out a key of lib/agent-sudo-keys.nix that this profile has in authorizedKeys: deploys from that machine would ask for a password (${toString lost})";
  } ++ lib.optionals ownKeys [
    {
      assertion = agentSudo;
      message = "sshAgentSudoOwnKeys is for hosts with sshAgentSudoEnable";
    }
    {
      assertion = config.security.pam.sshAgentAuth.authorizedKeysFiles == [ sudoKeysFile ];
      message = "sshAgentSudoOwnKeys: something else adds to security.pam.sshAgentAuth.authorizedKeysFiles, so sudo takes the keys of more files than its own";
    }
    {
      assertion = sudoKeys != null && sudoKeys != [ ] && lib.all (k: builtins.match "(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)) AAAA[^\n]*" k != null) sudoKeys;
      message = "sshAgentSudoOwnKeys needs sshAgentSudoKeys: plain ssh-ed25519, ssh-rsa or ecdsa keys, at least one, with one space after the type; not a service's key with options, and no sk-* (pam_ssh_agent_auth does not support them)";
    }
  ];

  # GUI askpass for non-TTY sudo invocations (e.g., Claude Code)
  # When sudo has no terminal, it automatically uses SUDO_ASKPASS to show a GUI dialog
  # Uses zenity --password for a proper GTK password entry dialog (Wayland-native)
  environment.systemPackages = lib.mkIf (systemSettings.sudoAskpassEnable or false) [
    pkgs.zenity
  ];

  environment.variables = lib.mkIf (systemSettings.sudoAskpassEnable or false) {
    SUDO_ASKPASS = let
      zenity-askpass = ''${pkgs.zenity}/bin/zenity --password --title="sudo: Authentication Required"'';
      # NixOS-WSL: a native Windows password box through interop. WSLg on
      # DESK_W11 (no usable vGPU, copy mode) paints the first Linux window
      # after a boot and no other -- an empty surface, with the window manager
      # stopped too (measured 2026-10-02) -- so a zenity askpass is invisible
      # from the second sudo on. The .ps1 is read by Windows from the store
      # through \\wsl.localhost; zenity stays as the fallback for a boot that
      # lost the WSLInterop binfmt entry.
      windows-askpass = ''
        ps=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
        script=${./windows-password-box.ps1}
        if [ -e /proc/sys/fs/binfmt_misc/WSLInterop ] && [ -x "$ps" ]; then
          win="\\\\wsl.localhost\\''${WSL_DISTRO_NAME:-NixOS}$(printf '%s' "$script" | ${pkgs.coreutils}/bin/tr '/' '\\')"
          exec "$ps" -NoProfile -ExecutionPolicy Bypass -File "$win" -Prompt "''${1:-sudo: authentication required}" 2>/dev/null < /dev/null
        fi
        exec ${zenity-askpass}
      '';
      askpass-script = pkgs.writeShellScript "sudo-askpass" (
        if (systemSettings.sudoAskpassWindowsNative or false) then windows-askpass else zenity-askpass
      );
    in "${askpass-script}";
  };

  # security.doas.enable = systemSettings.doasEnable;
  # security.doas.extraRules = [{
  #   users = [ "${userSettings.username}" ];
  #   noPass = systemSettings.DOASnoPass;
  #   keepEnv = true;
  #   persist = true;
  # }];

  # environment.systemPackages = lib.mkIf (systemSettings.wrappSudoToDoas == true) [
  #   # Alias sudo to doas
  #   (pkgs.writeScriptBin "sudo" ''exec doas "$@"'')
  # ];
}
