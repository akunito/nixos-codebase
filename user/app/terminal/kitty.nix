{ config, lib, systemSettings, userSettings, ... }:
{
  programs.kitty = {
    enable = true;
    font = { name = lib.mkForce userSettings.font; size = lib.mkForce 12; };
    settings = {
      background_opacity = lib.mkForce "0.85";
      enable_audio_bell = false;
      confirm_os_window_close = 0;
      copy_on_select = "clipboard";
      scrollback_lines = 10000;
      window_padding_width = 6;
    } // lib.optionalAttrs systemSettings.stylixEnable (lib.mapAttrs (_: base: "#${config.lib.stylix.colors.${base}}") {
      foreground = "base07";
      background = "base00";
      selection_foreground = "base07";
      selection_background = "base0D";
      cursor = "base07";
      cursor_text_color = "base00";
      color0 = "base00";
      color1 = "base08";
      color2 = "base0B";
      color3 = "base0A";
      color4 = "base0D";
      color5 = "base0E";
      color6 = "base0C";
      color7 = "base05";
      color8 = "base03";
      color9 = "base08";
      color10 = "base0B";
      color11 = "base0A";
      color12 = "base0D";
      color13 = "base0E";
      color14 = "base0C";
      color15 = "base07";
    });
    keybindings = {
      "ctrl+c" = "copy_and_clear_or_interrupt";
      "ctrl+v" = "paste_from_clipboard";
    };
  };
}
