# Game save hub (AINF-579): the NAS side of the ~/GameSaves sync. Each client machine/user has its own
# key, pinned (restrict + from=) to a Unison server inside a bubblewrap sandbox that sees ONLY its hub
# dir <gameSavesHubDir>/<hub>: aga's key cannot read or write Diego's saves and no key gets a shell.
# Layout: <hub>/saves = the synced tree (client root2), <hub>/.unison = server-side archives,
# <hub>/backups = hub-side copies of overwritten/deleted files (UNISONBACKUPDIR: the client sends its own
# -backupdir, a path that does not exist in the sandbox, and every overwrite on the hub then failed with
# "Cannot find canonical name", rc=3 — Opus audit 2026-11-30).
# The sandbox sees unison's store closure only, not /nix/store: the client picks the root path, and the
# NAS store holds decrypted *-source copies with secrets/domains.nix (audit: a hub key could copy them out).
# The dir lives in ssdpool/workstation_backups: ZFS auto-snapshots (frequent=4 × 15 min, hourly=24,
# daily=7 measured 2026-11-30), so about a week of hub history.
# Client side: user/app/games/gamesaves-sync.nix. Flags: gameSavesHubEnable, gameSavesHubDir,
# gameSavesHubKeys = { <hub> = [ "from=\"<tailnet IP>\" ssh-ed25519 … comment" … ]; }.
# Client and server take pkgs.unison from the same flake input (one store path on DESK, DESK_A and
# NAS_PROD, 2026-11-30); unison >= 2.52 also tolerates mismatched versions.
{ lib, pkgs, systemSettings, userSettings, ... }:
let
  user = userSettings.username;
  dir = systemSettings.gameSavesHubDir;
  hubs = systemSettings.gameSavesHubKeys or { };
  closure = pkgs.closureInfo { rootPaths = [ pkgs.unison ]; };
  server = pkgs.writeShellApplication {
    name = "gamesaves-unison-server";
    runtimeInputs = [ pkgs.util-linux ];
    bashOptions = [ "nounset" "pipefail" ];
    text = ''
      hub="''${1:-}"
      cmd="''${SSH_ORIGINAL_COMMAND:-}"
      [[ "$hub" =~ ^[a-z0-9_-]{1,32}$ ]] || { logger -t gamesaves-hub "DENY bad hub [$hub]"; exit 1; }
      # noise filter only (root and prefs come from the client): 2.54 sends "unison -server __new-rpc-mode"
      case "$cmd" in
        "unison -server"|"unison -server "*) ;;
        *) logger -t gamesaves-hub "DENY [$hub]: $cmd"; echo "gamesaves-hub: denied" >&2; exit 1 ;;
      esac
      root="${dir}/$hub"
      [ -d "$root/saves" ] && [ -d "$root/.unison" ] && [ -d "$root/backups" ] || { logger -t gamesaves-hub "missing $root"; exit 1; }
      binds=()
      while IFS= read -r p; do binds+=(--ro-bind "$p" "$p"); done < ${closure}/store-paths
      logger -t gamesaves-hub "sync [$hub] from ''${SSH_CLIENT%% *}"
      exec ${pkgs.bubblewrap}/bin/bwrap --unshare-all --die-with-parent --new-session \
        --dev /dev --proc /proc --tmpfs /tmp \
        "''${binds[@]}" \
        --bind "$root" "$root" \
        --clearenv --setenv HOME "$root" --setenv UNISON "$root/.unison" --setenv UNISONBACKUPDIR "$root/backups" \
        --setenv PATH /nonexistent \
        --setenv LANG C.UTF-8 \
        --chdir "$root" \
        ${pkgs.unison}/bin/unison -server
    '';
  };
in
lib.mkIf (systemSettings.gameSavesHubEnable or false) {
  assertions = lib.concatLists (lib.mapAttrsToList (hub: keys:
    [{ assertion = builtins.match "[a-z0-9_-]{1,32}" hub != null; message = "gameSavesHubKeys: bad hub name ${hub}"; }]
    ++ map (k: { assertion = lib.hasPrefix "from=" k; message = "gameSavesHubKeys.${hub} entries must start with from=\"<tailnet IP>\": ${k}"; }) keys
  ) hubs);

  # options joined with commas: a space would end the option list and sshd would reject the line
  users.users.${user}.openssh.authorizedKeys.keys = lib.concatLists (lib.mapAttrsToList (hub: keys:
    map (k: "restrict,command=\"${server}/bin/gamesaves-unison-server ${hub}\",${k}") keys) hubs);

  systemd.tmpfiles.rules = [ "d ${dir} 0700 ${user} users -" ]
    ++ lib.concatMap (hub: [
      "d ${dir}/${hub} 0700 ${user} users -"
      "d ${dir}/${hub}/saves 0700 ${user} users -"
      "d ${dir}/${hub}/.unison 0700 ${user} users -"
      "d ${dir}/${hub}/backups 0700 ${user} users -"
    ]) (lib.attrNames hubs);
}
