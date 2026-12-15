# Compressed swap in RAM ahead of the disk swap (AINF-443, 2026-10-22).
# Gated by zramSwapEnable (profiles/personal/configuration.nix).
#
# DESK 2026-10-19/20: "Under memory pressure, flushing caches" x10 in 21 min (gaming + VM + builds),
# then 24 s in "Deactivating swap /dev/mapper/luks-swap" at reboot. zram at priority 100 takes
# swap-out first; the LUKS partition (priority -1) only gets the overflow and stays the
# hibernate resume device. Hibernation is unaffected: the kernel writes the image to
# boot.resumeDevice, and systemd's hibernate-space check skips zram devices.
{ lib, ... }:
{
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 25; # of 30 GB = ~7.5 GB disksize (uncompressed capacity)
    priority = 100;
  };

  # Swappiness goes UP, not down: it is the relative IO cost of swap vs file paging (0-200,
  # kernel docs admin-guide/sysctl/vm.rst: "For in-memory swap, like zram or zswap ... values beyond
  # 100 can be considered"). 10 was right for disk-only swap; with zram first it makes the kernel
  # drop file cache (re-read from disk) instead of compressing cold anon pages in RAM.
  # mkOverride 90: performance.nix sets a plain 10 under enableDesktopPerformance, which mkDefault
  # would lose to; a profile can still mkForce.
  # page-cluster 0 (no swap readahead) and the two watermark values are Pop!_OS's zram defaults
  # (github.com/pop-os/default-settings/pull/163, adopted by the Arch wiki "Zram" page):
  # watermark_boost_factor 0 stops the post-fragmentation reclaim bursts, scale_factor 125 wakes
  # kswapd earlier (1.25 % of RAM gap) so reclaim runs in the background instead of in direct reclaim.
  boot.kernel.sysctl = {
    "vm.swappiness" = lib.mkOverride 90 150;
    "vm.page-cluster" = lib.mkDefault 0;
    "vm.watermark_boost_factor" = lib.mkDefault 0;
    "vm.watermark_scale_factor" = lib.mkDefault 125;
  };
}
