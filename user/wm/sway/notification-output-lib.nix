{ config, systemSettings }:
{
  enable = systemSettings.swayncOutputSwitchEnable or false;
  bin = "${config.home.profileDirectory}/bin/notification-output";
  dir = "${config.xdg.stateHome}/notification-output";
}
