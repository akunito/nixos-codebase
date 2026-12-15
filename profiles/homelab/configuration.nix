{ userSettings, systemSettings, lib, ... }:

{
  imports = [ ./base.nix
              ( import ../../system/security/sshd.nix {
                authorizedKeys = systemSettings.authorizedKeys; # SSH keys
                inherit userSettings;
                inherit systemSettings;
                inherit lib; })
            ]
            # On-demand llama.cpp backend (NAS_PROD: the RTX 3090 presets). Same module as DESK.
            ++ lib.optional (systemSettings.llamaServerEnable or false) ../../system/app/llama-server.nix
            ++ lib.optional (systemSettings.aiPresetsEnable or false) ../../system/app/ai-presets.nix
            ++ lib.optional (systemSettings.whisperSubsEnable or false) ../../system/app/whisper-subs.nix   # on-demand Whisper subtitles on the 3090
            ++ lib.optional (systemSettings.resticRestServerEnable or false) ../../system/app/restic-rest-server.nix; # AINF-629 append-only workstation backups over the tailnet
}
