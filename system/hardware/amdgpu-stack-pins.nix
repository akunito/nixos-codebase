# AMD GPU driver stack pins (AINF-616). kernel + linux-firmware: what the flake input `nixpkgs-amdgpu` (flake.nix,
# a fixed release URL of the system's nixos release) must produce; the input's rev decides what gets built, these lines are the
# assertion (system/hardware/amdgpu-stack-pin.nix fails eval when the input yields anything else) and what the
# smoke list compares `uname -r` against. mesaSeries gates the system channel's Mesa (not pinned, see the module).
# Edited only by scripts/amdgpu-stack-bump.sh --write (release, kernel, firmware, together with the URL) or by
# hand (mesaSeries).
{
  release = "26.11"; # nixos release of the pinned rev: must equal the system's
  kernelAttr = "linuxPackages_7_3";
  kernelVersion = "7.3.8";
  linuxFirmwareVersion = "20261124";
  # 26.1 -> 26.3 accepted 2026-12-14 with the 26.11 bump: DESK smoke on 7.3.8 / fw 20261124 green (RADV + radeonsi gfx1201, 3 S3 cycles clean, DMUB 0x0A001400).
  mesaSeries = "26.3"; # major.minor of the system's Mesa (64 + 32 bit); a -u that moves it fails eval until accepted here
}
