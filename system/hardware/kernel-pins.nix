{ config, pkgs, lib, systemSettings, ... }:

# AINF-405: pin the kernel series and fail the build when the NVIDIA driver or the
# OpenZFS major leaves the series the profile was tested with. A nixpkgs bump must not
# move kernel + nvidia kmod + zfs kmod together on a storage server without someone
# deciding it. Every flag defaults to null = no pin, no assertion (lib/defaults.nix).
#
# - kernelSeries "6_12" -> boot.kernelPackages = pkgs.linuxPackages_6_12, resolved
#   against THIS configuration's pkgs (nixpkgs-stable on homelab). Not
#   systemSettings.kernelPackages: lib/defaults.nix builds that from UNSTABLE pkgs.
# - The zfs kmod is config.boot.kernelPackages.${boot.zfs.package.kernelModuleAttribute}
#   (nixos zfs module), so a kernel outside zfs's kernelMaxSupportedMajorMinor makes
#   the kmod meta.broken and eval fails on its own (25.11: zfs 2.4.2 max = 7.0,
#   linuxPackages_7_1 broken). The assertions here catch the silent case: the series
#   itself moving on a nixpkgs bump.
# - Upgrade path: docs/akunito/infrastructure/services/nas.md "Kernel / NVIDIA / ZFS pins".
let
  s = systemSettings;
  series = s.kernelSeries or null;
  nvSeries = s.nvidiaDriverSeries or null;
  zfsSeries = s.zfsSeries or null;
  kver = config.boot.kernelPackages.kernel.version;
  isNvidia = (s.gpuType or "none") == "nvidia";
  zfsOn = config.boot.supportedFilesystems.zfs or false;
  zfsPkg = config.boot.zfs.package;
  zfsKmod = config.boot.kernelPackages.${zfsPkg.kernelModuleAttribute};
in
{
  config = lib.mkMerge [
    (lib.mkIf (series != null) {
      boot.kernelPackages = pkgs."linuxPackages_${series}";
      assertions = [{
        assertion = lib.versions.majorMinor kver == lib.replaceStrings [ "_" ] [ "." ] series;
        message = "kernelSeries = \"${series}\" but boot.kernelPackages is ${kver} (something else sets boot.kernelPackages).";
      }];
    })

    (lib.mkIf (nvSeries != null && isNvidia) {
      assertions = [{
        assertion = lib.versions.major config.hardware.nvidia.package.version == nvSeries;
        message = "NVIDIA driver not in the ${nvSeries} series: hardware.nvidia.package is ${config.hardware.nvidia.package.version} (nvidiaDriverChannel = ${s.nvidiaDriverChannel or "production"}). Follow the upgrade path in docs/akunito/infrastructure/services/nas.md, then bump nvidiaDriverSeries.";
      }];
    })

    (lib.mkIf (zfsSeries != null && zfsOn) {
      assertions = [
        {
          assertion = lib.versions.majorMinor zfsPkg.version == zfsSeries;
          message = "OpenZFS not in the ${zfsSeries} series: boot.zfs.package is ${zfsPkg.version}. Never let a nixpkgs bump pick the pool code; follow docs/akunito/infrastructure/services/nas.md, then bump zfsSeries.";
        }
        {
          # userland and kmod from different releases = zpool/zfs talking to a module
          # with another ioctl ABI. kmod .version is the bare zfs version (the kernel is
          # only in its name: zfs-kernel-2.4.2-6.12.93).
          assertion = zfsKmod.version == zfsPkg.version;
          message = "ZFS userland ${zfsPkg.version} and kernel module ${zfsKmod.version} differ.";
        }
      ];
    })
  ];
}
