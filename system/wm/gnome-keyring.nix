{ lib, ... }:

{
  services.gnome = {
    gnome-keyring.enable = true;
  };

  systemd.user.units."gcr-ssh-agent.socket".enable = lib.mkForce false;
  systemd.user.units."gcr-ssh-agent.service".enable = lib.mkForce false;
}
