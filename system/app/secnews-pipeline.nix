# secnews pipeline runner (AINF-533) — scripts/secnews/secnews.py on a timer
#
# DESK/X13 (secnewsPipelineEnable): user timer, daily; takes the per-day lock on the VPS first so only
# one workstation runs; inventory of itself + VPS + NAS over the forced key; critical items (exploited,
# or CVSS >= 9 outside the kernel) go to Telegram through the infra-bot relay; full report in
# ~/.local/state/secnews/runs/<day>/report.md. AI stages: Sonnet triage, then Opus plan + audit + Plane
# ticket per new high/critical finding (plan: docs/akunito/plans/security-news-pipeline.md).
# VPS (secnewsFallbackEnable): AI-free cover for days when no workstation ran (holidays) — runs in the
# afternoon only if today's lock is missing, with the VPS's own inventory.

{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  pipeline = systemSettings.secnewsPipelineEnable or false;
  fallback = systemSettings.secnewsFallbackEnable or false;
  user = userSettings.username;
  pkg = pkgs.runCommand "secnews" { } ''
    install -Dm755 ${../../scripts/secnews/secnews.py} $out/libexec/secnews.py
    mkdir -p $out/bin
    cat > $out/bin/secnews <<EOF
    #!${pkgs.runtimeShell}
    # claude is a Home Manager package (~/.nix-profile/bin, not in a user unit's PATH): without it the triage
    # fell back to the no-AI rule on every timer run (X13 2026-11-08, "No such file or directory: 'claude'").
    # That path is the claude-sync wrapper; secnews sets its own CLAUDE_CONFIG_DIR, so the wrapper execs the
    # real binary with no hub pull/lease (it still mkdirs its state dirs). git is also only in ~/.nix-profile:
    # before this the Opus plan stage (git worktree) never ran from the timer either.
    export PATH=/run/current-system/sw/bin:${lib.makeBinPath [ pkgs.openssh pkgs.coreutils ]}:/etc/profiles/per-user/${user}/bin:\$HOME/.nix-profile/bin:\$PATH
    exec ${pkgs.python3}/bin/python3 -I $out/libexec/secnews.py "\$@"
    EOF
    chmod +x $out/bin/secnews
  '';
in
lib.mkMerge [
  (lib.mkIf (pipeline || fallback) { environment.systemPackages = [ pkg ]; })

  (lib.mkIf pipeline {
    # The timer runs BatchMode without an agent: an unknown host key = "Host key verification failed"
    # (X13 → NAS on 2026-11-05). Pin the targets' keys instead of relying on each known_hosts.
    programs.ssh.knownHosts = lib.mapAttrs' (ip: key: lib.nameValuePair "secnews-${ip}" { hostNames = [ ip ]; publicKey = key; })
      (systemSettings.secnewsKnownHosts or { });
    systemd.user.services.secnews = {
      description = "Security news pipeline (AINF-533): inventory × CVE/KEV, critical items to Telegram";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkg}/bin/secnews --claim --notify";
        Nice = 10;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "60min"; # alert first, then at most ~15 min of Opus planning (+ the call in flight)
        # The Persistent timer fires on resume/login before Wi-Fi is up: retry instead of losing the day.
        Restart = "on-failure";
        RestartSec = "10min";
      };
      # /etc/systemd/user units run in EVERY user manager: on 2026-12-14 sddm's (uid 175) ran secnews with no key
      # (/var/lib/sddm/.ssh/secnews_ed25519), a partial inventory and sent=3 to Telegram (AINF-707). Owner only.
      unitConfig = { StartLimitIntervalSec = "2h"; StartLimitBurst = 6; ConditionUser = user; };
    };
    systemd.user.timers.secnews = {
      unitConfig.ConditionUser = user;
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = "*-*-* 08:30"; Persistent = true; RandomizedDelaySec = "10min"; };
    };
  })

  (lib.mkIf fallback {
    systemd.services.secnews-fallback = {
      description = "Security news AI-free fallback (AINF-533): only if no workstation ran today";
      after = [ "network-online.target" "tailscaled.service" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = user; # the claim dir /var/lib/secnews/runs is akunito 0700
        ExecStart = "${pkg}/bin/secnews --fallback --notify";
        Nice = 10;
        TimeoutStartSec = "30min";
        Restart = "on-failure";
        RestartSec = "10min";
      };
      unitConfig = { StartLimitIntervalSec = "2h"; StartLimitBurst = 6; };
    };
    systemd.timers.secnews-fallback = {
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = "*-*-* 15:00"; Persistent = true; };
    };
  })
]
