# AINF-709: third-party Windows games run as their own unprivileged user `games`, never as the human. Imported only with systemSettings.gameIsolationEnable.
#
# Launch: Lutris (linux runner, Lutris's own gamescope OFF) -> games-run <slug> [-- <gamescope args>] (no privilege;
# connects to the owner's %t/games-session.sock) -> games-session@ (owner's user manager, host namespaces: Lutris's FHS
# hides gamescope's X socket in a private tmpfs and cannot name the games uid in an ACL) re-checks the ACLs along the
# game dir's path, starts games-pulse and gamescope -> games-launch (gamescope's child: checks that DISPLAY is that
# gamescope's private Xwayland, grants only that X server and socket to games) -> /run/games-launch/socket
# (SocketUser=owner, 0600), passing a pidfd of its gamescope ->
# games-launcher@ (User=games, one instance per connection) checks the peer (SO_PEERCRED), validates the request against
# the Nix-built game map, checks that the X socket is served by the passed gamescope (SO_PEERCRED vs pidfd), seeds the
# pinned umu runtime once, starts bwrap from an EMPTY root (store, /etc per entry, /sys ro; tmpfs /run /tmp /var; THIS
# game's home and saves, the runtime as a per-game overlay, the game dir as an overlay, the one X socket, the games pulse
# socket, /dev/dri, the pad nodes of games-pads and only their udev data; own machine-id, no LAN /etc/hosts, no
# /etc/ssh, no /etc/static), seccomp (denylist both arches; socket families x86_64 only, i386 socketcall covered by
# kernelRareNetProtoBlacklist; no new netns), pid/ipc/uts/net namespaces, no capabilities, no_new_privs ->
# entry (umu-run + pinned Proton on the launcher-seeded runtime). Killing
# games-run (Lutris "Stop") ends the session -> gamescope exits -> games-launcher@ kills the sandbox. Offline by
# default, no DNS; network = true: pasta + nftables egress allowlist inside pasta's namespace (net-inner.sh).
#
# Why no sudo (audit 2026-12-14): Lutris is a buildFHSEnv bwrap, NoNewPrivs=1 reaches everything it starts, so a
# setuid wrapper can never elevate from there. The socket-activated unit also takes the game out of the owner's user
# slice, so polkit's allow_active rules never apply to it. Plus the
# 00-games-deny polkit rule and a system-bus policy. pipewire-pulse per-client rules were bypassable by a raw-protocol
# client (recorded the mic, killed another app's stream) -> games-pulse is a private PulseAudio with only a tunnel sink,
# sandboxed, whose upstream is a separate restricted pipewire-pulse without module loading.
{ config, lib, pkgs, systemSettings, userSettings, ... }:
let
  games = systemSettings.gameIsolationGames;
  uid = systemSettings.gameIsolationUid;
  owner = userSettings.username;
  ownerUid = config.users.users.${owner}.uid;
  homeRoot = "/home/games";
  bridge = "/run/games-bridge/pulse";
  padGroup = "games-pads";
  pins = pkgs.callPackage ../../user/app/games/gaming-pins.nix { };
  protonOf = g: if (g.proton or null) == null then pins.proton
    else if g.proton == "ge11" then pins.proton11
    else if g.proton == "umu11" then pins.umuProton11
    else throw "game-isolation: ${g.slug or "?"} has unknown proton '${g.proton}' (known: ge11, umu11)";
  # GE-Proton10-34 requires sniper (steamrt3); the Proton 11 builds require steamrt4 (their toolmanifest.vdf)
  runtimeOf = g: let rt = if (g.proton or null) == null then pins.steamrt3 else pins.steamrt4; in {
    tarball = "${rt}"; inherit (rt) version codename topDir;
  };
  gamesJson = pkgs.writeText "games-isolated.json" (builtins.toJSON (lib.mapAttrs (slug: g: {
    inherit (g) dir exe;
    args = g.args or [ ];
    env = g.env or { };
    network = g.network or false;
    gameId = g.gameId or "umu-0";
    preload = g.preload or null; # relative to the games sandbox home
    dllOverrides = lib.concatStringsSep ";" ([ "winemenubuilder.exe=d" ] ++ (g.dllOverrides or [ ]));
    proton = "${protonOf g}";
    runtime = runtimeOf g;
  }) games));

  dns = lib.unique (lib.filter (a: builtins.match "[0-9.]+" a != null) (systemSettings.nameServers or [ ]));
  nftRules = pkgs.writeText "games-egress.nft" ''
    table inet games {
      chain out {
        type filter hook output priority 0; policy accept;
        oif "lo" accept
        ${lib.optionalString (dns != [ ]) ''
        ip daddr { ${lib.concatStringsSep ", " dns} } udp dport 53 accept
        ip daddr { ${lib.concatStringsSep ", " dns} } tcp dport 53 accept''}
        ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } reject
        meta nfproto ipv6 reject
      }
    }
  '';
  netInner = pkgs.writeShellScript "games-net-inner" (''
    NFT=${pkgs.nftables}/bin/nft
    RULES=${nftRules}
  '' + builtins.readFile ./game-isolation/net-inner.sh);

  entry = pkgs.writeShellScript "games-entry" (''
    export PATH=${lib.makeBinPath (with pkgs; [ coreutils ])}:$PATH
    JQ=${pkgs.jq}/bin/jq
    UMU=${pkgs.umu-launcher}/bin/umu-run
  '' + builtins.readFile ./game-isolation/entry.sh);

  importPy = pkgs.writeText "games-import-inner.py" (builtins.readFile ./game-isolation/import.py);
  probe = pkgs.writeShellScript "games-probe" "exec ${pkgs.python3}/bin/python3 -I ${pkgs.writeText "games-probe.py" (builtins.readFile ./game-isolation/probe.py)}";
  polkitProbe = pkgs.writeShellScript "games-polkit-probe" (''
    export PATH=${lib.makeBinPath [ pkgs.dbus pkgs.coreutils pkgs.gnugrep ]}
  '' + builtins.readFile ./game-isolation/polkit-probe.sh);

  seccomp = pkgs.runCommandCC "games-seccomp.bpf" { buildInputs = [ pkgs.libseccomp ]; } ''
    cc -O2 -Wall -o gen ${./game-isolation/seccomp-gen.c} -lseccomp
    ./gen $out
  '';
  # i386 side of the filter, checked from inside the sandbox by the probe: raw int 0x80 (no libc), and a glibc-linked
  # program whose sockets go through socketcall (must keep working: old-WoW64 32-bit Wine)
  seccompTest32 = pkgs.pkgsi686Linux.runCommandCC "games-seccomp-test32" { } ''
    $CC -O1 -static -nostdlib -ffreestanding -fno-stack-protector -fno-pie -no-pie -o $out ${./game-isolation/seccomp-test32.c}
  '';
  seccompGlibc32 = pkgs.pkgsi686Linux.runCommandCC "games-seccomp-glibc32" { } ''
    $CC -O1 -Wall -o $out ${./game-isolation/seccomp-glibc32.c}
  '';
  hosts = pkgs.writeText "games-hosts" "127.0.0.1 localhost\n::1 localhost\n";
  clients = [ "${launch}/libexec/games-launch.py" "${importer}/libexec/games-import.py" ];
  # JSON inside a Python string literal: true/false/null and every string survive as Python values
  pyHeader = vars: "import json as _j\n" + lib.concatStrings (lib.mapAttrsToList (k: v: "${k} = _j.loads(${builtins.toJSON (builtins.toJSON v)})\n") vars);
  launcher = pkgs.writeText "games-launcher.py" (pyHeader {
    BWRAP = "${pkgs.bubblewrap}/bin/bwrap"; PASTA = "${pkgs.passt}/bin/pasta"; NETINNER = "${netInner}";
    ENTRY = "${entry}"; PROBE = "${probe}"; POLKIT_PROBE = "${polkitProbe}"; IMPORT_PY = "${importPy}";
    PYTHON = "${pkgs.python3}/bin/python3"; GAMES_JSON = "${gamesJson}"; GAMES_UID = uid; GAMES_GID = uid;
    OWNER_UID = ownerUid; CLIENTS = clients; HOME_ROOT = homeRoot; BRIDGE = bridge; PAD_GROUP = padGroup;
    EMPTY = "${pkgs.writeText "empty" ""}"; HOSTS = "${hosts}"; SECCOMP = "${seccomp}"; SH = "${pkgs.bash}/bin/sh";
    TAR = "${pkgs.gnutar}/bin/tar"; XZ_BIN = "${pkgs.xz}/bin"; SECCOMP_TEST32 = "${seccompTest32}"; SECCOMP_GLIBC32 = "${seccompGlibc32}";
  } + builtins.readFile ./game-isolation/launcher.py);

  grant = pkgs.writeShellApplication {
    name = "games-grant";
    runtimeInputs = with pkgs; [ jq acl coreutils ];
    text = ''
      GAMES_JSON=${gamesJson}
      GAMES_USER=games
      GAMES_UID=${toString uid}
      ROOTS=${lib.escapeShellArg (lib.concatStringsSep " " systemSettings.gameIsolationVolumeRoots)}
    '' + builtins.readFile ./game-isolation/games-grant.sh;
  };

  socketPath = "/run/games-launch/socket";
  # client scripts live in libexec so the launcher can recognise them in the peer's cmdline
  pyClient = name: file: vars: pkgs.runCommand name { } ''
    mkdir -p $out/bin $out/libexec
    { echo '#!${pkgs.python3}/bin/python3 -I'; printf '%s' ${lib.escapeShellArg (pyHeader vars)}; cat ${file}; } > $out/libexec/${name}.py
    chmod +x $out/libexec/${name}.py
    ln -s ../libexec/${name}.py $out/bin/${name}
  '';
  gsExes = [ "${pkgs.gamescope}/bin/.gamescope-wrapped" "${pkgs.gamescope}/bin/gamescope" ];
  sessionSocket = "%t/games-session.sock";
  launch = pyClient "games-launch" ./game-isolation/games-launch.py {
    GS_EXES = gsExes; REAPER_EXES = [ "${pkgs.gamescope}/bin/gamescopereaper" ]; NO_HOST_SELECTION = true;
    GAMES_JSON = "${gamesJson}"; SOCKET = socketPath; SS = "${pkgs.iproute2}/bin/ss";
    GAMES_USER = "games"; GAMES_UID = uid; XHOST = "${pkgs.xhost}/bin/xhost"; SETFACL = "${pkgs.acl}/bin/setfacl";
  };
  session = pyClient "games-session" ./game-isolation/games-session.py {
    GAMESCOPE = "${pkgs.gamescope}/bin/gamescope"; LAUNCH = "${launch}/bin/games-launch";
    GAMES_JSON = "${gamesJson}"; GRANT = "${grant}/bin/games-grant"; SYSTEMCTL = "${pkgs.systemd}/bin/systemctl";
  };
  run = pyClient "games-run" ./game-isolation/games-run.py { SESSION_SOCKET = sessionSocket; };
  importer = pyClient "games-import" ./game-isolation/games-import.py { SOCKET = socketPath; MAX_BYTES = 20 * 1024 * 1024 * 1024; };

  pulsePa = pkgs.writeText "games-pulse.pa" (builtins.readFile ./game-isolation/pulse.pa);
  # games-pulse's upstream: a SECOND pipewire-pulse (owner uid) that serves only games-pulse, restricted and with module
  # loading off. Measured 2026-12-14: a restricted address alone still accepted load-module (an .so path = code in the
  # owner's pipewire-pulse); the server-wide switch would also hit the owner's own server, hence a separate instance.
  upstreamDir = "/run/user/${toString ownerUid}/games-upstream";
  upstreamConf = pkgs.writeText "games-pulse-upstream.conf" (builtins.toJSON {
    "context.properties" = { };
    "context.spa-libs" = { "audio.convert.*" = "audioconvert/libspa-audioconvert"; "support.*" = "support/libspa-support"; };
    "context.modules" = [
      { name = "libpipewire-module-protocol-native"; }
      { name = "libpipewire-module-client-node"; }
      { name = "libpipewire-module-adapter"; }
      { name = "libpipewire-module-metadata"; }
      { name = "libpipewire-module-protocol-pulse"; args = {
          "server.address" = [ { address = "unix:${upstreamDir}/native"; "client.access" = "restricted"; } ];
          "pulse.allow-module-loading" = false;
          "server.dbus-name" = "";
        }; }
    ];
    # every client of this instance (only games-pulse can reach it): no recording, no volume changes on the owner's
    # devices. Matches all clients, so a raw client cannot dodge it by choosing its own properties (the bypass measured
    # on per-app rules in the owner's instance).
    "pulse.rules" = [ { matches = [ { "client.api" = "~.*"; } ]; actions.quirks = [ "block-record-stream" "block-source-volume" "block-sink-volume" ]; } ];
  });

  # /home/games = a fixed-size ext4 image (no btrfs quota: simple quotas set an incompat flag on the owner's home fs).
  # Sparse, NOCOW, on the root fs (outside /home, so no home snapshot or backup of the owner ever includes it).
  image = "/var/lib/games/home.img";
  imageSetup = pkgs.writeShellScript "games-home-image" ''
    set -eu
    export PATH=${lib.makeBinPath (with pkgs; [ coreutils e2fsprogs e2fsprogs.bin util-linux ])}
    if [ -e ${image} ]; then
      # before every mount (never on a mounted image): -p fixes what is safe, exit >= 4 = needs a human, mount refused
      mountpoint -q ${homeRoot} && exit 0
      rc=0; e2fsck -p ${image} || rc=$?
      [ "$rc" -lt 4 ] || { echo "games-home-image: e2fsck -p ${image} exit $rc, run e2fsck by hand" >&2; exit 1; }
      exit 0
    fi
    install -d -m 0700 /var/lib/games
    tmp=${image}.new
    rm -f "$tmp"; touch "$tmp"; chattr +C "$tmp" 2>/dev/null || true
    truncate -s ${toString systemSettings.gameIsolationImageGB}G "$tmp"
    mkfs.ext4 -q -m 0 -L games-home -E lazy_itable_init=1,lazy_journal_init=1 "$tmp"
    chmod 0600 "$tmp"; mv "$tmp" ${image}
  '';
  homeSetup = pkgs.writeShellScript "games-home-setup" ''
    set -eu
    export PATH=${lib.makeBinPath (with pkgs; [ coreutils util-linux ])}
    h=${homeRoot}
    mountpoint -q "$h" || { echo "games-home: $h is not mounted" >&2; exit 1; }
    # root touches only $h and overlay/*; everything inside sandbox-home is made AS games (no root walk in a tree games owns)
    chown games:games "$h"; chmod 0700 "$h"
    for d in overlay ${lib.concatMapStringsSep " " (s: "overlay/${s} overlay/${s}/upper overlay/${s}/work") (lib.attrNames games)}; do
      [ -L "$h/$d" ] && { echo "games-home: $h/$d is a symlink" >&2; exit 1; }
      mkdir -p "$h/$d"; chown games:games "$h/$d"; chmod 0700 "$h/$d"
    done
    ${lib.concatMapStrings (s: ''
      m=$h/overlay/${s}/machine-id
      [ -L "$m" ] && { echo "games-home: $m is a symlink" >&2; exit 1; }
      [ -s "$m" ] || { od -An -N16 -tx1 /dev/urandom | tr -d ' \n' > "$m"; echo >> "$m"; chown games:games "$m"; chmod 0444 "$m"; }
    '') (lib.attrNames games)}
    # per game: its own home (HOME in the sandbox), saves (bound at ~/GameSaves), pressure-vessel var; one runtime store
    setpriv --reuid games --regid games --clear-groups --inh-caps=-all \
      mkdir -p "$h/runtime" ${lib.concatMapStringsSep " " (s: "\"$h/sandbox-home/${s}/prefixes\" \"$h/sandbox-home/${s}/run/pulse\" \"$h/sandbox-home/${s}/GameSaves\" \"$h/sandbox-home/${s}/.local/share/umu\" \"$h/saves/${s}\" \"$h/umu-var/${s}\"") (lib.attrNames games)}
  '';
  padRules = lib.concatMapStrings (id: let p = lib.splitString ":" id; in ''
    SUBSYSTEM=="input", KERNEL=="event*|js*", ENV{ID_INPUT_JOYSTICK}=="1", ENV{ID_INPUT_KEYBOARD}!="1", ENV{ID_INPUT_MOUSE}!="1", ENV{ID_INPUT_TOUCHPAD}!="1", ATTRS{idVendor}=="${lib.elemAt p 0}", ATTRS{idProduct}=="${lib.elemAt p 1}", GROUP="${padGroup}", MODE="0660"
  '') systemSettings.gameIsolationPadIds;

  # saves of the games user -> its own NAS hub (never akunito's); unit sandboxed, network only to the hub
  sync = systemSettings.gameIsolationSavesSyncEnable;
  hub = systemSettings.gameIsolationSavesHub;
  syncHost = userSettings.gameSavesSyncHost;
  knownHosts = pkgs.writeText "games-sync-known-hosts" "${syncHost} ${userSettings.gameSavesSyncHostKey}\n";
  syncScript = pkgs.writeShellScript "games-saves-sync" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath (with pkgs; [ unison openssh coreutils util-linux ])}
    s=/var/lib/games-sync
    [ -f $s/id_ed25519 ] || { ssh-keygen -q -t ed25519 -N "" -C "gamesaves-${hub}@games" -f $s/id_ed25519; echo "games-saves-sync: new key $s/id_ed25519.pub; add it to gameSavesHubKeys.${hub} (NAS_PROD)"; }
    mkdir -p $s/unison $s/backups
    export UNISON=$s/unison
    rc=0
    unison ${homeRoot}/saves "ssh://${userSettings.gameSavesSyncHostUser}@${syncHost}/${systemSettings.gameSavesHubDir}/${hub}/saves" \
      -batch -auto -prefer newer -copyonconflict -times -perms 0 -dontchmod -fastcheck true -links false \
      -backup 'Name *' -backuploc central -backupdir $s/backups -maxbackups 3 \
      -ignore 'Name .unison.*' -ignore 'Name *.unison.tmp' -logfile $s/unison.log -terse \
      -sshargs "-i $s/id_ed25519 -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o UserKnownHostsFile=${knownHosts} -o StrictHostKeyChecking=yes -o ConnectTimeout=15" || rc=$?
    case $rc in 0|1|2) ;; *) exit "$rc" ;; esac
  '';
in
{
  assertions = [
    { assertion = uid < 61184 && uid >= 1000; message = "gameIsolationUid must be a fixed uid in 1000..61183 (below DynamicUser and every subuid range)"; }
    { assertion = lib.all (u: lib.all (r: uid < r.startUid || uid >= r.startUid + r.count) (u.subUidRanges or [ ])) (lib.attrValues config.users.users);
      message = "gameIsolationUid lies inside a subUidRanges entry"; }
    { assertion = !(lib.elem "games" (config.users.groups.users.members or [ ])) && config.users.users.games.group == "games"
        && lib.all (g: g == padGroup) config.users.users.games.extraGroups;
      message = "the games user must never be in group users (or any group but ${padGroup})"; }
    { assertion = lib.all (s: builtins.match "[a-z0-9][a-z0-9-]{0,63}" s != null) (lib.attrNames games);
      message = "gameIsolationGames: slugs must match [a-z0-9][a-z0-9-]{0,63}"; }
    { assertion = lib.all (g: lib.hasPrefix "/" g.dir && !(lib.hasInfix ".." g.dir) && !(lib.hasInfix ".." g.exe)
        && lib.any (r: lib.hasPrefix "${r}/" g.dir) systemSettings.gameIsolationVolumeRoots) (lib.attrValues games);
      message = "gameIsolationGames: dir must be absolute, under gameIsolationVolumeRoots, without '..'"; }
    # polkit sorts rules files by name across /etc/polkit-1/rules.d and the package dirs; ours must come first
    { assertion = let names = lib.sort (a: b: a < b) (map (n: lib.removePrefix "polkit-1/rules.d/" n)
          (lib.filter (lib.hasPrefix "polkit-1/rules.d/") (lib.attrNames config.environment.etc)));
        in names != [ ] && lib.head names == "00-games-deny.rules";
      message = "00-games-deny.rules must sort first in /etc/polkit-1/rules.d"; }
    { assertion = !(lib.any (r: lib.any (c: lib.hasInfix "games" (c.command or "")) (r.commands or [ ]) || (r.runAs or "") == "games")
          config.security.sudo.extraRules);
      message = "game-isolation: no sudo path to the games user (Lutris's NoNewPrivs; the launcher socket replaces it)"; }
    { assertion = !(systemSettings.sharedGamesEnable or false);
      message = "gameIsolationEnable and sharedGamesEnable both use /home/games"; }
    { assertion = !sync || builtins.match "[a-z0-9_-]{1,32}" hub != null && hub != (userSettings.gameSavesSyncHub or "");
      message = "gameIsolationSavesHub must be set and differ from the human's hub"; }
  ];

  users.groups.games.gid = uid;
  users.groups.${padGroup} = { };
  users.users.games = {
    inherit uid;
    group = "games";
    extraGroups = [ padGroup ];
    isSystemUser = true;
    home = homeRoot;
    createHome = false;
    shell = "${pkgs.shadow}/bin/nologin";
  };

  # tmpfs over /run, /tmp in the sandbox; this is the only bridge, 0750 owner:games
  systemd.tmpfiles.rules = [
    "d /run/games-bridge 0750 ${owner} games -"
    "d ${bridge} 0750 ${owner} games -"
  ] ++ lib.optional sync "d /var/lib/games-sync 0700 games games -";

  systemd.services.games-home-image = {
    description = "Create the games user's home image once, e2fsck -p it before every mount (AINF-709)";
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = imageSetup; };
    restartIfChanged = false;
  };
  systemd.mounts = [{
    what = image;
    where = homeRoot;
    type = "ext4";
    # nofail: a local mount otherwise gets an implicit Before=local-fs.target, and with After= the image service
    # (default deps → After=basic.target) that closed a cycle local-fs→mount→image→basic→sysinit→local-fs; systemd
    # broke it by dropping tmpfiles-setup & co. and SDDM had no EGL → black screens (gen 1038, 2026-12-15)
    options = "loop,nodev,nosuid,nofail";
    # boot ordering: the image (created or e2fsck'd) strictly before the mount, and a failed fsck keeps it unmounted
    requires = [ "games-home-image.service" ];
    after = [ "games-home-image.service" ];
    wantedBy = [ "multi-user.target" ];
  }];
  systemd.services.games-home = {
    description = "Ownership and layout of the games user's home (AINF-709)";
    requires = [ "home-games.mount" ];
    after = [ "home-games.mount" ];
    wantedBy = [ "multi-user.target" ];
    restartIfChanged = false;
    serviceConfig = { Type = "oneshot"; RemainAfterExit = true; ExecStart = homeSetup; };
  };

  # the launcher: socket owned by the owner (0600), one games-launcher@ instance per connection, as games
  systemd.sockets.games-launcher = {
    description = "Games launcher socket (AINF-709)";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = socketPath;
      Accept = true;
      SocketUser = owner;
      SocketMode = "0600";
      DirectoryMode = "0755";
      MaxConnections = 8;
    };
  };
  systemd.services."games-launcher@" = {
    description = "Games launcher instance (AINF-709)";
    requires = [ "games-home.service" ];
    after = [ "games-home.service" ];
    restartIfChanged = false;
    serviceConfig = {
      User = "games";
      Group = "games";
      ExecStart = "${pkgs.python3}/bin/python3 -I ${launcher}";
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      KillMode = "control-group";
      NoNewPrivileges = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectClock = true;
      ProtectHostname = true;
      UMask = "0077";
      # keep the instance out of the owner's slice: polkit must never see it as part of the owner's active session
      Slice = "system-games.slice";
    };
  };

  environment.etc."polkit-1/rules.d/00-games-deny.rules".text = ''
    // AINF-709: nothing the games user (or a game) asks of polkit is ever authorized. Measured 2026-12-14: without this,
    // a sessionless uid under akunito's user slice was authorized for udisks mount, NetworkManager, reboot, suspend.
    polkit.addRule(function (action, subject) {
      if (subject.user == "games") { return polkit.Result.NO; }
    });
  '';

  # dbus-broker: the games user may not call methods on or own names on the system bus (the sandbox also hides it)
  services.dbus.packages = [ (pkgs.writeTextDir "share/dbus-1/system.d/zz-games-deny.conf" ''
    <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
     "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
    <busconfig>
      <policy user="games">
        <deny send_type="method_call"/>
        <deny own="*"/>
      </policy>
    </busconfig>
  '') ];

  services.udev.extraRules = padRules;

  environment.systemPackages = [ run launch grant importer ];

  # one game session per connection, in the owner's user manager (host namespaces, outside any Lutris FHS)
  systemd.user.sockets.games-session = {
    description = "Isolated game sessions (AINF-709)";
    unitConfig.ConditionUser = owner;
    wantedBy = [ "sockets.target" ];
    socketConfig = { ListenStream = sessionSocket; Accept = true; SocketMode = "0600"; MaxConnections = 4; };
  };
  systemd.user.services."games-session@" = {
    description = "Isolated game session (AINF-709)";
    unitConfig.ConditionUser = owner;
    serviceConfig = {
      ExecStart = "${session}/bin/games-session";
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      KillMode = "control-group";
    };
  };


  # akunito's private PulseAudio for the games uid (started by games-run). bwrap: no network, only its own socket dir
  # and akunito's pipewire-pulse socket; a parser bug in it reaches akunito only through those two sockets.
  systemd.user.services.games-pulse-upstream = {
    description = "Restricted pipewire-pulse serving only games-pulse (AINF-709)";
    unitConfig.ConditionUser = owner;
    serviceConfig = {
      ExecStart = "${pkgs.pipewire}/bin/pipewire -c ${upstreamConf}";
      RuntimeDirectory = "games-upstream";
      RuntimeDirectoryMode = "0700";
      Restart = "on-failure";
    };
  };
  systemd.user.services.games-pulse = {
    description = "PulseAudio bridge for the games user (AINF-709)";
    unitConfig.ConditionUser = owner;
    requires = [ "games-pulse-upstream.service" ];
    after = [ "games-pulse-upstream.service" ];
    serviceConfig = {
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.bubblewrap}/bin/bwrap --unshare-all --die-with-parent --new-session --cap-drop ALL"
        "--ro-bind /nix /nix --ro-bind /etc /etc --proc /proc --dev /dev --tmpfs /tmp --tmpfs /run"
        "--bind ${bridge} ${bridge} --ro-bind ${upstreamDir}/native /run/upstream-pulse/native"
        "--clearenv --setenv HOME /tmp --setenv XDG_RUNTIME_DIR /tmp"
        "-- ${pkgs.pulseaudio}/bin/pulseaudio -n --daemonize=no --disallow-module-loading --disallow-exit"
        "--exit-idle-time=-1 --use-pid-file=no --system=no --log-target=stderr -F ${pulsePa}"
      ];
      Restart = "on-failure";
    };
  };

  systemd.services.games-saves-sync = lib.mkIf sync {
    description = "Sync the games user's saves with its own NAS hub (AINF-709)";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = "games";
      Group = "games";
      ExecStart = syncScript;
      Nice = 19;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "20min";
      IPAddressDeny = "any";
      IPAddressAllow = syncHost;
      RestrictAddressFamilies = [ "AF_INET" "AF_UNIX" ];
      ProtectSystem = "strict";
      ProtectHome = "tmpfs";
      BindPaths = [ "${homeRoot}/saves" ];
      ReadWritePaths = [ "/var/lib/games-sync" ];
      PrivateTmp = true;
      PrivateDevices = true;
      NoNewPrivileges = true;
      CapabilityBoundingSet = "";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      LockPersonality = true;
      SystemCallFilter = [ "@system-service" ];
    };
  };
  systemd.timers.games-saves-sync = lib.mkIf sync {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitActiveSec = "10min"; };
  };
}
