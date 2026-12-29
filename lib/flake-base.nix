# One profile -> { nixos, hm }. Settings: lib/defaults.nix, overridden by the profile's own file.
{ inputs, self, profileConfig }:
let
  defaults = import ./defaults.nix;
  systemStable = (profileConfig.systemSettings or { }).systemStable or defaults.systemSettings.systemStable;
  lib = if systemStable then inputs.nixpkgs-stable.lib else inputs.nixpkgs.lib;
  home-manager = if systemStable then inputs.home-manager-stable else inputs.home-manager-unstable;

  rawSystem = lib.recursiveUpdate defaults.systemSettings (profileConfig.systemSettings or { });
  rawUser = lib.recursiveUpdate defaults.userSettings (profileConfig.userSettings or { });

  systemSettings = rawSystem // {
    fonts = [
      pkgs.nerd-fonts.jetbrains-mono
      pkgs.nerd-fonts.symbols-only
      pkgs.powerline
      pkgs.noto-fonts
      pkgs.intel-one-mono
    ];
    background-package = pkgs.runCommand "background.png" { nativeBuildInputs = [ pkgs.imagemagick ]; } "magick -size 64x64 'xc:#1e1e2e' png:$out";
    systemPackages = if lib.isFunction rawSystem.systemPackages then rawSystem.systemPackages pkgs pkgs-unstable else rawSystem.systemPackages;
  };
  userSettings = rawUser // {
    wmType = if lib.elem rawUser.wm [ "sway" "plasma6" ] then "wayland" else "x11";
    homePackages = if lib.isFunction rawUser.homePackages then rawUser.homePackages pkgs pkgs-unstable else rawUser.homePackages;
    spawnEditor = "exec ${rawUser.term} -e ${rawUser.editor}";
  };

  swayNullOutputCrashFix = super: super.fetchpatch {
    name = "sway-null-output-autoconfigure.patch";
    url = "https://github.com/WillPower3309/swayfx/commit/a6ea43430eac3a104b688906c7f09a80242d4782.patch";
    hash = "sha256-oxpDQxRIc6QKeTd0fvEoWPbMcklS1bM7EUedB/2e3cc=";
  };
  swayfxNullOutputCrashFixOverlay = _: super: {
    swayfx-unwrapped = super.swayfx-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ (swayNullOutputCrashFix super) ];
    });
    sway-unwrapped = if lib.versionOlder super.sway-unwrapped.version "1.12" then
      super.sway-unwrapped.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ (swayNullOutputCrashFix super) ];
      }) else super.sway-unwrapped;
  };

  waybarUnstableOverlay = _: super: {
    waybar = if lib.versionOlder super.waybar.version "0.16.0" then pkgs-unstable.waybar else super.waybar;
  };

  gamescopeRemapCrashFixOverlay = _: super: {
    gamescope = if lib.versionAtLeast super.gamescope.version "3.17.0" then super.gamescope
      else super.gamescope.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ../patches/gamescope-wayland-remap-crash.patch ];
      });
  };

  swayncOverlay = _: super: {
    swaynotificationcenter = super.swaynotificationcenter.overrideAttrs (old: {
      patches = (old.patches or [ ])
        ++ lib.optional systemSettings.swayncMovableEnable ../patches/swaync-0.12.6-movable-popups.patch
        ++ lib.optional (systemSettings.swayncMovableEnable || systemSettings.swayncOutputSwitchEnable) ../patches/swaync-0.12.6-returned-monitor.patch;
    });
  };

  swayXwaylandZeroScalingOverlay = final: prev: {
    wlroots_0_20 = prev.wlroots_0_20.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/wlroots-0.19-xwayland-zero-scaling.patch ];
    });
    sway-unwrapped = (prev.sway-unwrapped.override { wlroots_0_20 = final.wlroots_0_20; }).overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-xwayland-zero-scaling.patch ];
    });
  };
  swayAboveFullscreenOverlay = final: prev: {
    sway-unwrapped = prev.sway-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-above-fullscreen.patch ];
    });
  };
  swayWindowStackingOverlay = final: prev: {
    sway-unwrapped = prev.sway-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-window-stacking.patch ];
    });
  };
  swayFloatingDriftFixOverlay = final: prev: {
    sway-unwrapped = prev.sway-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-floating-gaps-drift.patch ];
    });
  };
  swayOverlays =
    lib.optional systemSettings.swayXwaylandZeroScaling swayXwaylandZeroScalingOverlay
    ++ lib.optional systemSettings.swayAboveFullscreen swayAboveFullscreenOverlay
    ++ lib.optional systemSettings.swayWindowStacking swayWindowStackingOverlay
    ++ lib.optional systemSettings.swayFloatingDriftFix swayFloatingDriftFixOverlay;
  desktopOverlays = [
    swayfxNullOutputCrashFixOverlay
    waybarUnstableOverlay
    gamescopeRemapCrashFixOverlay
    swayncOverlay
  ] ++ swayOverlays;

  config = { allowUnfree = true; };
  pkgs-stable = import inputs.nixpkgs-stable { inherit config; inherit (rawSystem) system; overlays = desktopOverlays; };
  pkgs-unstable = import inputs.nixpkgs { inherit config; inherit (rawSystem) system; };
  pkgs = if systemStable then pkgs-stable else import inputs.nixpkgs { inherit config; inherit (rawSystem) system; overlays = desktopOverlays; };

  args = { inherit pkgs-stable pkgs-unstable systemSettings userSettings inputs; };
in
{
  nixos = lib.nixosSystem {
    inherit (rawSystem) system;
    modules = [
      (self + "/profiles/desktop/configuration.nix")
      { nixpkgs = { inherit config; overlays = desktopOverlays; }; }
    ];
    specialArgs = args;
  };
  hm = home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    modules = [ (self + "/profiles/desktop/home.nix") { news.display = "silent"; } ];
    extraSpecialArgs = args;
  };
}
