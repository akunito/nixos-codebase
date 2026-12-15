{ config, lib, pkgs, inputs, systemSettings, ... }:

# AMD GPU driver stack (AINF-616, flag amdgpuStackPinEnable). Kernel (amdgpu) + linux-firmware come from ONE fixed
# nixpkgs rev, the flake input `nixpkgs-amdgpu`, so a `-u` lock update moves neither and every machine with the
# flag boots the same store paths. Mesa/RADV stays on the system's nixpkgs (shared flake.lock = same store path on
# every machine) and is only gated: a major.minor change fails eval until accepted in amdgpu-stack-pins.nix.
# Bump = scripts/amdgpu-stack-bump.sh (URL + pins in one commit), smoke list in docs/user-modules/gaming.md.
# - Kernel + firmware frozen, Mesa not: the suspend/resume breakage on these cards came from the kernel side (AINF-282
#   SMU 6.17-7.0+, DMCUB resume wedge 7.1.x; rollback = reboot), and a kernel/firmware pin has no userspace ABI coupling.
#   A Mesa from another rev puts its glibc/libdrm/LLVM into every GL/Vulkan process (64 and 32 bit), while a Mesa
#   regression rolls back without a reboot. Measured 2026-12-01 on DESK: unstable apps (glibc 2.44: electron, Zen,
#   Telegram, Lutris) already load the stable Mesa 26.1.8 (glibc 2.42, libdrm 2.4.133) daily, so an older driver
#   in a newer process works; the reverse (newer Mesa on an older base) failed: GLIBC_2.44 not found, 2026-10-13.
# - One rev for kernel + firmware: Hydra built and cached them together, and the amdgpu blobs move with the kernel
#   that requests them (a kernel newer than its firmware can ask for blobs or MES versions the tree lacks).
# - All of linux-firmware is pinned (one firmware tree per kernel), amd-ucode/*.bin under /lib/firmware included.
#   Only the early-initrd CPU microcode (microcode-amd, hardware.cpu.amd.updateMicrocode) is rebuilt from the
#   system's linux-firmware, so the microcode the CPU actually loads at boot keeps following the channel.
# - A frozen kernel gets no security fixes until the next bump: bump at least when the system channel's series
#   moves on or a CVE matters. system/app/amdgpu-pin-check.nix (VPS, weekly) opens a Plane ticket when a bump is
#   recommended; the bump itself stays manual (scripts/amdgpu-stack-bump.sh).
let
  pins = import ./amdgpu-stack-pins.nix;
  # import, not legacyPackages: linux-firmware is unfreeRedistributableFirmware. Config does not change drv hashes:
  # with the input at the lock's nixpkgs-stable rev, linux-firmware's outPath equals the unpinned one (2026-12-01).
  p = import inputs.nixpkgs-amdgpu {
    system = systemSettings.system;
    config.allowUnfree = true;
  };
  kver = config.boot.kernelPackages.kernel.version;
  g = config.hardware.graphics;
  mesaSeries = m: lib.versions.majorMinor m.version;
in
{
  boot.kernelPackages = p.${pins.kernelAttr}; # system/hardware/kernel.nix steps aside when the flag is on

  nixpkgs.overlays = [
    (final: prev: {
      linux-firmware = p.linux-firmware;
      microcode-amd = prev.microcode-amd.override { linux-firmware = prev.linux-firmware; };
    })
  ];

  assertions = [
    { assertion = systemSettings.gpuType == "amd"; message = "amdgpuStackPinEnable needs gpuType = \"amd\" (is ${systemSettings.gpuType})."; }
    { assertion = (systemSettings.kernelSeries or null) == null; message = "amdgpuStackPinEnable and kernelSeries both set boot.kernelPackages: pick one."; }
    {
      assertion = p.lib.trivial.release == pins.release && config.system.nixos.release == pins.release;
      message = "nixpkgs-amdgpu is nixos ${p.lib.trivial.release}, the system ${config.system.nixos.release}, amdgpu-stack-pins.nix says ${pins.release}: move the pin to the system's release with scripts/amdgpu-stack-bump.sh.";
    }
    {
      assertion = kver == pins.kernelVersion && pkgs.linux-firmware.version == pins.linuxFirmwareVersion;
      message = "AMD GPU kernel/firmware differ from amdgpu-stack-pins.nix: kernel ${kver} (pin ${pins.kernelVersion}), linux-firmware ${pkgs.linux-firmware.version} (pin ${pins.linuxFirmwareVersion}). The flake input moved without the pins file, or another module overrides one of them. Use scripts/amdgpu-stack-bump.sh.";
    }
    {
      assertion = mesaSeries g.package == pins.mesaSeries && mesaSeries g.package32 == pins.mesaSeries;
      message = "Mesa moved to ${g.package.version} / ${g.package32.version} (32 bit), amdgpu-stack-pins.nix accepts ${pins.mesaSeries}.x. A Mesa minor bump came with this lock update: run the smoke list on DESK, then set mesaSeries; or keep the old lock.";
    }
  ];
}
