{ pkgs, lib, systemSettings, ... }:
let
  script = pkgs.writeShellScript "bt-audio-default" (''
    export PATH=${lib.makeBinPath [ pkgs.pulseaudio pkgs.pipewire pkgs.coreutils pkgs.gnused pkgs.gawk pkgs.gnugrep pkgs.bluez pkgs.systemd ]}:$PATH
  '' + builtins.readFile ./scripts/bt-audio-default.sh);
in
lib.mkIf (systemSettings.btAudioAutoDefaultEnable or false) {
  systemd.user.services.bt-audio-default = {
    Unit = {
      Description = "bt-audio-default: a connected Bluetooth headset is the default sink + source; the previous ones come back";
      Requisite = [ "sway-session.target" ];
      PartOf = [ "sway-session.target" ];
      After = [ "sway-session.target" "pipewire.service" "wireplumber.service" ];
      StartLimitIntervalSec = 0;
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
