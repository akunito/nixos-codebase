{ config, pkgs, lib, utils, systemSettings, ... }:

{
  boot.kernelPackages = lib.mkIf (!(systemSettings.amdgpuStackPinEnable or false)) systemSettings.kernelPackages; # pinned: amdgpu-stack-pin.nix
  boot.consoleLogLevel = 0;

  # Kernel 7.2 split the AMD 800-series chipset xHCI (1022:43fc/43fd, "Promontory 21")
  # out of xhci_pci into its own driver. nixos-generate-config can't detect it while
  # running an older kernel, so without this the chipset USB ports are dead in the
  # initrd — no keyboard at the LUKS passphrase prompt (DESK_A, gen 14).
  # The module doesn't exist before 7.2, hence the version gate.
  boot.initrd.availableKernelModules =
    lib.optionals (lib.versionAtLeast config.boot.kernelPackages.kernel.version "7.2")
      [ "xhci_pci_prom21" ];

  # emergencyAccess: the initrd carries no password database, so without it a failed unlock
  # drops to no shell at all (the disks stay encrypted either way).
  # initrdLuksKeyFile: LAPTOP_YOGA boots BIOS GRUB with cryptodisk, so the passphrase is already
  # typed once in GRUB (slow PBKDF2) and /boot sits inside the LUKS root. A key file appended to
  # the initrd (boot.initrd.secrets, stored under the encrypted /boot) lets stage 1 unlock root and
  # swap without the second prompt; systemd-cryptsetup falls back to the prompt if the key is missing.
  # X13's WD SN730 (fw 11170101, nothing on LVFS) raises "resetting controller due to persistent
  # internal error" in the same second as every s2idle "PM: suspend exit" (AINF-478). Its boot log says
  # "platform quirk: setting simple suspend": at s2idle the drive gets a full shutdown + D3, so APST
  # (nvmeApstDisable) is not on that path (reasoned from the quirk, not measured: it was live only one
  # boot, with no s2idle cycle) and costs idle power. nvmeNoAcpi drops the quirk: host-managed
  # low-power state across s2idle instead of D3 — on X13 that HUNG the first resume (2026-10-23: journal
  # ends at "PM: suspend entry", frozen screen, no network, hard power-off). Not for this drive.
  boot.kernelParams = lib.optional (systemSettings.nvmeApstDisable or false) "nvme_core.default_ps_max_latency_us=0"
    ++ lib.optional (systemSettings.nvmeNoAcpi or false) "nvme.noacpi=1";

  boot.initrd.luks.devices = lib.mkIf (systemSettings.initrdLuksKeyFile or null != null)
    # No fallbackToPassword: it was scripted-stage-1 only and 26.11 removed the option; systemd-cryptsetup falls back to a prompt itself.
    (lib.genAttrs (systemSettings.initrdLuksKeyFileDevices or [ ]) (_: { keyFile = "/luks.key"; }));
  boot.initrd.secrets = lib.mkIf (systemSettings.initrdLuksKeyFile or null != null) { "/luks.key" = systemSettings.initrdLuksKeyFile; };

  # Stage 1 is always systemd since 26.11 (scripted removed); lib/flake-base.nix asserts initrdSystemdEnable on every profile.
  boot.initrd.systemd = lib.mkIf (systemSettings.initrdSystemdEnable or false) {
    emergencyAccess = true;
    # initrdLuksPrimary: every other LUKS device unlocks AFTER this one. systemd-cryptsetup
    # accepts the kernel-keyring password cache only on a unit's FIRST try (a failed try
    # drops ASK_PASSWORD_ACCEPT_CACHED on purpose), and the cache holds the LAST passphrase
    # typed. Fully parallel units all consume a mistyped passphrase on try 1 and then each
    # prompts on its own: DESK 2026-10-23 boot = 4 prompts, 34 s initrd. Ordered, the root
    # unit absorbs the retries and the rest find the correct passphrase cached: 1 prompt.
    # Costs one verification (~2.5 s) of parallelism. Unit instance = escaped mapper name
    # (systemd-cryptsetup@luks\x2dswap.service in the journal).
    units = lib.mkIf (systemSettings.initrdLuksPrimary or null != null) (lib.listToAttrs (map (name: {
      name = "systemd-cryptsetup@${utils.escapeSystemdPath name}.service";
      value = {
        overrideStrategy = "asDropin";
        text = "[Unit]\nAfter=systemd-cryptsetup@${utils.escapeSystemdPath systemSettings.initrdLuksPrimary}.service\n";
      };
    }) (builtins.filter (n: n != systemSettings.initrdLuksPrimary) (builtins.attrNames config.boot.initrd.luks.devices))));
  };
}
