# AINF-628 phase A: fscrypt v2 homes unlocked by the login password (pam_fscrypt), locked by a root unit once the
# user manager has stopped. Design, threat model, runbook and hand tests: docs/akunito/plans/desk-a-akunito-home-encryption.md.
# Flags: fscryptEnable (PAM side: unlocks nothing without a login protector, but pam_fscrypt runs for every user: a
# wrong password is asked twice per attempt (unix-early), /run/fscrypt/<uid>.count, a stat of every mountpoint),
# extraLoginUsers.*.encryptedHome (lock unit,
# GC pins, job conditions, logind kill), sshPasswordUnlockUsers (ssh key + password for those users only).
# No /etc/fscrypt.conf here: `fscrypt setup` writes it with hash costs measured on the machine (design section 6 step 5).
# The PAM rules API is experimental upstream: every order below is relative to a built-in rule's order, and the
# assertions fail evaluation if a nixpkgs bump reorders what the unlock depends on. The ExecConditions of
# home_backup_<user> and steam-shared-autoupdate-<user> are added here, not in restic.nix / shared-steam-library.nix.
{ config, lib, pkgs, systemSettings, ... }:
let
  fl = import ./fscrypt-home-lib.nix { inherit pkgs systemSettings; };
  inherit (fl) enabled encUsers;
  allEnc = builtins.filter (u: u.encryptedHome or false) (systemSettings.extraLoginUsers or [ ]);
  sshUnlock = if enabled then systemSettings.sshPasswordUnlockUsers or [ ] else [ ];
  pam = config.security.pam.services;
  homeOf = u: config.users.users.${u.name}.home;
  rtPath = lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.e2fsprogs pkgs.fscrypt pkgs.gnused pkgs.procps config.systemd.package ];

  lockScript = pkgs.writeShellScript "home-lock" ''
    export PATH=${rtPath}
    unset HOME_LOCK_RUNDIR HOME_LOCK_GCDIR
    exec ${pkgs.bash}/bin/bash ${./home-lock.sh} "$@"
  '';
  loginWait = pkgs.writeShellScript "home-lock-login-wait" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux ]}
    export ENC_USERS=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u.name) encUsers)}
    unset HOME_LOCK_RUNDIR
    exec ${pkgs.bash}/bin/bash ${./home-lock-login-wait.sh}
  '';

  # pam_fscrypt's default close_session locks at the last session close, while user@<uid> (Plasma leftovers, the
  # final save sync) still runs. unlock_only everywhere a session is opened as the user; home-lock does the lock.
  # A fixed list: mapping over config.security.pam.services here recurses; sddm (useDefaultRules = false) has no
  # fscrypt rule of its own and does not evaluate with one, it includes `login`.
  unlockOnly = [ "login" "sshd" "su" "sudo" "runuser" "runuser-l" ] ++ lib.optional config.security.polkit.enable "systemd-run0";
  waitRule = svc: {
    ${svc}.rules.session.home-lock-wait = {
      control = "optional";
      modulePath = "${config.security.pam.package}/lib/security/pam_exec.so";
      args = [ "quiet" "${loginWait}" ];
      # before upstream's fscrypt-skip-systemd ([success=1] = skip the next rule): between the two, the skip would jump
      # over this rule instead of pam_fscrypt for systemd-user (audit F1)
      order = pam.${svc}.rules.session.fscrypt-skip-systemd.order - 10;
    };
  };
  hasBackup = n: (systemSettings.homeBackupEnable or false) && builtins.any (b: b.user == n) (systemSettings.homeBackupExtraUsers or [ ]);
  hasSteam = n: (systemSettings.sharedSteamLibraryEnable or false) && builtins.elem n (systemSettings.sharedGamesUsers or [ ]);
  sessionOrder = svc: name: pam.${svc}.rules.session.${name}.order;
  ruleOn = svc: name: (pam.${svc}.rules.session ? ${name}) && pam.${svc}.rules.session.${name}.enable;
in
lib.mkMerge [
  # Assertions also when the flag is off: an encryptedHome entry without fscryptEnable must not evaluate.
  (lib.mkIf (allEnc != [ ]) {
    assertions = lib.concatMap (u: let n = u.name; in [
      { assertion = enabled; message = "extraLoginUsers ${n}: encryptedHome needs fscryptEnable"; }
      { assertion = (u.uid or null) != null; message = "extraLoginUsers ${n}: encryptedHome needs uid (home-lock hangs off user@<uid>.service)"; }
      # a lingering user manager never stops, so the home never locks
      { assertion = (config.users.users.${n}.linger or null) != true; message = "${n}: encryptedHome and linger are incompatible"; }
      # a login without a password starts a session on a locked home (design 4.10)
      { assertion = config.services.displayManager.autoLogin.user != n
          && config.services.getty.autologinUser != n
          && !(config.services.greetd.enable && (config.services.greetd.settings.initial_session.user or null) == n)
          && (systemSettings.devBoxAutoLoginUser or null) != n;
        message = "${n}: encryptedHome needs a password at every login: no autologin for this user"; }
      { assertion = !pam.login.fprintAuth; message = "${n}: encryptedHome: fingerprint login (security.pam.services.login.fprintAuth) brings no password to unlock the home"; }
    ]) allEnc;
  })

  (lib.mkIf enabled {
    security.pam.enableFscrypt = true;
    environment.systemPackages = [ pkgs.fscrypt ];

    # pam_unix is `sufficient` in the password stack: on success the stack ends and pam_fscrypt (next, optional) never
    # rewraps the login protector, so after `passwd` the next login stays locked. `required` keeps going; nothing after
    # pam_fscrypt in these stacks is sufficient, so success still means "pam_unix succeeded". login covers the
    # expired-password change at SDDM (sddm substacks login).
    security.pam.services = lib.mkMerge ([
      { passwd.rules.password.unix.control = lib.mkForce "required"; }
      { login.rules.password.unix.control = lib.mkForce "required"; }
      (waitRule "login")
      (waitRule "sshd")
    ] ++ map (s: { ${s}.rules.session.fscrypt.settings.unlock_only = true; }) unlockOnly
      ++ lib.optional (sshUnlock != [ ]) {
      # NixOS derives sshd's unixAuth from PasswordAuthentication (false) → auth is only pam_deny. Forced on, sshd's
      # PAM auth runs only for the password method, which the Match block below allows only for sshUnlock users.
      sshd.unixAuth = lib.mkForce true;
    });

    assertions = [
      # KWallet (kwallet-pam 6.6.6) reads its salt in open_session, from the home: pam_fscrypt must unlock first, and
      # before pam_systemd starts the user manager on it (design 4.9).
      { assertion = sessionOrder "login" "fscrypt" < sessionOrder "login" "systemd"
          && (!(ruleOn "login" "kwallet") || sessionOrder "login" "fscrypt" < sessionOrder "login" "kwallet");
        message = "fscryptEnable: in security.pam.services.login the session rule fscrypt must come before systemd and kwallet"; }
      { assertion = pam.passwd.rules.password.fscrypt.order > pam.passwd.rules.password.unix.order
          && pam.login.rules.password.fscrypt.order > pam.login.rules.password.unix.order;
        message = "fscryptEnable: pam_fscrypt must follow pam_unix in the password stack (it rewraps with the tokens pam_unix set)"; }
    ];

    systemd.tmpfiles.rules = [
      "d /run/home-lock 0700 root root -"
      "d /nix/var/nix/gcroots/encrypted-homes 0755 root root -"
    ];
  })

  (lib.mkIf (encUsers != [ ]) {
    # Without it, a process left in the session scope keeps the session "closing", user@<uid> never stops and the home
    # never locks. Only these users: everyone else keeps KillUserProcesses=no.
    services.logind.settings.Login = {
      KillUserProcesses = true;
      KillOnlyUsers = lib.concatMapStringsSep " " (u: u.name) encUsers;
    };
    # Password changes that bypass PAM chauthtok leave the login protector on the OLD password (next login: locked home,
    # recovery needed). Hand test 2026-12-07: KDE System Settings → Users sets the hash through accounts-daemon
    # (change-own-password, auth_admin here; another user's password = user-administration), pam_fscrypt never runs.
    # So both are refused while an encrypted home exists: an encrypted user changes it with `passwd` (rewraps the
    # protector), and users are declared in Nix anyway. Root (`sudo passwd`) is not polkit and stays possible: that is
    # the documented forgotten-password path (design section 5).
    security.polkit.extraConfig = ''
      polkit.addRule(function (action, subject) {
        var enc = ${builtins.toJSON (map (u: u.name) encUsers)};
        if (action.id == "org.freedesktop.accounts.user-administration") return polkit.Result.NO;
        if (action.id == "org.freedesktop.accounts.change-own-password" && enc.indexOf(subject.user) >= 0) return polkit.Result.NO;
        return polkit.Result.NOT_HANDLED;
      });
    '';
    # `passwd` rewraps the fscrypt protector (PAM) but not the KWallet password (pam_kwallet has no chauthtok; hand test
    # 2026-12-07): the next login would show the wallet prompt. For these users `passwd` on their own account (no argument,
    # or their own name) also requests KWallet's change-password dialog (org.kde.kwalletd6 changePassword: in kwallet 6.26
    # kwalletd6 is a shim forwarding to ksecretd, it replies at once whether or not a dialog appears, so the message says
    # "requested") when run in the local desktop session (not over ssh, where DISPLAY may be a forwarded X); otherwise it
    # says what to do.
    environment.interactiveShellInit = ''
      case " ${lib.concatMapStringsSep " " (u: u.name) encUsers} " in *" $USER "*)
        passwd() {
          command passwd "$@" || return
          [ "$#" -eq 0 ] || { [ "$#" -eq 1 ] && [ "$1" = "$USER" ]; } || return 0
          if [ -z "''${SSH_CONNECTION:-}" ] && [ -n "''${WAYLAND_DISPLAY:-}''${DISPLAY:-}" ] && command -v busctl >/dev/null \
            && busctl --user call org.kde.kwalletd6 /modules/kwalletd6 org.kde.KWallet changePassword sxs kdewallet 0 passwd >/dev/null 2>&1; then
            echo "passwd: KDE Wallet password change requested: in its dialog set the SAME new password (if no dialog appears, use KWalletManager → Change Password), or the next login asks for the old wallet password."
          else
            echo "passwd: now change the KDE Wallet password to the same one (KWalletManager → Change Password), or the next login asks for the old one."
          fi
        }
        ;;
      esac
    '';
    # nixpkgs gives logind restartIfChanged = false and no trigger on logind.conf: a logind.conf change would wait for a reboot.
    # logind is Type=notify-reload (re-reads logind.conf, sessions untouched). 26.11's logind module sets reloadIfChanged = true,
    # so a restartTrigger makes the switch RELOAD it (a reloadTrigger next to reloadIfChanged is an eval warning since 26.11).
    systemd.services = lib.mkMerge ([
      { systemd-logind.restartTriggers = [ config.environment.etc."systemd/logind.conf".source ]; }
    ] ++ map (u: let
      unit = "home-lock-${u.name}";
      waitUnits = lib.optional (hasBackup u.name) "home_backup_${u.name}.service"
        ++ lib.optional (hasSteam u.name) "steam-shared-autoupdate-${u.name}.service";
      # final save sync (the 50 s TimeoutStopSec of gamesaves-sync-on-exit is too short for a sleeping NAS) and the
      # Steam tool reclaim (a tool left in the shared library makes aga's Steam refuse to start while he is away)
      userCmds = [ "@HOME@/.local/state/nix/profiles/home-manager/home-path/bin/gamesaves-sync" ]
        ++ lib.optional (hasSteam u.name) "/run/current-system/sw/bin/steam-shared-tools-reclaim";
    in {
      ${unit} = {
        description = "Lock ${u.name}'s encrypted home once nothing of ${u.name} runs (AINF-628)";
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lockScript} ${u.name} ${toString u.uid} ${homeOf u}";
          TimeoutStartSec = "40min";
          Environment = [
            "HOME_LOCK_WAIT_UNITS=${lib.concatStringsSep " " waitUnits}"
            "HOME_LOCK_USER_CMDS=${lib.concatStringsSep " " userCmds}"
          ];
        };
      };
      # restartIfChanged = false as in work/configuration.nix's drop-in on the same unit: a deploy must not log him out
      "user@${toString u.uid}" = {
        overrideStrategy = "asDropin";
        restartIfChanged = false;
        serviceConfig.ExecStopPost = [ "-+${config.systemd.package}/bin/systemctl start --no-block ${unit}.service" ];
      };
    # backup and autoupdate read the home as the user: skipped (not failed) while it is locked or being locked
    } // lib.optionalAttrs (hasBackup u.name) {
      "home_backup_${u.name}".serviceConfig.ExecCondition = "+${fl.unlockedCheck} ${u.name} ${homeOf u}";
    } // lib.optionalAttrs (hasSteam u.name) {
      "steam-shared-autoupdate-${u.name}".serviceConfig.ExecCondition = "+${fl.unlockedCheck} ${u.name} ${homeOf u}";
    }) encUsers);

    # retry: finishes a "Partially" (busy files), a lock skipped because something still ran, or a lost --no-block start
    systemd.timers = lib.listToAttrs (map (u: lib.nameValuePair "home-lock-${u.name}" {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnBootSec = "10min"; OnUnitInactiveSec = "10min"; };
    }) encUsers);
  })

  (lib.mkIf (sshUnlock != [ ]) {
    # Key from /etc/ssh/authorized_keys.d (readable while the home is locked) AND the login password, which pam_fscrypt
    # uses to unlock. Method `password`, not keyboard-interactive: OpenSSH runs kbd-int PAM auth in a forked sshpam
    # child, so the password pam_fscrypt stashes as PAM data never reaches the session (I, from OpenSSH's design; hand
    # test 8.14). Everyone else keeps the global PasswordAuthentication no + AuthenticationMethods publickey.
    services.openssh.settings.AllowUsers = map (s: s.name) sshUnlock;
    services.openssh.extraConfig = lib.mkAfter (lib.concatMapStrings (s: ''
      Match User ${s.name}
        PasswordAuthentication yes
        AuthenticationMethods publickey,password
    '') sshUnlock);
    users.users = lib.listToAttrs (map (s: lib.nameValuePair s.name { openssh.authorizedKeys.keys = s.keys; }) sshUnlock);
  })
]
