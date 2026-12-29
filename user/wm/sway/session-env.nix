{
  config,
  pkgs,
  lib,
  ...
}:

let
  set-sway-theme-vars = pkgs.writeShellScriptBin "set-sway-theme-vars" ''
    ${pkgs.dbus}/bin/dbus-update-activation-environment --systemd \
      WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_DATA_DIRS VK_ICD_FILENAMES \
      QT_QPA_PLATFORMTHEME QT_STYLE_OVERRIDE \
      GTK_THEME GTK_APPLICATION_PREFER_DARK_THEME GTK_USE_PORTAL \
      PATH
  '';

  set-sway-systemd-session-vars = pkgs.writeShellScriptBin "set-sway-systemd-session-vars" ''
    #!/bin/sh
    ${pkgs.dbus}/bin/dbus-update-activation-environment --systemd \
      WAYLAND_DISPLAY SWAYSOCK XDG_CURRENT_DESKTOP XDG_DATA_DIRS VK_ICD_FILENAMES PATH \
      QT_QPA_PLATFORMTHEME QT_STYLE_OVERRIDE \
      GTK_THEME GTK_APPLICATION_PREFER_DARK_THEME GTK_USE_PORTAL
  '';

  write-sway-session-env = pkgs.writeShellScriptBin "write-sway-session-env" ''
        #!/bin/sh
        ENV_FILE="/run/user/$(id -u)/sway-session.env"
        umask 077
        mkdir -p "$(dirname "$ENV_FILE")" 2>/dev/null || true
        cat >"$ENV_FILE.$$" <<EOF && mv -f "$ENV_FILE.$$" "$ENV_FILE"
    WAYLAND_DISPLAY=''${WAYLAND_DISPLAY:-}
    SWAYSOCK=''${SWAYSOCK:-}
    XDG_CURRENT_DESKTOP=''${XDG_CURRENT_DESKTOP:-sway}
    QT_QPA_PLATFORMTHEME=''${QT_QPA_PLATFORMTHEME:-}
    GTK_THEME=''${GTK_THEME:-}
    GTK_APPLICATION_PREFER_DARK_THEME=''${GTK_APPLICATION_PREFER_DARK_THEME:-}
    QT_STYLE_OVERRIDE=''${QT_STYLE_OVERRIDE:-}
    EOF
  '';

  write-sway-portal-env-file = pkgs.writeShellScript "write-sway-portal-env-file" ''
        #!/bin/sh
        ENV_FILE="/run/user/$(id -u)/sway-portal.env"
        umask 077
        mkdir -p "$(dirname "$ENV_FILE")" 2>/dev/null || true
        cat >"$ENV_FILE" <<EOF
    WAYLAND_DISPLAY=''${WAYLAND_DISPLAY:-}
    XDG_CURRENT_DESKTOP=''${XDG_CURRENT_DESKTOP:-sway}
    XDG_SESSION_TYPE=wayland
    GDK_BACKEND=wayland
    EOF
  '';

  xdg-desktop-portal-gtk-wrapper = pkgs.writeShellScriptBin "xdg-desktop-portal-gtk-wrapper" ''
    #!/bin/sh
    COREUTILS="${pkgs.coreutils}/bin"

    XDG_CD="''${XDG_CURRENT_DESKTOP:-}"
    SWAYSOCK_VAL="''${SWAYSOCK:-}"
    WAYLAND_VAL="''${WAYLAND_DISPLAY:-}"
    XDR_VAL="''${XDG_RUNTIME_DIR:-/run/user/$($COREUTILS/id -u)}"

    WAYLAND_SOCK="$XDR_VAL/$WAYLAND_VAL"
    SWAYSOCK_EXISTS=false
    if [ -n "$SWAYSOCK_VAL" ] && [ -S "$SWAYSOCK_VAL" ]; then
      SWAYSOCK_EXISTS=true
    fi
    WAYLAND_SOCK_EXISTS=false
    if [ -n "$WAYLAND_VAL" ] && [ -S "$WAYLAND_SOCK" ]; then
      WAYLAND_SOCK_EXISTS=true
    fi

    IS_SWAY=false
    if [ "$SWAYSOCK_EXISTS" = "true" ]; then
      IS_SWAY=true
    elif [ "$WAYLAND_SOCK_EXISTS" = "true" ] && echo "$XDG_CD" | ${pkgs.gnugrep}/bin/grep -qi "sway"; then
      IS_SWAY=true
    fi

    if [ "$IS_SWAY" = "true" ]; then
      export GDK_BACKEND=wayland
      export XDG_SESSION_TYPE=wayland
      unset DISPLAY
    fi

    exec ${pkgs.xdg-desktop-portal-gtk}/libexec/xdg-desktop-portal-gtk
  '';

  write-sway-portal-env = pkgs.writeShellScriptBin "write-sway-portal-env" ''
    exec ${write-sway-portal-env-file}
  '';

  sway-session-refresh-env = pkgs.writeShellScriptBin "sway-session-refresh-env" ''
    #!/bin/sh
    if ! ${pkgs.systemd}/bin/systemctl --user is-active sway-session.target >/dev/null 2>&1; then
      exit 0
    fi
    exec ${write-sway-session-env}/bin/write-sway-session-env
  '';

  rebuild-ksycoca = pkgs.writeShellScriptBin "rebuild-ksycoca" ''
    #!/bin/sh

    if [ -x "${pkgs.kdePackages.kservice}/bin/kbuildsycoca6" ]; then
      "${pkgs.kdePackages.kservice}/bin/kbuildsycoca6" --noincremental || true
    fi
  '';
in
{
  user.wm.sway._internal.scripts.setSwayThemeVars = set-sway-theme-vars;
  user.wm.sway._internal.scripts.setSwaySystemdSessionVars = set-sway-systemd-session-vars;
  user.wm.sway._internal.scripts.writeSwaySessionEnv = write-sway-session-env;
  user.wm.sway._internal.scripts.writeSwayPortalEnv = write-sway-portal-env;
  user.wm.sway._internal.scripts.swaySessionRefreshEnv = sway-session-refresh-env;
  user.wm.sway._internal.scripts.rebuildKsycoCa = rebuild-ksycoca;

  xdg.configFile."systemd/user/xdg-desktop-portal-gtk.service.d/10-sway-portal-env.conf" = {
    text = ''
      [Unit]
      PartOf=graphical-session.target
      After=graphical-session.target
      StartLimitIntervalSec=60
      StartLimitBurst=5

      [Service]
      Restart=on-failure
      RestartSec=1s

      EnvironmentFile=-%t/sway-portal.env
      UnsetEnvironment=DISPLAY

      ExecStart=
      ExecStart=${xdg-desktop-portal-gtk-wrapper}/bin/xdg-desktop-portal-gtk-wrapper
    '';
  };

  home.activation.cleanupBrokenPortalUnits = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    portal_units="xdg-desktop-portal.service xdg-desktop-portal-gtk.service"
    for unit in $portal_units; do
      unit_path="$HOME/.config/systemd/user/$unit"

      if [ -e "$unit_path" ] && ! ${pkgs.gnugrep}/bin/grep -q '^ExecStart=' "$unit_path" 2>/dev/null; then
        if ${pkgs.gnugrep}/bin/grep -q '^EnvironmentFile=-%t/sway-session\\.env' "$unit_path" 2>/dev/null; then
          ${pkgs.coreutils}/bin/rm -f "$unit_path" || true
        fi
      fi

      for link in "$HOME/.config/systemd/user/"*.wants/"$unit"; do
        if [ -L "$link" ]; then
          ${pkgs.coreutils}/bin/rm -f "$link" || true
        fi
      done
    done

    ${pkgs.systemd}/bin/systemctl --user daemon-reload >/dev/null 2>&1 || true
  '';
}
