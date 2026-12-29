{
  pkgs,
  pkgs-unstable,
  userSettings,
  systemSettings,
  lib,
  config,
  ...
}:
let
  basicAliases = {
    ll = "ls -la";
    ".." = "cd ..";
    gl = "git log --graph";
    fd = "fd -Lu";
    w3m = "w3m -no-cookie -v";
    ls = "eza --icons -l -T -L=1";
    cat = "bat";
    htop = if userSettings.duplicateAppsEnable then "btm" else "btop";
    neofetch = "disfetch";
    fetch = "disfetch";
    gitfetch = "onefetch";
    tre = "eza --long --tree";
    tre1 = "eza --long --tree --level=1";
    tre2 = "eza --long --tree --level=2";
    tre3 = "eza --long --tree --level=3";
    tra = "eza -a --long --tree";
    tra1 = "eza -a --long --tree --level=1";
    tra2 = "eza -a --long --tree --level=2";
    tra3 = "eza -a --long --tree --level=3";
  };
  zshEnv = ''
    unset __HM_SESS_VARS_SOURCED
    . "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh"
  '';
in
{
  imports = lib.optional userSettings.starshipEnable ./starship.nix;

  programs.zsh = {
    enable = true;
    dotDir = "${config.xdg.configHome}/zsh";
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;
    enableCompletion = true;
    shellAliases = basicAliases;
    initContent = userSettings.zshinitContent + "\n" + "clear && disfetch";
    envExtra = zshEnv;
  };

  programs.bash = {
    enable = true;
    enableCompletion = true;
    shellAliases = basicAliases;
  };

  home.packages = with pkgs; [
    gnugrep
    gnused
    direnv
    nix-direnv
    disfetch
    onefetch
    bat
    eza
  ] ++ lib.optional userSettings.duplicateAppsEnable bottom ++ [
    fd
    bc
    pkgs-unstable.atuin
  ];

  programs.direnv.enable = true;
  programs.direnv.enableZshIntegration = true;
  programs.direnv.nix-direnv.enable = true;

  programs.atuin = {
    enable = true;
    package = pkgs-unstable.atuin;
    enableZshIntegration = true;
    settings = {
      auto_sync = systemSettings.atuinAutoSync;
      sync_frequency = "5m";
      sync_address = "https://api.atuin.sh";
      enter_accept = true;
      records = true;
    };
  };
}
