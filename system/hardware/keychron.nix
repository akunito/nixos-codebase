{ pkgs, ... }:

# Keychron keyboards (vendor 3434) on hidraw for the Keychron Launcher / VIA over WebHID.
# Rule MUST sort before 73-seat-late.rules (uaccess builtin): services.udev.extraRules lands in 99-local.rules, so on
# hotplug the uaccess tag came too late and the ACL only appeared at the next login/VT switch (Opus audit 2026-11-09,
# same fix as rpi-debug-probe.nix).
{
  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "keychron-udev";
      destination = "/etc/udev/rules.d/70-keychron.rules";
      text = ''
        KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="3434", MODE="0660", GROUP="users", TAG+="uaccess"
      '';
    })
  ];
}
