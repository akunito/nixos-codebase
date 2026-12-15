# Shared Steam library (AINF-624): one Steam library folder in the shared game dir (AINF-623, system/app/shared-games.nix)
# so a game installed by one gaming user is installed for all of them. Each user's Steam lists it as an extra library
# (user/app/games/steam-shared-library.nix writes the libraryfolders.vdf entry).
# Steam puts a game's Proton prefix and shader cache INSIDE the game's library (<lib>/steamapps/compatdata/<appid>,
# shadercache/<appid>). Shared, they would mix both users' saves, and Wine refuses a prefix owned by another uid
# ("is not owned by you"). So in each user's Steam namespace (Steam always runs in its bubblewrap FHS on NixOS) those two
# dirs are bind-mounted from ~/.local/share/steam-shared-library/; outside Steam they are empty, immutable root:root 0755
# dirs, so nothing can create a shared prefix there, and the wrapper refuses to start Steam when they are not intact.
# The bind source is NOT the user's own steamapps/compatdata: a prefix moved between that and the shared library (Steam's
# "Move install folder") crosses a mount (rename = EXDEV) and, if both were the same dir, a copy-then-delete would delete
# the prefix it just copied onto itself (reasoned, not measured: Steam's move was not run).
# extraBwrapArgs are spliced unquoted into the wrapper's bash array (nixpkgs build-fhsenv-bubblewrap), after the
# automatic "--bind /home /home", and extraPreBwrapCmds runs earlier in the same script: the array set there expands
# to nothing for a user without access to the library (non-gamers), so their Steam still starts.
# Risk (decision for Diego, AINF-624; AINF-623 accepted the same for Lutris): every gamers member can rewrite every game
# binary in the library, so code planted by one account runs as the other when they start that game.
{ config, lib, pkgs, systemSettings, userSettings, ... }:
let
  enabled = systemSettings.sharedSteamLibraryEnable or false;
  libDir = "${systemSettings.sharedGamesDir}/SteamLibrary";
  apps = "${libDir}/steamapps";
  users = systemSettings.sharedGamesUsers;
  q = lib.escapeShellArg;
  shared = "d:g::rwX,d:m::rwX,d:o::-";

  # Tool lists shared with the reclaim helper and its test; provenance there.
  inherit (import ./shared-steam-library-tools.nix) toolDirRe toolIds warnDirRe warnIds;

  # Moves the calling user's tools out of the shared library into their library 0 (rules + measurements in the script).
  # In PATH too: the manual fallback is the same command, run as the owner.
  reclaimPkg = pkgs.writeShellScriptBin "steam-shared-tools-reclaim" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.findutils pkgs.gnugrep pkgs.gawk pkgs.acl pkgs.libnotify ]}
    export SSL_APPS=${q apps} SSL_TOOL_RE=${q toolDirRe} SSL_TOOL_IDS=${q (lib.concatStringsSep " " toolIds)} SSL_LIB=${./steam-manifest-lib.sh}
    unset SSL_PROC SSL_TEST_HOOK
    exec ${pkgs.bash}/bin/bash ${./steam-shared-tools-reclaim.sh} "$@"
  '';
  reclaim = "${reclaimPkg}/bin/steam-shared-tools-reclaim";

  # ReadWritePaths makes one bind mount per path and rename(2) across two mounts is EXDEV even on one filesystem
  # (measured 2026-12-01 with systemd-run ProtectSystem=strict: two paths -> "Invalid cross-device link", their common
  # parent -> renamed). So the unit gets the common parent of the library and the user's home (/home on DESK_A).
  commonDir = a: b:
    let r = lib.concatStringsSep "/" (lib.lists.commonPrefix (lib.splitString "/" a) (lib.splitString "/" b));
    in if r == "" then "/" else r;

  # Exit 0 = safe (bind targets intact, no executing tool in the library, bind sources created); else message +
  # notification + refused.txt, exit 1. Warnings (shared-steam-library-tools.nix) never block.
  check = pkgs.writeShellScript "steam-shared-library-check" ''
    set -u
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.libnotify ]} LC_ALL=C
    source ${./steam-manifest-lib.sh}
    apps=${q apps}
    bad=""; fix=""; warn=""
    for d in "$apps" "$apps/compatdata" "$apps/shadercache"; do
      if [[ -L $d || ! -d $d ]]; then bad="$d is missing or a symlink"; break; fi
      if [[ $(stat -c %u -- "$d") != 0 ]]; then bad="$d is not owned by root"; break; fi
    done
    if [[ -z $bad ]]; then
      re=${q toolDirRe}; wre=${q warnDirRe}
      ids=" ${lib.concatStringsSep " " toolIds} "; wids=" ${lib.concatStringsSep " " warnIds} "
      declare -A seen=()
      # $1 refuse|warn, $2 dir name ("" if unknown), $3 manifest path or "", $4 owner
      tool() {
        local t="" src="$apps/common/$2" dst='~/.local/share/Steam/steamapps' ds='~/.local/state/steam-shared-library/displaced/manual'
        if [[ $1 == refuse ]]; then
          t+=$'\n'"Owned by $4: checked and moved back automatically (as $4, only while no Steam of any user runs, only when fully installed) at $4's next Steam start or exit, or within ~10 min by steam-shared-autoupdate-$4. If it stays: as $4, with Steam closed in BOTH sessions, run steam-shared-tools-reclaim (the same checked move) and read why in journalctl -t steam-shared-tools-reclaim. If it still stays (e.g. a download that never finished), set the shared copy aside; Steam installs it again next to the game and the next run moves it:"
          t+=$'\n'"  mkdir -p $ds"
          if [[ -n $2 && $2 != */* && $2 != . && $2 != .. ]] && [[ -e $src || -L $src ]]; then
            t+=$'\n'"  mv -T --no-copy --update=none-fail $(printf %q "$src") $ds/$(printf %q "$2")"
          fi
          [[ -n $3 ]] && t+=$'\n'"  mv -T --no-copy --update=none-fail $(printf %q "$3") $ds/$(printf %q "''${3##*/}")"
          bad="Steam tools in the shared library (they must stay in each user's own library)"; fix+=$t; return
        fi
        t+=$'\n'"As $4, with Steam closed in BOTH sessions:"
        if [[ -z $2 ]]; then :
        elif [[ $2 == */* || $2 == . || $2 == .. ]]; then
          t+=$'\n'"  installdir '$2' in $3 is not a plain folder name: check that manifest by hand, nothing to move for it"
        elif [[ -e $src || -L $src ]]; then
          t+=$'\n'"  mv -T --no-copy --update=none-fail $(printf %q "$src") $dst/common/$(printf %q "$2")"
        fi
        [[ -n $3 ]] && t+=$'\n'"  mv -T --no-copy --update=none-fail $(printf %q "$3") $dst/$(printf %q "''${3##*/}")"
        t+=$'\n'"  (if mv says the target exists, that user already has it: delete the shared copy instead, rm -r of the same source paths)"
        warn+=$t
      }
      for m in "$apps"/appmanifest_*.acf; do
        [[ -e $m || -L $m ]] || continue
        id=''${m##*/appmanifest_}; id=''${id%.acf}
        # the same strict reader as steam-shared-tools-reclaim (steam-manifest-lib.sh): what it rejects is refused here
        if ! readman "$m"; then
          bad=''${bad:-"an appmanifest in the shared library fails the strict manifest rules"}
          fix+=$'\n'"$m: $why. As $(stat -c %U -- "$m"), with Steam closed in BOTH sessions, set it aside (mkdir -p ~/.local/state/steam-shared-library/displaced/manual; mv -T --no-copy --update=none-fail $(printf %q "$m") ~/.local/state/steam-shared-library/displaced/manual/$(printf %q "''${m##*/}")) or rm it"
          continue
        fi
        dir=$mf_installdir
        if [[ $ids == *" $id "* || ( -n $dir && $dir =~ $re ) ]]; then k=refuse
        elif [[ $wids == *" $id "* || ( -n $dir && $dir =~ $wre ) ]]; then k=warn
        else continue; fi
        tool $k "$dir" "$m" "$(stat -c %U -- "$m")"; [[ -n $dir ]] && seen[$dir]=1
      done
      for c in "$apps"/common/*; do
        n=''${c##*/}
        [[ ( -e $c || -L $c ) && -z ''${seen[$n]:-} ]] || continue
        if [[ $n =~ $re ]]; then tool refuse "$n" "" "$(stat -c %U -- "$c")"
        elif [[ $n =~ $wre ]]; then tool warn "$n" "" "$(stat -c %U -- "$c")"; fi
      done
    fi
    if [[ -z $bad ]] && ${reclaim} --busy; then
      bad="a Steam tool move of this user is running or was interrupted (~/.local/state/steam-shared-library/staging not empty); it finishes as soon as no Steam of any user runs: close Steam in both sessions and start it again, or run steam-shared-tools-reclaim (log: journalctl -t steam-shared-tools-reclaim)"
    fi
    s="$HOME/.local/share/steam-shared-library"
    if [[ -z $bad ]] && ! mkdir -p "$s/compatdata" "$s/shadercache"; then bad="cannot create $s"; fi
    st="''${XDG_STATE_HOME:-$HOME/.local/state}/steam-shared-library"
    if [[ -n $warn ]]; then
      wmsg="Shared Steam library ${libDir}: Steamworks Shared / Steam Controller Configs are in it. Steam is allowed to start, but both users can modify them. To move them back:$warn
    Details: AINF-624, docs/user-modules/gaming.md (Shared Steam library)."
      echo "$wmsg" >&2
      # notify once per change, not at every Steam start
      if mkdir -p "$st" && [[ $(cat "$st/warning.txt" 2>/dev/null) != "$wmsg" ]]; then
        printf '%s\n' "$wmsg" > "$st/warning.txt"
        notify-send -a Steam "Shared Steam library: warning" "$wmsg
    (saved in $st/warning.txt)" 2>/dev/null || true
      fi
    else
      rm -f "$st/warning.txt" 2>/dev/null
    fi
    [[ -z $bad ]] && exit 0
    msg="Steam NOT started: shared Steam library ${libDir} is not safe to use: $bad.$fix
    Details: AINF-624, docs/user-modules/gaming.md (Shared Steam library)."
    echo "$msg" >&2
    mkdir -p "$st" && printf '%s\n' "$msg" > "$st/refused.txt" && msg="$msg
    (saved in $st/refused.txt)"
    notify-send -u critical -a Steam "Steam not started" "$msg" 2>/dev/null || true
    exit 1
  '';

  # "Update only when launched" (AutoUpdateBehavior 1) on every game of the shared library, so the Steam of the other,
  # idle session never updates a game under a player (Diego 2026-12-01). Runs AS each user on that user's own
  # appmanifests: the replacement file is created by that same user, so the owner does not change (root writing in a
  # tree both users can write would be a symlink race). Only while no Steam/steamcmd of any uid runs: a running Steam may
  # write its in-memory manifest back over ours (assumed, not measured). Fails closed when /proc hides other uids
  # (hidepid, ProtectProc): it cannot tell then whether the other user's Steam runs. Silent when there is nothing to do.
  autoUpdate = pkgs.writeText "steam-shared-autoupdate.py" ''
    import os, re, stat, sys
    apps = sys.argv[1]
    uid = os.getuid()
    try:  # canary: pid 1 is root's, so it is visible only if other uids' processes are
        with open("/proc/1/status") as f: other = int(f.read().split("\nUid:\t", 1)[1].split("\t", 1)[0]) != uid
    except (OSError, IndexError, ValueError):
        other = False
    if not other:
        print("cannot see other uids' processes in /proc (hidepid/ProtectProc?): nothing changed"); sys.exit(0)
    for pid in os.listdir("/proc"):
        if not pid.isdigit(): continue
        try:
            with open("/proc/%s/comm" % pid) as f: comm = f.read().strip()
        except OSError: continue
        if comm in ("steam", "steamwebhelper", "steamcmd"): sys.exit(0)
    done = []
    key = re.compile(r'^(\t"AutoUpdateBehavior"\t\t")([^"]*)(")$', re.M)
    anchor = re.compile(r'^\t"StateFlags"\t\t"[^"]*"$', re.M)
    for n in sorted(os.listdir(apps)):
        if not (n.startswith("appmanifest_") and n.endswith(".acf")): continue
        p = os.path.join(apps, n)
        tmp = os.path.join(apps, "." + n + ".ssl-tmp")
        made = False
        try:
            st = os.lstat(p)
            if not stat.S_ISREG(st.st_mode) or st.st_uid != uid: continue
            # the other member can swap the name between lstat and open: no symlink (O_NOFOLLOW), no blocking FIFO open
            # (O_NONBLOCK), the opened inode must be the lstat'ed regular file, at most 64 KiB
            fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
            try:
                fs = os.fstat(fd)
                if not stat.S_ISREG(fs.st_mode) or (fs.st_dev, fs.st_ino) != (st.st_dev, st.st_ino) or fs.st_size > 65536:
                    print("%s: swapped while opened or larger than 64 KiB, skipped" % n); continue
                b = os.read(fd, 65537)
            finally:
                os.close(fd)
            if len(b) > 65536: print("%s: larger than 64 KiB, skipped" % n); continue
            t = b.decode("utf-8")
            m = key.search(t)
            if m:
                if m.group(2) == "1": continue
                t2 = t[:m.start(2)] + "1" + t[m.end(2):]
            else:
                a = anchor.search(t)
                if not a: print("%s: no StateFlags line, left unchanged" % n); continue
                t2 = t[:a.end()] + '\n\t"AutoUpdateBehavior"\t\t"1"' + t[a.end():]
            try:
                ts = os.lstat(tmp)
                if not stat.S_ISREG(ts.st_mode) or ts.st_uid != uid:
                    print("%s: %s exists and is not my regular file, skipped" % (n, tmp)); continue
                os.unlink(tmp)
            except FileNotFoundError: pass
            fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_WRONLY | os.O_CLOEXEC, 0o600)
            made = True
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(t2); f.flush(); os.fchmod(f.fileno(), stat.S_IMODE(st.st_mode))
            os.replace(tmp, p); made = False
            done.append(n)
        except (OSError, UnicodeDecodeError) as e:
            print("%s: %r, skipped" % (n, e))
        finally:
            if made:
                try: os.unlink(tmp)
                except OSError: pass
    if done: print("AutoUpdateBehavior=1 set in: " + ", ".join(done))
  '';
in
lib.mkIf enabled {
  assertions = [
    { assertion = systemSettings.sharedGamesEnable or false; message = "sharedSteamLibraryEnable needs sharedGamesEnable (the gamers group and /home/games)"; }
    { assertion = userSettings.steamPackEnable or false; message = "sharedSteamLibraryEnable needs steamPackEnable"; }
  ];

  # Group-shared dirs root-owned so neither user can chmod/chown them; Steam creates everything below.
  # steamapps has no sticky bit on purpose: with +t the other user's steamcmd reported success but left the appmanifest
  # it did not own unwritten (measured 2026-12-01; Steam replaces files, it does not write in place). So a member could
  # rmdir/rename the two empty bind targets: +i makes them immutable (no rmdir, no rename, no entries), and the Steam
  # wrapper refuses to start if they are not root-owned real dirs anyway. Removing the library needs `chattr -i` first.
  systemd.tmpfiles.rules = [
    "d ${libDir} 2770 root gamers -"
    "a ${libDir} - - - - ${shared}"
    "d ${apps} 2770 root gamers -"
    "a ${apps} - - - - ${shared}"
    "d ${apps}/common 2770 root gamers -"
    "a ${apps}/common - - - - ${shared}"
    "d ${apps}/compatdata 0755 root root -"
    "d ${apps}/shadercache 0755 root root -"
    "h ${apps}/compatdata - - - - +i"
    "h ${apps}/shadercache - - - - +i"
  ];

  # Fail closed: a user who can write the library gets the binds or no Steam at all (a Steam without the binds would
  # create group-writable prefixes shared by both users). Users who cannot reach the library start Steam unchanged.
  # The check-then-bwrap window is not atomic: this guards against accidents (Steam, a cleanup), not against a member
  # racing it on purpose (that member can already rewrite every game binary).
  environment.systemPackages = [ reclaimPkg ];

  programs.steam.package = pkgs.steam.override {
    extraPreBwrapCmds = ''
      # AINF-624: per-user Proton prefixes + shader cache for the shared library (system/app/shared-steam-library.nix)
      shared_steam_binds=()
      if [[ -w ${q libDir} || -w ${q apps} ]]; then
        ${reclaim} || true
        ${check} || exit 1
        shared_steam_binds=(--bind "$HOME/.local/share/steam-shared-library/compatdata" ${q "${apps}/compatdata"} --bind "$HOME/.local/share/steam-shared-library/shadercache" ${q "${apps}/shadercache"})
        # after Steam exits: this script execs bwrap under the same PID ($$); double fork so bwrap is not its parent
        ( ${reclaim} --after-pid $$ </dev/null >/dev/null 2>&1 & )
      fi
    '';
    extraBwrapArgs = [ ''"''${shared_steam_binds[@]}"'' ];
  };

  # Reclaim first: autoUpdate would otherwise set "update only when launched" on a tool's manifest before it moves.
  systemd.services = lib.listToAttrs (map (u: lib.nameValuePair "steam-shared-autoupdate-${u}" {
    description = "Shared Steam library: move ${u}'s Steam tools back + update-on-launch for ${u}'s games (AINF-624)";
    after = [ "local-fs.target" "systemd-tmpfiles-setup.service" ];
    unitConfig.ConditionPathIsDirectory = apps;
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "10min";
      User = u;
      ExecStart = [ "-${reclaim}" "${pkgs.python3}/bin/python3 -I ${autoUpdate} ${apps}" ];
      Nice = 19;
      ProtectSystem = "strict";
      ReadWritePaths = [ (commonDir apps config.users.users.${u}.home) ];
      PrivateTmp = true;
      NoNewPrivileges = true;
    };
  }) users);

  # every 10 min: a game installed (manifest written with Steam's default) gets the flag, and a tool Steam put next to a
  # game goes back to its owner's library 0, at the first moment no Steam runs
  systemd.timers = lib.listToAttrs (map (u: lib.nameValuePair "steam-shared-autoupdate-${u}" {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "2min"; OnUnitActiveSec = "10min"; };
  }) users);
}
