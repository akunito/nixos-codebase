# Nolvus (Skyrim modlist) on NixOS — plan: docs/akunito/gaming/skyrim-nolvus-2026.md
#
# Two community tools do the work, both prebuilt generic-Linux binaries kept OUTSIDE the store
# (they self-update and keep their data next to themselves):
# - sableeyed/NolvusDashboard (Linux port of the installer, .NET 10 + CEF): runs inside the
#   `nolvus-dashboard` buildFHSEnv below, from the extracted release tarball in nolvusDashboardDir.
# - Fluorine Manager (MO2 port, FUSE VFS) to play: must run on the HOST, not in the FHS env — bwrap
#   sets no_new_privs, which breaks setuid fusermount3 (Fluorine #219). Hence nix-ld with the
#   library list from Fluorine's README. In Fluorine set Settings → Proton → Runtime wrapper =
#   steam-run (steam-run comes from system/app/steam.nix).
#
# /Nolvus symlink: Wine shows host paths as Z:\<full path>; the deepest Nolvus file sits 244 chars
# below the instance dir, so the instance path must be ≤ 13 chars or the game crashes ~20 s after
# launch (dashboard docs "Path length", issue #59). Point Fluorine's executables at /Nolvus/...
#
# Flags: nolvusEnable, nolvusDashboardDir, nolvusInstanceDir (lib/defaults.nix).

{ lib, pkgs, systemSettings, ... }:

let
  dashboardDir = systemSettings.nolvusDashboardDir or "";
  instanceDir = systemSettings.nolvusInstanceDir or "";

  fontsConf = pkgs.makeFontsConf {
    fontDirectories = with pkgs; [ dejavu_fonts liberation_ttf ];
  };

  # libcef.so's RUNPATH is only $ORIGIN (readelf, 4.0.4): its system deps must sit in the FHS
  # /usr/lib (buildFHSEnv stages only listed packages, not their closure). List from luv2code/nolvus-flake (2026-11-22), the
  # only published NixOS recipe that got CEF/SSO working.
  cefRuntimeLibs = with pkgs; [
    gtk3 glib pango cairo atk at-spi2-atk at-spi2-core gdk-pixbuf harfbuzz
    nss nspr libdrm mesa libglvnd libgbm libxkbcommon alsa-lib cups.lib dbus expat
    fontconfig freetype
    libx11 libice libsm libxi libxext libxcursor libxrandr libxrender libxfixes libxdamage
    libxcomposite libxtst libxscrnsaver libxinerama libxcb libxshmfence
    zlib libnotify systemdLibs lttng-ust
    icu openssl krb5 libunwind stdenv.cc.cc.lib cacert
  ];

  # The dashboard shells out to xrandr (resolution), glxinfo + lspci (GPU detection); the release
  # bundles its own 7z/xdelta3/BSArch under lib/.
  runtimeTools = with pkgs; [
    xrandr xwayland mesa-demos pciutils coreutils findutils which bashInteractive
  ];

  launcher = pkgs.writeShellScript "nolvus-dashboard-launch" ''
    set -eu
    dir="''${NOLVUS_DIR:-${dashboardDir}}"
    if [ -z "$dir" ] || [ ! -x "$dir/NolvusDashboard" ]; then
      echo "nolvus-dashboard: no NolvusDashboard in '$dir'." >&2
      echo "Extract Binaries-<ver>.tar.gz from github.com/sableeyed/NolvusDashboard/releases there (or set NOLVUS_DIR)." >&2
      exit 1
    fi
    # host/fxr lives under share/dotnet in nixpkgs' dotnet-runtime_10 (checked 10.0.15).
    export DOTNET_ROOT=${pkgs.dotnet-runtime_10}/share/dotnet
    export DOTNET_ROOT_X64="$DOTNET_ROOT"
    export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
    export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
    export SSL_CERT_DIR=${pkgs.cacert}/etc/ssl/certs
    export FONTCONFIG_FILE=${fontsConf}
    # Without a UTF-8 locale 7z mangles non-ASCII mod file names and extraction fails (issue #47).
    export LANG=C.UTF-8 LC_ALL=C.UTF-8
    # CefGlue under the CLR only loads if libcef is preloaded ("static TLS block"); HarfBuzzSharp first.
    # Pruned search: Cache/ and Instances/ can hold hundreds of thousands of files mid-install.
    find_lib() {
      find "$dir" -maxdepth 4 \( -path "$dir/Cache" -o -path "$dir/Instances" -o -path "$dir/lib/Patches" \) -prune \
        -o -name "$1" -print -quit 2>/dev/null || true
    }
    cef="$(find_lib libcef.so)"
    hb="$(find_lib libHarfBuzzSharp.so)"
    if [ -n "$cef" ]; then
      export LD_PRELOAD="''${hb:+$hb:}$cef''${LD_PRELOAD:+:$LD_PRELOAD}"
    else
      echo "nolvus-dashboard: libcef.so not found under $dir — the Nexus SSO window will fail." >&2
    fi
    cd "$dir"
    exec ./NolvusDashboard "$@"
  '';

  dashboard = pkgs.buildFHSEnv {
    name = "nolvus-dashboard";
    targetPkgs = _: cefRuntimeLibs ++ runtimeTools ++ [ pkgs.dotnet-runtime_10 ];
    runScript = "${launcher}";
  };
in
lib.mkIf (systemSettings.nolvusEnable or false) {
  environment.systemPackages = [ dashboard ];

  programs.nix-ld.enable = true;
  # Fluorine README "Runtime Requirements (Mainly NixOS)". Lists merge if system/app/nix-ld.nix
  # (nixLdEnable) is ever imported too; DESK does not import it today.
  programs.nix-ld.libraries = with pkgs; [
    libGL libglvnd libx11 libxkbcommon fontconfig stdenv.cc.cc.lib nss nspr wayland libxcb libgbm expat
  ];

  # Plain L, never L+: L+ deletes an existing /Nolvus file or directory at every boot/switch — a real
  # instance moved there (ext4 fallback) would be wiped. Changing instanceDir = fix the link by hand.
  systemd.tmpfiles.rules = lib.optional (instanceDir != "") "L /Nolvus - - - - ${instanceDir}";
}
