# Shared game library (AINF-623): one install dir for every gaming user of the machine (group "gamers"), so a game
# installed once is playable by all of them. Prefixes/saves stay private in each home (user/app/games/lutris-shared-library.nix).
# Group bits drift: akunito's umask is 077 on DESK_A (since AINF-609: his user manager via extraLoginUsers.umask, his shells
# via userPrivateFilesEnable) and installers/tar/cp -p set explicit modes. A directory with a default ACL ignores the umask
# (acl(5)), so files created in place get group rwX; shared-games-perms-<user> repairs moved-in or chmod'ed ones (boot + daily). It runs AS each user on that user's
# own files only: a root walk over a tree both users can write is a symlink-swap race to root (Opus audit 2026-11-29).
# Accepted risk (Diego 2026-11-29): both users can rewrite any game binary, so whatever aga runs could tamper with a
# game akunito later starts (his home + unlocked ssh agent). Mitigation is procedural: only Diego installs games.
# tmpfiles "a" (not "A": A is recursive and would walk the whole library at every boot and every deploy).
{ lib, pkgs, systemSettings, ... }:
let
  dir = systemSettings.sharedGamesDir;
  users = systemSettings.sharedGamesUsers;
  # one pass (GNU find comma operator); errors (a file vanishing while a game updates) are logged, not fatal
  fixPerms = pkgs.writeShellScript "shared-games-perms" ''
    export PATH=${lib.makeBinPath [ pkgs.findutils pkgs.coreutils pkgs.acl ]}
    [ -d ${lib.escapeShellArg dir} ] || exit 0
    # the outer \( \) matters: "," binds loosest, so without it -user filtered only the first clause (measured 2026-11-29:
    # aga's job tried to chmod akunito's files, EPERM)
    find ${lib.escapeShellArg dir} -mindepth 1 -user "$(id -u)" \( \
      \( ! -group gamers -exec chgrp -h gamers {} + \) , \
      \( -type d ! -perm -2070 -exec chmod u+rwx,g+rwxs {} + -exec setfacl -m d:g::rwX,d:m::rwX,d:o::- {} + \) , \
      \( -type f ! -perm -g+rw -exec chmod u+rw,g+rw {} + \) , \
      \( -type f -perm -u+x ! -perm -g+x -exec chmod g+x {} + \) \)
    exit 0
  '';
in
lib.mkIf (systemSettings.sharedGamesEnable or false) {
  users.groups.gamers.members = users;

  systemd.tmpfiles.rules = [
    "d ${dir} 2770 root gamers -"
    "a ${dir} - - - - d:g::rwX,d:m::rwX,d:o::-"
    "L /Games - - - - ${dir}"
  ];

  systemd.services = lib.listToAttrs (map (u: lib.nameValuePair "shared-games-perms-${u}" {
    description = "Repair group access to ${u}'s files in the shared game library (AINF-623)";
    after = [ "local-fs.target" "systemd-tmpfiles-setup.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = u;
      ExecStart = fixPerms;
      Nice = 19;
      IOSchedulingClass = "idle";
      ProtectSystem = "strict";
      ReadWritePaths = [ dir ];
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  }) users);

  systemd.timers = lib.listToAttrs (map (u: lib.nameValuePair "shared-games-perms-${u}" {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnCalendar = "daily"; Persistent = true; RandomizedDelaySec = "1h"; };
  }) users);
}
