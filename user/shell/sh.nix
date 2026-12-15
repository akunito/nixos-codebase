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
  privateFiles = userSettings.userPrivateFilesEnable or false;
  privateTmp = "${config.xdg.cacheHome}/tmp"; # inside .cache: backup-manager.sh excludes it
  # Basic aliases that don't depend on external packages
  basicAliases = {
    ll = "ls -la";
    ".." = "cd ..";
    gl = "git log --graph";
    fd = "fd -Lu";
    w3m = "w3m -no-cookie -v";
    startup = "${config.home.homeDirectory}/.nix-profile/bin/desk-startup-apps-launcher";
    ssh-smart = "ssh-smart";
    controlpanel = "${config.home.homeDirectory}/Projects/mySCRIPTS/ControlPanel/menu.sh";
    ls = "eza --icons -l -T -L=1";
    cat = "bat";
    htop = "btm";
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

    # Darwin rebuild shortcuts
    darwin-rebuild = "cd ~/.dotfiles && sudo darwin-rebuild switch --flake .#system";
    darwin-rebuild-test = "cd ~/.dotfiles && darwin-rebuild build --flake .#system";
  };
in
{
  # ============================================================================
  # STARSHIP PROMPT (controlled by starshipEnable flag)
  # Import starship module - config is in separate file for modularity
  # ============================================================================
  imports = lib.optional userSettings.starshipEnable ./starship.nix;

  programs.zsh =
    if (systemSettings.systemStable == false) then
      {
        # UNSTABLE SYSTEM
        enable = true;
        dotDir = "${config.xdg.configHome}/zsh";
        autosuggestion.enable = true;
        syntaxHighlighting.enable = true;
        enableCompletion = true;
        shellAliases = basicAliases;
        initContent = userSettings.zshinitContent + "\n" + "clear && disfetch";
        # Force reload session vars so new terminals pick up changes after sync-user.sh
        # without requiring a full re-login (the WM inherits a stale guard from login)
        envExtra = ''
          unset __HM_SESS_VARS_SOURCED
          . "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh"
        '';
      }
    else
      {
        # STABLE SYSTEM
        enable = true;
        dotDir = "${config.xdg.configHome}/zsh";
        autosuggestion.enable = true;
        syntaxHighlighting.enable = true;
        enableCompletion = true;
        shellAliases = basicAliases;
        initContent = userSettings.zshinitContent + "\n" + "clear && disfetch";
        # Force reload session vars so new terminals pick up changes after sync-user.sh
        # without requiring a full re-login (the WM inherits a stale guard from login)
        envExtra = ''
          unset __HM_SESS_VARS_SOURCED
          . "$HOME/.nix-profile/etc/profile.d/hm-session-vars.sh"
        '';
      };

  programs.bash = {
    enable = true;
    enableCompletion = true;
    shellAliases = basicAliases;
    bashrcExtra = lib.mkIf privateFiles "umask 077";
  };

  # userPrivateFilesEnable (AINF-609). umask: hm-session-vars.sh runs in every zsh (envExtra above clears its guard) and
  # in login shells; bashrcExtra covers non-login bash. Plasma and user units inherit the manager's UMask (system side).
  home.sessionVariablesExtra = lib.mkIf privateFiles "umask 077";
  home.sessionVariables.TMPDIR = lib.mkIf privateFiles privateTmp;
  systemd.user.sessionVariables.TMPDIR = lib.mkIf privateFiles privateTmp; # environment.d: the user manager + Plasma session
  # Read by the system-wide user units systemd-tmpfiles-setup (every user-manager start) and -clean (daily): files untouched
  # for 10 d are aged out. Not HM's systemd.user.tmpfiles.rules: its activation step runs `systemd-tmpfiles --user --create`
  # over every config, systemd's own 20-systemd-varlink.conf included (on DESK_A), and its `d %t/varlink/registry/` line
  # exits 73 when XDG_RUNTIME_DIR names a dir the user cannot create (that line measured alone, 2026-12-01; unset = skipped,
  # exit 0): an exit there would abort this HM activation (autodeploy step 5b runs it via runuser).
  xdg.configFile."user-tmpfiles.d/private-tmp.conf" = lib.mkIf privateFiles { text = "d ${privateTmp} 0700 - - 10d\n"; };
  home.activation.privateTmpDir = lib.mkIf privateFiles (lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg privateTmp}
  '');

  # Combined shell packages
  home.packages = with pkgs; [
    gnugrep
    gnused
    direnv
    nix-direnv
    disfetch
    onefetch
    bat
    eza
    bottom
    fd
    bc
    pkgs-unstable.atuin
  ];

  programs.direnv.enable = true;
  programs.direnv.enableZshIntegration = true;
  programs.direnv.nix-direnv.enable = true;

  # Atuin shell history sync (controlled by atuinAutoSync flag)
  # Pinned to pkgs-unstable so DESK (stable nixos-25.11) gets a build that
  # knows the `history author intent` migration already applied to history.db.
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
