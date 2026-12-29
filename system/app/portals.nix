{
  pkgs,
  lib,
  systemSettings,
  userSettings,
  ...
}:

{

  xdg.portal = {
    enable = true;

    extraPortals = with pkgs; [
      kdePackages.xdg-desktop-portal-kde
      xdg-desktop-portal-gtk
      xdg-desktop-portal-wlr
    ];

    config = {
      plasma = {
        default = "kde";
        "org.freedesktop.impl.portal.FileChooser" = "kde";
        "org.freedesktop.impl.portal.Settings" = "gtk";
      };
      sway = {
        default = lib.mkForce "kde";
        "org.freedesktop.impl.portal.FileChooser" = lib.mkForce "kde";
        "org.freedesktop.impl.portal.Settings" = lib.mkForce "gtk";
        "org.freedesktop.impl.portal.ScreenCast" = lib.mkForce "wlr";
        "org.freedesktop.impl.portal.Screenshot" = lib.mkForce "wlr";
      };
      common = {
        default = "kde";
        "org.freedesktop.impl.portal.FileChooser" = "kde";
        "org.freedesktop.impl.portal.Settings" = "gtk";
      };
    };

    xdgOpenUsePortal = false;

  };

  systemd.user.services.xdg-desktop-portal-wlr.path = [ pkgs.slurp ];

  environment.systemPackages = with pkgs; [
    kdePackages.kio
    kdePackages.kio-extras
    adwaita-qt
    adwaita-qt6
  ];
}
