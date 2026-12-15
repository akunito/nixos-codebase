# claude-sync, system side of a client (AINF-664; user side: user/app/claude-code/claude-sync.nix).
# At shutdown every Claude session pushes its last turns and releases its lease from inside user@. Without ordering,
# user@ stops in parallel with the network: LAPTOP_X13's log had "Network is unreachable" in most of its shutdowns
# (2026-12-11), and every lease left waiting for its 20-minute TTL. After= here = user@ stops BEFORE them.
# network.target and not only NetworkManager: wpa_supplicant is ordered before that target and before nothing else.
# At boot network.target waits for the network services to have started, not for a connection.
{ lib, systemSettings, ... }:
lib.mkIf (systemSettings.claudeSyncEnable or false) {
  systemd.services."user@".after = [ "network.target" "tailscaled.service" ];
}
