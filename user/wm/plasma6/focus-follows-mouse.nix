{ lib, pkgs, ... }:

# AINF-632: Sway's `focus_follows_mouse yes` in Plasma 6 (flag plasmaFocusFollowsMouseEnable, HM only).
# Keys and semantics read from KWin 6.6.6 (kwin.kcfg [Windows], options.cpp, window.cpp pointerEnterEvent,
# activation.cpp requestFocus):
# - FocusPolicy=FocusFollowsMouse: focus moves only when the pointer itself moves into a window, not when a
#   window appears under a still pointer (#92290), like Sway. requestFocus() never raises.
# - NextFocusPrefersMouse=false: after a close, focus goes to the most recently used window (Sway's focus stack).
# - AutoRaise=false: z-order stays put on hover (Sway raises nothing on hover).
# - DelayFocusInterval=0: Sway has no delay (KWin default 300 ms; 0 = QTimer next loop pass).
# - ClickRaise=true: clicking the focused but covered window raises it (Sway raises a clicked floating window);
#   with it false, Window::getMousePressCommand passes the click without raising.
# - SeparateScreenFocus=true: already KWin's default; written to pin it against a System Settings change.
#   Per-output focus like Sway's per-output workspaces.
# - FocusStealingPreventionLevel not written: Low (1) is KWin's default; Wayland activation already needs an
#   xdg-activation token, and higher levels also keep new windows unfocused, which Sway does not.
# KWin only reads [Windows] (Options::loadConfig); it never writes these keys back, so a file write sticks.
# Live: org.kde.KWin.reconfigure (deferred 200 ms in KWin). Every activation sets the keys (a change in System
# Settings is undone by the next switch). The live path depends only on /run/user/<uid>/bus existing, not on who
# runs the activation: autodeploy step 5b (runuser -u akunito, scripts/autoSystemDeploy.sh) also reconfigures his
# live KWin when he is logged in. With no socket (not logged in) the file alone applies at the next login.
let
  kw = "${pkgs.kdePackages.kconfig}/bin/kwriteconfig6";
  keys = [
    [ "FocusPolicy" "FocusFollowsMouse" ]
    [ "NextFocusPrefersMouse" "false" ]
    [ "AutoRaise" "false" ]
    [ "DelayFocusInterval" "0" ]
    [ "ClickRaise" "true" ]
    [ "SeparateScreenFocus" "true" ]
  ];
  writes = lib.concatMapStrings (e: let k = builtins.elemAt e 0; v = builtins.elemAt e 1; in
    "run ${kw} --file kwinrc --group Windows --key ${k} ${v} || warnEcho ${lib.escapeShellArg "plasmaFocusFollowsMouse: kwriteconfig6 failed: kwinrc Windows ${k}"}\n") keys;
in
{
  home.activation.plasmaFocusFollowsMouse = lib.hm.dag.entryAfter [ "linkGeneration" ] (writes + ''
    # Subshell: the bus address stays out of later entries; always the socket tested here. Two busctl calls
    # (status probe + reconfigure), 3 s timeout each: at most ~6 s (measured 3 s with KWin SIGSTOPped: status answers).
    if [ -S "/run/user/$(id -u)/bus" ]; then (
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
      export DBUS_SESSION_BUS_ADDRESS
      if ${pkgs.systemd}/bin/busctl --user --timeout=3 status org.kde.KWin >/dev/null 2>&1; then
        run ${pkgs.systemd}/bin/busctl --user --timeout=3 call org.kde.KWin /KWin org.kde.KWin reconfigure >/dev/null \
          || warnEcho "plasmaFocusFollowsMouse: KWin reconfigure failed or timed out; focus policy applies at next login"
      fi
    ) || true; fi
  '');
}
