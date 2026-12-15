{ pkgs, lib, systemSettings ? {}, ... }:

{
  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  programs.gnupg.agent = {
    enable = true;
    enableSSHSupport = true;
    
    # CRITICAL: Ensures the password prompt appears in a nice GUI window
    # Use pinentry-qt since you are on KDE/Plasma
    #
    # gpgPinentryWslg (NixOS-WSL): gpg-agent runs as a user service without
    # DISPLAY/WAYLAND_DISPLAY, and the ssh protocol carries no tty, so a
    # pinentry-curses launched for an `ssh` from a non-TTY process (Claude Code's
    # Bash tool) draws over whatever owns GPG_TTY — the prompt is invisible and
    # the passphrase is typed blind. WSLg always exposes :0 / wayland-0, so this
    # wrapper pins them and opens pinentry-qt as a window on the Windows desktop;
    # if WSLg is not there (no X socket) it falls back to pinentry-curses.
    pinentryPackage =
      let
        wslgPinentry = pkgs.writeShellScriptBin "pinentry" ''
          if [ -S /tmp/.X11-unix/X0 ] || [ -S /mnt/wslg/.X11-unix/X0 ]; then
            export DISPLAY="''${DISPLAY:-:0}"
            export WAYLAND_DISPLAY="''${WAYLAND_DISPLAY:-wayland-0}"
            export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(${pkgs.coreutils}/bin/id -u)}"
            exec ${pkgs.pinentry-qt}/bin/pinentry-qt "$@"
          fi
          exec ${pkgs.pinentry-curses}/bin/pinentry-curses "$@"
        '';
        # gpgPinentryWindowsNative (NixOS-WSL): the passphrase box is a native
        # Windows window through interop. WSLg on DESK_W11 paints only the
        # first Linux window of a boot; every later pinentry-qt is an empty
        # surface (measured 2026-10-02, window manager stopped). The WSLg
        # wrapper stays as the fallback for a boot without interop.
        windowsPinentry = pkgs.writeShellScriptBin "pinentry" ''
          export PB_SCRIPT=${./windows-password-box.ps1}
          export PB_FALLBACK=${wslgPinentry}/bin/pinentry
          export PATH=${pkgs.coreutils}/bin:$PATH
          exec ${pkgs.bash}/bin/bash ${./pinentry-windows.sh} "$@"
        '';
      in
      if (systemSettings.gpgPinentryCurses or false) then pkgs.pinentry-curses
      else if (systemSettings.gpgPinentryWindowsNative or false) then windowsPinentry
      else if (systemSettings.gpgPinentryWslg or false) then wslgPinentry
      else pkgs.pinentry-qt;

    settings = let
      # Defaults: 8 h of inactivity, 24 h hard cap (AINF-619). Reason: an unlocked ssh key is passwordless sudo on
      # every sshAgentSudo host. They bound gpg-agent's RAM cache ONLY. pinentry-qt is built with libsecret: before
      # asking, it looks the passphrase up by keygrip in the Secret Service, and stores it there when "save" is
      # ticked (pinentry 1.3.2 pinentry.c:1631-1660 lookup, :1745-1751 save). So on a wallet host an expired TTL is
      # refilled silently from KWallet and the effective bound is the KWallet session, not 8 h/24 h.
      # Measured 2026-11-30: DESK and X13 (Sway, ksecretd unlocked by PAM) hold "GnuPG: s/<keygrip>" items, so they
      # never prompt again, reboots included. pinentry skips the wallet when XDG_SESSION_DESKTOP=KDE unless
      # PINENTRY_KDE_USE_WALLET is set (gpgPinentryUseWallet below, Diego's choice for DESK_A).
      # `no-allow-external-cache` would turn it off on every host; hardening follow-up: AINF-630.
      # After changing the TTLs: gpgconf --kill gpg-agent.
      ttl = systemSettings.gpgCacheTtlSeconds or 28800;
      maxTtl = systemSettings.gpgMaxCacheTtlSeconds or 86400;
    in {
      # Time a cache entry stays valid since its last use
      default-cache-ttl = ttl;
      # Hard cap regardless of use, before forcing a re-entry
      max-cache-ttl = maxTtl;
      # Same limits for the ssh keys held by the agent
      default-cache-ttl-ssh = ttl;
      max-cache-ttl-ssh = maxTtl;
    } // lib.optionalAttrs (systemSettings.gpgDisableScdaemon or false) {
      # No smartcard here, yet scdaemon's built-in CCID driver scans USB (libusb). On DESK's wedged xHCI
      # (2026-11-16) gpg-agent took 30 s to stop, twice; suspected: its SIGTERM waits for open connections,
      # and one blocked on scdaemon's USB scan is the likely holder (AINF-550). "" renders the bare
      # option (`disable-scdaemon true` fails: "argument not expected"). Takes effect on an agent restart.
      disable-scdaemon = "";
    };
  };

  # The agent runs from this NixOS user unit (/etc/systemd/user/gpg-agent.service, socket-activated; measured on
  # DESK_A 2026-11-30) and pinentry inherits its environment: gpg-agent forwards only its session-env list, which
  # lacks XDG_SESSION_DESKTOP / PINENTRY_KDE_USE_WALLET, so pinentry sees the agent's own environ. A running agent
  # keeps its old environment: after the deploy, `gpgconf --kill gpg-agent` (or log out and in) to pick this up.
  systemd.user.services.gpg-agent.environment = lib.mkIf (systemSettings.gpgPinentryUseWallet or false) {
    PINENTRY_KDE_USE_WALLET = "1";
  };
}
