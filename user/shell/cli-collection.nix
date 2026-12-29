{ pkgs, lib, userSettings, ... }:
{
  home.packages = with pkgs;
    [
      killall
      timer
      gnugrep
      bat
      eza
      fd
    ]
    ++ lib.optional userSettings.duplicateAppsEnable bottom
    ++ [
      ripgrep
      rsync
      unzip
      w3m
      pandoc
      numbat
      fzf
      jq
      vim
      neovim
    ]
    ++ lib.optionals (!pkgs.stdenv.hostPlatform.isDarwin) [
      libnotify
      brightnessctl
      hwinfo
      pciutils
      (pkgs.writeShellScriptBin "airplane-mode" ''
        #!/bin/sh
        connectivity="$(nmcli n connectivity)"
        if [ "$connectivity" == "full" ]
        then
            nmcli n off
        else
            nmcli n on
        fi
      '')
    ];
}
