{ lib, systemSettings, ... }:

{
  networking.firewall = {
    enable = true;
    allowedTCPPorts = systemSettings.allowedTCPPorts;
    allowedUDPPorts = systemSettings.allowedUDPPorts;
    interfaces = systemSettings.firewallInterfaces or { };
    logRefusedConnections = lib.mkIf (systemSettings.firewallLogRefusedEnable or false) true;

    checkReversePath =
      if (systemSettings.firewallReversePathLoose or false) then "loose" else true;
  };
}