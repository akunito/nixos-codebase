# Cloudflare Access JWT verifier for nginx auth_request (2026-12-08). Public vhosts published through the
# remotely-managed tunnel (nginxLocalServices.<name>.cfAccessPublic, nginx-local.nix) ask it about every request, so
# the origin stays closed even if the Access application in the dashboard is deleted or set to Bypass/Everyone.
# One instance = ONE Access application: it accepts only tokens whose aud contains cfAccessVerifyAud.
# Script + offline tests: ./cf-access-verify/ (the tests run in this build: a failing test fails the deploy).
{ lib, pkgs, systemSettings, ... }:
let
  cfg = systemSettings;
  port = cfg.cfAccessVerifyPort or 3020;
  team = cfg.cfAccessVerifyTeam or "";
  aud = cfg.cfAccessVerifyAud or "";
  users = cfg.cfAccessVerifyUsers or { };
  py = pkgs.python3.withPackages (ps: [ ps.pyjwt ps.cryptography ]);
  verifier = pkgs.runCommand "cf-access-verify" { nativeBuildInputs = [ py ]; } ''
    mkdir -p $out work
    cp ${./cf-access-verify/verify.py} work/verify.py
    cp ${./cf-access-verify/test_verify.py} work/test_verify.py
    python3 -I work/test_verify.py
    install -m 0444 work/verify.py $out/verify.py
  '';
in
{
  assertions = [
    { assertion = lib.elem port (cfg.firewallLoopbackNginxOnlyPorts or [ ]);
      message = "cfAccessVerifyEnable: port ${toString port} must be in firewallLoopbackNginxOnlyPorts (only nginx asks it)"; }
    { assertion = builtins.match "[a-z0-9][a-z0-9-]*" team != null;
      message = "cfAccessVerifyTeam must be the <team> of <team>.cloudflareaccess.com"; }
  ];
  # Not an assertion: an unfilled secret must not block every other VPS change. The unit refuses to start instead
  # (verify.py), nginx then answers 500 on the public vhost: closed either way.
  warnings = lib.optional (aud == "" || users == { })
    "cfAccessVerifyEnable: cfAccessVerifyAud or cfAccessVerifyUsers is empty, cf-access-verify will refuse to start and the public vhosts answer 500";

  # The AUD tag and the email are not credentials, but they stay out of the world-readable store (secret-files.nix).
  homelab.secretFiles."cf-access-verify.json" = { text = builtins.toJSON { inherit aud users; }; mode = "0400"; };

  systemd.services.cf-access-verify = {
    description = "Cloudflare Access JWT verifier for nginx auth_request";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    # A missing /etc/secrets file fails LoadCredential before exec: stop after 10 tries instead of looping all day.
    startLimitIntervalSec = 300;
    startLimitBurst = 10;
    environment = {
      CFV_TEAM = team;
      CFV_PORT = toString port;
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      PYTHONSAFEPATH = "1";
    };
    serviceConfig = {
      ExecStart = "${py}/bin/python3 -I ${verifier}/verify.py";
      LoadCredential = "config:/etc/secrets/cf-access-verify.json";
      DynamicUser = true;
      UMask = "0077";
      Restart = "always";
      RestartSec = 5;
      RestartPreventExitStatus = 2; # config refused (empty AUD/users): stay down instead of a restart loop
      MemoryMax = "128M";
      TasksMax = 64;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
      # Egress only for the JWKS (https://<team>.cloudflareaccess.com), hence no IPAddressDeny.
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
    };
  };

  # DENY lines = a request reached the public origin with a missing or invalid Access token. "no-token" in bulk
  # means the Access application no longer covers the hostname. The unit being down (config refused = exit 2, no
  # restart; a missing credential file or a crash loop = start limit) alerts once per state change, not every run.
  # Root timer on purpose (the DynamicUser cannot read infra-notify's bot token).
  # infra-notify sends parse_mode=HTML: the path in a DENY line is attacker-chosen, so it is escaped here as well as
  # restricted to [A-Za-z0-9/._~%-] by verify.py (Telegram answers 400 on a stray < and `|| true` would hide it).
  systemd.services.cf-access-verify-denied-alert = {
    description = "Telegram alert when cf-access-verify denied requests or is down";
    serviceConfig = { Type = "oneshot"; StateDirectory = "cf-access-verify-alert"; };
    path = [ pkgs.systemd pkgs.gnugrep pkgs.gnused pkgs.coreutils ];
    script = ''
      D=/var/lib/cf-access-verify-alert
      C=$D/cursor
      notify() { /run/current-system/sw/bin/infra-notify send "$1" >/dev/null 2>&1 && return 0; echo "infra-notify failed"; return 1; }
      esc() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

      st=$(systemctl is-active cf-access-verify.service || true)
      [ "$st" = active ] || st="down:$st/$(systemctl show -p Result --value cf-access-verify.service)"
      prev=$(cat "$D/state" 2>/dev/null || echo active)
      if [ "$st" != "$prev" ]; then
        # State is saved only after a successful send, so a failed Telegram call retries on the next run.
        if [ "$st" = active ]; then msg="✅ cf-access-verify is running again (was $(printf '%s' "$prev" | esc))"
        else msg="🚨 cf-access-verify is NOT running ($(printf '%s' "$st" | esc)): the public Access origin answers 500 — journalctl -u cf-access-verify"; fi
        if notify "$msg"; then printf '%s\n' "$st" > "$D/state"; fi
      fi

      # journalctl refuses --since together with --cursor-file: start at the tail once, then read from the cursor.
      [ -e "$C" ] || journalctl -u cf-access-verify.service -n 0 --cursor-file="$C" >/dev/null
      out=$(journalctl -u cf-access-verify.service --cursor-file="$C" -o cat --no-pager) || { echo "journalctl failed"; exit 1; }
      lines=$(printf '%s\n' "$out" | grep -E '^(DENY |config refused|no JWKS)' || true)
      [ -n "$lines" ] || exit 0
      n=$(printf '%s\n' "$lines" | wc -l)
      notify "🚨 cf-access-verify: $n denial/config line(s) on the public Access origin — $(printf '%s\n' "$lines" | tail -1 | cut -c1-120 | esc)"
    '';
  };
  systemd.timers.cf-access-verify-denied-alert = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "*:0/15"; Persistent = false; };
  };
}
