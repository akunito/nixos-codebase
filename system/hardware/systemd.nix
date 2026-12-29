{ lib, systemSettings, ... }:

{
  services.journald.settings.Journal = {
    SystemMaxUse = systemSettings.journaldMaxUse;
    MaxRetentionSec = systemSettings.journaldMaxRetentionSec;
    Compress = systemSettings.journaldCompress;
    RateLimitBurst = 500;
    RateLimitIntervalSec = "30s";
  } // lib.optionalAttrs (systemSettings.journaldKeepFree != null) { SystemKeepFree = systemSettings.journaldKeepFree; }
    // lib.optionalAttrs (systemSettings.journaldMaxFileSec != null) { MaxFileSec = systemSettings.journaldMaxFileSec; };
  systemd.coredump.settings.Coredump.MaxUse = lib.mkIf (systemSettings.coredumpMaxUse != null) systemSettings.coredumpMaxUse;
  systemd.coredump.settings.Coredump.Storage = lib.mkIf (systemSettings.coredumpStorageNone or false) "none";
}
