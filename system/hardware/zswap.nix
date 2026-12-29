{ lib, config, ... }:
let
  params = { enabled = "Y"; compressor = "zstd"; max_pool_percent = "25"; shrinker_enabled = "Y"; };
in
{
  assertions = [
    { assertion = !config.zramSwap.enable; message = "zswapEnable and zramSwapEnable together compress every page twice; pick one."; }
    { assertion = config.swapDevices != [ ]; message = "zswapEnable needs a disk swap device behind the pool."; }
  ];
  boot.kernelParams = lib.mapAttrsToList (k: v: "zswap.${k}=${v}") params;
  boot.kernel.sysfs.module.zswap.parameters = params;
  boot.kernel.sysctl."vm.swappiness" = lib.mkOverride 90 100;
}
