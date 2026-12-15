# Shared Steam library, user side (AINF-624; system side + why compatdata/shadercache are per user:
# system/app/shared-steam-library.nix). Every HM activation adds <sharedGamesDir>/SteamLibrary to this user's Steam
# library list (config/libraryfolders.vdf + steamapps/libraryfolders.vdf) when it is missing. Never while this user's
# Steam runs (Steam rewrites the file on exit and would drop the entry): skipped with a message, next activation adds it.
# Appends it as the next numbered library and never touches config.vdf, so the default install library stays library 0
# (Steam tools must not land in the shared one: the Steam wrapper refuses to start if they do). Never edits an entry that
# exists, never touches library 0 or the apps lists (expected: Steam fills "apps" from the
# appmanifests it finds in the library; not measured with the real client: AINF-624 hand test).
# Round trip measured on aga's real file (copy, DESK_A 2026-12-01): output = input + the new entry, byte for byte.
# Non-fatal: any error warns and the rest of the activation goes on. Fallback by hand: Steam > Settings > Storage > Add Drive.
{ lib, pkgs, userSettings, systemSettings, ... }:
let
  enabled = (systemSettings.sharedSteamLibraryEnable or false) && (userSettings.steamPackEnable or false);
  libDir = "${systemSettings.sharedGamesDir or "/home/games"}/SteamLibrary";

  apply = pkgs.writeText "steam-shared-library.py" ''
    import os, sys
    lib = sys.argv[1]
    P = "steam-shared-library: "
    root = os.path.expanduser("~/.local/share/Steam")
    files = [f for f in (os.path.join(root, "config/libraryfolders.vdf"), os.path.join(root, "steamapps/libraryfolders.vdf")) if os.path.isfile(f)]
    if not files:
        print(P + "Steam not set up for this user yet (no libraryfolders.vdf) - library added at the next activation"); sys.exit(0)
    if not os.access(os.path.join(lib, "steamapps"), os.W_OK | os.X_OK):
        print(P + lib + "/steamapps not writable by this user (not in gamers, or the group needs a re-login) - skipped"); sys.exit(0)
    uid = os.getuid()
    for pid in os.listdir("/proc"):
        if not pid.isdigit(): continue
        try:
            with open("/proc/%s/status" % pid) as f: st = f.read()
        except OSError: continue
        comm = st.split("\n", 1)[0].split("\t", 1)[-1]
        ruid = int(st.split("\nUid:\t", 1)[1].split("\t", 1)[0])
        if ruid == uid and comm in ("steam", "steamwebhelper"):
            print(P + "Steam is running - library not added now (Steam would overwrite it on exit); next activation adds it"); sys.exit(0)

    # Valve KeyValues text: "key" "value" | "key" { ... }; // comments; [$COND] tags skipped. Pairs kept as lists (order, duplicates).
    def tokens(s):
        i, n = 0, len(s)
        while i < n:
            c = s[i]
            if c.isspace(): i += 1
            elif s.startswith("//", i): i = s.find("\n", i); i = n if i < 0 else i
            elif c in "{}": yield c; i += 1
            elif c == '"':
                out = []; i += 1
                while s[i] != '"':
                    if s[i] == "\\" and i + 1 < n: out.append({"n": "\n", "t": "\t"}.get(s[i + 1], s[i + 1])); i += 2
                    else: out.append(s[i]); i += 1
                i += 1; yield ("s", "".join(out))
            elif c == "[": i = s.index("]", i) + 1
            else:
                j = i
                while j < n and not s[j].isspace() and s[j] not in '{}"': j += 1
                yield ("s", s[i:j]); i = j
    def parse(it, top):
        pairs = []
        for t in it:
            if t == "}":
                if top: raise ValueError("unbalanced }")
                return pairs
            if t == "{": raise ValueError("{ without key")
            v = next(it)
            pairs.append([t[1], parse(it, False) if v == "{" else v[1]])
        if not top: raise ValueError("missing }")
        return pairs
    def dump(pairs, d=0):
        e = lambda x: '"' + x.replace("\\", "\\\\").replace('"', '\\"') + '"'
        out = []
        for k, v in pairs:
            if isinstance(v, list): out += ["\t" * d + e(k), "\t" * d + "{"] + dump(v, d + 1) + ["\t" * d + "}"]
            else: out.append("\t" * d + e(k) + "\t\t" + e(v))
        return out
    get = lambda pairs, k: next((v for kk, v in pairs if kk.lower() == k.lower()), None)

    contentid = None
    try:
        with open(os.path.join(lib, "libraryfolder.vdf"), encoding="utf-8") as f:
            contentid = get(get(parse(tokens(f.read()), True), "libraryfolder") or [], "contentid")
    except (OSError, ValueError, StopIteration, IndexError): pass
    real = os.path.realpath(lib)
    rc = 0
    for path in files:
        try:
            with open(path, encoding="utf-8") as f: doc = parse(tokens(f.read()), True)
            lf = get(doc, "libraryfolders")
            if not isinstance(lf, list): raise ValueError("no libraryfolders block")
            if any(isinstance(v, list) and isinstance(get(v, "path"), str) and os.path.realpath(get(v, "path")) == real for k, v in lf):
                continue
            n = max([int(k) for k, v in lf if k.isdigit()] + [-1]) + 1
            entry = [["path", lib], ["label", ""]] + ([["contentid", contentid]] if isinstance(contentid, str) else []) + \
                    [["totalsize", "0"], ["update_clean_bytes_tally", "0"], ["time_last_update_verified", "0"], ["apps", []]]
            lf.append([str(n), entry])
            bak = path + ".pre-AINF-624"
            if not os.path.exists(bak):
                with open(path, "rb") as a, open(bak, "wb") as b: b.write(a.read())
            tmp = path + ".tmp-ssl"
            with open(tmp, "w", encoding="utf-8") as f: f.write("\n".join(dump(doc)) + "\n")
            os.replace(tmp, path)
            print(P + "added " + lib + " as library " + str(n) + " in " + path)
        except (OSError, ValueError, StopIteration, IndexError) as ex:
            print(P + "left " + path + " unchanged: " + repr(ex)); rc = 1
    sys.exit(rc)
  '';
in
lib.mkIf enabled {
  home.activation.steamSharedLibrary = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    run ${pkgs.python3}/bin/python3 -I ${apply} ${lib.escapeShellArg libDir} || warnEcho "steam-shared-library failed (shared Steam library not added for this user); rest of the activation continues"
  '';
}
