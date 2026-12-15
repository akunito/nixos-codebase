# Game save sync, system side of a client (AINF-579; user side: user/app/games/gamesaves-sync.nix).
# The user unit gamesaves-sync-on-exit syncs when user@ stops. Without ordering, user@ stops in parallel
# with tailscaled and NetworkManager at shutdown and the last sync can find no route to the NAS (Opus
# audit 2026-11-30, from the unit graph). After= here = user@ stops BEFORE them; at boot they are up early
# anyway, so the login is not delayed in practice.
{ lib, userSettings, ... }:
lib.mkIf (userSettings.gameSavesSyncEnable or false) {
  systemd.services."user@".after = [ "tailscaled.service" "NetworkManager.service" ];
}
