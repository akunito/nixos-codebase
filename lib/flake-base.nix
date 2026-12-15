# Base flake module
# This contains the common flake structure that all profiles share
# It accepts profile-specific config and merges with defaults

{ inputs, self, profileConfig, ... }:

let
  # Get lib first (needed for recursiveUpdate)
  # We'll determine which lib to use after checking systemStable
  lib-unstable = inputs.nixpkgs.lib;
  lib-stable = inputs.nixpkgs-stable.lib;

  # Import defaults - need to use a temporary pkgs for defaults
  # AINF-445 2026-10-22: legacyPackages, not `import` (shared instance, DESK drvPaths identical). Measured: no eval gain — these sets were already lazy; the HM cost (~5.4 GB) is module eval, not flake-base.
  tempPkgs = inputs.nixpkgs.legacyPackages.x86_64-linux;
  defaults = import ./defaults.nix { pkgs = tempPkgs; };

  # Merge defaults with profile config
  # Use recursiveUpdate for nested structures, but allow complete replacement of lists
  systemSettingsRaw = lib-unstable.recursiveUpdate defaults.systemSettings (profileConfig.systemSettings or {});
  userSettingsRaw = lib-unstable.recursiveUpdate defaults.userSettings (profileConfig.userSettings or {});

  # Handle systemStable - check both systemSettings and userSettings (for HOME profile inconsistency)
  # Also check profile name for homelab/worklab
  systemStable = systemSettingsRaw.systemStable or userSettingsRaw.systemStable or
                 ((systemSettingsRaw.profile == "homelab") || (systemSettingsRaw.profile == "worklab"));

  # Now determine which lib to use
  lib = if systemStable then lib-stable else lib-unstable;

  # Re-merge with correct lib
  systemSettings = lib.recursiveUpdate defaults.systemSettings (profileConfig.systemSettings or {});
  userSettingsMerged = lib.recursiveUpdate defaults.userSettings (profileConfig.userSettings or {});

  # Get temporary pkgs for font computation
  tempPkgsStable = inputs.nixpkgs-stable.legacyPackages.${systemSettings.system};
  tempPkgsUnstable = inputs.nixpkgs.legacyPackages.${systemSettings.system};

  # Compute fonts based on systemStable (if not overridden in profile config)
  # Check if fonts were explicitly set in profile config
  fontsFromConfig = (profileConfig.systemSettings or {}).fonts or null;
  computedFonts = if fontsFromConfig != null
                  then fontsFromConfig
                  else if systemStable
                       then [
                         tempPkgsStable.nerd-fonts.jetbrains-mono
                         tempPkgsStable.nerd-fonts.symbols-only
                         tempPkgsStable.powerline
                         tempPkgsStable.noto-fonts
                       ]
                       else [
                         tempPkgsUnstable.nerd-fonts.jetbrains-mono
                         tempPkgsUnstable.nerd-fonts.symbols-only
                         tempPkgsUnstable.powerline
                         tempPkgsUnstable.noto-fonts
                       ];

  # Compute derived userSettings values first
  userSettings = userSettingsMerged // {
    # Compute wmType from wm
    wmType = if ((userSettingsMerged.wm == "plasma") || (userSettingsMerged.wm == "plasma6") || (userSettingsMerged.wm == "sway"))
             then "wayland"
             else "x11";

    # Compute spawnEditor from editor and term
    spawnEditor = if (userSettingsMerged.editor == "emacsclient") then
                    "emacsclient -c -a 'emacs'"
                  else
                    (if ((userSettingsMerged.editor == "vim") ||
                         (userSettingsMerged.editor == "nvim") ||
                         (userSettingsMerged.editor == "nano")) then
                           "exec " + userSettingsMerged.term + " -e " + userSettingsMerged.editor
                     else
                       userSettingsMerged.editor);

    # Auto-enable tmux session persistence for personal profiles using kitty.
    # Profiles can still override explicitly (profileConfig wins over the default via recursiveUpdate).
    tmuxPersistenceEnable =
      let explicit = (profileConfig.userSettings or {}).tmuxPersistenceEnable or null;
      in if explicit != null then explicit
         else (systemSettings.profile or "") == "personal" && userSettingsMerged.term == "kitty";
  };

  # Evaluate package lists if they're functions (now that userSettings is defined)
  systemPackagesEvaluatedBase = if lib.isFunction (systemSettings.systemPackages or [])
                            then systemSettings.systemPackages pkgs pkgs-unstable
                            else systemSettings.systemPackages or [];

  homePackagesEvaluated = if lib.isFunction (userSettings.homePackages or [])
                          then userSettings.homePackages pkgs pkgs-unstable
                          else userSettings.homePackages or [];

  # Set fontPkg based on font name if not already set
  fontPkgMap = {
    "Intel One Mono" = pkgs.intel-one-mono;
    "JetBrainsMono Nerd Font" = pkgs.nerd-fonts.jetbrains-mono;
    "JetBrainsMono Nerd Font Mono" = pkgs.nerd-fonts.jetbrains-mono;
    # Add more font mappings as needed
  };
  userSettingsWithFontPkg = userSettings // {
    fontPkg = userSettings.fontPkg or fontPkgMap.${userSettings.font} or pkgs.intel-one-mono;
    homePackages = homePackagesEvaluated;
  };

  # Handle background-package if it references assets
  # If background-package is a path or needs self, we'll compute it here
  backgroundPackage = if systemSettings ? background-package && lib.isString systemSettings.background-package
                      then systemSettings.background-package
                      else if systemSettings ? background-package
                           then systemSettings.background-package
                           else pkgs.stdenvNoCC.mkDerivation {
                                name = "background-image";
                                # A path literal copies only this directory. `self + "/…"` made the WHOLE
                                # flake source (decrypted secrets included) an input of this drv, one
                                # world-readable store copy per evaluation (79 found on DESK, AINF-480).
                                src = ../assets/wallpapers;
                                dontUnpack = true;
                                installPhase = ''
                                  cp $src/fuji.jpg $out
                                '';
                              };

  # Add SDDM theme override if using plasma6 (which uses SDDM)
  # This needs to be done after backgroundPackage is computed.
  #
  # SDDM theme configuration (controlled by feature flags)
  # - sddmForcePasswordFocus: Force password field focus (fixes multi-monitor focus issues)
  # - Keep the background image (Breeze "dark mode" via solid color was too aggressive)
  sddmThemeConfig = if systemSettings.sddmForcePasswordFocus
    then ''
      [General]
      background = ${toString backgroundPackage}
      ForcePasswordFocus=true
    ''
    else ''
      [General]
      background = ${toString backgroundPackage}
    '';

  systemPackagesEvaluated = systemPackagesEvaluatedBase ++
    lib.optional (systemSettings.sddmBreezePatchedTheme or false) (
      pkgs.writeTextDir "share/sddm/themes/breeze-patched/theme.conf.user" sddmThemeConfig
    );

  systemSettingsWithFonts = systemSettings // {
    fonts = computedFonts;
    systemPackages = systemPackagesEvaluated;
    background-package = backgroundPackage;
  };

  # Create patched nixpkgs
  # Note: Original code used systemSettings.gpu but field is actually gpuType
  nixpkgs-patched = (import inputs.nixpkgs {
      system = systemSettingsWithFonts.system;
      rocmSupport = (if (systemSettingsWithFonts.gpuType or "") == "amd" then true else false);
    }).applyPatches {
      name = "nixpkgs-patched";
      src = inputs.nixpkgs;
      patches = [
        # ./patches/emacs-no-version-check.patch
        # ./patches/nixpkgs-348697.patch
      ];
    };

  # NOTE — REMOVED: noOpenldapTestsOverlay / noPatoolTestsOverlay (2026-08-22).
  #
  # Both disabled a flaky test suite with `doCheck = false`. That looks free but
  # is not: overriding a derivation changes its hash, so the result is no longer
  # the one Hydra built and cache.nixos.org has. openldap is a dependency of
  # gnupg, so the override forced a from-source rebuild of the ENTIRE reverse
  # closure on every machine, every update:
  #
  #   openldap -> gnupg -> gpgme -> gpgmepp -> kwallet -> kio
  #                     -> gcr -> gnome-keyring -> bitwarden-desktop
  #                     -> thunderbird / nextcloud-client / git-crypt
  #
  # Measured on LAPTOP_A 2026-08-22: 614 of 664 paths came from cache.nixos.org;
  # the ~50 that did not were this closure, and they pinned 8 cores for hours.
  # DESK had built the same overridden openldap locally two days earlier.
  #
  # The overrides were also self-perpetuating: a package is only test-run when
  # it is built locally, and the override is what forced the local build. With
  # stock derivations the tests never execute here at all — Hydra already ran
  # them. Upstream additionally deletes the cited flaky test itself: openldap's
  # preCheck does `rm -f tests/scripts/test*-sync*`, which covers
  # test017-syncreplication-refresh.
  #
  # If Hydra lag ever forces a local openldap/patool build again and the tests
  # fail, re-add the override TEMPORARILY and drop it once the cache catches up.

  # SwayFX 0.5.3 SEGFAULTs the whole compositor in view_autoconfigure when a
  # client (gamescope running a fullscreen game, e.g. Metro Exodus) commits a
  # fullscreen-workspace surface before its workspace has an output assigned
  # (ws->output == NULL). Fixed upstream by PR #478 ("view: check for NULL output
  # on autoconfigure"), on master but NOT in any tagged release. Applied as an
  # overlay on swayfx-unwrapped so every `pkgs.swayfx` (system programs.sway AND
  # Home Manager wayland.windowManager.sway — the latter is what SDDM actually
  # launches) picks it up. Added to BOTH pkgs-stable and the nixpkgs-patched
  # branch below, since a profile's `pkgs` is one or the other by systemStable.
  #
  # ‼️ THE BUG IS NOT SWAYFX'S — SwayFX inherited it, and so does upstream sway.
  # Verified 2026-09-02 against sway 1.11's own sway/tree/view.c: it computes
  # `output = ws ? ws->output : NULL` and then dereferences `output->lx` in the
  # FULLSCREEN_WORKSPACE branch with no further check, byte for byte the same as
  # the SwayFX code that crashed. So a profile with swayUseSwayfx = false would
  # walk straight back into the Metro Exodus session-killer if only swayfx were
  # patched. The fix is a one-line guard and its hunk context is identical in
  # both trees, so the SAME patch file is applied to both packages.
  swayNullOutputCrashFix = super: super.fetchpatch {
    name = "sway-478-null-output-autoconfigure.patch";
    url = "https://github.com/WillPower3309/swayfx/commit/a6ea43430eac3a104b688906c7f09a80242d4782.patch";
    hash = "sha256-oxpDQxRIc6QKeTd0fvEoWPbMcklS1bM7EUedB/2e3cc=";
  };
  swayfxNullOutputCrashFixOverlay = _: super: {
    swayfx-unwrapped = super.swayfx-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ (swayNullOutputCrashFix super) ];
    });
    # sway 1.12 (nixpkgs 26.05) ships the guard upstream (view.c view_autoconfigure: `output && ...`):
    # the patch then fails the build with "Reversed (or previously applied) patch detected" (measured on
    # X13 2026-10-23, Home Manager sway). swayfx 0.5.3 still lacks it. Apply only to older sway.
    sway-unwrapped = if lib.versionOlder super.sway-unwrapped.version "1.12" then
      super.sway-unwrapped.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ (swayNullOutputCrashFix super) ];
      }) else super.sway-unwrapped;
  };

  # Waybar must be >= 0.16.0; stable (26.05) ships 0.15.0, so on systemStable hosts the flake-base pkgs (Home
  # Manager, where programs.waybar and the bar's home.packages entry live) take unstable's (cache hit, no source
  # build). System-level pkgs are NOT covered: lib.nixosSystem builds its own nixpkgs (see the ‼️ note in
  # nixosConfiguration below); no system module installs waybar as of 2026-11-30.
  # Unlike the #5287 patch it replaces, this overlay does NOT fail loudly when obsolete: once stable ships
  # >= 0.16.0 it silently becomes a no-op (delete it then). Until then waybar follows the unstable flake.lock.
  #
  # AINF-605: 0.15.0's pulseaudio backend, on PA_CONTEXT_FAILED, makes a new pa_context without unref'ing the old
  # one and retries at once. Measured 2026-11-30 (nested sway, pulse socket that drops every connection): 1006
  # contexts and fd 1024/1024 in < 1 s, VSZ 1.9 TB, RSS 684 MB; 0.16.0 (upstream 26ec0dc2, 1 s reconnect timer +
  # unref) stays at 16 fds. On DESK 2026-11-27 17:21 a system switch stopped pipewire-pulse, the EMFILE made the
  # battery module throw (/sys/class/power_supply iterator) -> abort, and systemd-coredump spent 5 min on the
  # core: waybar.service 14.3G memory peak, 40.9G written to disk. Steady state is NOT a leak: 21 h awake
  # instances peaked at 114-137M.
  #
  # Also needed for Electron >= 43.3 tray icons ("Invalid Status Notifier Item" in 0.15.0):
  # Electron >= 43.3 registers its item under a WELL-KNOWN bus name
  # (org.freedesktop.StatusNotifierItem-PID-N) instead of the unique connection
  # name, and answers property requests only on that name. Waybar's watcher does
  # not parse the combined "bus_name/object_path" string it now receives, so the
  # item never reaches the bar. Diagnosed here 2026-09-02 by swapping ONLY the
  # runtime under vesktop: electron 42.7.1 registers instantly, 43.4.1 never
  # appears. Trayscale publishes the same well-known-name shape and fails the
  # same way, so this is one bug, not two.
  # Fixed by PR #5287 (bcb91b77), which 0.16.0 contains; this overlay used to patch it into 0.15.0.
  waybarUnstableOverlay = _: super: {
    waybar = if lib.versionOlder super.waybar.version "0.16.0" then pkgs-unstable.waybar else super.waybar;
  };

  # gamescope's Wayland backend crashes the game it hosts when its window is
  # briefly left with nothing to present (Black Desert's launcher chain:
  # Launcher -> PALauncher -> game window). CWaylandPlane::Present( nullopt )
  # attaches a NULL buffer to the PRIMARY surface, which unmaps its
  # xdg_toplevel; xdg-shell then requires a fresh configure/ack cycle before
  # the next attach, which gamescope never performs. Whether the next
  # Present() beats the compositor's configure is a race — that is the
  # intermittency. When it loses, sway kills the connection with
  #
  #   xdg_surface#50: "xdg_surface has never been configured"
  #
  # and gamescope's input thread aborts (SIGABRT, rc=134), reaping the game
  # ~10s into launch. Diagnosed 2026-09-05 from WAYLAND_DEBUG captures (three
  # identical deaths); code identical in 3.16.17, 3.16.28 and master as of
  # 2026-09-03, so a version bump cannot fix it. The patch keeps the last
  # frame on screen instead of unmapping (overlay subplanes have no xdg role
  # and still hide via the null attach). Local patch file — no upstream PR to
  # pin. Applies to both stable and unstable gamescope; the hunk drifting is
  # the signal to re-check upstream.
  # 3.17.0 fixed it upstream (checked 2026-12-14 in the 26.11 source, WaylandBackend.cpp ~1629-1651): a NULL attach on a
  # mapped libdecor surface sets m_bUnmappedAwaitingConfigure and Present() skips the attach until the next configure,
  # which is exactly the missing configure/ack wait. Our hunk no longer applies there (build failure, found by a
  # patch-phase build in the 26.11 bump), so the patch is kept only for older gamescope. Re-test the BDO launcher chain.
  gamescopeRemapCrashFixOverlay = _: super: {
    gamescope = if lib.versionAtLeast super.gamescope.version "3.17.0" then super.gamescope
      else super.gamescope.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ../patches/gamescope-wayland-remap-crash.patch ];
      });
  };

  # AINF-709: with gameIsolationEnable, a gamescope started with GAMESCOPE_NO_HOST_SELECTION=1 (set by games-session,
  # checked by games-launch) does not forward the game's X selections from its nested Wayland backend to the host.
  # Measured 2026-12-14 on a headless test Sway: unpatched, a game under another uid set the host clipboard; patched,
  # the host kept its own. Host -> game: no data-offer listener found in 3.17.0's nested backend (code read only, not
  # measured on a real Sway). postPatch fails the build when a gamescope bump moves the hunk out of SetSelection.
  gamescopeNoHostSelectionOverlay = _: super: lib.optionalAttrs (systemSettingsWithFonts.gameIsolationEnable or false) {
    gamescope = super.gamescope.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/gamescope-no-host-selection.patch ];
      postPatch = (old.postPatch or "") + ''
        awk '/void CWaylandConnector::SetSelection\(/ { f = 1 } f && /GAMESCOPE_NO_HOST_SELECTION/ { ok = 1; exit }
             f && /^    }$/ { exit } END { exit !ok }' src/Backends/WaylandBackend.cpp || {
          echo "AINF-709: gamescope-no-host-selection.patch is not inside CWaylandConnector::SetSelection in gamescope ${old.version}: re-port it" >&2
          exit 1
        }
      '';
    });
  };

  # Xwayland at physical pixels — see swayXwaylandZeroScaling in lib/defaults.nix.
  # wlroots gets a per-client xdg-output geometry hook and a scene-surface scale
  # override (input mapped back); sway gets the `xwayland_zero_scaling` command
  # and converts between its layout and X11's physical coordinate space.
  # Verified 2026-10-13 in a nested sway at scale 1.5: X screen 1920x1080 for a
  # 1280x720 logical output, xterm configured 1914x1038 at +3+39, pointer
  # coordinates delivered in X pixels exactly (150,75 for a 100,50 logical
  # offset), text 1:1 instead of the 1.5x smear of the unpatched build.
  # Applied only on profiles with the flag: it rebuilds wlroots + sway.
  swayXwaylandZeroScalingOverlay = final: prev: {
    # 26.05: sway 1.12 takes `wlroots_0_20` (25.11's sway 1.11 took `wlroots` = 0.19). wlroots 0.20.0 + sway 1.12 with these patches (+ window-stacking, + above-fullscreen) build-tested on DESK 2026-10-23 from nixpkgs da6dc0e7. Measured gotcha: the sway patch re-based with fuzz 2 put `scale`/`last_configure` into struct sway_xdg_shell_view (view.h) → xwayland.c failed to compile on X13; the patch is now regenerated against 1.12 and applies with -F0. Runtime (scale 1.5 xterm test, docs in lib/defaults.nix) still to re-verify on X13.
    wlroots_0_20 = prev.wlroots_0_20.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/wlroots-0.19-xwayland-zero-scaling.patch ];
    });
    sway-unwrapped = (prev.sway-unwrapped.override { wlroots_0_20 = final.wlroots_0_20; }).overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-xwayland-zero-scaling.patch ];
    });
  };
  # `above_fullscreen` command — see swayAboveFullscreen in lib/defaults.nix.
  # Appends to whatever patches the overlays before it left on sway-unwrapped
  # (zero scaling), so both apply; the patch applies on either base.
  swayAboveFullscreenOverlay = final: prev: {
    sway-unwrapped = prev.sway-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-above-fullscreen.patch ];
    });
  };
  # Peek, pin, z and floating window:move events — see swayWindowStacking in
  # lib/defaults.nix. Last in the list: it appends after the zero-scaling and
  # above-fullscreen patches and applies with zero fuzz with or without them.
  swayWindowStackingOverlay = final: prev: {
    sway-unwrapped = prev.sway-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-window-stacking.patch ];
    });
  };
  # Floaters drifting a few px per bar hide/show (every deploy restarts waybar) — see
  # swayFloatingDriftFix in lib/defaults.nix. Touches only sway/tree/arrange.c, which no
  # other patch here does, so it applies in any order.
  swayFloatingDriftFixOverlay = final: prev: {
    sway-unwrapped = prev.sway-unwrapped.overrideAttrs (old: {
      patches = (old.patches or [ ]) ++ [ ../patches/sway-floating-gaps-drift.patch ];
    });
  };
  zeroScalingOverlays = lib.optional (systemSettingsWithFonts.swayXwaylandZeroScaling or false)
    swayXwaylandZeroScalingOverlay
    ++ lib.optional (systemSettingsWithFonts.swayAboveFullscreen or false)
    swayAboveFullscreenOverlay
    ++ lib.optional (systemSettingsWithFonts.swayWindowStacking or false)
    swayWindowStackingOverlay
    ++ lib.optional (systemSettingsWithFonts.swayFloatingDriftFix or false)
    swayFloatingDriftFixOverlay;

  # Configure pkgs-stable
  pkgs-stable = import inputs.nixpkgs-stable {
    system = systemSettingsWithFonts.system;
    config = {
      allowUnfree = true;
      allowUnfreePredicate = (_: true);
      # Allow insecure packages needed by some profiles (olm for Matrix E2E)
      permittedInsecurePackages = [
        "olm-3.2.16"
      ];
    };
    # swayfx #478 crash fix — DESK is systemStable=true, so its `pkgs` (and thus
    # the Home Manager compositor via homeConfigurations `inherit pkgs`) is
    # pkgs-stable. The overlay must live here too, not only on the unstable branch.
    overlays = [ swayfxNullOutputCrashFixOverlay waybarUnstableOverlay gamescopeRemapCrashFixOverlay gamescopeNoHostSelectionOverlay ] ++ zeroScalingOverlays;
  };

  # Configure pkgs-unstable
  # Check if rust-overlay should be used (from profile config or default to false)
  useRustOverlay = profileConfig.useRustOverlay or false;
  rustOverlay = if useRustOverlay && (inputs ? rust-overlay)
                then inputs.rust-overlay.overlays.default
                else (_: _: {});
  pkgs-unstable = import inputs.nixpkgs {
    system = systemSettingsWithFonts.system;
    config = unstableConfig;
    overlays = lib.optional useRustOverlay rustOverlay;
  };
  unstableConfig = {
    allowUnfree = true;
    allowUnfreePredicate = (_: true);
    permittedInsecurePackages = [
      "olm-3.2.16"
      # bitwarden-desktop-2026.5.0 still bundles electron 39 (EOL upstream).
      # Allow until nixpkgs ships a bitwarden-desktop on a maintained Electron.
      "electron-39.8.10"
      # pnpm-10.29.2 is a build-time-only tool for vesktop (JS/Electron app);
      # flagged insecure upstream (CVE-2026-48995 et al.). Not shipped at
      # runtime. Allow until nixpkgs-unstable bumps vesktop's pnpm.
      "pnpm-10.29.2"
    ];
    # nixpkgs-unstable 2026-11 marks gtk2 broken (removal before 27.05, nixpkgs#410814) and
    # refuses to evaluate it; lutris' FHS env (user/app/games/games-heavy.nix) still pulls it.
    # "warn" keeps lutris building; drop once lutris no longer needs gtk2.
    problems.handlers."gtk+".broken = "warn";
  };

  # REA sandbox toolchain (user/app/rea, AINF-445 2026-10-22): its own hand-bumped nixpkgs pin. Config must stay equal to pkgs-unstable's and overlays empty, or REA drvs stop matching pkgs-unstable's at an equal rev. Lazy: only REA forces it.
  pkgs-rea = import inputs.nixpkgs-rea {
    system = systemSettingsWithFonts.system;
    config = unstableConfig;
    overlays = [ ];
  };

  # Configure pkgs based on systemStable and profile
  pkgs = if systemStable
         then
           pkgs-stable
         else
           (import nixpkgs-patched {
             system = systemSettingsWithFonts.system;
             config = {
               allowUnfree = true;
               allowUnfreePredicate = (_: true);
             };
             overlays = (lib.optional useRustOverlay rustOverlay) ++ [ swayfxNullOutputCrashFixOverlay waybarUnstableOverlay gamescopeRemapCrashFixOverlay ] ++ zeroScalingOverlays;
           });

  # Configure home-manager
  home-manager = if systemStable
                 then
                   inputs.home-manager-stable
                 else
                   inputs.home-manager-unstable;

  # Systems that can run tests
  supportedSystems = [ "aarch64-linux" "i686-linux" "x86_64-linux" ];

  # Function to generate a set based on supported systems
  forAllSystems = lib-unstable.genAttrs supportedSystems;

  # Attribute set of nixpkgs for each system
  # AINF-445 2026-10-22: legacyPackages instead of a second `import` of the same set (install drvPath unchanged).
  nixpkgsFor = forAllSystems (system: inputs.nixpkgs.legacyPackages.${system});

  # NixOS-specific configuration
  nixosConfiguration = {
    nixosConfigurations = {
      system = lib.nixosSystem {
        system = systemSettingsWithFonts.system;
        modules = [
          (self + "/profiles" + ("/" + systemSettingsWithFonts.profile) + "/configuration.nix")
          (self + "/system/bin/aku.nix")
          # Refuses to build a generation whose fileSystems carry Docker overlay
          # mounts (the emergency-mode brick). Applied to every profile on
          # purpose — script-level guards only cover the install.sh path.
          (self + "/system/security/hwconfig-guard.nix")
          (self + "/system/hardware/initrd-ssh-unlock.nix") # flag-gated: initrdSshUnlockEnable
          (self + "/system/packages/yt-dlp.nix")
          # ‼️ lib.nixosSystem instantiates its OWN nixpkgs — flake-base's
          # pkgs-stable/pkgs-unstable (and their overlays) only feed Home
          # Manager and specialArgs. Verified 2026-09-05: with the gamescope
          # patch overlay only on pkgs-stable, the deployed system's gamescope
          # still came from cache.nixos.org unpatched, because
          # programs.steam.extraPackages resolves through the module system's
          # pkgs. Any overlay that must reach SYSTEM-level packages (Steam's
          # FHS, environment.systemPackages) has to be injected here.
          { nixpkgs.overlays = [ gamescopeRemapCrashFixOverlay gamescopeNoHostSelectionOverlay ] ++ zeroScalingOverlays; }
          # Stage 1 history: DESK, VPS_PROD, NAS_PROD moved to systemd stage 1 on 2026-10-25 (AINF-510), LAPTOP_X13 earlier, LAPTOP_YOGA (AINF-568: its /luks.key still enters through boot.initrd.secrets, GRUB appends it) and DESK_A (AINF-571) on 2026-11-22, LAPTOP_A with the 26.11 bump (2026-12-14); initrd SSH unlock = system/hardware/initrd-ssh-unlock.nix. emergencyAccess: without it a failed unlock (crypttab tries=3) or any stage-1 failure ends in a locked emergency.target with no shell on the console (audit 2026-10-25).
          # 26.11 REMOVED scripted stage 1: boot.initrd.systemd.enable is now a removed option (hard eval error "Scripted initrd has been removed"), systemd stage 1 is the only one. initrdSystemdEnable stays as the per-profile statement that the host was migrated on purpose (LUKS keyfile / initrd SSH checked), and must be true everywhere.
          ({ config, ... }: { boot.initrd.systemd.emergencyAccess = systemSettingsWithFonts.initrdSystemdEnable or false;
            assertions = [ { assertion = !config.boot.initrd.enable || (systemSettingsWithFonts.initrdSystemdEnable or false); message = "NixOS 26.11 has no scripted stage 1: set initrdSystemdEnable = true in this profile after checking its LUKS/keyfile unlock under systemd stage 1."; } ]; }) # WSL (DESK_W11) has no initrd
          # Core-dump cap on every profile (AINF-605, Diego 2026-11-30: global, no flag). Measured on DESK 2026-11-27: the
          # waybar 0.15.0 core (fd-leaked pulse memfd pools, VSZ in the TB range) ran systemd-coredump into its 5 min
          # timeout, 14.3G memory peak in waybar.service and 40.9G written to the SSD. systemd's 64-bit default is 32G
          # for both. 26.05 removed systemd.coredump.extraConfig (hard eval error): settings.Coredump only.
          { systemd.coredump.settings.Coredump = { ProcessSizeMax = "2G"; ExternalSizeMax = "2G"; }; }
          # 26.11 made programs.fuse opt-in (fusermount3 wrapper + /etc/fuse.conf only when a consumer module enables it). We use
          # fuse outside those modules: the sshfs package in system-basic-tools (needs the fusermount3 wrapper), interactive
          # `restic mount`, and programs.fuse.userAllowOther on homelab/vps/work profiles (does nothing
          # without enable). Kept on everywhere = the 26.05 behaviour.
          { programs.fuse.enable = lib.mkDefault true; }
        ];
        specialArgs = {
          inherit pkgs-stable;
          inherit pkgs-unstable;
          inherit pkgs-rea;
          systemSettings = systemSettingsWithFonts;
          userSettings = userSettingsWithFontPkg;
          inherit inputs;
        };
      };
    };
  };

  # Home configurations
  homeConfiguration = {
    homeConfigurations = {
      user = home-manager.lib.homeManagerConfiguration {
        inherit pkgs;
        modules = [
          (self + "/profiles" + ("/" + systemSettingsWithFonts.profile) + "/home.nix")
          # "There are N unread and relevant news items" closed every deploy log (393 on DESK, 2026-10-24)
          { news.display = "silent"; }
        ];
        extraSpecialArgs = {
          inherit pkgs-stable;
          inherit pkgs-unstable;
          inherit pkgs-rea;
          systemSettings = systemSettingsWithFonts;
          userSettings = userSettingsWithFontPkg;
          inherit inputs;
        };
      };
    };
  };

in
  # Merge all configurations
  homeConfiguration
  // nixosConfiguration
  // {
    packages = forAllSystems (system:
      let pkgs = nixpkgsFor.${system};
      in {
        default = self.packages.${system}.install;

        install = pkgs.writeShellApplication {
          name = "install";
          runtimeInputs = with pkgs; [ git ];
          text = ''${self}/install.sh "$@"'';
        };
      });

    apps = forAllSystems (system: {
      default = self.apps.${system}.install;

      install = {
        type = "app";
        program = "${self.packages.${system}.install}/bin/install";
      };
    });
  }
