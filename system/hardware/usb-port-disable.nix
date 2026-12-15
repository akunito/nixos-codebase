# Disables the USB port of each listed device ("vvvv:pppp") as soon as it enumerates: the device is
# logically disconnected and the port powered off, so dpm_resume has no usb_device of it to reset-resume.
# AINF-625 (measured 2026-11-30, LAPTOP_YOGA): the Fibocom L830-EB WWAN (2cb7:0210, no SIM) timed out
# four descriptor reads in every S3 reset-resume and dpm_resume waits for it: user space frozen 44-47 s,
# 21 of 21 resumes; port disabled -> 0.71 s. rfkill tpacpi_wwan_sw only asserts W_DISABLE#; it stays on USB.
# Kernel 7.3 hub.c hub_port_connect powers a port back on after a root-hub reset-resume ("maybe switch
# power back on") without checking power_bits: the device then re-enumerates in hub_wq (after thaw, no
# freeze) and this rule disables it again. udevd writes through the `port` symlink (systemd 260.5 chase()).
# A failed write is only "Failed to write … ignoring" in the systemd-udevd journal.
# Re-enable: drop the id from the profile and deploy; echo 0 > …/port/disable just re-triggers this rule.
{ lib, systemSettings, ... }:

let
  ids = systemSettings.usbPortDisableDevices or [ ];
  rule = id:
    let p = lib.splitString ":" (lib.toLower id); in
    ''ACTION=="add", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="${builtins.elemAt p 0}", ATTR{idProduct}=="${builtins.elemAt p 1}", ATTR{port/disable}="1"'';
in
lib.mkIf (ids != [ ]) {
  services.udev.extraRules = lib.concatMapStringsSep "\n" rule ids;
}
