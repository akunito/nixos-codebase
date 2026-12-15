{ pkgs, lib, userSettings, ... }:

# webpanel: single-page, chrome-less WebKitGTK window (userSettings.webPanelEnable).
# Chosen over a stripped Zen / Brave --app profile for control (no UI at all, own single instance, opacity and URL
# owned by the app), not mainly for memory. Measured 2026-11-10 on example.com, total PSS standalone: webpanel 357 MB
# (UI + WebKitNetworkProcess + WebKitWebProcess, bwrap sandbox helpers ~0.5 MB) vs Brave --app with a fresh profile
# 395 MB (12 processes). With a browser already running, a --app window of THAT browser costs only one more renderer
# (estimated 60-120 MB, not measured), i.e. less than this standalone stack.
# Keys/URL/opacity live in sway-apps (Hyper+] toggle, Hyper+Shift+] URL bar = `webpanel --show-url`, floating rule; DESK.json) and in the app itself
# (Ctrl+L URL, Ctrl+Shift+Up/Down opacity, Ctrl+Shift+0 resets opacity + background, Ctrl +/-/0 zoom; CLI `webpanel --url/--opacity/--bg/--zoom/--status`; --bg = the Logitech pad, keyd-devices.json logi_pad).
let
  webpanel = pkgs.stdenv.mkDerivation {
    pname = "webpanel";
    version = "0.1.0";
    src = ./webpanel.c;
    dontUnpack = true;
    nativeBuildInputs = [ pkgs.pkg-config pkgs.wrapGAppsHook4 ];
    buildInputs = [
      pkgs.gtk4
      pkgs.webkitgtk_6_0
      pkgs.json-glib # sway get_tree for the remembered geometry
      pkgs.glib-networking # TLS for https
      pkgs.gst_all_1.gst-plugins-base # <video>/<audio>
      pkgs.gst_all_1.gst-plugins-good
      pkgs.gst_all_1.gst-libav
    ];
    buildPhase = ''
      $CC -O2 -Wall -Wextra -o webpanel $src $(pkg-config --cflags --libs gtk4 webkitgtk-6.0 json-glib-1.0)
    '';
    # First-launch output (make/model/connector substring); after that the saved geometry wins.
    preFixup = lib.optionalString ((userSettings.webPanelDefaultOutput or "") != "") ''
      gappsWrapperArgs+=(--set-default WEBPANEL_DEFAULT_OUTPUT ${lib.escapeShellArg userSettings.webPanelDefaultOutput})
    '';
    installPhase = ''
      install -Dm755 webpanel $out/bin/webpanel
      install -Dm644 /dev/stdin $out/share/applications/com.akunito.webpanel.desktop <<EOF
      [Desktop Entry]
      Type=Application
      Name=Web Panel
      Comment=Single page, no browser UI
      Exec=webpanel
      Icon=web-browser
      StartupWMClass=com.akunito.webpanel
      Categories=Network;
      EOF
    '';
  };
in
{
  home.packages = [ webpanel ];
}
