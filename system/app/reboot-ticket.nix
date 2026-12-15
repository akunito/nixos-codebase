# reboot-ticket (AINF-637 phase 5, docs/akunito/plans/lock-rollout.md §5): "when the NAS or the VPS needs a reboot,
# I get a Telegram notification and a Plane ticket with a due date" (Diego, 2026-12-02); he reboots them himself.
# Nodes publish nixos_reboot_state (scripts/reboot-signal.sh via host-health, flag rebootNoticeEnable); this reconciler
# on the VPS reads its Prometheus every 30 min and keeps one AINF ticket per node and need (scripts/reboot-ticket.py).
# DynamicUser: the container loopback block (profiles/vps/base.nix nixos-fw-ctr-lo) refuses only the docker uid, so
# 127.0.0.1:9090 answers it. Plane credentials (/etc/secrets/claude-mcp.env, akunito 0400) through LoadCredential;
# Telegram through the infra-bot relay's POST /deploy (any tailnet peer, the VPS included): no token in this unit.
{ lib, pkgs, systemSettings, ... }:

let
  s = systemSettings;
  checklists = pkgs.writeText "reboot-ticket-checklists.json" (builtins.toJSON (s.rebootTicketChecklists or { }));
  args = lib.escapeShellArgs [
    "--profiles" (lib.concatStringsSep "," (s.rebootTicketProfiles or [ ]))
    "--hold" (toString ((s.rebootTicketHoldHours or 1) * 3600))
    "--due-days" (toString (s.rebootTicketDueDays or 7))
    "--relay" "${s.infraBotUrl or "http://100.64.0.6:8765"}/deploy"
    "--checklists" "${checklists}"
  ];
in
lib.mkIf (s.rebootTicketEnable or false) {
  systemd.services.reboot-ticket = {
    description = "AINF-637: reboot required on a server -> one Plane ticket with a due date + one Telegram line";
    after = [ "network-online.target" "tailscaled.service" "prometheus.service" ];
    wants = [ "network-online.target" ];
    environment.TZ = s.timezone or "Europe/Warsaw"; # due dates and "overdue" are local days
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      StateDirectory = "reboot-ticket";
      LoadCredential = [ "plane:/etc/secrets/claude-mcp.env" ];
      ExecStart = "${pkgs.python3}/bin/python3 -I ${../../scripts/reboot-ticket.py} ${args}";
      TimeoutStartSec = "5min";
      NoNewPrivileges = true;
      ProtectHome = true;
    };
  };
  systemd.timers.reboot-ticket = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*:07,37"; Persistent = true; };
  };
}
