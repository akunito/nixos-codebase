{ config, pkgs, pkgs-unstable, lib, userSettings, systemSettings, ... }:
let
  voxtypePkg = pkgs-unstable.voxtype.override { vulkanSupport = true; };
in
{
  # Voxtype - Local voice dictation for Sway
  # Hold Hyper+I (CapsLock held + i) → speak → release → text appears at cursor
  # Uses whisper.cpp engine, runs fully local, no cloud dependency
  # Equivalent to open-wispr on macOS

  # Install voxtype and required dependencies
  # 2026-10-22 (AINF-446): nixpkgs voxtype (1.1.1) with Vulkan instead of the pinned 0.6.6 flake. Measured on DESK:
  # CPU path takes 64–120 s for 4 s of audio with any model (unusable); Vulkan on the 9070 XT does large-v3-turbo in 1.2 s.
  # The override is not in cache.nixos.org, but the build took 24 s (deps cached), so a nixpkgs bump costs nothing notable.
  home.packages = [
    voxtypePkg
    pkgs.wtype # Text injection for Wayland (recommended by voxtype)
  ];

  # Sway keybindings for hold-to-speak workflow
  # This configuration is merged into wayland.windowManager.sway.config.keybindings
  # when Sway is enabled (userSettings.wm == "sway")
  wayland.windowManager.sway.config.keybindings = lib.mkIf (userSettings.wm == "sway") {
    # Hold Hyper+I to record, release to transcribe and paste. Hyper = Mod4+Control+Mod1 (CapsLock via keyd);
    # Super+V was dropped 2026-10-22 (Diego: too easy to collide with app shortcuts); Hyper+i was unused (Hyper+o too).
    # --no-repeat: only the initial key press; --release: fires on key release.
    "--no-repeat Mod4+Control+Mod1+i" = "exec voxtype record start";
    "--release Mod4+Control+Mod1+i" = "exec voxtype record stop";
  };

  # 2026-10-21 (AINF-446): `voxtype record start/stop` only signal a running `voxtype daemon`; nothing started
  # one, so Super+V never did anything. The daemon runs as a sway-session service (same binding/limits as the
  # other Wayland daemons, see user/wm/sway/session-systemd.nix) and fetches its model on first start.
  # Model: large-v3-turbo + language auto — Diego dictates in Spanish and English; the .en models are English-only.
  # voxtype 1.1.1 accepts a partial config (0.6.6 did not). Model: large-v3-turbo + auto language (Spanish/English).
  xdg.configFile."voxtype/config.toml".text = ''
    [whisper]
    model = "large-v3-turbo"
    language = "auto"
  '';
  systemd.user.services.voxtype = lib.mkIf (userSettings.wm == "sway") {
    Unit = {
      Description = "voxtype push-to-talk dictation daemon (Hyper+I via sway binds)";
      PartOf = [ "sway-session.target" ];
      BindsTo = [ "sway-session.target" ];
      After = [ "sway-session.target" ];
      StartLimitIntervalSec = 60;
      StartLimitBurst = 5;
    };
    Service = {
      EnvironmentFile = [ "-%t/sway-session.env" ];
      # Not `voxtype setup --download`: it rewrites config.toml, which is a read-only HM symlink (os error 30, 2026-10-21).
      ExecStartPre = "${pkgs.writeShellScript "voxtype-model" ''
        m="$HOME/.local/share/voxtype/models/ggml-large-v3-turbo.bin"
        [ -s "$m" ] || ${pkgs.curl}/bin/curl -fL --create-dirs -o "$m" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin
      ''}";
      # --no-hotkey (AINF-708): the built-in hotkey opens EVERY keyboard's evdev node and needs the `input` group; the
      # sway binds above already drive it, and DESK dropped `input` (raw keyboard nodes closed to user processes).
      ExecStart = "${voxtypePkg}/bin/voxtype --no-hotkey daemon";
      Restart = "on-failure";
      RestartSec = "3s";
    };
    Install.WantedBy = [ "sway-session.target" ];
  };

  # Note: Voxtype configuration lives at ~/.config/voxtype/config.toml
  # On first run, voxtype will download the whisper.cpp model (base.en by default)
  # You can configure model size, language, and other settings in the config file
  # See: https://github.com/peteonrails/voxtype#configuration
}
