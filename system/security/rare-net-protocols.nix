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
