{ pkgs, lib, ... }:
{
  # Collection of useful CLI apps (cross-platform)
  home.packages = with pkgs;
    # === Cross-platform CLI tools ===
    # 2026-10-21 AINF-446: eye-candy lolcat, cowsay, starfetch, cava, pokemon-colorscripts removed (disfetch stays: sh.nix runs it on zsh start).
    [
      killall
      timer
      gnugrep
      bat
      eza
      fd
      bottom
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
    # === Linux-only CLI tools ===
    ++ lib.optionals (!pkgs.stdenv.hostPlatform.isDarwin) [
      libnotify      # Linux notification system
      brightnessctl  # Linux brightness control
      hwinfo         # Linux hardware info
      pciutils       # Linux PCI utilities
      # airplane-mode script uses nmcli (NetworkManager) - Linux only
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
