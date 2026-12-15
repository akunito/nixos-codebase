# Baby Buddy daily digest + feed-gap alert (AINF-578 phase 6, plan docs/akunito/plans/babybuddy-fork-evolution.md).
# The fork's commands (`manage.py evolution_digest` / `evolution_feed_gap`) decide and write the text inside the
# container; babybuddy-notify (system/app/babybuddy-notify/) runs them with `docker exec` as akunito against the
# rootless daemon, parses strictly and posts PLAIN text (no parse_mode) with the Plane bot into the IRIN topic.
# sendMessage does not conflict with plane-bot's getUpdates poller; replies to these messages are read by nobody.
# Order: deploy the image with the commands FIRST, then turn the flags on; a rollback to an image without them means
# turning the flags off (the units would fail every run otherwise).
{ config, lib, pkgs, pkgs-unstable, systemSettings, userSettings, ... }:

let
  token = systemSettings.planeBotToken or "";
  chats = systemSettings.planeBotChats or { };
  irin = lib.filterAttrs (_: m: (m.IRIN or "") != "") chats;
  chat = lib.head (lib.attrNames irin ++ [ "" ]);
  thread = if chat == "" then "" else irin.${chat}.IRIN;
  digestOn = systemSettings.babybuddyDigestEnable or false;
  gapOn = systemSettings.babybuddyFeedGapAlertEnable or false;
  pkg = pkgs.callPackage ./babybuddy-notify/package.nix { };
  onFailure = lib.optional (systemSettings.notificationOnFailureEnable or false) "notify-failure@%n.service";
  base = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = [ pkgs-unstable.docker ]; # pkgs.docker is marked insecure on the pinned stable nixpkgs
    environment = {
      DOCKER_HOST = "unix:///run/user/1000/docker.sock"; # rootless daemon of akunito, lingering on VPS_PROD
      BB_CHAT = chat;
      BB_THREAD = thread;
      BB_CONTAINER = "babybuddy";
      PYTHONUNBUFFERED = "1";
    };
  };
  svc = extra: lib.recursiveUpdate base {
    serviceConfig = {
      Type = "oneshot";
      User = userSettings.username;
      EnvironmentFile = "/etc/secrets/babybuddy-notify.env";
      StateDirectory = "babybuddy-notify";
      # no ProtectHome: it would hide /run/user/1000 and the docker socket with it
    } // extra.serviceConfig;
    unitConfig = { OnFailure = onFailure; } // (extra.unitConfig or { });
    inherit (extra) description; # recursiveUpdate below takes only what is listed here (Opus audit: it was dropped)
  };
in
lib.mkIf (digestOn || gapOn) {
  assertions = [
    { assertion = token != ""; message = "babybuddy-notify: planeBotToken is empty (secrets)"; }
    # exactly one chat with a non-empty IRIN thread: an empty thread is dropped by tgcommon and posts to General
    { assertion = lib.length (lib.attrNames irin) == 1; message = "babybuddy-notify: planeBotChats must hold exactly one chat with an IRIN topic"; }
  ];

  homelab.secretFiles."babybuddy-notify.env" = {
    text = "TELEGRAM_BOT_TOKEN=${token}\n"; # the bot token only: plane-bot.env also holds every person's Plane token
    mode = "0400";
    user = "root"; # read by PID 1 for EnvironmentFile, before User= applies
  };

  environment.systemPackages = [ pkg ]; # `babybuddy-notify digest --dry-run` by hand (needs DOCKER_HOST and BB_*)

  systemd.services.babybuddy-digest = lib.mkIf digestOn (svc {
    description = "Baby Buddy daily digest to Telegram (IRIN)";
    serviceConfig = {
      ExecStart = "${pkg}/bin/babybuddy-notify digest";
      # retry every 10 min; after ~2 h the start limit is hit and the unit stays failed (SystemdServiceFailed + OnFailure).
      # A run is bounded by the script's 120 s docker exec timeout: 13 × (10 min + 2 min) < 6 h, so the limit is reached
      # even when every run times out (a 150 min window would never fill with slow runs: Opus audit 2026-11-23).
      Restart = "on-failure";
      RestartSec = "10min";
      RestartMode = "direct"; # OnFailure only when the start limit is hit, not per retried attempt (measured 2026-10-27)
      TimeoutStartSec = "5min";
    };
    unitConfig = { StartLimitIntervalSec = "6h"; StartLimitBurst = 13; };
  });
  systemd.timers.babybuddy-digest = lib.mkIf digestOn {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* ${systemSettings.babybuddyDigestTime or "08:00"}:00 Europe/Warsaw";
      Persistent = true; # a VPS down at 08:00 sends on boot; the state file keeps it to one message per day
    };
  };

  systemd.services.babybuddy-feed-gap = lib.mkIf gapOn (svc {
    description = "Baby Buddy feed-gap alert to Telegram (IRIN)";
    # exits 1 only on the 3rd failed run in a row (the unit fails once → OnFailure + SystemdServiceFailed), then counts
    # quietly until a run succeeds: a deploy or a long restart does not page every 10 minutes
    serviceConfig = { ExecStart = "${pkg}/bin/babybuddy-notify feedgap"; TimeoutStartSec = "5min"; };
  });
  systemd.timers.babybuddy-feed-gap = lib.mkIf gapOn {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*:0/10"; Persistent = false; };
  };
}
