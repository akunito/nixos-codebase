# AINF-708: no user process may read the keyboards' raw evdev/hidraw/usbfs nodes. The profile drops "input" from the user's groups
# (/dev/input/event* are root:input 0660, a member keylogs every keyboard); this module closes the other routes and
# keeps what needs device access working:
#  - keyboard evdev nodes (ID_INPUT_KEYBOARD, not joysticks) lose the uaccess tag 60-openrgb.rules gives every child of a
#    Keychron/Logitech/… USB device (SUBSYSTEMS=="usb|hidraw" per vendor): measured 2026-12-14, event3/6/7/12 had
#    user:akunito:rw- without the input group.
#  - usbfs nodes (/dev/bus/usb/B/D) of USB devices with a HID interface lose it too (same openrgb rules): with an ACL a user
#    process can USBDEVFS_DISCONNECT the keyboard interface, claim it and read the reports. Kept: Valve (28de, Steam
#    controllers), the Raspberry Pi Debug Probe (2e8a, rpi-debug-probe.nix).
#  An ACL already applied stays until the device is replugged or the machine reboots: TAG-= only stops new ones.
#  - hidraw nodes whose report descriptor carries keyboard data lose their uaccess ACL and the group from
#    keychron.nix / 60-openrgb.rules (both tag whole devices, the keyboard interface included). Keychron Launcher keeps
#    its vendor interface (usage page 0xFF60, no keyboard usages); openrgb runs as root (rgb-off.nix).
#  - sway-apps input's own uinput devices (name "sway-apps*": the live keyboard 5341:0001 and the test fakes) get a
#    uaccess ACL, so their grab probes and tests read their own nodes.
# Gamepads keep the stock uaccess ACL (70-joystick); /dev/uinput gets its ACL from 60-steam-input + 60-sunshine.rules (with
# neither, sway-apps input loses uinput). keyd/joycond run as root.
# MUST sort before 73-seat-late.rules (uaccess builtin) and after 60-openrgb/70-keychron (they set the tag/group).
{ pkgs, ... }:
let
  # Walks the HID items (short items; long items skipped): keyboard = a Usage of Generic Desktop/Keyboard (page 1,
  # usage 6, also as a 4-byte extended usage) or any Usage Page 7 (Keyboard/Keypad: boot and NKRO key reports).
  hidKbd = pkgs.writeScript "hid-is-keyboard" ''
    #!${pkgs.python3}/bin/python3 -I
    import sys
    try:
        d = open(sys.argv[1], "rb").read()
    except OSError:
        sys.exit(0)
    i, page = 0, 0
    while i < len(d):
        b = d[i]
        if b == 0xFE:
            i += 3 + (d[i + 1] if i + 1 < len(d) else 0)
            continue
        n = (0, 1, 2, 4)[b & 3]
        v = int.from_bytes(d[i + 1:i + 1 + n], "little")
        t = b & 0xFC
        if t == 0x04:
            page = v
            if v == 7:
                print("keyboard"); sys.exit(0)
        elif t == 0x08:
            if (n == 4 and v == 0x00010006) or (n < 4 and page == 1 and v == 6) or (n == 4 and v >> 16 == 7):
                print("keyboard"); sys.exit(0)
        i += 1 + n
  '';
in
{
  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "input-hardening-udev";
      destination = "/etc/udev/rules.d/72-input-hardening.rules";
      text = ''
        SUBSYSTEM=="hidraw", KERNEL=="hidraw*", PROGRAM="${hidKbd} /sys%p/device/report_descriptor", RESULT=="keyboard", TAG-="uaccess", GROUP="root", MODE="0600"
        SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_KEYBOARD}=="1", ENV{ID_INPUT_JOYSTICK}!="1", TAG-="uaccess"
        SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{ID_USB_INTERFACES}=="*:03????:*", ATTR{idVendor}!="28de", ATTR{idVendor}!="2e8a", TAG-="uaccess"
        SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="sway-apps*", TAG+="uaccess"
      '';
    })
  ];
}
