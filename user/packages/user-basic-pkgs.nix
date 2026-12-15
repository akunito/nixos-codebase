{
  config,
  lib,
  pkgs,
  pkgs-stable,
  pkgs-unstable,
  userSettings,
  systemSettings,
  ...
}:
{
  config = lib.mkIf (userSettings.userBasicPkgsEnable or true) {
    home.packages = [
      # === Basic User Packages ===

      # Theming & Icons
      pkgs-unstable.candy-icons

      # CLI Tools
      pkgs.fzf # Fuzzy finder

      # Utilities
      pkgs.system-config-printer
      pkgs-unstable.gnome-calculator
      pkgs-unstable.mission-center

      # Security & Privacy
      pkgs-unstable.bitwarden-desktop
      pkgs-unstable.git-crypt # Git transparent encryption (unstable to dedupe with development.nix on stable-system profiles)
      pkgs.bfg-repo-cleaner # Git history cleaner (BFG Repo-Cleaner)

      # Cloud & Sync
      pkgs-unstable.nextcloud-client

      # Communication & Messaging
      # 2026-10-21 AINF-446: element-desktop removed (unused, 1.6 GB closure); Hyper+O Sway binding dropped with it.
      pkgs-unstable.telegram-desktop
      pkgs-unstable.vesktop # Discord client (Wayland-native); replaces the official client (AINF-358)
    ]
    # split here so the package order (buildEnv paths) stays the same for every profile that keeps Teams
    ++ lib.optional (userSettings.userTeamsEnable or true) pkgs-unstable.teams-for-linux
    ++ [
      # Productivity & Office
      pkgs-unstable.obsidian
      pkgs-stable.libreoffice # using stable — unstable rev not in binary cache (builds from source for hours)
      pkgs-stable.calibre # eBook manager (using stable — unstable broken: missing qmake)

      # Media & Entertainment
      pkgs-unstable.spotify
      pkgs-unstable.vlc

      # Audio & Video Production
      pkgs.easyeffects

      # Remote Access & Streaming
      pkgs-unstable.moonlight-qt

      # Browsers (pre-built from binary cache - no source compilation)
      # Brave from the system's channel: its libqt6_shim loads the session's Qt platform plugins (QT_PLUGIN_PATH) under
      # KDE, and an unstable Brave (Qt 6.12) on a stable Plasma (Qt 6.11) aborts at start: "Could not load the Qt
      # platform plugin wayland even though it was found" (LAPTOP_YOGA 2026-10-26). Chromium survived the same test.
      # No --password-store=kwallet6 here: it reads KWallet folder "Brave Keys", which does not exist, so Brave would
      # make a new key and drop every cookie + saved password (audit 2026-10-28). The key lives in the Secret Service
      # (ksecretd, kdewallet item application=brave); user/wm/sway/startup-apps.nix keeps gnome-keyring off that name.
      (if systemSettings.systemStable or false then pkgs-stable.brave else pkgs-unstable.brave)
    ]
    # Thunderbird: opt-out per profile (userThunderbirdEnable). Aga's LAPTOP_A
    # does not use it, and it is one of the heavier things in this list.
    ++ lib.optional (userSettings.userThunderbirdEnable or true) pkgs-unstable.thunderbird
    ++ lib.optional (userSettings.userChromiumEnable or true) pkgs-unstable.chromium
    # Replaces the flatpak Exodus (AINF-446). nixpkgs wraps the zip in requireFile (manual download) although
    # downloads.exodus.com serves it (HTTP 200, checked 2026-10-21), so the src is fetched directly; bump version + hash together
    # (`nix-prefetch-url https://downloads.exodus.com/releases/exodus-linux-x64-<v>.zip`). Wallet data: ~/.config/Exodus.
    ++ lib.optional (userSettings.userExodusEnable or false) (pkgs-unstable.exodus.overrideAttrs (final: prev: {
      version = "26.3.11";
      src = pkgs.fetchurl {
        url = "https://downloads.exodus.com/releases/exodus-linux-x64-26.3.11.zip";
        sha256 = "0wwyb7wbrgi9a0zgd77g477arhyind2rz99bvhzg5qfdj6bm8bd6";
      };
    }))
    ++ lib.optional (userSettings.syncthingEnable or false) pkgs.syncthing;

    # Pin the Nextcloud account's server URL.
    #
    # ~/.config/Nextcloud/nextcloud.cfg is runtime state the client owns and
    # rewrites, so it cannot be a managed file — but the one line that decides
    # whether syncing works at all can still be asserted. X13 sat silently
    # disconnected from 2026-08-07 to 2026-09-04 pointing at the public host,
    # and LAPTOP_A was found in the same state; both had to be corrected by
    # hand, which is exactly the kind of drift the repo is supposed to prevent.
    #
    # Only the url= line is touched. Folder mappings, the sync journal and the
    # credentials in KWallet are left alone. Changing the URL does orphan the
    # keyring entry, so the account needs one GUI re-login afterwards.
    #
    # The `.` in the pattern stands for the literal backslash in the key name
    # (`0\url=`), which would otherwise need three levels of escaping to reach
    # sed intact.
    home.activation.nextcloudAccountUrl =
      lib.mkIf ((systemSettings.nextcloudUrl or "") != "")
        (lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          cfg="$HOME/.config/Nextcloud/nextcloud.cfg"
          want="${systemSettings.nextcloudUrl}"
          if [ -f "$cfg" ] && ! ${pkgs.gnugrep}/bin/grep -qF "url=$want" "$cfg"; then
            ${pkgs.gnused}/bin/sed -i -E "s|^([0-9]+.url=).*|\1$want|" "$cfg"
            echo "nextcloud: account URL re-pinned to $want"
          fi
        '');

    # The client's own "launch on login" writes ~/.config/autostart/Nextcloud.desktop mode 0755, and
    # systemd-xdg-autostart-generator warns about the executable bit on every login (AINF-442,
    # 2026-10-22). The file stays: on Sway the HM nextcloud-client.service starts the client
    # (xdg-desktop-autostart.target is never started there), on Plasma this file is the only starter.
    home.activation.nextcloudAutostartNoExec = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      f="$HOME/.config/autostart/Nextcloud.desktop"
      if [ -f "$f" ] && [ ! -L "$f" ] && [ -x "$f" ]; then
        ${pkgs.coreutils}/bin/chmod a-x "$f"
      fi
    '';

    # Discord deep links (OAuth handoff, invite links) → Vesktop.
    # Kept explicit even though the official client is gone: any app shipping a
    # .desktop with MimeType=x-scheme-handler/discord would otherwise win the
    # lookup and the browser hangs forever on "Opening Discord App." (AINF-358)
    xdg.mimeApps.defaultApplications = {
      "x-scheme-handler/discord" = "vesktop.desktop";
    };

    # Element (Matrix) — pre-configure default homeserver (no credentials)
    home.file.".config/Element/config.json".text = builtins.toJSON {
      default_server_config = {
        "m.homeserver" = {
          base_url = "https://matrix.akunito.com";
          server_name = "matrix.akunito.com";
        };
      };
      room_directory = {
        servers = [ "matrix.akunito.com" ];
      };
    };
  };
}
