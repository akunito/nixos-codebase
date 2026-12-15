# Off-host copy of the journal (AINF-498, 2026-11-04, Opus-audited).
# Sender (journalUploadEnable, VPS): systemd-journal-upload pushes to journalUploadUrl and keeps
# its cursor in /var/lib/systemd/journal-upload/state, so the receiver (NAS) sleeping for hours only
# delays it — the VPS keeps 30 days locally. Threat model: root on the sender can stop the upload but
# cannot erase what the receiver already holds. Plain http: the path is the tailnet (WireGuard).
# Receiver (journalRemoteEnable, NAS): systemd-journal-remote on journalRemotePort; the Headscale ACL
# decides who may reach it (VPS_PROD@ → TrueNAS@:19532).
{ lib, systemSettings, ... }:
let
  s = systemSettings;
in
lib.mkMerge [
  (lib.mkIf (s.journalUploadEnable or false) {
    services.journald.upload = {
      enable = true;
      settings.Upload.URL = s.journalUploadUrl;
      # zstd uploads were intermittently rejected by the NAS receiver (journal-remote debug 2026-11-05:
      # "ZSTD decoded less data than indicated, probably corrupted stream" → 400 → "Empty reply",
      # ~26 uploader restarts/h, 2 of 46 batches). Tailnet-only, small volume: send uncompressed.
      settings.Upload.Compression = "no"; # boolean: "none" is not a valid algorithm (journal-upload: "not supported, ignoring")
    };
  })
  (lib.mkIf (s.journalRemoteEnable or false) {
    services.journald.remote = {
      enable = true;
      # 26.11: `listen` removed (systemd built without GnuTLS, journal-remote is http-only now); plain http was already the choice.
      port = s.journalRemotePort or 19532;
      settings.Remote = {
        SplitMode = "host";
        MaxUse = s.journalRemoteMaxUse or "20G";
      };
    };
  })
]
