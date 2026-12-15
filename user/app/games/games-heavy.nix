{
  pkgs,
  pkgs-unstable,
  userSettings,
  systemSettings,
  lib,
  inputs,
  ...
}:
let
  # gamingStackPinEnable (AINF-615): UMU_RUNTIME_UPDATE=0 keeps the runtime gaming-stack-pinned.nix installs; without
  # it umu moves ~/.local/share/umu/steamrt3 to Valve's latest at every launch. --set-default: an explicit caller value
  # wins (manual debugging); Lutris 0.5.22 and Heroic 2.22.4 never set it, Heroic's winetricks sets "0" itself.
  # Heroic runs the UNWRAPPED umu: its FHS /etc/profile puts /usr/bin first and the rootfs /usr/bin/umu-run is plain
  # umu-launcher (Heroic 2.22.4 searchForExecutableOnPath("umu-run")). Only the variable inherited from this heroic
  # wrapper protects the runtime there; its spawn helper passes { ...process.env } (read in app.asar, not tested with a
  # Heroic game: none configured, 2026-11-30).
  pinnedUmuRuntime =
    pkg: bin:
    if (userSettings.gamingStackPinEnable or false) then
      pkgs.symlinkJoin {
        name = "${pkg.name}-pinned-runtime";
        paths = [ pkg ];
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = "wrapProgram $out/bin/${bin} --set-default UMU_RUNTIME_UPDATE 0";
      }
    else
      pkg;
  # Conditional wrapper arguments for AMD GPUs to fix Vulkan driver discovery
  amdWrapperArgs =
    if (systemSettings.gpuType or "") == "amd" then
      ''--run 'mkdir -p $HOME/.local/state' --run 'echo "--- Lutris Wrapper $(date) ---" >> $HOME/.local/state/lutris-wrapper.log' --run 'echo "NODEVICE_SELECT=$NODEVICE_SELECT" >> $HOME/.local/state/lutris-wrapper.log' --run 'echo "VK_ICD_FILENAMES=$VK_ICD_FILENAMES" >> $HOME/.local/state/lutris-wrapper.log' --set NODEVICE_SELECT "1" --set VK_ICD_FILENAMES "/run/opengl-driver/share/vulkan/icd.d/radeon_icd.x86_64.json:/run/opengl-driver-32/share/vulkan/icd.d/radeon_icd.i686.json" --prefix XDG_DATA_DIRS : "/run/opengl-driver/share:/run/opengl-driver-32/share"''
    else
      "";
in
{
  config = lib.mkIf (userSettings.protongamesEnable or false) {
    home.packages = [
      ((pkgs-unstable.bottles.override { removeWarningPopup = true; }).overrideAttrs (old: {
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.makeWrapper ];
        buildCommand = ''
          ${old.buildCommand}
          wrapProgram $out/bin/bottles ${amdWrapperArgs}
        '';
      }))
      # Lutris with explicit Vulkan environment wrapping to fix FHS/sandbox driver discovery.
      # Patch (AINF-623, 2026-11-29): 0.5.22 starts a game ~2 s before `umu-run createprefix` exits, two wineservers
      # share the prefix's /dev/shm fsync file and the first one's exit kills the game ("err:fsync:fsync_init",
      # "Failed to create process ... 731") on EVERY first launch with a new prefix. Backport of upstream ef50832dc5
      # (in 0.5.23); dropped automatically once nixpkgs ships >= 0.5.23.
      ((pkgs-unstable.lutris.override {
        lutris-unwrapped = pkgs-unstable.lutris-unwrapped.overrideAttrs (o: {
          patches = (o.patches or [ ]) ++ lib.optional (lib.versionOlder o.version "0.5.23") ./patches/lutris-0.5.22-wait-umu-createprefix.patch;
        });
      }).overrideAttrs (old: {
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.makeWrapper ];
        buildCommand = ''
          ${old.buildCommand}
          wrapProgram $out/bin/lutris ${amdWrapperArgs} \
            --set PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION "python"
        '';
      }))
      # umu-launcher: Lutris runs GE-Proton/Proton games through `umu-run`. It must
      # be on PATH or Proton games silently fail to launch. It was only present
      # transitively (Heroic pulls it in when GOGlauncherEnable=true), so profiles
      # with Proton games but no Heroic (e.g. DESK_A) had no umu and couldn't launch
      # any Lutris Proton game. Declare it explicitly here.
      (pinnedUmuRuntime pkgs-unstable.umu-launcher "umu-run")
      pkgs-unstable.protonup-qt
      # Wine and debugging tools
      pkgs.wineWow64Packages.stagingFull # Wine 64-bit with WoW64 32-bit support (binary cached)
      pkgs.winetricks # Wine helper tool
      pkgs.vulkan-tools # Provides vulkaninfo, vkcube
      (lib.lowPrio pkgs.mesa-demos) # OpenGL debugging (glxinfo, eglinfo) — low priority to avoid /bin/engine conflict with ollama
    ]
    ++ (lib.optionals (userSettings.GOGlauncherEnable == true) [
      (pinnedUmuRuntime pkgs-unstable.heroic "heroic")
    ]);
    # 2026-10-21 AINF-446: rsi-launcher + nix-citizen input removed; starcitizenEnable now only sets the sysctls in system/app/starcitizen.nix.

    # Session variable to suppress Bottles warning (User Session Scope)
    # Also adding Gaming Optimizations for AMD
    home.sessionVariables = {
      BOTTLES_IGNORE_SANDBOX = "1";
      # AMD RDNA 4 Optimizations (9700XT)
      # RADV_PERFTEST=gpl is scoped per-game via Steam launch options instead of session-wide
      # to avoid wasting VRAM on non-game Vulkan apps (Sway, Chromium, etc.)
      AMD_VULKAN_ICD = "radv"; # Ensure Mesa driver is used over AMDVLK
      NODEVICE_SELECT = "1"; # Fix crash on RDNA 4 (disable VK_LAYER_MESA_device_select)
      # MangoHud is scoped per-game via gamescope --mangoapp instead of session-wide
      # to avoid duplicate injection (gamescope compositor + game)
    };

    nixpkgs.config = {
      allowUnfree = true;
      allowUnfreePredicate = (_: true);
    };
  };
}
