# Raspberry Pi Debug Probe (CMSIS-DAP, 2e8a:000c): give the seat user an ACL on its raw USB node so OpenOCD
# (rootless docker --device) can flash Pico boards over SWD. Default node is root:root 0664 (measured DESK 2026-11-09).
# Only the uaccess ACL works inside rootless docker: runc setgroups() drops akunito's supplementary groups and gid
# dialout is not in the userns map. The rule MUST sort before 73-seat-late.rules (which runs the uaccess builtin);
# services.udev.extraRules lands in 99-local.rules = tag added too late, ACL only appears at the next login/VT switch
# (Opus audit 2026-11-09; keychron.nix has the same latent issue).
{ pkgs, ... }:

{
  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "rpi-debug-probe-udev";
      destination = "/etc/udev/rules.d/70-rpi-debug-probe.rules";
      text = ''
        SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="2e8a", ATTR{idProduct}=="000c", TAG+="uaccess"
      '';
    })
  ];
}
