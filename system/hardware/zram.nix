{ lib, systemSettings, ... }:
{
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = systemSettings.zramSwapMemoryPercent or 25;
    priority = 100;
  };

  boot.kernel.sysctl = {
    "vm.swappiness" = lib.mkOverride 90 100;
    "vm.page-cluster" = lib.mkDefault 0;
    "vm.watermark_boost_factor" = lib.mkDefault 0;
    "vm.watermark_scale_factor" = lib.mkDefault 125;
  };
}
