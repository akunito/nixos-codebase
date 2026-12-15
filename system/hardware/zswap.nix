# zswap: compressed RAM cache in front of the disk swap (AINF-548). Flag zswapEnable.
#
# Not nixpkgs' boot.zswap: the 26.05 module always emits zswap.zpool=, a parameter kernel 7.3 no longer has
# (/sys/module/zswap/parameters has no zpool, X13 2026-11-16) — the unstable module gates it on < 6.18.
# Built-in zswap reads the command line at boot; the sysfs entries (tmpfiles 'w') are meant to apply it on a
# switch without a reboot — check /sys/module/zswap/parameters after the first switch.
#
# Why not zram (DESK 2026-11-16): the 25 % zram filled first with the coldest pages (idle MCP/node heaps, ~3.6:1),
# then everything warmer spilled to luks-swap on the system NVMe, where each 4 KiB fault waited behind other IO.
# zswap keeps the pool LRU-ordered and the shrinker writes its coldest pages to the disk swap, so what reaches the
# NVMe is what is least likely to be touched.
# Hibernation (X13: 33.2 GiB luks-swap, 30 GiB RAM) is NOT proven safe: every page held in the pool keeps its slot
# on the disk swap reserved, and the pool itself goes into the image. A full 7.5 GiB pool at ~3.6:1 (DESK's zram
# ratio, not X13's) reserves ~27 GiB of slots — estimated. With heavy swap use a hibernate can fail with
# "Not enough free swap". Test hibernate with > 10 GiB swapped before rolling out to a hibernating machine.
# zstd + zsmalloc are built in (CONFIG_CRYPTO_ZSTD=y, CONFIG_ZSMALLOC=y, kernel 7.3.1, checked on X13 2026-11-16).
{ lib, config, ... }:
let
  params = { enabled = "Y"; compressor = "zstd"; max_pool_percent = "25"; shrinker_enabled = "Y"; };
in
{
  assertions = [
    { assertion = !config.zramSwap.enable; message = "zswapEnable and zramSwapEnable together compress every page twice; pick one (AINF-548)."; }
    { assertion = config.swapDevices != [ ]; message = "zswapEnable needs a disk swap device behind the pool (AINF-548)."; }
  ];
  boot.kernelParams = lib.mapAttrsToList (k: v: "zswap.${k}=${v}") params;
  boot.kernel.sysfs.module.zswap.parameters = params;
  # 100 = anon and file paging cost the same. zram.nix used 150 (swap in RAM only); with a disk swap behind the
  # pool that kept pushing anon pages to the NVMe while ~10 GiB of page cache stayed (DESK 2026-11-16).
  # performance.nix's plain 10/20 was written for disk-only swap and would leave zswap idle. Estimated, not
  # measured: revisit with X13/DESK PSI after a week. mkOverride 90 as in zram.nix (beats the plain value).
  boot.kernel.sysctl."vm.swappiness" = lib.mkOverride 90 100;
}
