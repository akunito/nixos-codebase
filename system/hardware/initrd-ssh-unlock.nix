{ config, lib, pkgs, utils, systemSettings, ... }:
# LUKS unlock over SSH in the systemd initrd, LAN only (AINF-514; design + Opus audits 2026-10-25/26).
# `ssh -p <port> root@<address>` lands straight in systemd-tty-ask-password-agent; the console prompt stays active,
# whichever answers first wins. From outside home: Tailscale with accept-routes (X13 toggles it when away) through the
# pfSense subnet router (192.168.8.0/24, 192.168.20.0/24). No port forward on pfSense → never internet-facing.
# Primary wired NIC by permanent MAC (initrdSshUnlockMac/Address); more wired NICs (initrdSshUnlockExtraLinks, X13:
# dock r8152 matched by Driver); one Wi-Fi NIC (initrdSshUnlockWifi*, wpa_supplicant + PSK/PMK file from
# boot.initrd.secrets, readable on the unencrypted ESP — Diego accepted that for X13 at home, 2026-10-26).
# NAS/DESK (no extras, no wifi) produce the same initrd as before the extension (checked).
# Unlock how-to: .claude/commands/unlock-nas.md. Requires initrdSystemdEnable.
let
  s = systemSettings;
  on = s.initrdSshUnlockEnable or false;
  addr = s.initrdSshUnlockAddress or null;
  gw = s.initrdSshUnlockGateway or null;
  extra = s.initrdSshUnlockExtraLinks or [ ];
  wifi = s.initrdSshUnlockWifiEnable or false;
  wIf = s.initrdSshUnlockWifiInterface or "";
  wAddr = s.initrdSshUnlockWifiAddress or null;
  wConf = s.initrdSshUnlockWifiConfig or "/etc/secrets/initrd/wpa_supplicant-initrd.conf";
  wDev = "sys-subsystem-net-devices-${utils.escapeSystemdPath wIf}.device";
  # dbus/pcsc/readline off: the stock build drags dbus-lib, pcsclite, systemd-minimal (97 MiB closure)
  wpa = pkgs.wpa_supplicant.override { dbusSupport = false; withPcsclite = false; withReadline = false; };
  net = match: a: netWith match { address = [ a ]; };
  # new links: IPv4 ACD (RFC 5227) so a foreign 192.168.8.0/24 (cable elsewhere) or a stale lease never gets a duplicate
  netAcd = match: a: netWith match { addresses = [ { Address = a; DuplicateAddressDetection = "ipv4"; } ]; };
  netWith = match: addrCfg: addrCfg // {
    matchConfig = match;
    routes = lib.optional (gw != null) { Gateway = gw; Metric = 2048; };
    networkConfig = { DHCP = "no"; IPv6AcceptRA = false; LinkLocalAddressing = "no"; };
    linkConfig.RequiredForOnline = "no";
  };
  extraAddrs = map (l: l.address) extra ++ lib.optional wifi wAddr;
in
lib.mkIf on (lib.mkMerge [
  {
    assertions = [
      { assertion = s.initrdSystemdEnable or false; message = "initrdSshUnlockEnable needs initrdSystemdEnable (systemd stage 1)"; }
      { assertion = (s.initrdSshUnlockAuthorizedKeys or [ ]) != [ ]; message = "initrdSshUnlockAuthorizedKeys is empty"; }
      { assertion = (s.initrdSshUnlockMac or "") != "" && addr != null; message = "initrdSshUnlockMac and initrdSshUnlockAddress must be set"; }
    ];
    boot.initrd.availableKernelModules = s.initrdSshUnlockKernelModules or [ ];
    boot.initrd.systemd.network.enable = true;
    boot.initrd.network.ssh = {
      enable = true;
      port = s.initrdSshUnlockPort or 2222;
      hostKeys = [ (if (s.initrdSshUnlockHostKey or null) != null then s.initrdSshUnlockHostKey else "/etc/secrets/initrd/ssh_host_ed25519_key") ];
      authorizedKeys = s.initrdSshUnlockAuthorizedKeys or [ ];
      extraConfig = ''
        MaxAuthTries 2
        LoginGraceTime 30
        MaxStartups 3:50:10
        PerSourceMaxStartups 2
      '';
    };
    boot.initrd.systemd.users.root.shell = "/bin/systemd-tty-ask-password-agent";
    boot.initrd.systemd.network.networks."10-initrd-unlock" = net { PermanentMACAddress = s.initrdSshUnlockMac; } addr;
    boot.initrd.systemd.storePaths = [ "${pkgs.iproute2}/bin/ip" ];
    boot.initrd.systemd.services.initrd-unlock-net-flush = {
      description = "Remove the initrd SSH-unlock address before switch-root";
      wantedBy = [ "initrd-switch-root.target" ];
      before = [ "initrd-switch-root.service" ];
      after = [ "initrd-fs.target" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = [
          "-${pkgs.iproute2}/bin/ip -4 route flush metric 2048"
          "-${pkgs.iproute2}/bin/ip -4 address flush to ${addr}"
        ] ++ map (a: "-${pkgs.iproute2}/bin/ip -4 address flush to ${a}") extraAddrs;
      };
    };
  }

  (lib.mkIf (!config.systemd.network.enable) {
    # The initrd networkd leaves /run/systemd/netif/state behind (carrier, ADDRESS_STATE=off once the flush above
    # ran). Without networkd in stage 2 (NetworkManager hosts) nothing rewrites it, and timesyncd reads it as offline
    # for the whole boot: DESK 2026-11-24, no NTP since boot 8 days earlier, clock 11 s fast (AINF-592). With the
    # directory gone timesyncd treats the network as online (no networkd data = online).
    systemd.services.initrd-netif-state-drop = {
      description = "Drop the initrd networkd state so timesyncd sees the network";
      wantedBy = [ "sysinit.target" ];
      before = [ "sysinit.target" "systemd-timesyncd.service" ];
      unitConfig.DefaultDependencies = false;
      # RemainAfterExit: without it every transaction that pulls sysinit.target re-ran it; DESK 2026-12-01 boot: 5 starts
      # in 4 s, then start-limit-hit and 2 "Failed to start" errors (harmless, the first run had already worked).
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = "${pkgs.coreutils}/bin/rm -rf /run/systemd/netif"; };
    };
  })

  (lib.mkIf (extraAddrs != [ ]) {
    # flush only after networkd (and wpa_supplicant) are gone, or networkd may re-add the address
    boot.initrd.systemd.services.initrd-unlock-net-flush.after = [ "systemd-networkd.service" ] ++ lib.optional wifi "initrd-unlock-wifi.service";
  })

  {
    boot.initrd.availableKernelModules = lib.concatMap (l: l.kernelModules or [ ]) extra;
    boot.initrd.systemd.network.networks = lib.listToAttrs (lib.imap1 (i: l: {
      name = "1${toString i}-initrd-unlock-wired";
      value = netAcd (l.match or { PermanentMACAddress = l.mac; }) l.address; # match = { Driver = "r8152"; } survives a dock MAC pass-through change
    }) extra);
  }

  (lib.mkIf wifi {
    assertions = [
      { assertion = wIf != "" && (s.initrdSshUnlockWifiMac or "") != "" && wAddr != null; message = "initrdSshUnlockWifiInterface, initrdSshUnlockWifiMac and initrdSshUnlockWifiAddress must be set"; }
    ];
    # ccm/ctr (CCMP), cmac (PMF/BIP): mac80211 request_module()s them at key install; not in the initrd otherwise
    # (measured). No gcm: GCMP would also need ghash-generic, and the home AP is CCMP.
    boot.initrd.availableKernelModules = (s.initrdSshUnlockWifiKernelModules or [ ]) ++ [ "ccm" "ctr" "cmac" ];
    # wireless-regdb (regulatory.db + .p7s) arrives through hardware.firmware: cfg80211 lists it as MODULE_FIRMWARE
    boot.initrd.systemd.network.networks."19-initrd-unlock-wifi" = netAcd { PermanentMACAddress = s.initrdSshUnlockWifiMac; } wAddr;
    # appended to the initrd on the ESP at bootloader install, like the host key; must exist before the deploy
    boot.initrd.secrets."/etc/wpa_supplicant-initrd.conf" = wConf;
    boot.initrd.systemd.storePaths = [ "${wpa}/bin/wpa_supplicant" ];
    boot.initrd.systemd.services.initrd-unlock-wifi = {
      description = "Wi-Fi association for the initrd SSH unlock";
      # pulled in by the netdev, NOT by initrd.target: a target waits for its Wants= (implicit After=), so a missing
      # wlp3s0 would hold switch-root for the 90 s device timeout after the passphrase
      wantedBy = [ wDev ];
      bindsTo = [ wDev ];
      after = [ wDev "initrd-nixos-copy-secrets.service" ];
      wants = [ "initrd-nixos-copy-secrets.service" ];
      # stopped (deauth) before switch-root; NetworkManager starts its own wpa_supplicant in stage 2
      conflicts = [ "initrd-switch-root.target" "shutdown.target" ];
      before = [ "initrd-switch-root.target" "shutdown.target" ];
      unitConfig = { DefaultDependencies = false; ConditionPathExists = "/etc/wpa_supplicant-initrd.conf"; };
      serviceConfig = {
        ExecStart = "${wpa}/bin/wpa_supplicant -D nl80211 -i ${wIf} -c /etc/wpa_supplicant-initrd.conf";
        Restart = "on-failure";
        RestartSec = 5;
        TimeoutStopSec = 5;
      };
    };
  })
])
