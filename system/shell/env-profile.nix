
{ systemSettings, lib, pkgs, ... }:

{
  environment.sessionVariables = {
    ENV_PROFILE = systemSettings.envProfile;
  };

  environment.variables = {
    ENV_PROFILE = systemSettings.envProfile;
  };

  environment.etc."profile.d/env-profile.sh" = {
    text = ''
      export ENV_PROFILE="${systemSettings.envProfile}"
    '';
    mode = "0644";
  };
}
