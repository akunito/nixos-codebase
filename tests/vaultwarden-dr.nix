# VM test of the Vaultwarden DR path (AINF-511): VPS push -> NAS standby -> failback bundle. Run from the repo root:
#   nix build --impure -L -f tests/vaultwarden-dr.nix
let
  flake = builtins.getFlake "git+file://${toString ../.}";
  system = "x86_64-linux";
  pkgs = import flake.inputs.nixpkgs-stable { inherit system; };
  pkgs-unstable = import flake.inputs.nixpkgs { inherit system; };
  # Throwaway test keys, generated at build time.
  keys = pkgs.runCommand "vw-dr-test-keys" { nativeBuildInputs = [ pkgs.age pkgs.openssh ]; } ''
    mkdir $out; age-keygen -o $out/identity 2>/dev/null; age-keygen -y $out/identity | tr -d '\n' > $out/recipient
    ssh-keygen -q -t ed25519 -N "" -f $out/ssh
  '';
  recipient = builtins.readFile "${keys}/recipient";
  mkUser = pkgs.writeText "mkuser.sql" ''
    DO $$ DECLARE c text; v text; BEGIN
      SELECT string_agg(quote_ident(column_name), ','), string_agg(CASE
          WHEN column_name = 'uuid' THEN quote_literal('00000000-0000-4000-8000-000000000001')
          WHEN column_name = 'email' THEN quote_literal('a@b.test')
          WHEN column_name = 'client_kdf_iter' THEN '654321'
          WHEN data_type LIKE 'timestamp%' THEN 'now()' WHEN data_type = 'bytea' THEN quote_literal('\x00')
          WHEN data_type = 'boolean' THEN 'true' WHEN data_type IN ('integer','bigint') THEN '0'
          ELSE quote_literal('x') END, ',') INTO c, v
        FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'users'
          AND ((is_nullable = 'NO' AND column_default IS NULL) OR column_name = 'client_kdf_iter');
      EXECUTE 'INSERT INTO public.users (' || c || ') VALUES (' || v || ')';
    END $$;
  '';
  common = { networking.useDHCP = false; };
in
pkgs.testers.runNixOSTest {
  name = "vaultwarden-dr";
  node.specialArgs = { inherit pkgs-unstable; userSettings.username = "akunito"; };
  nodes.vps = { ... }: {
    imports = [ common ../system/app/vaultwarden-dr-push.nix ];
    _module.args.systemSettings = { vaultwardenDrPushEnable = true; vaultwardenDrRecipient = recipient; vaultwardenDrTarget = "akunito@nas"; };
    services.postgresql = { enable = true; package = pkgs.postgresql_17; ensureDatabases = [ "vaultwarden" ]; ensureUsers = [ { name = "vaultwarden"; ensureDBOwnership = true; } ]; };
    services.vaultwarden = { enable = true; dbBackend = "postgresql"; package = pkgs-unstable.vaultwarden; webVaultPackage = pkgs-unstable.vaultwarden.webvault;
      config = { DATABASE_URL = "postgresql://vaultwarden@%2Frun%2Fpostgresql/vaultwarden"; DOMAIN = "https://vault.test"; SIGNUPS_ALLOWED = true; ROCKET_PORT = 8222; }; };
    systemd.tmpfiles.rules = [ "d /var/lib/prometheus-node-exporter/textfile 0775 root wheel -" ];
    environment.systemPackages = [ pkgs.curl pkgs.rsync ];
  };
  nodes.nas = { ... }: {
    imports = [ common ../system/app/vaultwarden-standby.nix ];
    _module.args.systemSettings = { vaultwardenStandbyEnable = true; vaultwardenDomain = "vault.test"; vaultwardenStandbyLan = "192.168.1.0/24"; vaultwardenStandbyLanIp = "192.168.1.1"; vaultwardenStandbyProbeHost = "vault.local.test"; vaultwardenStandbyProbeIp = "127.0.0.1";
      vaultwardenStandbyPushKeys = [ "from=\"192.168.1.0/24,2001:db8:1::/64\" ${pkgs.lib.trim (builtins.readFile "${keys}/ssh.pub")}" ]; };
    users.users.akunito.isNormalUser = true;
    services.openssh.enable = true;
    environment.systemPackages = [ pkgs.curl pkgs.age pkgs.postgresql_17 ];
    virtualisation.memorySize = 2048;
  };
  testScript = ''
    start_all()
    vps.wait_for_unit("vaultwarden.service"); vps.wait_for_open_port(8222); nas.wait_for_unit("sshd.service")
    # 1.37 has no one-step register endpoint: fill every NOT NULL column generically.
    vps.succeed("runuser -u postgres -- psql -v ON_ERROR_STOP=1 -d vaultwarden -f ${mkUser}")
    vps.succeed("echo '{\"domain\":\"https://evil\"}' > /var/lib/vaultwarden/config.json; mkdir -p /var/lib/vaultwarden/attachments; echo hi > /var/lib/vaultwarden/attachments/x")
    vps.succeed("install -d -m700 /var/lib/vaultwarden-dr-push; install -m600 ${keys}/ssh /var/lib/vaultwarden-dr-push/id_ed25519")
    vps.succeed("systemctl start vaultwarden-dr-push.service")
    print(vps.succeed("journalctl -u vaultwarden-dr-push --no-pager; cat /var/lib/prometheus-node-exporter/textfile/vaultwarden_dr.prom; stat -c %a /var/lib/prometheus-node-exporter/textfile/vaultwarden_dr.prom"))
    nas.succeed("ls /var/lib/vaultwarden-dr/incoming/vault-*.tar.age")
    # The push key: no shell, no read-back, no overwrite, no delete. </dev/null: ssh would swallow the driver's backdoor shell.
    sshopt = "timeout 60 ssh -i /var/lib/vaultwarden-dr-push/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no"
    copy = nas.succeed("ls /var/lib/vaultwarden-dr/incoming").strip()
    digest = nas.succeed(f"sha256sum /var/lib/vaultwarden-dr/incoming/{copy}")
    def denied(cmd):
        out = vps.fail(f"{cmd} 2>&1 </dev/null"); print("DENIED:", cmd, "->", out)
        assert "rrsync" in out, "refused by something other than rrsync: " + out
    denied(f"{sshopt} akunito@nas id")
    denied(f"rsync -e '{sshopt}' akunito@nas:{copy} /tmp/stolen")
    denied(f"rsync -e '{sshopt}' -r akunito@nas:./ /tmp/stolen-dir/")
    vps.fail("test -e /tmp/stolen"); vps.fail("ls /tmp/stolen-dir/vault-*")
    vps.succeed(f"mkdir -p /tmp/o && echo junk > /tmp/o/{copy} && mkdir -p /tmp/empty")
    print("OVERWRITE:", vps.execute(f"rsync -e '{sshopt}' /tmp/o/{copy} akunito@nas:{copy} 2>&1 </dev/null"))
    print("DELETE:", vps.execute(f"rsync -e '{sshopt}' -r --delete /tmp/empty/ akunito@nas:./ 2>&1 </dev/null"))
    assert digest == nas.succeed(f"sha256sum /var/lib/vaultwarden-dr/incoming/{copy}"), "existing copy changed or vanished"
    nas.succeed("install -m600 ${keys}/identity /var/lib/vaultwarden-dr/identity.age; cp ${keys}/recipient /var/lib/vaultwarden-dr/recipient")
    nas.fail("systemctl is-active vaultwarden-dr.service")
    out = nas.succeed("vault-dr-up 2>&1"); print(out); assert "1 users" in out
    nas.wait_for_open_port(8222)
    nas.succeed("curl -fsS http://127.0.0.1:8222/alive"); nas.succeed("curl -fsS http://127.0.0.1:8222/ | grep -qi vault")
    nas.succeed("for p in prelogin prelogin/password; do curl -sS -X POST -H 'Content-Type: application/json' -d '{\"email\":\"a@b.test\"}' http://127.0.0.1:8222/identity/accounts/$p; done | grep 654321")
    assert "vault.test" in nas.succeed("curl -fsS http://127.0.0.1:8222/api/config")
    assert nas.succeed("iptables -S nixos-fw | grep -c 'dport 443'").strip() == "1"
    nas.fail("test -e /var/lib/vaultwarden-dr/live/data/config.json"); nas.succeed("grep hi /var/lib/vaultwarden-dr/live/data/attachments/x")
    nas.succeed("systemctl reload firewall.service"); assert nas.succeed("iptables -S nixos-fw | grep -c 'dport 443'").strip() == "1"
    nas.succeed("runuser -u vwstandby -- psql -h /run/vaultwarden-dr -d vaultwarden -c \"update users set name='edited'\"")
    nas.succeed("systemctl restart vaultwarden-dr"); assert nas.succeed("iptables -S nixos-fw | grep -c 'dport 443'").strip() == "1"
    nas.shutdown(); nas.start(); nas.wait_for_unit("multi-user.target"); nas.fail("systemctl is-active vaultwarden-dr.service")
    nas.fail("vault-dr-up"); nas.succeed("vault-dr-up --resume"); nas.wait_for_open_port(8222); print(nas.succeed("vault-dr-down"))
    nas.fail("iptables -S nixos-fw | grep 'dport 443'"); nas.fail("test -e /var/lib/vaultwarden-dr/live")
    nas.fail("vault-dr-up")  # unmerged edits block a fresh start
    nas.succeed("f=$(ls /var/lib/vaultwarden-dr/failback/*.age); vault-dr-up --file $f")
    assert "edited" in nas.succeed("runuser -u vwstandby -- psql -h /run/vaultwarden-dr -d vaultwarden -Atc 'select name from users'")
    nas.succeed("vault-dr-down --discard")
    # a truncated copy must not leave a half standby
    nas.succeed("f=$(ls /var/lib/vaultwarden-dr/incoming/*.age); head -c 3000 $f > /tmp/bad.age"); nas.fail("vault-dr-up --file /tmp/bad.age"); nas.fail("test -e /var/lib/vaultwarden-dr/live")
    nas.shutdown(); vps.succeed("systemctl start vaultwarden-dr-push.service")
  '';
}
