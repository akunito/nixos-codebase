# AINF-709: kernel modules for rare socket families and protocols that nothing on the machine uses, kept from loading
# at all. They are reachable from any unprivileged process through module autoload (socket(AF_X) -> net-pf-N alias,
# socket(AF_INET, *, 132) -> net-pf-2-proto-132), the i386 socketcall path of the games sandbox included, which no
# seccomp filter can see into. Measured 2026-12-14 with kmod 31 (`modprobe -C <conf> -n -v net-pf-2-proto-132`):
# `blacklist sctp` alone still resolves the alias to insmod sctp.ko; `install sctp <false>` stops it. Both are set.
# Covers ONLY the modules listed here and only while they are not loaded (a loaded one stays until reboot or rmmod).
# Not listed: vsock and af_alg (loaded and in use on the machine).
{ lib, pkgs, ... }:
let
  mods = [
    "tipc" "sctp" "l2tp_core" "l2tp_ppp" "l2tp_ip" "l2tp_ip6" "l2tp_eth" "l2tp_netlink" "rds" "rds_tcp" "rds_rdma"
    "kcm" "smc" "dccp" "ax25" "netrom" "rose" "x25" "appletalk" "ipx" "can" "can_raw" "can_bcm" "can_gw" "can_isotp"
    "can_j1939" "atm" "ieee802154" "ieee802154_socket" "af_802154" "nfc" "phonet" "caif" "caif_socket" "llc2" "qrtr"
    "rxrpc" "pppoe" "pptp" "af_key"
  ];
in
{
  boot.blacklistedKernelModules = mods;
  boot.extraModprobeConfig = lib.concatMapStrings (m: "install ${m} ${pkgs.coreutils}/bin/false\n") mods;
}
