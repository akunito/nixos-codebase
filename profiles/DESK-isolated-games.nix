# Games that run as the `games` user on DESK (AINF-709, system/app/game-isolation.nix). Fields: dir (absolute install dir
# under gameIsolationVolumeRoots), exe (relative to dir), optional proton (null = GE-Proton10-34, "ge11", "umu11"),
# network (default false = offline, no DNS), args, env, dllOverrides, preload (path inside the games sandbox home), gameId.
# Lutris yml of an entry: linux runner, exe /run/current-system/sw/bin/games-run, args "<slug> -- <gamescope flags>"
# (e.g. "-W 2560 -H 1440 -f"), Lutris's gamescope OFF (games-session starts gamescope outside Lutris's FHS).
{
  darkwood = {
    dir = "/mnt/DATA_SATA3/Games/Darkwood";
    exe = "Darkwood.exe";
    proton = "ge11"; # measured working 2026-12-14 (DXVK on the 9070 XT) in the prototype sandbox
  };
}
