# devbox — an unattended development/test box driven over SSH (winsub on DESK_A_DEV).
#
# Everything an operator at the keyboard would otherwise do:
#   - greetd starts Sway for devBoxAutoLoginUser without a password (initial_session;
#     ReGreet stays as the fallback greeter after a logout);
#   - the user's systemd --user manager lingers, so harness units survive logouts and
#     start at boot without a session;
#   - a hung kernel reboots itself: systemd pets the hardware watchdog (sp5100_tco on
#     AMD; some boards disable it in BIOS -> check `wdctl`), and the panic sysctls turn
#     hung tasks / soft+hard lockups into a panic, which reboots after panic=10. A GPU
#     hang alone does NOT trip the watchdog (PID 1 keeps petting); that case is handled
#     over SSH or by the Pico-driven RESET header;
#   - firmware boot entries (devbox-boot.sh, by the PARTUUID devBoxEspPartUuid of this
#     install's ESP; three OSes = three ESPs, so hand-off is BootNext, never bootctl):
#     `sudo devbox-reboot` = BootNext to this OS + reboot (a deploy/test reboot comes back
#     here); with devBoxBootOrderFirst the entry is also moved first in BootOrder at every
#     boot. DESK_A_DEV leaves it off (2026-12-14): the box is Aga's daily desktop, so her
#     DESK_A entry stays first and decides power-on, power loss and watchdog reboots.
# Flags: devBoxEnable, devBoxAutoLoginUser, devBoxEspPartUuid, devBoxBootOrderFirst (lib/defaults.nix).
{ config, lib, pkgs, systemSettings, ... }:
let
  enabled = systemSettings.devBoxEnable or false;
  user = systemSettings.devBoxAutoLoginUser or null;
  espUuid = systemSettings.devBoxEspPartUuid or null;
  devboxBoot = pkgs.writeShellApplication {
    name = "devbox-boot";
    runtimeInputs = with pkgs; [ efibootmgr gnugrep gnused coreutils systemd util-linux ];
    text = builtins.readFile ./devbox-boot.sh;
  };
  devboxReboot = pkgs.writeShellScriptBin "devbox-reboot" "exec ${devboxBoot}/bin/devbox-boot next ${lib.escapeShellArg espUuid}";
in
lib.mkIf enabled {
  services.greetd.settings.initial_session = lib.mkIf (user != null) {
    command = "sway";
    inherit user;
  };
  users.users = lib.mkIf (user != null) { ${user}.linger = true; };

  boot.kernelParams = [ "panic=10" "nmi_watchdog=1" ];
  boot.kernel.sysctl = {
    "kernel.hung_task_panic" = 1;
    "kernel.hung_task_timeout_secs" = 120;
    "kernel.softlockup_panic" = 1;
    "kernel.hardlockup_panic" = 1;
  };
  systemd.settings.Manager = { RuntimeWatchdogSec = "30s"; RebootWatchdogSec = "10min"; };

  environment.systemPackages = lib.mkIf (espUuid != null) [ devboxBoot devboxReboot ];

  systemd.services.devbox-bootorder = lib.mkIf (espUuid != null && (systemSettings.devBoxBootOrderFirst or false)) {
    description = "Keep this ESP's boot entry first in the firmware BootOrder";
    wantedBy = [ "multi-user.target" ];
    after = [ "local-fs.target" ];
    serviceConfig = { Type = "oneshot"; ExecStart = "${devboxBoot}/bin/devbox-boot first ${lib.escapeShellArg espUuid}"; };
  };
}
