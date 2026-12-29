{ systemSettings, ... }:

{
  security.polkit = {
    enable = true;
    extraConfig = systemSettings.polkitRules;
  };
}
