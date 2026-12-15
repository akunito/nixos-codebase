# Gaming stack pins (AINF-615): what a game launch would otherwise download at runtime, pinned by hash. One commit
# moves the whole set; bump with scripts/gaming-stack-bump.sh, then run the smoke list in docs/user-modules/gaming.md.
# Same file on every gamingStackPinEnable profile (DESK, DESK_A aga + akunito), so the machines cannot drift.
#
# GE-Proton pinned by hash (AINF-615/623): Lutris games use PROTONPATH = this store path, never umu's "GE-Proton"
# (= latest at launch: GE-Proton11-15 corrupted Trine 4 on RDNA4 on 2026-11-29, 10-34 rendered clean).
# nixpkgs' proton-ge-bin is 11-1 (stable) / 11-12 (unstable), so the release tarball is fetched here.
#
# steamrt3 = the Steam Linux Runtime "sniper" that umu runs Proton in. umu picks the runtime from the Proton's
# toolmanifest.vdf: GE-Proton10-34 has require_tool_appid 1628350 = sniper = steamrt3. A Proton that requires another
# runtime (steamrt4) needs that runtime pinned here too, or umu downloads it unpinned. Valve keeps every version at
# repo.steampowered.com/steamrt3/images/<version>/ with a SHA256SUMS file (3.0.20260805 was still there 2026-11-30).
# 3.0.20261110.268881 is the runtime DESK_A ran when Trine 4 rendered clean on GE-Proton10-34 (2026-11-29).
{ fetchzip, fetchurl }:
let
  protonVersion = "GE-Proton10-34";
  protonHash = "sha256-lzPsYYcrp5NoT3B0WFj3o10Z7tXx7xva1wEP3edeuqM=";
  # Second Proton, opt-in per game (registry field proton = "ge11"): Syberia: The World Before exits at start on 10-34
  # and on Proton Experimental, runs on 11-17 (measured on DESK 2026-12-13). Its toolmanifest requires appid 4183110 =
  # steamrt4 (pinned below since AINF-709, used only by the games user's sandbox; akunito's umu still installs its own when missing and, with UMU_RUNTIME_UPDATE=0, never updates it).
  # The x86_64 tarball name changed with 11-x ("-x86_64" suffix); sha512 checked against the release's .sha512sum.
  proton11Version = "GE-Proton11-17";
  proton11Hash = "sha256-dZQ1aV2tC5OD0Z/6HrctckTeWTXYP1h3fPy2Hhj1IzE=";
  # Third Proton, opt-in per game (proton = "umu11"): UMU-Proton = Valve's Proton 11 rebuilt by Open-Wine-Components.
  # Mass Effect 1 LE exits within seconds on GE-Proton10-34 AND 11-17, runs on Proton Experimental 11.0-100
  # and on this build (measured on DESK 2026-12-14). Also requires steamrt4 (same caveat as proton11).
  umuProton11Version = "UMU-Proton-11.0-2e";
  umuProton11Hash = "sha256-j7tUrflsrJd8/c1RJJfnZyD0EZU86++nG2Y8RcGRG7Y=";
  steamrt3Version = "3.0.20261110.268881";
  steamrt3Hash = "sha256-ncQt9+OcdRAXsZ9+e8oTu8UA+dVMSKvhGEIl37zsjUs=";
  # steamrt4 for the Proton 11 builds: the version umu installed on DESK (AINF-709 runs games offline, so umu cannot
  # download it there); hash = Valve's SHA256SUMS for SteamLinuxRuntime_4.tar.xz (read 2026-12-14). Top dir differs from
  # sniper's naming: SteamLinuxRuntime_4, codename (VERSIONS.txt first column) steamrt4.
  steamrt4Version = "4.0.20261110.268882";
  steamrt4Hash = "sha256-RKwaiTqrbYtgLgjzboV8GqriaKeEJzFoOwnbg9xifyQ=";
in
{
  # store path unchanged from the former ge-proton-pinned.nix (same name/url/hash): the PROTONPATH in DESK_A's ymls stays valid
  proton = fetchzip {
    name = "ge-proton-${protonVersion}";
    url = "https://github.com/GloriousEggroll/proton-ge-custom/releases/download/${protonVersion}/${protonVersion}.tar.gz";
    hash = protonHash;
    passthru.version = protonVersion;
  };

  proton11 = fetchzip {
    name = "ge-proton-${proton11Version}";
    url = "https://github.com/GloriousEggroll/proton-ge-custom/releases/download/${proton11Version}/${proton11Version}-x86_64.tar.gz";
    hash = proton11Hash;
    passthru.version = proton11Version;
  };

  umuProton11 = fetchzip {
    name = "umu-proton-${umuProton11Version}";
    url = "https://github.com/Open-Wine-Components/umu-proton/releases/download/${umuProton11Version}/${umuProton11Version}-x86_64.tar.gz";
    hash = umuProton11Hash;
    passthru.version = umuProton11Version;
  };

  steamrt3 = fetchurl {
    name = "SteamLinuxRuntime_sniper-${steamrt3Version}.tar.xz";
    url = "https://repo.steampowered.com/steamrt3/images/${steamrt3Version}/SteamLinuxRuntime_sniper.tar.xz";
    hash = steamrt3Hash;
    passthru = {
      version = steamrt3Version;
      codename = "sniper"; # first column of VERSIONS.txt; the tarball's top dir is SteamLinuxRuntime_<codename>
      topDir = "SteamLinuxRuntime_sniper";
    };
  };

  steamrt4 = fetchurl {
    name = "SteamLinuxRuntime_4-${steamrt4Version}.tar.xz";
    url = "https://repo.steampowered.com/steamrt4/images/${steamrt4Version}/SteamLinuxRuntime_4.tar.xz";
    hash = steamrt4Hash;
    passthru = {
      version = steamrt4Version;
      codename = "steamrt4";
      topDir = "SteamLinuxRuntime_4";
    };
  };
}
