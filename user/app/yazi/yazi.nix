{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  stylixActive = systemSettings.stylixEnable && (userSettings.wm != "plasma6" || (systemSettings.swayBesidePlasmaEnable or false));
  c = lib.mapAttrs (_: v: "#${v}") (lib.getAttrs (map (d: "base0${d}") (lib.stringToCharacters "0123456789ABCDEF"))
    (if stylixActive then config.lib.stylix.colors else import ../../../lib/base16-palette.nix { inherit lib; theme = userSettings.theme; }));

  settings = lib.importTOML ./yazi.toml;
in
{
  programs.yazi = {
    enable = true;
    shellWrapperName = "y";
    settings = settings // {
      opener = settings.opener // {
        open = map (o: o // { run = builtins.replaceStrings [ "@gio@" ] [ "${pkgs.glib.bin}/bin/gio" ] o.run; }) settings.opener.open;
      };
    };
    keymap = lib.importTOML ./keymap.toml;
    plugins.dolphin = ./dolphin.yazi;
    initLua = ''require("dolphin"):setup()'';

    theme = {
      mgr.border_style.fg = c.base02;
      indicator = {
        parent.bg = c.base02;
        current = { bg = c.base02; bold = true; };
        preview.bg = c.base01;
      };
      tabs = {
        active = { fg = c.base00; bg = c.base0D; bold = true; };
        inactive = { fg = c.base0D; bg = c.base01; };
      };
      mode = {
        normal_main = { fg = c.base00; bg = c.base0D; bold = true; };
        normal_alt = { fg = c.base0D; bg = c.base01; };
        select_main = { fg = c.base00; bg = c.base08; bold = true; };
        select_alt = { fg = c.base08; bg = c.base01; };
        unset_main = { fg = c.base00; bg = c.base08; bold = true; };
        unset_alt = { fg = c.base08; bg = c.base01; };
      };
      which = { rest.fg = c.base03; separator_style.fg = c.base03; desc.fg = c.base0E; };
      confirm.btn_labels = [ "  [Y]es  " "  (N)o  " ];
    };
  };

  home.packages = [ pkgs.imagemagick pkgs.poppler-utils pkgs.file pkgs.sqlite-interactive ];

  xdg.configFile."yazi/cheatsheet.txt".source = ./cheatsheet.txt;

  programs.kitty.extraConfig = ''
    map --when-focus-on cmdline:/bin/\.?yazi ctrl+v send_key ctrl+v
    map --when-focus-on cmdline:/bin/\.?yazi ctrl+shift+n send_key f10
  '';
}
