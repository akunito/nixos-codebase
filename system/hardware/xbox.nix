{ config, pkgs, lib, systemSettings, ... }:

{
    # NOTE you might need to add xpad as Kernel Module on your flake.nix

    hardware.xone.enable = false; # Xbox wireless controller # DISABLE because 24.11 kernel does not support it
    hardware.xpadneo.enable = true; # Enable the xpadneo driver for Xbox One controllers

    environment.systemPackages = with pkgs; [
        gamepad-tool
    ];

    # No `options bluetooth disable_ertm=Y` any more (AINF-442, 2026-10-22): nixpkgs' xpadneo module only needs it on
    # kernels < 5.12, and on 7.x it broke every ERTM L2CAP server (bluetoothd: AVCTP + OBEX profiles "setsockopt(L2CAP_OPTIONS):
    # Invalid argument" on each boot). Diego's Xbox controllers are wired, so nothing depends on it.
}