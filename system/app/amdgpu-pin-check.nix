# amdgpu-pin-check (AINF-616): weekly check whether the pinned AMD GPU kernel + linux-firmware (nixpkgs-amdgpu,
# system/hardware/amdgpu-stack-pin.nix) should be bumped; keeps one Plane ticket "[amdgpu-pin] bump recommended …"
# in AINF for Claude, Telegram (weekly topic) when it opens one. Criteria + dedupe: scripts/amdgpu-pin-check.py.
# Runs on VPS_PROD (always on, Plane credentials in /etc/secrets/claude-mcp.env, relay allowed from 100.64.0.6).
# The pins file, flake.nix, flake.lock and the bump script are baked in from the DEPLOYED commit as single files
# (path literals, not the repo: the repo carries decrypted secrets): VPS deploys weekly on Friday, the timer runs on
# Saturday, so a bump pushed during the week is seen. A ticket closed for the same pin+channel state is not reopened.
{ config, lib, pkgs, systemSettings, userSettings, ... }:

let
  s = systemSettings;
  tree = pkgs.runCommand "amdgpu-pin-check-tree" { } ''
    install -Dm644 ${../../flake.nix} $out/flake.nix
    install -Dm644 ${../../flake.lock} $out/flake.lock
    install -Dm644 ${../hardware/amdgpu-stack-pins.nix} $out/system/hardware/amdgpu-stack-pins.nix
    install -Dm755 ${../../scripts/amdgpu-stack-bump.sh} $out/scripts/amdgpu-stack-bump.sh
    install -Dm755 ${../../scripts/amdgpu-pin-check.py} $out/libexec/amdgpu-pin-check.py
  '';
  args = lib.escapeShellArgs ([
    "--bump" "${tree}/scripts/amdgpu-stack-bump.sh"
    "--max-patch-behind" (toString (s.amdgpuPinCheckMaxPatchBehind or 3))
    "--max-age-days" (toString (s.amdgpuPinCheckMaxAgeDays or 28))
    "--firmware-days" (toString (s.amdgpuPinCheckFirmwareDays or 60))
  ] ++ lib.optional (s.amdgpuPinCheckTelegram or true) "--telegram");
  check = pkgs.writeShellScriptBin "amdgpu-pin-check" ''
    export PATH=${lib.makeBinPath [ pkgs.bash pkgs.python3 config.nix.package pkgs.curl pkgs.coreutils pkgs.gnused pkgs.gnugrep ]}
    exec python3 -I ${tree}/libexec/amdgpu-pin-check.py ${args} "$@"
  '';
in
lib.mkIf (s.amdgpuPinCheckEnable or false) {
  environment.systemPackages = [ check ]; # `amdgpu-pin-check --dry-run [--set channel.kernel=7.3.9]` by hand
  systemd.services.amdgpu-pin-check = {
    description = "AINF-616: is a bump of the pinned AMD GPU kernel/firmware recommended? (Plane ticket for Claude)";
    after = [ "network-online.target" "tailscaled.service" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = userSettings.username; # /etc/secrets/claude-mcp.env is akunito 0400
      ExecStart = "${check}/bin/amdgpu-pin-check";
      Nice = 15;
      IOSchedulingClass = "idle";
      MemoryMax = "6G"; # three nixpkgs evaluations in a row (pinned, lock, channel)
      TimeoutStartSec = "45min";
      # Sandbox, tested 2026-12-01 as a transient unit on X13 with these exact properties: nix eval --impure +
      # fetchTarball works through the daemon socket on the read-only /, /etc/secrets/claude-mcp.env (in /etc, so
      # ProtectHome does not touch it) stays readable, /home shows nothing, /tmp is private. ~akunito is never read:
      # HOME and the nix fetcher/eval cache live in the CacheDirectory.
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = "tmpfs";
      RestrictSUIDSGID = true;
      CacheDirectory = "amdgpu-pin-check";
      Environment = [ "HOME=/var/cache/amdgpu-pin-check" "XDG_CACHE_HOME=/var/cache/amdgpu-pin-check" ];
      Restart = "on-failure";
      RestartSec = "30min";
    };
    unitConfig = { StartLimitIntervalSec = "6h"; StartLimitBurst = 4; };
  };
  systemd.timers.amdgpu-pin-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = s.amdgpuPinCheckCalendar or "Sat *-*-* 10:00:00"; Persistent = true; RandomizedDelaySec = "30min"; };
  };
}
