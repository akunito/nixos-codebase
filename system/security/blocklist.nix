{ inputs, systemSettings, ... }:

let blocklist = builtins.readFile "${inputs.blocklist-hosts}/alternates/gambling-porn/hosts";
in
{
  # networking.extraHosts = ''
  # ${blocklist}
  # '';

  # Per-profile /etc/hosts lines (systemSettings.extraHosts): names that exist only on this machine.
  networking.extraHosts = systemSettings.extraHosts or "";
}
