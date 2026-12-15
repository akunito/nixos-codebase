{
  config,
  pkgs,
  lib,
  userSettings,
  ...
}:

{
  # Various packages related to virtualization, compatability and sandboxing
  home.packages =
    with pkgs;
    lib.mkIf (userSettings.virtualizationEnable == true) (
      # 2026-10-21 AINF-446: HM copies of libvirt, virt-manager, qemu, uefi-run, lxc, swtpm, dosfstools, virtiofsd removed; system/app/virtualization.nix provides them.
      [
        virtio-win
      ]
      ++ (lib.optionals (userSettings.protongamesEnable == false) [
        bottles
      ])
    );

  # home.file.".config/libvirt/qemu.conf".text = ''
  # nvram = ["/run/libvirt/nix-ovmf/OVMF_CODE.fd:/run/libvirt/nix-ovmf/OVMF_VARS.fd"]
  #   '';

  home.file.".config/libvirt/qemu.conf".text = ''
    nvram = [
      "/run/libvirt/nix-ovmf/OVMF_CODE.fd:/run/libvirt/nix-ovmf/OVMF_VARS.fd"
      "/run/libvirt/nix-ovmf/OVMF_CODE.secboot.fd:/run/libvirt/nix-ovmf/OVMF_VARS.fd"
    ];
  '';

  # Virtualization: Connections for virt-manager
  dconf.settings = lib.mkIf (userSettings.virtualizationEnable == true) {
    "org/virt-manager/virt-manager/connections" = {
      autoconnect = [ "qemu:///system" ];
      uris = [ "qemu:///system" ];
    };
  };

}
