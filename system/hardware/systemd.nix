{ lib, systemSettings, ... }:

{
  # Journald limits - prevent disk thrashing and limit log size
  # 26.11: services.journald.extraConfig removed (hard eval error); settings.Journal is the structured journald.conf.
  services.journald.settings.Journal = {
    SystemMaxUse = systemSettings.journaldMaxUse;
    MaxRetentionSec = systemSettings.journaldMaxRetentionSec;
    Compress = systemSettings.journaldCompress;
    RateLimitBurst = 500;
    RateLimitIntervalSec = "30s";
  } // lib.optionalAttrs (systemSettings.journaldKeepFree != null) { SystemKeepFree = systemSettings.journaldKeepFree; }
    // lib.optionalAttrs (systemSettings.journaldMaxFileSec != null) { MaxFileSec = systemSettings.journaldMaxFileSec; };
  # 26.05: systemd.coredump.extraConfig removed (hard eval error); settings.Coredump is the structured coredump.conf.
  systemd.coredump.settings.Coredump.MaxUse = lib.mkIf (systemSettings.coredumpMaxUse != null) systemSettings.coredumpMaxUse;
  # The ProcessSizeMax/ExternalSizeMax cap (lib/flake-base.nix, AINF-605) stays: it bounds the processing that still runs for the journal backtrace.
  systemd.coredump.settings.Coredump.Storage = lib.mkIf (systemSettings.coredumpStorageNone or false) "none";
}
