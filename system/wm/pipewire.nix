{ lib, pkgs, systemSettings, userSettings, ... }:

let
  # ALSA card name -> friendly name. See systemSettings.audioDeviceRenames.
  renames = systemSettings.audioDeviceRenames or { };

  # Realtime without xdg-desktop-portal (pipewireRealtimeEnable). module-rt 1.6.6 order (strings of the installed
  # libpipewire-module-rt.so + page_module_rt.html): RLIMIT_RTPRIO >= rt.prio -> sched_setscheduler itself; else the
  # Portal if org.freedesktop.portal.Desktop is on the session bus; RTKit ONLY when the portal is absent ("found session
  # bus but no portal, trying RTKit fallback") — a portal that answers with an error is not retried through RTKit.
  # Measured on DESK 2026-12-07: portal 1.20.4 answers "Could not get pidns for pid 659329: Could not fstatat ns/pid:
  # Not a directory" (kernel 7.3), so the PipeWire restarted at 09:59:49 ran data-loop.0 SCHED_OTHER nice 0 (rtkit had
  # given the previous instance RT 20 / nice -11, presumably requested before the portal was on the bus); Sound Blaster follower resyncs went from <= 26/h to
  # 1.5k-7.9k/h and both 1-2 s call glitches that day fell in Home Manager activations.
  # 1) the user joins `pipewire`: nixpkgs' pipewire module already writes `@pipewire - rtprio 95`, `nice -19` and
  #    `memlock 4194304` (KB = 4 GiB) into limits.conf (upstream 25-pw-rlimits.conf, checked in DESK's /etc/pam.d/systemd-user
  #    conf=); the group grants nothing else unless services.pipewire.systemWide. pam_limits runs in /etc/pam.d/systemd-user,
  #    so it takes a new user manager (Linger=yes on DESK: a reboot, not a re-login).
  #    Real scope: after that reboot EVERY process started from the session (Steam/Proton, Brave, games) may make itself
  #    SCHED_FIFO/RR up to 95 or nice down to -19, with RLIMIT_RTTIME unlimited for anything that is not module-rt, and
  #    kernel.sched_rt_runtime_us = 1000000 on DESK (RT throttling off; not set in this repo or /etc/sysctl.d — probably the
  #    kernel 7.3 default next to the fair deadline server, unverified). gamescope checks CAP_SYS_NICE, not this rlimit.
  #    No rttime cap: NixOS' loginLimits item enum has no "rttime", and with a hard RLIMIT_RTTIME of 200000 module-rt's
  #    check_realtime_privileges() logs "setrlimit() failed: Operation not permitted" (prlimit + pw-cli, 2026-12-07, with
  #    and without the drop-in below), so a cap would risk disabling the very rlimit path this flag adds.
  # 2) module.rt.args (module-rt reads it wherever it loads: daemon, pipewire-pulse, clients on client.conf — checked with
  #    pw-cli + this drop-in: "Portal Realtime disabled"): portal off, so without the rlimit RTKit is used again; rt.time 200 ms = RTKit's RTTimeUSecMax, the cap
  #    the RTKit path always had (RLIMIT_RTTIME on PipeWire's own processes: a spinning RT thread gets SIGXCPU/SIGKILL).
  rt = systemSettings.pipewireRealtimeEnable or false;
  rtArgs = {
    "module.rt.args" = {
      "rtportal.enabled" = false;
      "rt.time.soft" = 200000;
      "rt.time.hard" = 200000;
    };
  };

  # RNNoise mic cleanup. See systemSettings.micNoiseSuppression.
  mic = systemSettings.micNoiseSuppression or null;
in
{
  # Pipewire
  security.rtkit.enable = true;
  users.users.${userSettings.username}.extraGroups = lib.mkIf rt [ "pipewire" ];
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    # Off by default (AINF-712, 2026-12-14): jack.enable exports the system pipewire's libjack through the session-wide
    # LD_LIBRARY_PATH. Measured on DESK/26.11: sdl3 has DT_NEEDED libjack.so.0; pkgs-unstable gamescope 3.17.1 links
    # pipewire 1.6.11, so libpipewire-0.3.so.0 (1.6.11) is already loaded when sdl2-compat dlopens SDL3; the redirected
    # libjack from pipewire-1.6.12-jack needs pw_thread_loop_set_thread_utils (1.6.12 only), its RUNPATH cannot help
    # because the soname is already resolved -> "undefined symbol (fatal)" -> "Failed loading SDL3 library." rc=134.
    # Any binary linked against a different pipewire than the system one breaks the same way. 26.11 deprecates the
    # option for this reason. No JACK client is configured on any profile (2026-12-14); one that needs it runs as
    # `${pkgs.pipewire.jack}/bin/pw-jack <app>` (not on PATH, neither before nor after this change).
    jack.enable = systemSettings.pipewireJackEnable or false;

    # pipewire 1.6.6 segfaults in module-x11-bell (loop_destroy_source <- x11_io_error_exit_handler) whenever
    # its X connection dies: each deploy that restarted Xwayland and the compositor-first shutdown on DESK
    # 2026-11-16 (4 core dumps that day; the respawn mid-shutdown left an unkillable wireplumber). Only the
    # main pipewire process loads it; lost: the XBell sound for X11 clients.
    # The stock pipewire.conf loads it only under `condition = [ { module.x11.bell = !false } ]` (AINF-552).
    extraConfig.pipewire."99-no-x11-bell" = lib.mkIf (systemSettings.pipewireX11BellDisable or false) {
      "context.properties"."module.x11.bell" = false;
    };

    extraConfig.pipewire."98-rt-no-portal" = lib.mkIf rt rtArgs;
    extraConfig.pipewire-pulse."98-rt-no-portal" = lib.mkIf rt rtArgs;
    extraConfig.client."98-rt-no-portal" = lib.mkIf rt rtArgs;

    # Friendly labels for USB audio gear that reports a useless generic ident
    # (cheap mics almost all enumerate as "USB PnP Audio Device"). Without this
    # they are indistinguishable from each other in Discord/pavucontrol.
    #
    # Matching is on the ALSA card name, i.e. keyed to the HARDWARE, not to a
    # machine: plug the same mic into any profile with audio and it gets the
    # right label. The rule is inert when the card is absent, which is why the
    # map lives in lib/defaults.nix for every host instead of being enabled
    # per-profile.
    #
    # NOTE: the props are applied to every node on the matched card, so only use
    # this for single-purpose devices (a mic, a headset) — labelling a
    # multi-channel interface this way would name all of its nodes identically.
    # WirePlumber loads module-rt too (its own wireplumber.conf); whether its context reads module.rt.args is not verified
    # here — after the reboot the rlimit path (1) covers it either way.
    wireplumber.extraConfig = lib.optionalAttrs rt { "98-rt-no-portal" = rtArgs; } // lib.optionalAttrs (renames != { }) {
      "51-audio-device-names" = {
        "monitor.alsa.rules" = lib.mapAttrsToList (card: friendly: {
          matches = [ { "api.alsa.card.name" = card; } ];
          actions.update-props = {
            "device.description" = friendly;
            "device.nick" = friendly;
            "node.description" = friendly;
            "node.nick" = friendly;
          };
        }) renames;
      };
    };

    # Mic noise suppression: high-pass -> RNNoise -> virtual "clean" source.
    #
    # Aimed at STEADY noise (fans, PC/NAS hum), which is what RNNoise was
    # trained on. It does little for impulsive noise like keyboard or chair
    # knocks. The high-pass runs first because roughly half the noise energy on
    # a desk mic sits below 250 Hz, and stripping it before RNNoise leaves the
    # network a cleaner problem than it would otherwise get.
    #
    # `target.object` pins the capture side to a specific hardware source. That
    # matters: without it the chain would bind to the DEFAULT source, and once
    # the clean source is itself the default, it would capture its own output.
    #
    # Rate is pinned to 48 kHz because RNNoise only operates there; letting the
    # graph negotiate another rate silently degrades the model.
    #
    # Unlike audioDeviceRenames this is NOT a global default. A rename is inert
    # without its hardware, but a filter chain whose target is absent still
    # publishes a virtual source that produces silence — worse to debug than a
    # missing one. So each profile opts in.
    extraConfig.pipewire."99-mic-noise-suppression" = lib.mkIf (mic != null) ({
        "context.modules" = [
          {
            name = "libpipewire-module-filter-chain";
            args = {
              "node.description" = mic.description;
              "media.name" = mic.description;
              "filter.graph" = {
                nodes = [
                  {
                    type = "builtin";
                    name = "hp";
                    label = "bq_highpass";
                    control = {
                      "Freq" = mic.highPassHz or 90;
                      "Q" = 0.707;
                    };
                  }
                  {
                    type = "ladspa";
                    name = "rn";
                    plugin = "${pkgs.rnnoise-plugin}/lib/ladspa/librnnoise_ladspa.so";
                    label = "noise_suppressor_mono";
                    control = {
                      # Higher = more aggressive gating of non-speech.
                      "VAD Threshold (%)" = mic.vadThreshold or 50.0;
                      # Keeps the gate open briefly so word endings survive.
                      "VAD Grace Period (ms)" = 200;
                      "Retroactive VAD Grace (ms)" = 0;
                    };
                  }
                ];
                links = [ { output = "hp:Out"; input = "rn:Input"; } ];
              };
              "capture.props" = {
                "node.name" = "${mic.nodeName}.capture";
                "node.passive" = true;
                "target.object" = mic.target;
                "audio.rate" = 48000;
              };
              "playback.props" = {
                "node.name" = mic.nodeName;
                "media.class" = "Audio/Source";
                "audio.rate" = 48000;
              };
            };
          }
        ];
      });
  };
}
