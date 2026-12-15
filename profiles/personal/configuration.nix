# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{
  lib,
  systemSettings,
  ...
}:
let
  priv = (import ../../lib/import-private.nix ./configuration-private.nix (_: { early = [ ]; mid = [ ]; late = [ ]; })) { inherit lib systemSettings; };
in
{
  imports =
    [ ../work/configuration.nix # Personal is essentially work system + games.
      ../../system/hardware-configuration.nix
      ../../system/packages/system-basic-tools.nix # Basic system packages (vim, rsync, cryptsetup, etc.)
      ../../system/packages/system-network-tools.nix # Advanced networking tools (nmap, traceroute, etc.)
      ../../system/app/gamemode.nix # GameMode for performance tuning (This is breaking my system, probably AMDGPU driver related)
    ] ++ priv.early ++ [ # AINF-644 P2: private modules, each fragment in place (module order = package order)
      ../../system/app/steam.nix
      ../../system/app/proton.nix
      ../../system/app/shared-games.nix # shared game library for all gaming users (self-gates on sharedGamesEnable; AINF-623)
      ../../system/app/shared-steam-library.nix # shared Steam library, per-user prefixes (self-gates on sharedSteamLibraryEnable; AINF-624)
      ../../system/app/gamesaves-client.nix # user@ stops before tailscaled/NM so the shutdown save sync has network (self-gates on gameSavesSyncEnable; AINF-579)
      ../../system/app/claude-sync-client.nix # user@ stops before tailscaled/NM so Claude sessions can push and release their leases at shutdown (self-gates on claudeSyncEnable; AINF-664)
      ../../system/app/starcitizen.nix # Kernel tweaks only (packages in games.nix)
      ../../system/hardware/nfs_client.nix # NFS share directories over network
      ../../system/hardware/keychron.nix # Keychron keyboard udev rules for WebHID access
      ../../system/security/sudo.nix
      ../../system/security/gpg.nix
      ../../system/security/blocklist.nix
      ../../system/security/firewall.nix
    ]
    ++ lib.optional (systemSettings.kernelRareNetProtoBlacklist or false) ../../system/security/rare-net-protocols.nix # no autoload of rare socket families/protocols (AINF-709)
    ++ lib.optional (systemSettings.gameIsolationEnable or false) ../../system/app/game-isolation.nix # third-party Windows games as the user `games` in a bwrap sandbox (AINF-709)
    ++ lib.optional (systemSettings.nolvusEnable or false) ../../system/app/nolvus.nix # Nolvus Skyrim modlist tooling (dashboard FHS env, Fluorine nix-ld libs, /Nolvus link)
    ++ lib.optional (systemSettings.nfsServerEnable or false) ../../system/hardware/nfs_server.nix # Export local directories over NFS (DESK shares its Games drives)
  ++ lib.optional (systemSettings.webcamControlsEnable or false) ../../system/hardware/webcam-controls.nix # Persist v4l2 webcam controls across reboot/hotplug
    ++ lib.optional (systemSettings.rpiDebugProbeEnable or false) ../../system/hardware/rpi-debug-probe.nix # SWD flashing of Pico boards
    ++ lib.optional (systemSettings.inputHardeningEnable or false) ../../system/hardware/input-hardening.nix # AINF-708: no user process reads the keyboards
    ++ lib.optional (systemSettings.agentSudoEnable or false) ../../system/security/agent-sudo.nix # AINF-717: deploy helper + narrow NOPASSWD list
    ++ lib.optional (systemSettings.win11VmctlEnable or false) ../../system/app/win11-vmctl.nix # AINF-717: win11 guest control wrapper, NOPASSWD
    ++ lib.optional (systemSettings.xhciWatchdogEnable or false) ../../system/hardware/xhci-watchdog.nix # Rebind an xHCI controller after "HC died"
    ++ lib.optional (systemSettings.usbWakeGuardEnable or false) ../../system/hardware/usb-wake-guard.nix # Keep listed USB devices from waking the machine, log the waking IRQ
    ++ lib.optional ((systemSettings.usbPortDisableDevices or [ ]) != [ ]) ../../system/hardware/usb-port-disable.nix # Disable the USB port of listed devices on enumeration (AINF-625)
    ++ lib.optional (systemSettings.networkBondingEnable or false) ../../system/hardware/network-bonding.nix # Network bonding (LACP)
    ++ lib.optional (systemSettings.prometheusWorkstationExporterEnable or false) ../../system/app/prometheus-workstation-exporter.nix # Lightweight metrics exporter for workstations
    ++ priv.mid
    ++ lib.optional (systemSettings.infraNotifyEnable or false) ../../system/app/infra-notify.nix # deploy announcements to Infra Alerts (AINF-368)
    ++ lib.optional (systemSettings.wifiAuditEnable or false) ../../system/security/wifi-audit.nix # WiFi security audit toolkit (aircrack-ng + hashcat + wireshark)
    ++ lib.optional ((systemSettings.rgbOffOpenrgbArgs or [ ]) != [ ] || (systemSettings.rgbOffUsbDevices or [ ]) != [ ]) ../../system/hardware/rgb-off.nix # one-shot OpenRGB at boot/resume/hotplug (RGB off, Tartarus colour)
    ++ lib.optional (systemSettings.devBoxEnable or false) ../../system/hardware/devbox.nix # unattended dev/test box: Sway autologin, watchdog, BootNext hand-off (winsub on DESK_A_DEV)
    ++ lib.optional (systemSettings.tmpHygieneEnable or false) ../../system/hardware/tmp-hygiene.nix # /tmp on root disk: cleanOnBoot + 3d age on Claude/opencode scratch (AINF-436)
    ++ lib.optional (systemSettings.zramSwapEnable or false) ../../system/hardware/zram.nix # zram swap ahead of the disk swap + zram sysctls (AINF-443)
    ++ lib.optional (systemSettings.wolEnable or false) ../../system/hardware/wol.nix # Persist Wake-on-LAN arming on a dedicated NIC (woken by pfSense)
    ++ lib.optional (systemSettings.llamaServerEnable or false) ../../system/app/llama-server.nix # Local LLM inference server (llama.cpp Vulkan, OpenAI-compatible)
    ++ lib.optional (systemSettings.ollamaServerEnable or false) ../../system/app/ollama-server.nix # Local LLM inference server (Ollama ROCm; serves BOTH /v1 and /api/chat)
    ++ lib.optional (systemSettings.vramSamplerEnable or false) ../../system/app/vram-sampler.nix # Longitudinal VRAM peak tracking (answers "what does the desktop ACTUALLY peak at", which no snapshot can)
    ++ priv.late
    ++ lib.optional (systemSettings.nixExtraCachesEnable or false) ../../system/app/nix-extra-caches.nix # pwndbg + nix-community Cachix substituters (AINF-445)
    ++ lib.optional (systemSettings.developmentToolsEnable or false) ../../system/app/adb.nix; # adb/fastboot udev rules + adbusers group (binaries via development.nix)
}

