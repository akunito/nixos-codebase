# Secret files rendered OUTSIDE the Nix store (AINF-503, 2026-10-23).
#
# Measured gotcha: `environment.etc.<x>.text` and every value inside
# `services.<x>.config/settings` land in /nix/store with mode 0444 for every uid,
# so the 0440 copy under /etc/secrets was decorative (20 files on the VPS: all DB
# passwords, redis, smtp2go SASL, Telegram bot tokens, restic repo passwords,
# Grafana OAuth secret, plus Vaultwarden's env with the admin token).
#
# Modules declare `homelab.secretFiles.<name>` instead. install.sh evaluates the
# option with `nix eval --json` (plain stdout, no store path is created for a
# string) and pipes it into scripts/render-secret-files.py, which writes
# /etc/secrets/<name> with the declared owner/mode BEFORE nixos-rebuild runs.
# `generate = N` makes the renderer create an N-byte random secret once (kept on
# later runs) instead of taking `text` — for credentials that only exist on the host.
{ lib, config, ... }:
let
  fileType = lib.types.submodule {
    options = {
      text = lib.mkOption { type = lib.types.str; default = ""; };
      generate = lib.mkOption { type = lib.types.int; default = 0; };
      mode = lib.mkOption { type = lib.types.str; default = "0400"; };
      user = lib.mkOption { type = lib.types.str; default = "root"; };
      group = lib.mkOption { type = lib.types.str; default = "root"; };
    };
  };
in
{
  options.homelab.secretFiles = lib.mkOption {
    type = lib.types.attrsOf fileType;
    default = { };
    description = "Files install.sh renders into /etc/secrets on the target; never in the store.";
  };

  config = {
    # 0711 = traversal without listing: postgres/mysql/grafana/cloudflared open their
    # 0440/0600 files by name, no other uid can enumerate what exists (AINF-499).
    # 0700 would break those readers. initrd/ holds only root's host key.
    system.activationScripts.secretsPermissions = {
      text = ''
        if [ -d /etc/secrets ]; then
          chmod 711 /etc/secrets
        fi
        if [ -d /etc/secrets/initrd ]; then
          chmod 700 /etc/secrets/initrd
        fi
      '';
      deps = [ "etc" ];
    };

    assertions = [
      {
        assertion = !(lib.any (n: lib.hasPrefix "secrets/" n) (lib.attrNames config.environment.etc));
        message = "environment.etc carries a /etc/secrets file: it would land world-readable in /nix/store. Declare it in homelab.secretFiles (system/security/secret-files.nix).";
      }
    ];
  };
}
