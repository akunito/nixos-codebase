{ lib, pkgs, ... }:

# AINF-633: Sway-style focus border in Plasma 6 (flag plasmaActiveBorderEnable, HM only).
# Values from Sway on DESK/X13 (~/.config/sway/config, 2026-11-30): `default_border pixel 2`,
# client.focused child_border #285577, client.unfocused child_border #222222 (Home Manager's default sway
# colours: stylix sets none there). Sway's indicator #2e9ef4 (split side only) has no KWin equivalent.
# Why a compositor effect and not Breeze: Breeze only paints server-side decorations, and kitty
# (hide_window_decorations), Zen and Electron apps draw their own or none, so they would get no border.
# KWin 6.6.6 scripts (JS or QML) cannot paint on a window, and no built-in effect outlines the active one.
# kde-rounded-corners (nixpkgs, built against the same kdePackages.kwin as the system) is an OffscreenEffect
# that draws the outline inside every normal window's frame (it covers the outer 2 px of content; Sway's
# border sits outside), decorated or not.
# Cost: the effect is always active, so its prePaintWindow/drawWindow run for every painted window every
# frame, and every outlined window is redirected into an offscreen texture (one extra pass when it repaints).
# Only real fullscreen is unredirected (DisableOutlineFullScreen/DisableRoundFullScreen → Window::hasEffect
# false → drawWindow unredirect; its blocksDirectScanout() is false), so fullscreen games keep direct scanout;
# maximized or borderless-windowed games keep the outline, lose direct scanout and pay the offscreen pass.
# To spare one later: kwinrc [Round-Corners] Exclusions (StringList, case-insensitive substring of the window
# class or caption, Window::configChanged in 0.8.7); none set now.
# KWin refuses (debug log, no crash) a plugin whose IID carries another KWin version: EffectPluginFactory_iid
# = "org.kde.kwin.EffectPluginFactory" KWIN_PLUGIN_VERSION_STRING (effectloader.cpp, 6.6.6). The same 6.6.6
# from another build IS dlopened, and its ABI may differ: autoSystemDeploy.sh rolls back only the system
# while step 5b's HM stays new. Hence the login guard below (plasma-workspace/env, sourced by
# startplasma-wayland 6.6.6 runEnvironmentScripts() before startPlasmaSession() starts kwin_wayland).
# breezerc: the effect writes [Common] OutlineIntensity=OutlineOff, RoundedCorners=false, OutlineEnabled=false
# when it loads, and its destructor (every effect unload, so every KWin shutdown, unless the last write was
# under 10 s before) writes the hard-coded OutlineMedium/true/true, not the previous values (Effect.cpp
# WriteBreezeConfig).
# Stale outline: KWin 6.6.6 Window::setActive schedules no repaint and kde-rounded-corners 0.8.7 repaints
# only while animating, so a window that commits nothing on (de)activation (paused video, game, no raise
# with focus follows mouse) kept the old colour until its next damage. The companion JS effect repaints
# the old and new active window on windowActivated; with no animations AnimationEffect::isActive() is
# false, so it is never in the paint chain and costs nothing per frame.
# Both ship as store packages in home.packages (~/.nix-profile/lib/qt-6/plugins and /share are in the
# session's QT_PLUGIN_PATH/XDG_DATA_DIRS via /etc/set-environment), never xdg.dataFile: KPackage refuses
# per-file store symlinks, and the plugin finds its shader through QStandardPaths (share/kwin/shaders).
# A running KWin cannot load the C++ effect of a new HM generation: Qt canonicalizes QT_PLUGIN_PATH once at
# start (~/.nix-profile → the then-current home-path store dir), so the first activation needs a re-login.
let
  outline = "kwin4_effect_shapecorners";
  repaintId = "akunito_active_border_repaint";
  kwin = pkgs.kdePackages.kwin;
  kw = "${pkgs.kdePackages.kconfig}/bin/kwriteconfig6";
  bc = "${pkgs.systemd}/bin/busctl --user --timeout=3";

  roundedCorners =
    # buildInputs hold kwin's dev output (stdenv getDev); compare the out path.
    assert lib.assertMsg (lib.any (d: (d.out.outPath or null) == kwin.outPath) pkgs.kde-rounded-corners.buildInputs)
      "active-border.nix: kde-rounded-corners is not built against pkgs.kdePackages.kwin; the login guard would compare the wrong KWin";
    pkgs.kde-rounded-corners;

  repaintEffect = pkgs.runCommand "kwin-effect-${repaintId}" {
    metadata = builtins.toJSON {
      KPackageStructure = "KWin/Effect";
      KPlugin = {
        Id = repaintId;
        Name = "Active border repaint";
        Description = "Repaints the old and new active window so the focus outline follows activation (AINF-633)";
        Category = "Focus";
        EnabledByDefault = true;
        License = "MIT";
      };
      X-Plasma-API = "javascript";
    };
    script = ''
      "use strict";
      let last = effects.activeWindow;
      function repaint(w) {
          if (w && !w.deleted) w.addRepaintFull();
      }
      effects.windowActivated.connect(function (w) {
          repaint(last);
          repaint(w);
          last = w;
      });
      effects.windowDeleted.connect(function (w) {
          if (w === last) last = null;
      });
    '';
    passAsFile = [ "metadata" "script" ];
  } ''
    d=$out/share/kwin/effects/${repaintId}
    mkdir -p $d/contents/code
    cp $metadataPath $d/metadata.json
    cp $scriptPath $d/contents/code/main.js
  '';

  # Login guard: sourced by /bin/sh (plasma-sourceenv.sh, waitForFinished(-1): a hang here blocks login), so a
  # subshell (no variable leaks, no exit of the sourcing shell), all I/O detached, kwriteconfig6 under timeout.
  # Running system's KWin != the one the plugin was built against → disable the C++ effect and leave a marker;
  # once they match again, re-enable only what the guard itself disabled (a manual disable stays).
  # Unresolvable system KWin (readlink -e: missing file) → no change.
  loginGuard = pkgs.writeText "plasma-active-border-guard.sh" ''
    # AINF-633 (user/wm/plasma6/active-border.nix): keep ${outline} off while the system KWin differs from its build.
    (
      want=${kwin}
      have=$(${pkgs.coreutils}/bin/readlink -e /run/current-system/sw/bin/kwin_wayland) || have=
      have=''${have%/bin/kwin_wayland}
      marker="''${XDG_STATE_HOME:-$HOME/.local/state}/plasma-active-border-guard.disabled"
      log() { ${pkgs.util-linux}/bin/logger -t plasmaActiveBorder -- "$1"; }
      if [ -n "$have" ] && [ "$have" != "$want" ]; then
        if ${pkgs.coreutils}/bin/timeout 5 ${kw} --file kwinrc --group Plugins --key ${outline}Enabled false; then
          ${pkgs.coreutils}/bin/mkdir -p "''${marker%/*}" && : > "$marker"
          log "system KWin $have, ${outline} built for $want: effect disabled for this login"
        else
          log "system KWin $have, ${outline} built for $want: kwriteconfig6 failed, effect NOT disabled"
        fi
      elif [ -n "$have" ] && [ -e "$marker" ]; then
        ${pkgs.coreutils}/bin/timeout 5 ${kw} --file kwinrc --group Plugins --key ${outline}Enabled true \
          && ${pkgs.coreutils}/bin/rm -f "$marker" && log "system KWin matches ${outline} again: effect re-enabled"
      fi
    ) </dev/null >/dev/null 2>&1
  '';

  # kwinrc [Round-Corners] (options.kcfg of kde-rounded-corners 0.8.7). Square corners like Sway; no second
  # (default 1 px white) or outer outline; native decoration shadows. AnimationDuration 0: Sway switches
  # instantly, and Animation::setActiveWindowChanged sets both configs at once with 0.
  # Tiled/maximized windows keep the outline (Sway: hide_edge_borders none); fullscreen has none.
  settings = {
    Size = "0";
    InactiveCornerRadius = "0";
    AnimationDuration = "0";
    OutlineThickness = "2";
    InactiveOutlineThickness = "2";
    OutlineColor = "40,85,119"; # #285577
    InactiveOutlineColor = "34,34,34"; # #222222
    ActiveOutlineAlpha = "255";
    InactiveOutlineAlpha = "255";
    ActiveOutlineUsePalette = "false";
    InactiveOutlineUsePalette = "false";
    ActiveOutlineUseCustom = "true";
    InactiveOutlineUseCustom = "true";
    SecondOutlineThickness = "0";
    InactiveSecondOutlineThickness = "0";
    OuterOutlineThickness = "0";
    InactiveOuterOutlineThickness = "0";
    UseNativeDecorationShadows = "true";
    IncludeNormalWindows = "true";
    IncludeDialogs = "true";
    DisableOutlineTile = "false";
    DisableOutlineMaximize = "false";
    DisableOutlineFullScreen = "true";
    DisableRoundFullScreen = "true";
  };

  wr = group: key: value:
    "run ${kw} --file kwinrc --group ${lib.escapeShellArg group} --key ${lib.escapeShellArg key} ${lib.escapeShellArg value}"
    + " || warnEcho ${lib.escapeShellArg "plasmaActiveBorder: kwriteconfig6 failed: kwinrc ${key}"}\n";
in
{
  home.packages = [ roundedCorners repaintEffect ];

  xdg.configFile."plasma-workspace/env/plasma-active-border-guard.sh".source = loginGuard;

  # Files always: KWin reads them at the next login (the guard runs first). Then, when akunito's session bus
  # exists (also in autodeploy step 5b: runuser as akunito while he is logged in), at most 5 D-Bus calls of
  # 3 s; the first failure ends the block, never fatal.
  # C++ effect: reconfigure if loaded, never loadEffect live: the running KWin cannot see the new generation
  # (canonicalized QT_PLUGIN_PATH) and could only find an older plugin build, maybe one the login guard
  # disabled for a mismatched KWin. JS repaint effect: found through XDG_DATA_DIRS at call time, loaded live.
  home.activation.plasmaActiveBorder = lib.hm.dag.entryAfter [ "linkGeneration" ] (
    lib.concatStrings (lib.mapAttrsToList (wr "Round-Corners") settings)
    + wr "Plugins" "${repaintId}Enabled" "true"
    # Same check as the login guard (a KWin restarted inside a session does not rerun plasma-workspace/env).
    + ''
      abHave=$(readlink -e /run/current-system/sw/bin/kwin_wayland) || abHave=
      abHave=''${abHave%/bin/kwin_wayland}
      if [ -n "$abHave" ] && [ "$abHave" != ${kwin} ]; then
        ${wr "Plugins" "${outline}Enabled" "false"}  run mkdir -p "''${XDG_STATE_HOME:-$HOME/.local/state}" && run touch "''${XDG_STATE_HOME:-$HOME/.local/state}/plasma-active-border-guard.disabled"
        warnEcho "plasmaActiveBorder: system KWin $abHave is not the one ${outline} was built for (${kwin}): effect left disabled until they match"
      else
        ${wr "Plugins" "${outline}Enabled" "true"}fi
    ''
    + ''
      if [ -S "/run/user/$(id -u)/bus" ]; then (
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
        export DBUS_SESSION_BUS_ADDRESS
        ${bc} status org.kde.KWin >/dev/null 2>&1 || exit 0
        for e in ${outline} ${repaintId}; do
          if ! r=$(${bc} call org.kde.KWin /Effects org.kde.kwin.Effects isEffectLoaded s "$e"); then
            warnEcho "plasmaActiveBorder: D-Bus call to KWin failed or timed out; effects apply at next login"
            break
          fi
          if [ "$r" = "b true" ]; then
            run ${bc} call org.kde.KWin /Effects org.kde.kwin.Effects reconfigureEffect s "$e" >/dev/null \
              || { warnEcho "plasmaActiveBorder: reconfigureEffect $e failed; config applies at next login"; break; }
          elif [ "$e" = ${outline} ]; then
            noteEcho "plasmaActiveBorder: focus border not active in this session yet (expected after the first activation): log out and in"
          elif [[ ! -v DRY_RUN ]]; then
            r=$(${bc} call org.kde.KWin /Effects org.kde.kwin.Effects loadEffect s "$e") || r=failed
            [ "$r" = "b true" ] || warnEcho "plasmaActiveBorder: KWin did not load $e ($r); it loads at next login"
            [ "$r" != failed ] || break
          fi
        done
      ) fi
    ''
  );
}
