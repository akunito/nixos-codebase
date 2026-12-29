{ config, pkgs, lib, systemSettings, ... }:

{

    hardware.xone.enable = false;
    hardware.xpadneo.enable = true;

    environment.systemPackages = with pkgs; [
        gamepad-tool
    ];

}