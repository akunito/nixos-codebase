{
  config,
  lib,
  pkgs,
  inputs,
  userSettings,
  systemSettings,
  ...
}:

let
  themePath = "../../../themes" + ("/" + userSettings.theme + "/" + userSettings.theme) + ".yaml";
  themePolarity = lib.removeSuffix "\n" (
    builtins.readFile (./. + "../../../themes" + ("/" + userSettings.theme) + "/polarity.txt")
  );
  backgroundUrl = lib.removeSuffix "\n" (
    builtins.readFile (./. + "../../../themes" + ("/" + userSettings.theme) + "/backgroundurl.txt")
  );
  backgroundSha256 = lib.removeSuffix "\n" (
    builtins.readFile (./. + "../../../themes/" + ("/" + userSettings.theme) + "/backgroundsha256.txt")
  );

  dark = themePolarity == "dark";
  gtkTheme = if dark then "Adwaita-dark" else "Adwaita";
  qtStyle = if dark then "adwaita-dark" else "adwaita";
  iconTheme = if dark then "breeze-dark" else "breeze";
  preferDark = if dark then 1 else 0;

  qtPortal = userSettings.qtPortalFileDialogEnable or false;

  colourTable = builtins.replaceStrings [ "ColorScheme=BreezeDark\n" ] [ "ColorScheme=${if dark then "BreezeDark" else "BreezeLight"}\n" ]
    (builtins.readFile ./Trolltech.conf.mustache);

  kdeglobalsTemplate =
    let
      template = colourTable;
      from = [ "[General]\n" "desktopFont=Intel One Mono,12" "\nfont=Intel One Mono,12" "menuFont=Intel One Mono,12" "smallestReadableFont=Intel One Mono,10" "toolBarFont=Intel One Mono,10" "activeFont=Intel One Mono,10" ];
      to = [ "[General]\nTerminalApplication=${userSettings.term}\n" "desktopFont=Noto Sans,10" "\nfont=Noto Sans,10" "menuFont=Noto Sans,10" "smallestReadableFont=Noto Sans,8" "toolBarFont=Noto Sans,10" "activeFont=Noto Sans,10" ];
      tuned = builtins.replaceStrings from to template;
    in
    if userSettings.dolphinTunedEnable then
      lib.throwIfNot (lib.all (x: lib.hasInfix x tuned) to)
        "user/style/stylix.nix: Trolltech.conf.mustache changed, kdeglobalsTemplate no longer finds all its lines"
        tuned
    else
      template;
in
if systemSettings.stylixEnable == true then
  {
    imports = [ inputs.stylix.homeModules.stylix ];

    home.file = lib.mkMerge [
      {
        ".local/share/pixmaps/nixos-snowflake-stylix.svg".source = config.lib.stylix.colors {
          template = builtins.readFile ../../user/pkgs/nixos-snowflake-stylix.svg.mustache;
          extension = "svg";
        };
        ".currenttheme".text = userSettings.theme;
      }
      (lib.mkIf (userSettings.wm != "plasma6") {
        ".config/Trolltech.conf" = {
          source = config.lib.stylix.colors {
            template = colourTable;
            extension = ".conf";
          };
          force = true;
        };
        ".config/kdeglobals" = {
          source = config.lib.stylix.colors {
            template = kdeglobalsTemplate;
            extension = "";
          };
          force = true;
        };
      })
      (lib.mkIf (userSettings.wm == "plasma6" && (systemSettings.swayBesidePlasmaEnable or false) == false) {
        ".config/qt5ct/qt5ct.conf".text = "";
        ".config/qt5ct/colors/oomox-current.conf".text = "";
      })

      (lib.mkIf (userSettings.wm != "plasma6" || (systemSettings.swayBesidePlasmaEnable or false) == true) {
        ".config/qt6ct/qt6ct.conf".text = ''
          [Appearance]
          color_scheme_path=${config.home.homeDirectory}/.config/qt6ct/colors/oomox-current.conf
          custom_palette=false
          standard_dialogs=default
          style=${qtStyle}
        '';

        ".config/qt6ct/colors/oomox-current.conf".source = config.lib.stylix.colors {
          template = colourTable;
          extension = ".conf";
        };
      })

      {
        ".config/plasma-workspace/env/unset-qt-theme.sh".text =
          if qtPortal then
            ''
              export QT_QPA_PLATFORMTHEME=
            ''
          else
            ''
              unset QT_QPA_PLATFORMTHEME
            '';
      }

      (lib.mkIf qtPortal {
        ".config/systemd/user/plasma-xdg-desktop-portal-kde.service.d/10-platform-theme.conf".text = ''
          [Service]
          Environment=QT_QPA_PLATFORMTHEME=kde
          Environment=QT_PLUGIN_PATH=${pkgs.kdePackages.plasma-integration}/lib/qt-6/plugins:${config.home.profileDirectory}/lib/qt-6/plugins
        '';
      })
    ];
    stylix.autoEnable = false;
    stylix.polarity = themePolarity;
    stylix.image = pkgs.fetchurl {
      url = backgroundUrl;
      sha256 = backgroundSha256;
    };
    stylix.base16Scheme = ./. + themePath;

    stylix.fonts = {
      monospace = {
        name = "JetBrainsMono Nerd Font Mono";
        package = pkgs.nerd-fonts.jetbrains-mono;
      };
      serif = {
        name = "JetBrainsMono Nerd Font Mono";
        package = pkgs.nerd-fonts.jetbrains-mono;
      };
      sansSerif = {
        name = "JetBrainsMono Nerd Font";
        package = pkgs.nerd-fonts.jetbrains-mono;
      };
      emoji = {
        name = "Noto Emoji";
        package = pkgs.noto-fonts-monochrome-emoji;
      };
      sizes = {
        terminal = 18;
        applications = 12;
        popups = 12;
        desktop = 12;
      };
    };


    gtk = lib.mkIf ((userSettings.wm != "plasma6" || (systemSettings.swayBesidePlasmaEnable or false) == true)) {
      enable = true;
      gtk2.configLocation = "${config.xdg.configHome}/gtk-2.0/gtkrc";
      gtk2.extraConfig = ''
        gtk-enable-animations=1
        gtk-primary-button-warps-slider=1
        gtk-toolbar-style=3
        gtk-menu-images=1
        gtk-button-images=1
        gtk-cursor-blink-time=1000
        gtk-cursor-blink=1
        gtk-cursor-theme-size=24
        gtk-cursor-theme-name="breeze_cursors"
        gtk-icon-theme-name="${iconTheme}"
        gtk-font-name="Noto Sans 10"
      '';
      gtk3.extraConfig = {
        gtk-theme-name = gtkTheme;
        gtk-application-prefer-dark-theme = preferDark;

        gtk-button-images = 1;
        gtk-cursor-blink = 1;
        gtk-cursor-blink-time = 1000;
        gtk-cursor-theme-name = "breeze_cursors";
        gtk-cursor-theme-size = 24;
        gtk-decoration-layout = "icon:minimize,maximize,close";
        gtk-enable-animations = 1;
        gtk-font-name = "Noto Sans, 10";
        gtk-icon-theme-name = iconTheme;
        gtk-menu-images = 1;
        gtk-primary-button-warps-slider = 1;
        gtk-toolbar-style = 3;
      };
      gtk4.extraConfig = {
        gtk-theme-name = gtkTheme;

        gtk-cursor-blink = 1;
        gtk-cursor-blink-time = 1000;
        gtk-cursor-theme-name = "breeze_cursors";
        gtk-cursor-theme-size = 24;
        gtk-decoration-layout = "icon:minimize,maximize,close";
        gtk-enable-animations = 1;
        gtk-font-name = "Noto Sans, 10";
        gtk-icon-theme-name = iconTheme;
        gtk-primary-button-warps-slider = 1;
      };
    };

    home.sessionVariables = {
      QT_QPA_PLATFORMTHEME = lib.mkForce (if qtPortal then "xdgdesktopportal" else "qt6ct");

      GTK_THEME =
        if (userSettings.wm == "plasma6" && !(systemSettings.swayBesidePlasmaEnable or false)) then
          lib.mkForce ""
        else
          lib.mkForce gtkTheme;

      GTK_APPLICATION_PREFER_DARK_THEME =
        if (userSettings.wm == "plasma6" && !(systemSettings.swayBesidePlasmaEnable or false)) then
          lib.mkForce ""
        else
          lib.mkForce (toString preferDark);
      GTK_USE_PORTAL = lib.mkForce "1";
      QT_STYLE_OVERRIDE =
        if (userSettings.wm == "plasma6" && !(systemSettings.swayBesidePlasmaEnable or false)) then
          lib.mkForce ""
        else
          lib.mkDefault qtStyle;
    };

    dconf.settings =
      lib.mkIf ((userSettings.wm != "plasma6" || (systemSettings.swayBesidePlasmaEnable or false) == true))
        {
          "org/gnome/desktop/interface" = {
            color-scheme = if dark then "prefer-dark" else "default";
            gtk-theme = gtkTheme;
          };
        };

    systemd.user.services.xdg-desktop-portal-gtk.Service.Environment = lib.mkIf (
      (userSettings.wm != "plasma6" || (systemSettings.swayBesidePlasmaEnable or false) == true)
    ) (lib.mkForce [ "GTK_THEME=${gtkTheme}" ]);

    home.packages =
      with pkgs;
      [
        pkgs.noto-fonts-monochrome-emoji
      ]
      ++ lib.optionals ((userSettings.wm != "plasma6" || (systemSettings.swayBesidePlasmaEnable or false) == true)) [
        pkgs.adwaita-qt
        pkgs.adwaita-qt6
        pkgs.kdePackages.breeze
      ];

    qt = lib.mkIf ((userSettings.wm != "plasma6" || (systemSettings.swayBesidePlasmaEnable or false) == true)) {
      enable = true;
    };
    fonts.fontconfig.defaultFonts = {
      monospace = [ "JetBrainsMono Nerd Font Mono" "Symbols Nerd Font Mono" ];
      sansSerif = [ "JetBrainsMono Nerd Font" "Symbols Nerd Font Mono" ];
      serif = [ "JetBrainsMono Nerd Font Mono" "Symbols Nerd Font Mono" ];
    };
  }
else
  {
  }
