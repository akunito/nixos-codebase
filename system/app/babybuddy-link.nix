# Baby Buddy "Login with Pocket ID" link service for our Android build (AINF-572).
# Design + Opus audits: docs/akunito/plans/babybuddy-pocketid-app-login.md. Flag: babybuddyLinkEnable (VPS_PROD).
#
# The service runs as DynamicUser `babybuddy-link`; peer auth maps that OS user to the PG role of the same name, which
# pg_hba lets into the babybuddy database only (postgresqlServerLocalAuthPrepend in the profile — the catch-all
# `local all all peer` would admit it everywhere). Its only grant there: EXECUTE public.akunito_rotate_device_token
# (text), SECURITY DEFINER owned by `babybuddy` (owner of every table) with the device accounts hard-coded. It still
# has what PUBLIC has (catalogs, TEMP), no table privileges — unlike `babybuddy`, which could UPDATE auth_user.
{ config, lib, pkgs, systemSettings, ... }:
let
  port = 3016;
  origin = "https://babybuddy.${systemSettings.wildcardLocal or "local.example.com"}";
  # Pocket ID username (tinyauth Remote-User) -> Baby Buddy device account
  accounts = systemSettings.babybuddyLinkAccounts or { };
  devices = lib.concatMapStringsSep ", " (a: "'${a}'") (lib.attrValues accounts);
  pg = config.services.postgresql.package;
  setupSql = pkgs.writeText "babybuddy-link-setup.sql" ''
    \set ON_ERROR_STOP 1
    DO $$ BEGIN
      IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'babybuddy-link') THEN
        CREATE ROLE "babybuddy-link" LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;
      END IF;
    END $$;
    -- 40 lowercase hex like DRF's binascii.hexlify(os.urandom(20)); gen_random_uuid() uses pg_strong_random.
    CREATE OR REPLACE FUNCTION public.akunito_rotate_device_token(p_username text) RETURNS text
      LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $f$
    DECLARE uid integer; k text;
    BEGIN
      IF p_username NOT IN (${devices}) THEN RAISE EXCEPTION 'not a device account'; END IF;
      SELECT u.id INTO uid FROM public.auth_user u JOIN public.babybuddy_settings s ON s.user_id = u.id
        WHERE u.username = p_username AND u.is_active AND NOT u.is_superuser AND NOT u.is_staff
          AND (s.access_expires IS NULL OR s.access_expires > now());
      IF uid IS NULL THEN RAISE EXCEPTION 'account unavailable'; END IF;
      k := left(encode(sha256(convert_to(gen_random_uuid()::text || gen_random_uuid()::text, 'UTF8')), 'hex'), 40);
      DELETE FROM public.authtoken_token WHERE user_id = uid;
      INSERT INTO public.authtoken_token (key, created, user_id) VALUES (k, now(), uid);
      RETURN k;
    END $f$;
    ALTER FUNCTION public.akunito_rotate_device_token(text) OWNER TO babybuddy;
    REVOKE ALL ON FUNCTION public.akunito_rotate_device_token(text) FROM PUBLIC;
    GRANT EXECUTE ON FUNCTION public.akunito_rotate_device_token(text) TO "babybuddy-link";
  '';
in
{
  assertions = [
    { assertion = accounts != { } && lib.all (a: builtins.match "[a-z0-9-]+" a != null) (lib.attrValues accounts);
      message = "babybuddyLinkAccounts must map Pocket ID usernames to device accounts matching [a-z0-9-]+"; }
  ];

  systemd.services.babybuddy-link-db = {
    description = "Baby Buddy link service: PG role + token rotation function (AINF-572)";
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "postgres";
      # -1: one transaction, so the function is never visible with PUBLIC's default EXECUTE before the REVOKE.
      ExecStart = "${pg}/bin/psql -X -q -1 -d babybuddy -f ${setupSql}";
    };
  };

  systemd.services.babybuddy-link = {
    description = "Baby Buddy login-with-Pocket-ID link service (AINF-572)";
    after = [ "babybuddy-link-db.service" ];
    requires = [ "babybuddy-link-db.service" ];
    wantedBy = [ "multi-user.target" ];
    environment = {
      BB_ORIGIN = origin;
      BB_ACCOUNTS = builtins.toJSON accounts;
      BB_APP_PACKAGE = "com.akunito.babybuddy";
      BB_PSQL = "${pg}/bin/psql";
      BB_PORT = toString port;
      PYTHONSAFEPATH = "1";
    };
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./babybuddy-link/link.py}";
      DynamicUser = true; # User = unit name = PG role babybuddy-link (peer)
      Restart = "on-failure";
      RestartSec = 5;
      MemoryMax = "128M";
      TasksMax = 32;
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
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" "~@privileged" ];
      RestrictAddressFamilies = [ "AF_INET" "AF_UNIX" ];
      IPAddressAllow = [ "localhost" ];
      IPAddressDeny = [ "any" ];
    };
  };
}
