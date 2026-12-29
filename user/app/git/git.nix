{ config, pkgs, userSettings, ... }:

{
  home.packages = [ pkgs.git ];
  programs.git.enable = true;
  programs.git.settings.user.name = userSettings.gitUser;
  programs.git.settings.user.email = userSettings.gitEmail;
  programs.git.settings = {
    init.defaultBranch = "main";
    credential.helper = "${
      pkgs.git.override { withLibsecret = true; }
    }/bin/git-credential-libsecret";
    pull = { rebase = true; };
    color = { ui = "auto"; };
  };
}
