# Registry games (AINF-623) set up for THIS user on every HM activation: Lutris yml <slug>-shared.yml, pga.db row
# (upsert by slug, keeps id/playtime/lastplayed; other rows with that slug → installed=0), cover art + banner from the
# entry's optional `cover`/`banner` image paths (written only when missing). Non-fatal: a failure
# warns and the rest of the HM activation goes on (aga's autodeploy would otherwise skip her later HM steps). Install dirs are shared
# (systemSettings.sharedGamesDir, system/app/shared-games.nix); prefixes are private: per-game ~/Games/<slug>, or one
# fixed prefix (lutrisPrefixFixed). The registry is the source of truth: hand edits to a *-shared.yml are overwritten.
# Proton: wine.version is the pinned name and system.env.PROTONPATH the store path. Measured on Lutris 0.5.22
# 2026-11-29: version "ge-proton" forces PROTONPATH=GE-Proton (latest) over any env; a version name Lutris cannot find
# in runners/wine (0.5.23 also scans Steam's compatibilitytools.d, proton.py _iter_proton_locations) selects the umu
# executable but keeps the game-level version; an env PROTONPATH with a non-"ge-proton" version always wins
# (update_proton_env never overwrites it), so every pinned Proton runs from its store path for every user.
{ lib, pkgs, userSettings, systemSettings, config, ... }:
let
  registryPath = userSettings.lutrisSharedLibraryRegistry or null;
  enabled = registryPath != null;
  registry = if enabled then import registryPath else [ ];
  pins = pkgs.callPackage ./gaming-pins.nix { };
  # registry field proton: absent = the default pin; "ge11" = pins.proton11; "umu11" = pins.umuProton11. A game on a non-default Proton always gets
  # its own prefix ~/Games/<slug>, also for a lutrisPrefixFixed user: a Proton 11 launch would upgrade the shared
  # prefix every other game of that user runs in.
  protonOf = g: if (g.proton or null) == null then pins.proton
    else if g.proton == "ge11" then pins.proton11
    else if g.proton == "umu11" then pins.umuProton11
    else throw "lutris-shared-library: ${g.slug} has unknown proton '${g.proton}' (known: ge11, umu11)";
  home = config.home.homeDirectory;
  sharedDir = systemSettings.sharedGamesDir or "/home/games";
  fixedPrefix = userSettings.lutrisPrefixFixed or "";

  # local, already cropped images (cover 264x352, banner 184x69): upstream image URLs are mutable, a changed image would
  # fail a fixed-output hash and with it the whole HM build of every user
  art = g: key: if builtins.hasAttr key g then "${g.${key}}" else null;

  games = map (g: {
    inherit (g) slug name;
    directory = "${sharedDir}/${g.dir}";
    exe = "${sharedDir}/${g.dir}/${g.exe}";
    workingDir = if g ? workingDir then "${sharedDir}/${g.dir}/${g.workingDir}" else null;
    args = g.args or null;
    prefix = if fixedPrefix != "" && (g.proton or null) == null then fixedPrefix else "${home}/Games/${g.slug}";
    env = (g.env or { }) // { PROTONPATH = "${protonOf g}"; };
    version = (protonOf g).version;
    cover = art g "cover";
    banner = art g "banner";
  }) registry;

  data = pkgs.writeText "lutris-shared-library.json" (builtins.toJSON games);

  apply = pkgs.writeText "lutris-shared-library.py" ''
    import json, os, shutil, sqlite3, sys, time
    games = json.load(open(sys.argv[1]))
    home = os.path.expanduser("~")
    data_dir = os.path.join(home, ".local/share/lutris")
    # mirrors Lutris 0.5.22 settings.py: CONFIG_DIR = ~/.config/lutris if it exists, else DATA_DIR
    cfg = os.path.join(home, ".config/lutris")
    if not os.path.exists(cfg):
        cfg = data_dir
    gdir = os.path.join(cfg, "games")
    os.makedirs(gdir, exist_ok=True)
    q = lambda v: json.dumps(v, ensure_ascii=False)  # JSON string = YAML double-quoted scalar; keys quoted too (YAML 1.1 reads a bare ON as True)
    changed = []
    for g in games:
        lines = ["game:", "  exe: " + q(g["exe"]), "  prefix: " + q(g["prefix"])]
        if g["workingDir"]: lines.append("  working_dir: " + q(g["workingDir"]))
        if g["args"]: lines.append("  args: " + q(g["args"]))
        lines += ["system:", "  disable_runtime: true", "  env:"]
        lines += ["    %s: %s" % (q(k), q(v)) for k, v in sorted(g["env"].items())]
        lines += ["wine:", "  version: " + q(g["version"]), ""]
        text = "\n".join(lines)
        path = os.path.join(gdir, g["slug"] + "-shared.yml")
        try:
            old = open(path).read()
        except FileNotFoundError:
            old = None
        if old != text:
            tmp = path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f: f.write(text)
            os.replace(tmp, path)
            changed.append(g["slug"])
        for kind, sub in (("cover", "coverart"), ("banner", "banners")):
            if not g[kind]: continue
            d = os.path.join(data_dir, sub); os.makedirs(d, exist_ok=True)
            dst = os.path.join(d, g["slug"] + ".jpg")
            if not os.path.lexists(dst):
                shutil.copyfile(g[kind], dst); os.chmod(dst, 0o644)
    db = os.path.join(data_dir, "pga.db")
    if not os.path.isfile(db):
        print("lutris-shared-library: no pga.db yet (Lutris never started) - rows are added on the next activation")
        sys.exit(0)
    c = sqlite3.connect(db, timeout=15)
    now = int(time.time())
    for g in games:
        row = c.execute("select id from games where slug=? order by id limit 1", (g["slug"],)).fetchone()
        vals = (g["name"], g["directory"], g["slug"] + "-shared")
        if row:
            c.execute("update games set name=?, runner='wine', platform='Windows', directory=?, configpath=?, installed=1, installed_at=coalesce(installed_at,?) where id=?", vals + (now, row[0]))
            c.execute("update games set installed=0 where slug=? and id<>?", (g["slug"], row[0]))
        else:
            c.execute("insert into games (name, sortname, slug, runner, platform, directory, configpath, installed, installed_at, playtime) values (?,?,?, 'wine', 'Windows', ?, ?, 1, ?, 0)", (g["name"], g["name"], g["slug"], g["directory"], g["slug"] + "-shared", now))
    c.commit(); c.close()
    # Lutris 0.5.22 caches exe paths in ~/.cache/lutris/game-paths.json and rebuilds it only when the file is missing
    # (path_cache.build_path_cache): after a path change every moved game showed "Missing" (2026-11-29). Drop it so the
    # next Lutris start rebuilds it; a Lutris already running keeps its in-memory copy until restarted.
    if changed:
        try: os.remove(os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.join(home, ".cache"), "lutris/game-paths.json"))
        except FileNotFoundError: pass
    print("lutris-shared-library: %d games registered, yml rewritten: %s" % (len(games), ", ".join(changed) or "none"))
  '';
in
lib.mkIf enabled {
  home.activation.lutrisSharedLibrary = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${pkgs.python3}/bin/python3 -I ${apply} ${data} || warnEcho "lutris-shared-library failed (games not updated for this user); rest of the activation continues"
  '';
}
