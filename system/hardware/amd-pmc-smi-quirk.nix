# Rebuilds only amd_pmc with one more entry in fwbug_list, instead of the kernel (boot.kernelPatches).
# Lenovo firmware runs an SMI on the NVMe D3->D0 transition (DSDT GPP8.P0NV._ON: APMC = HDSI, gated by
# SI3R); the quirk clears that bit first. Without it X13 Gen 2a stalled 10.25 s in every resume, all CPUs
# frozen: nvme, Renesas xHCI and HDMI audio returned within 1 ms of each other (measured 2026-10-31).
# Upstream 7.2.11 lists 20XH, not 20XJ. Same fix for T14 Gen 2a 20XL: kernel bug 221755, e25fb2258bdd.
# The insert point is matched, so a kernel bump that moves it fails the build rather than the machine.
{ config, lib, pkgs, systemSettings, ... }:

let
  product = systemSettings.amdPmcSmiQuirkProduct or null;
  # Built with the SYSTEM's stdenv against a kernel from another nixpkgs (unstable by default, nixpkgs-amdgpu with
  # amdgpuStackPinEnable): its compiler may differ from the kernel's. Loads on X13 today (7.3.5 unstable kernel, stable gcc,
  # updates/amd-pmc.ko.xz in use 2026-12-01). kernelPackages.stdenv would match but rebuilds X13's module.
  kernel = config.boot.kernelPackages.kernel;
  module = pkgs.stdenv.mkDerivation {
    pname = "amd-pmc-smi-quirk";
    version = kernel.version;
    src = kernel.src;
    nativeBuildInputs = kernel.moduleBuildDependencies ++ [ pkgs.xz ];
    unpackPhase = ''
      tar -xf $src --wildcards '*/drivers/platform/x86/amd/pmc/*' --strip-components=6
    '';
    patchPhase = ''
      grep -q 'fwbug_list\[\] = {$' pmc-quirks.c
      sed -i '/fwbug_list\[\] = {$/a\	{\n\t\t.ident = "${product}",\n\t\t.driver_data = \&quirk_s2idle_spurious_8042,\n\t\t.matches = {\n\t\t\tDMI_MATCH(DMI_BOARD_VENDOR, "LENOVO"),\n\t\t\tDMI_MATCH(DMI_PRODUCT_NAME, "${product}"),\n\t\t}\n\t},' pmc-quirks.c
      grep -q 'DMI_PRODUCT_NAME, "${product}"' pmc-quirks.c
    '';
    dontConfigure = true;
    buildPhase = ''
      make ${lib.escapeShellArgs kernel.commonMakeFlags} -j$NIX_BUILD_CORES \
        -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build M=$PWD modules
    '';
    installPhase = ''
      d=$out/lib/modules/${kernel.modDirVersion}/updates
      mkdir -p $d
      strip --strip-debug amd-pmc.ko
      # Kernel XZ decoder takes CRC32 only: xz's default CRC64 builds fine and fails at load
      # (dontConfigure skips the nixpkgs hook's XZ_OPT; updates/ shadows the in-tree module).
      xz --check=crc32 --lzma2=dict=1MiB -c amd-pmc.ko > $d/amd-pmc.ko.xz
      xz -lvv $d/amd-pmc.ko.xz | grep -q 'CRC32'
    '';
  };
in
lib.mkIf (product != null) {
  boot.extraModulePackages = [ module ];
}
