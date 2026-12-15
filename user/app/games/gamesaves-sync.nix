# Game save sync (AINF-579): two-way Unison between ~/GameSaves and this user's hub on the NAS
# (system/app/gamesaves-hub.nix). Every prefix/bottle links its save dirs into ~/GameSaves
# (scripts/redirect-game-saves.sh), so this one tree is all there is to sync.
# Runs: 3 min after the user manager starts, every 10 min, and once when the user manager stops. With
# linger (DESK) that is shutdown/reboot only, not logout; system/app/gamesaves-client.nix orders user@
# after tailscaled/NetworkManager so the network is still up then. user@'s stop timeout (1 min) caps it.
# Conflicts (one file changed on both sides): the newer wins (-prefer newer) and -copyonconflict keeps the
# loser next to it as "<name> (conflict_on_YYYY-MM-DD)", synced everywhere and never rotated away. Measured
# (Opus audit 2026-11-30): without it a fresh "new game" slot with a newer mtime silently replaced the real
# save on the hub and then on every machine. Exception, measured: delete on one side vs modify on the
# other ends with the file DELETED everywhere and the content only as "<name> (conflict_on_…_was_deleted)":
# the game no longer sees it, rename it back by hand (needs a machine offline for days + slot rotation).
# Plain overwrites/deletes are also backed up: locally in ~/.local/share/gamesaves-sync/backups, on the hub
# in <hub>/backups (last 3 each), plus ZFS snapshots.
# confirmbigdel (default on) aborts a run that would delete EVERYTHING under a sync path (rc=3). With one
# -path per top-level bucket (the dirs redirect-game-saves.sh creates) the check applies to each bucket,
# so an emptied Local or Roaming cannot wipe the hub and every other machine; partial deletions inside a
# bucket do propagate.
# -fastcheck true: a same-size rewrite less than ~2 s after a version a sync just copied stays unsynced until
# the file changes again (measured); accepted, a full content scan of ~500 MB every 10 min is not.
# Key: ~/.ssh/gamesaves_ed25519, created by the activation if missing, no passphrase (the timer has no
# agent). It only opens the sandboxed Unison server for this hub (restrict + from= + forced command), so
# its public half goes into gameSavesHubKeys.<hub> on NAS_PROD and a NAS deploy follows.
# Lost client state (~/.local/state/gamesaves-sync) leaves a hub archive behind and the next run fails:
# run `gamesaves-sync -ignorearchives` once.
# Flags: gameSavesSyncEnable, gameSavesSyncHub, gameSavesSyncHost, gameSavesSyncHostUser, gameSavesSyncHostKey (user);
# gameSavesHubDir (system, the same value as on the NAS).
{ lib, pkgs, userSettings, systemSettings, config, ... }:
let
  enabled = userSettings.gameSavesSyncEnable or false;
  hub = userSettings.gameSavesSyncHub or "";
  host = userSettings.gameSavesSyncHost;
  home = config.home.homeDirectory;
  key = "${home}/.ssh/gamesaves_ed25519";
  state = "${home}/.local/state/gamesaves-sync";
  knownHosts = pkgs.writeText "gamesaves-known-hosts" "${host} ${userSettings.gameSavesSyncHostKey}\n";
  remote = "ssh://${userSettings.gameSavesSyncHostUser}@${host}/${systemSettings.gameSavesHubDir}/${hub}/saves";

  sync = pkgs.writeShellApplication {
    name = "gamesaves-sync";
    runtimeInputs = with pkgs; [ unison openssh util-linux coreutils ];
    bashOptions = [ "nounset" "pipefail" ];
    text = ''
      mkdir -p "${state}/unison" "${home}/.local/share/gamesaves-sync/backups"
      [ -d "${home}/GameSaves" ] || { echo "no ~/GameSaves; nothing to sync"; exit 0; }
      [ -f "${key}" ] || { echo "missing ${key} (created by the home-manager activation)" >&2; exit 1; }
      # one run at a time: the timer and the shutdown run can overlap
      exec 9>"${state}/lock"
      flock -w 120 9 || { echo "another gamesaves-sync is still running" >&2; exit 1; }
      export UNISON="${state}/unison"
      rc=0
      unison "${home}/GameSaves" "${remote}" \
        -batch -auto -prefer newer -copyonconflict -times -perms 0 -dontchmod -fastcheck true \
        -backup 'Name *' -backuploc central -backupdir "${home}/.local/share/gamesaves-sync/backups" -maxbackups 3 \
        -path Documents -path Local -path LocalLow -path Roaming -path SavedGames \
        -ignore 'Name .unison.*' -ignore 'Name *.unison.tmp' \
        -logfile "${state}/unison.log" -terse \
        -sshargs "-i ${key} -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o UserKnownHostsFile=${knownHosts} -o StrictHostKeyChecking=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4" \
        "$@" || rc=$?
      # unison 2.54: 0 all synced; 1 something skipped (conflict/props); 2 non-fatal failures, which
      # includes "Transfer aborted" for a file a game rewrote mid-copy (measured 2026-11-30, the next run
      # copies it); 3 fatal (unreachable, big deletion, archive mismatch)
      case $rc in
        0) ;;
        1|2) echo "unison exit $rc: some items were skipped or aborted; the next run retries (details: ${state}/unison.log)" ;;
        *) echo "unison exit $rc (see ${state}/unison.log)" >&2; exit "$rc" ;;
      esac
    '';
  };
in
lib.mkIf enabled {
  assertions = [{ assertion = builtins.match "[a-z0-9_-]{1,32}" hub != null; message = "gameSavesSyncHub must be set (a-z0-9_-) when gameSavesSyncEnable"; }];

  home.packages = [ sync ];

  home.activation.gamesavesSyncKey = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    if [ ! -f "${key}" ]; then
      run mkdir -p -m 700 "${home}/.ssh"
      run ${pkgs.openssh}/bin/ssh-keygen -q -t ed25519 -N "" -C "gamesaves-${hub}@$(${pkgs.hostname}/bin/hostname)" -f "${key}"
      noteEcho "gamesaves-sync: new key ${key}.pub; add it to gameSavesHubKeys.${hub} (NAS_PROD) and deploy the NAS"
    fi
  '';

  systemd.user.services.gamesaves-sync = {
    Unit.Description = "Sync ~/GameSaves with the NAS hub (AINF-579)";
    Service = {
      Type = "oneshot";
      ExecStart = "${sync}/bin/gamesaves-sync";
      Nice = 19;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "20min";
    };
  };
  systemd.user.timers.gamesaves-sync = {
    Unit.Description = "Sync ~/GameSaves with the NAS hub every 10 min (AINF-579)";
    Timer = { OnStartupSec = "3min"; OnUnitActiveSec = "10min"; };
    Install.WantedBy = [ "timers.target" ];
  };
  # last sync when the user manager stops. X-RestartIfChanged=false: a home-manager switch that changes
  # this unit would otherwise stop it, i.e. run a sync in the middle of the activation.
  systemd.user.services.gamesaves-sync-on-exit = {
    Unit = {
      Description = "Sync ~/GameSaves with the NAS hub when the user manager stops (AINF-579)";
      X-RestartIfChanged = false;
    };
    Service = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/true";
      ExecStop = "${sync}/bin/gamesaves-sync";
      TimeoutStopSec = "50s";
    };
    Install.WantedBy = [ "default.target" ];
  };
}
