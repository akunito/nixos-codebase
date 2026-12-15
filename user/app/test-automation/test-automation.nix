# Test automation tools diego-notify, realme-check, test-host (AINF-703; Diego's rule 2026-12-14: tests are automated, never asked of him)
#   diego-notify [--urgent] TITLE BODY   desktop notification on DESK + Telegram (infra-bot relay), from any machine
#   realme-check [--purpose TEXT] …      is the Realme ready for an automated test; tells Diego when it is not
#   test-host status|pick|lease|release  which of DESK / LAPTOP_X13 / DESK_A / DESK_A_DEV runs the tests now; leases on the VPS
# Recipes per app kind and the measured facts: docs/akunito/infrastructure/services/test-automation.md.
# Tests: scripts/tests/test-automation-test.sh (stubs for ssh/adb/curl/notify-send/tailscale).
# Flag: userSettings.testAutomationToolsEnable (DESK, LAPTOP_X13).
{ lib, pkgs, systemSettings, userSettings, ... }:
let
  self = systemSettings.envProfile or "unknown";
  relay = systemSettings.infraBotUrl or "";
  u = userSettings.username;
  # Data, not a host check: the machines tests may run on. BLOCKED = why a host cannot be one today (shown by status).
  # DESK_A (AINF-714): akunito logs in over ssh with keys (DESK_A-config extraLoginUsers.sshKeys). Aga's daily Plasma
  # desktop: no Brave (Zen), no docker, no Sway session (the `desktop` need requires one), no Realme, so only `gpu`
  # (RX 9060 XT; the probe refuses it while Aga games). hostname: the box may run DESK_A_DEV instead. onlyNeeds: never
  # probed nor picked without a matching --need (each probe = an akunito login = a gamesaves NAS sync, test-host.sh).
  # DESK_A_DEV = the same box booted from its own drive (docs/akunito/infrastructure/desk-a-dev-install.md). Its own
  # tailnet node, so `offline` whenever the box runs Aga's OS; hostname = the probe must answer as nixosakudev, or the
  # host is `other-os` and never tested on. Install day: ssh + ip = its tailnet IP, blocked = "".
  hosts = userSettings.testAutomationHosts or [
    { name = "DESK"; ssh = "${u}@100.64.0.5"; ip = "100.64.0.5"; caps = "web,android,desktop,gpu"; blocked = ""; }
    { name = "LAPTOP_X13"; ssh = "${u}@100.64.0.8"; ip = "100.64.0.8"; caps = "web,desktop"; blocked = ""; }
    { name = "DESK_A"; ssh = "${u}@100.64.0.11"; ip = "100.64.0.11"; caps = "gpu"; blocked = ""; hostname = "nixosagadesk"; onlyNeeds = true; }
    { name = "DESK_A_DEV"; ssh = ""; ip = ""; caps = "web,desktop,gpu"; hostname = "nixosakudev";
      blocked = "not installed (dev drive not fitted; docs/akunito/infrastructure/desk-a-dev-install.md)"; }
  ];
  # no single quote in any field (bash parses quotes inside "${X:=…}" and the default below would not parse) and no `|`
  # (the field separator: a `|` in a reason would shift the hostname field and make the host other-os for ever)
  hostsSpec = assert lib.all (h: let all = lib.concatStrings [ h.name h.ssh h.ip h.caps h.blocked (h.hostname or "") ]; in !(lib.hasInfix "'" all) && !(lib.hasInfix "|" all) && lib.isBool (h.onlyNeeds or false)) hosts;
    lib.concatMapStringsSep "\n" (h: "${h.name}|${h.ssh}|${h.ip}|${h.caps}|${h.blocked}|${h.hostname or ""}|${lib.optionalString (h.onlyNeeds or false) "1"}") hosts;

  env = ''
    : "''${TA_SELF:=${self}}"
    : "''${RC_HOST_PROFILE:=DESK}"
    : "''${RC_SERIAL:=603a358f}"
  '';

  diegoNotify = pkgs.writeShellApplication {
    name = "diego-notify";
    runtimeInputs = with pkgs; [ coreutils curl jq gnused gawk findutils openssh libnotify hostname ];
    text = env + ''
      : "''${DN_DESKTOP_PROFILE:=DESK}"
      : "''${DN_DESKTOP_SSH:=${u}@100.64.0.5}"
      : "''${DN_RELAY_URL:=${relay}}"
    '' + builtins.readFile ./diego-notify.sh;
  };

  # adb deliberately NOT in runtimeInputs (see realme-check.sh: a client of another version restarts the server)
  realmeCheck = pkgs.writeShellApplication {
    name = "realme-check";
    runtimeInputs = with pkgs; [ coreutils gawk gnugrep util-linux procps diegoNotify ];
    text = env + builtins.readFile ./realme-check.sh;
  };

  testHost = pkgs.writeShellApplication {
    name = "test-host";
    # tailscale from PATH (the system's, same version as tailscaled); missing = reachability by ssh only
    runtimeInputs = with pkgs; [ coreutils gawk gnused gnugrep jq openssh procps ];
    text = env + ''
      : "''${TH_HOSTS:=${hostsSpec}}"
      : "''${TH_LEASE_SSH:=${u}@100.64.0.6}"
      : "''${TH_LEASE_PORT:=56777}"
      : "''${TH_PROBE:=${./test-host-probe.sh}}"
      : "''${TH_LEASES:=${./test-host-leases.sh}}"
    '' + builtins.readFile ./test-host.sh;
  };
in
{
  home.packages = [ diegoNotify realmeCheck testHost ];
}
