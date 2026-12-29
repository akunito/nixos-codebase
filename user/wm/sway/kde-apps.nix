{ pkgs, lib, systemSettings, userSettings, ... }:

let
  duplicates = userSettings.duplicateAppsEnable;
  tuned = userSettings.dolphinTunedEnable;

  konsolePart = pkgs.runCommand "konsolepart-${pkgs.kdePackages.konsole.version}" { } ''
    mkdir -p $out/lib/qt-6/plugins/kf6 $out/share
    ln -s ${pkgs.kdePackages.konsole}/lib/qt-6/plugins/kf6/parts $out/lib/qt-6/plugins/kf6/parts
    ln -s ${pkgs.kdePackages.konsole}/share/knotifications6 $out/share/knotifications6
  '';

  imageApps = [ "org.gnome.Loupe.desktop" ] ++ lib.optional duplicates "org.kde.gwenview.desktop";
in
{

  home.packages = with pkgs.kdePackages; lib.optionals duplicates [
    gwenview
  ] ++ [
    kolourpaint
    ark
    okular
    kate
  ] ++ [
    pkgs.loupe
    pkgs.swayimg
  ] ++ lib.optionals tuned [
    pkgs.ffmpegthumbnailer
    kdegraphics-thumbnailers
    kimageformats
    qtimageformats
    konsolePart
    pkgs.xdg-terminal-exec
  ];

  xdg.configFile."xdg-terminals.list" = lib.mkIf tuned { text = "${userSettings.term}.desktop\n"; };

  home.activation.dolphinDefaultView = lib.mkIf tuned (lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    dolphinView="$HOME/.local/share/dolphin/view_properties/global"
    if [ ! -e "$dolphinView/.directory" ] && ! ${pkgs.attr}/bin/getfattr -n 'user.kde.fm.viewproperties#1' "$dolphinView" >/dev/null 2>&1; then
      run mkdir -p "$dolphinView"
      run cp --no-preserve=mode ${pkgs.writeText "dolphin-global-view" "[Dolphin]\nVersion=4\nViewMode=1\n"} "$dolphinView/.directory"
    fi
  '');

  xdg.configFile."menus/plasma-applications.menu".text = ''
    <!DOCTYPE Menu PUBLIC "-//freedesktop//DTD Menu 1.0//EN"
      "http://www.freedesktop.org/standards/menu-spec/1.0/menu.dtd">
    <Menu>
      <Name>Applications</Name>
      <DefaultAppDirs/>
      <DefaultDirectoryDirs/>
      <DefaultMergeDirs/>
      <DefaultLayout>
        <Merge type="menus"/>
        <Merge type="files"/>
      </DefaultLayout>
    </Menu>
  '';

  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
    "image/png" = "org.gnome.Loupe.desktop";
    "image/jpeg" = "org.gnome.Loupe.desktop";
    "image/gif" = "org.gnome.Loupe.desktop";
    "image/bmp" = "org.gnome.Loupe.desktop";
    "image/svg+xml" = "org.gnome.Loupe.desktop";
    "image/webp" = "org.gnome.Loupe.desktop";
    "image/tiff" = "org.gnome.Loupe.desktop";
    "image/avif" = "org.gnome.Loupe.desktop";
    "image/heif" = "org.gnome.Loupe.desktop";
    "image/x-icon" = "org.gnome.Loupe.desktop";

    "application/pdf" = "okularApplication_pdf.desktop";
    "application/epub+zip" = "okularApplication_epub.desktop";

    "application/zip" = "org.kde.ark.desktop";
    "application/x-tar" = "org.kde.ark.desktop";
    "application/x-compressed-tar" = "org.kde.ark.desktop";
    "application/x-bzip2-compressed-tar" = "org.kde.ark.desktop";
    "application/x-xz-compressed-tar" = "org.kde.ark.desktop";
    "application/x-zstd-compressed-tar" = "org.kde.ark.desktop";
    "application/x-7z-compressed" = "org.kde.ark.desktop";
    "application/vnd.rar" = "org.kde.ark.desktop";
    "application/gzip" = "org.kde.ark.desktop";
    "application/x-xz" = "org.kde.ark.desktop";
    "application/zstd" = "org.kde.ark.desktop";



    "text/plain" = "org.kde.kate.desktop";
    "text/x-python" = "org.kde.kate.desktop";
    "text/x-shellscript" = "org.kde.kate.desktop";
    "text/xml" = "org.kde.kate.desktop";
    "text/markdown" = "org.kde.kate.desktop";
    "text/x-nix" = "org.kde.kate.desktop";
    "text/x-c" = "org.kde.kate.desktop";
    "text/x-c++src" = "org.kde.kate.desktop";
    "text/x-java" = "org.kde.kate.desktop";
    "text/x-rust" = "org.kde.kate.desktop";
    "text/css" = "org.kde.kate.desktop";
    "text/javascript" = "org.kde.kate.desktop";
    "application/json" = "org.kde.kate.desktop";
    "application/x-yaml" = "org.kde.kate.desktop";
    "application/toml" = "org.kde.kate.desktop";
    "application/xml" = "org.kde.kate.desktop";

  };

    associations.added = {
    "image/png" = imageApps;
    "image/jpeg" = imageApps;
    "image/gif" = imageApps;
    "image/bmp" = imageApps;
    "image/svg+xml" = imageApps;
    "image/webp" = imageApps;
    "image/tiff" = imageApps;
    "image/avif" = imageApps;
    "image/heif" = imageApps;
    "image/x-icon" = imageApps;

    "application/pdf" = "okularApplication_pdf.desktop";
    "application/epub+zip" = "okularApplication_epub.desktop";

    "application/zip" = "org.kde.ark.desktop";
    "application/x-tar" = "org.kde.ark.desktop";
    "application/x-compressed-tar" = "org.kde.ark.desktop";
    "application/x-bzip2-compressed-tar" = "org.kde.ark.desktop";
    "application/x-xz-compressed-tar" = "org.kde.ark.desktop";
    "application/x-zstd-compressed-tar" = "org.kde.ark.desktop";
    "application/x-7z-compressed" = "org.kde.ark.desktop";
    "application/vnd.rar" = "org.kde.ark.desktop";
    "application/gzip" = "org.kde.ark.desktop";
    "application/x-xz" = "org.kde.ark.desktop";
    "application/zstd" = "org.kde.ark.desktop";



    "text/plain" = "org.kde.kate.desktop";
    "text/x-python" = "org.kde.kate.desktop";
    "text/x-shellscript" = "org.kde.kate.desktop";
    "text/xml" = "org.kde.kate.desktop";
    "text/markdown" = "org.kde.kate.desktop";
    "text/x-nix" = "org.kde.kate.desktop";
    "text/x-c" = "org.kde.kate.desktop";
    "text/x-c++src" = "org.kde.kate.desktop";
    "text/x-java" = "org.kde.kate.desktop";
    "text/x-rust" = "org.kde.kate.desktop";
    "text/css" = "org.kde.kate.desktop";
    "text/javascript" = "org.kde.kate.desktop";
    "application/json" = "org.kde.kate.desktop";
    "application/x-yaml" = "org.kde.kate.desktop";
    "application/toml" = "org.kde.kate.desktop";
    "application/xml" = "org.kde.kate.desktop";
    };
  };
}
