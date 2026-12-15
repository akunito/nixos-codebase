# bt-audio-default (Diego 2026-12-07): a Bluetooth headset that connects becomes DESK's default sink and source; on
# disconnect the previous defaults come back. Why a unit and not a WirePlumber priority rule: scripts/bt-audio-default.sh.
# Flag btAudioAutoDefaultEnable (+ btAudioFallbackSink/Source).
{ pkgs, lib, systemSettings, ... }:
let
  script = pkgs.writeShellScript "bt-audio-default" (''
    export PATH=${lib.makeBinPath [ pkgs.pulseaudio pkgs.pipewire pkgs.coreutils pkgs.gnused pkgs.gawk pkgs.gnugrep ]}:$PATH
  '' + builtins.readFile ./scripts/bt-audio-default.sh);
in
lib.mkIf (systemSettings.btAudioAutoDefaultEnable or false) {
  systemd.user.services.bt-audio-default = {
    Unit = {
      Description = "bt-audio-default: a connected Bluetooth headset is the default sink + source; the previous ones come back";
      BindsTo = [ "sway-session.target" ];
      After = [ "sway-session.target" "pipewire.service" "wireplumber.service" ];
      StartLimitIntervalSec = 0;  # the script waits for the server itself; a crash is retried every RestartSec, never given up
    };
    Service = {
      ExecStart = "${script}";
      Environment = [
        "BT_FALLBACK_SINK=${systemSettings.btAudioFallbackSink or ""}"
        "BT_FALLBACK_SOURCE=${systemSettings.btAudioFallbackSource or ""}"
      ];
      Restart = "always";
      RestartSec = 5;
    };
    Install.WantedBy = [ "sway-session.target" ];
  };
}
