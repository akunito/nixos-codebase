# Pinned gaming stack, user side (AINF-615, flag gamingStackPinEnable). Pins come from ./gaming-pins.nix; the umu
# wrapper (UMU_RUNTIME_UPDATE=0) is in ./games-heavy.nix, Steam's compat tool in system/app/steam.nix.
# - Lutris: runners/wine/GE-Proton-pinned -> pinned GE-Proton, set as the wine runner's default version, so games
#   without a version (and new installs) get it instead of "ge-proton" (= umu downloads the latest GE at launch:
#   Lutris 0.5.22 get_default_wine_version returns GE_PROTON_LATEST). The alias name never changes on a bump, so a yml
#   naming it cannot be stranded: a version name Lutris cannot find falls back to the LATEST GE (measured 2026-11-29).
#   A game-level "ge-proton" counts as unset (wine.py read_version_from_config), so those games get the pinned one too.
#   Other explicit versions ("Proton - Experimental") are left alone: scripts/lutris-pin-proton.sh moves them.
# - Lutris runtime auto-update off (auto_update_runtime=False in lutris.conf). A Lutris that is running during the
#   activation rewrites lutris.conf from memory on its next setting change; the next activation sets it again.
# - umu: the pinned Steam Linux Runtime is installed into ~/.local/share/umu/steamrt3 the way umu 1.4.4 installs it
#   (tarball top dir swapped in, .installed.ok, umu -> _v2-entry-point); with UMU_RUNTIME_UPDATE=0 umu never moves it.
#   Skipped while a game runs from it; retried at the next activation.
# Every step is non-fatal: a failure warns and the rest of the HM activation goes on.
{ lib, pkgs, userSettings, ... }:
let
  pins = pkgs.callPackage ./gaming-pins.nix { };
  protonAlias = "GE-Proton-pinned";

  lutrisConfig = pkgs.writeText "gaming-pins-lutris.py" ''
    import configparser, io, os, sys, yaml

    version = sys.argv[1]
    home = os.path.expanduser("~")
    # mirrors Lutris 0.5.22 settings.py: CONFIG_DIR = ~/.config/lutris if it exists, else DATA_DIR
    cfg = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.join(home, ".config"), "lutris")
    if not os.path.exists(cfg):
        cfg = os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.join(home, ".local/share"), "lutris")

    def atomic_write(path, text):
        tmp = path + ".gaming-pins.tmp"
        with open(tmp, "w") as f:
            f.write(text)
        os.replace(tmp, path)

    runners = os.path.join(cfg, "runners")
    os.makedirs(runners, exist_ok=True)
    path = os.path.join(runners, "wine.yml")
    data = {}
    if os.path.exists(path):
        with open(path) as f:
            data = yaml.safe_load(f) or {}
    wine = data.get("wine") or {}
    if wine.get("version") != version:
        wine["version"] = version
        data["wine"] = wine
        atomic_write(path, yaml.safe_dump(data, default_flow_style=False))
        print("gaming-pins: Lutris wine default version -> " + version)

    path = os.path.join(cfg, "lutris.conf")
    conf = configparser.RawConfigParser()
    conf.read(path)
    if conf.get("lutris", "auto_update_runtime", fallback=None) != "False":
        if not conf.has_section("lutris"):
            conf.add_section("lutris")
        conf.set("lutris", "auto_update_runtime", "False")
        buf = io.StringIO()
        conf.write(buf)
        atomic_write(path, buf.getvalue())
        print("gaming-pins: Lutris runtime auto-update off")
  '';

  umuRuntime = pkgs.writeShellScript "gaming-pins-umu-runtime" ''
    set -euo pipefail
    export PATH=${lib.makeBinPath (with pkgs; [ coreutils gawk gnutar xz procps util-linux ])}
    tarball=$1 version=$2 codename=$3
    umu="''${XDG_DATA_HOME:-$HOME/.local/share}/umu"
    rt="$umu/steamrt3"
    ver_of() { awk -F'\t' -v c="$codename" '$1 == c { print $2; exit }' "$1/VERSIONS.txt" 2>/dev/null || true; }
    # pressure-vessel's srt-bwrap lives for the whole session with argv[0] "$rt/pressure-vessel/libexec/..." (measured
    # 2026-11-30, umu 1.4.4). A launch still in umu's python (before the container) does not match; it uses whichever tree
    # $rt names when the container starts, so the exchange below is safe for it.
    in_use() { pgrep -u "$(id -u)" -f -- "$rt/" >/dev/null; }
    installed() { cur=$(ver_of "$rt"); [ -f "$rt/.installed.ok" ] && [ "$cur" = "$version" ]; }
    # no-op activations never wait on the lock (umu holds it while it installs/updates)
    leftovers() { for d in "$umu"/.gaming-pins.*; do [ -e "$d" ] && return 0; done; return 1; }
    if installed && ! leftovers; then exit 0; fi
    mkdir -p "$umu"
    # umu's runtime lock: blocks umu's own install/update while we swap. It does NOT block a launch: with the marker
    # present and UMU_RUNTIME_UPDATE=0 umu starts games without taking it (umu_runtime.py setup_umu), hence in_use.
    exec 9>"$umu/umu.lock"
    flock -w 120 9
    # leftovers: an interrupted run, or an old tree kept because a game still ran from it at swap time
    if ! in_use; then rm -rf "$umu"/.gaming-pins.*; fi
    if installed; then exit 0; fi
    if in_use; then echo "gaming-pins: $rt is in use by a running game; steamrt3 $version installs at the next activation"; exit 0; fi
    tmp=$(mktemp -d "$umu/.gaming-pins.XXXXXX")
    keep=0
    trap '[ "$keep" = 1 ] || rm -rf "$tmp"' EXIT
    tar -xJf "$tarball" -C "$tmp"
    new="$tmp/SteamLinuxRuntime_$codename"
    got=$(ver_of "$new")
    if [ "$got" != "$version" ]; then echo "gaming-pins: tarball holds $codename '$got', expected $version" >&2; exit 1; fi
    printf 'ok\n' > "$new/.installed.ok"
    ln -sfn _v2-entry-point "$new/umu"
    # a game may have started during the extraction (tens of seconds)
    if in_use; then echo "gaming-pins: a game started from $rt meanwhile; steamrt3 $version installs at the next activation"; exit 0; fi
    # atomic: umu's unlocked mkdir of $rt (umu_run.py) cannot land between two renames and nest the tree
    if [ -e "$rt" ] || [ -L "$rt" ]; then mv -T --exchange "$new" "$rt"; else mv -T "$new" "$rt"; fi
    if [ ! -f "$rt/.installed.ok" ] || [ "$(ver_of "$rt")" != "$version" ]; then
      echo "gaming-pins: $rt is not $version after the swap" >&2; exit 1
    fi
    # a game that started between the last check and the exchange still runs from the old tree (now in $tmp)
    if in_use; then keep=1; echo "gaming-pins: old runtime kept in $tmp until no game runs from it"; fi
    echo "gaming-pins: umu steamrt3 ''${cur:-none} -> $version"
  '';
in
{
  config = lib.mkIf ((userSettings.gamingStackPinEnable or false) && (userSettings.protongamesEnable or false)) {
    xdg.dataFile."lutris/runners/wine/${protonAlias}".source = pins.proton;
    # Lutris 0.5.23 installs GOG games only through gogdl, a runtime component (util/gogdl.py: RUNTIME_DIR/gogdl/gogdl,
    # no PATH lookup); with runtime updates off it is never downloaded -> "gogdl runtime component not found" (NWN
    # Diamond, 2026-12-05). nixpkgs gogdl 1.3.0 takes every flag Lutris 0.5.23 passes (_build_command) and its log lines
    # match Lutris's progress regexes (audited 2026-12-05; Lutris's own runtime shipped 1.2.1). NOT pinned: it follows
    # nixpkgs. force: a manual "Update Runtime" rmtree's runtime/gogdl and extracts a real binary (runtime.py _extract)
    # once lutris.net publishes a newer gogdl; without force the next HM activation aborts on "existing file in the way".
    xdg.dataFile."lutris/runtime/gogdl/gogdl" = { source = "${pkgs.gogdl}/bin/gogdl"; force = true; };

    home.activation.gamingStackPins = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
      run ${pkgs.python3.withPackages (p: [ p.pyyaml ])}/bin/python3 -I ${lutrisConfig} ${protonAlias} \
        || warnEcho "gaming-pins: Lutris default/runtime settings not applied; rest of the activation continues"
      run ${umuRuntime} ${pins.steamrt3} ${pins.steamrt3.version} ${pins.steamrt3.codename} \
        || warnEcho "gaming-pins: pinned umu runtime not installed; rest of the activation continues"
    '';
  };
}
