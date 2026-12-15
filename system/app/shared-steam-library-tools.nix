# Steam tools for the shared Steam library (AINF-624), one definition for the Steam wrapper's guard and the reclaim
# helper (system/app/shared-steam-library.nix) and scripts/tests/steam-shared-tools-reclaim-test.sh (nix eval --file).
# Steam tools that EXECUTE games (Proton, Steam Linux Runtime, EAC/BattlEye runtimes) run for every Proton game of the
# user whose Steam uses them: in a dir both users can write, one account could tamper with what runs for all the other's
# games, so they must stay in each user's own library 0 and the wrapper refuses to start Steam otherwise.
# Steamworks Shared (redistributable installers) and Steam Controller Configs are likely put next to the game by Steam
# (audit 2026-12-01; not measurable with anonymous steamcmd), and refusing them would lock both users out after every
# install: they only WARN (notification once per change + warning.txt).
# Matched by exact installdir (a game called "Proton Pulse" must not match) or appid. Read from Steam's own
# appmanifests on DESK 2026-12-01: 1493710 "Proton - Experimental", 2180100 "Proton Hotfix", 2805730 "Proton 9.0 (Beta)",
# 3658110 "Proton 10.0", 1628350 SteamLinuxRuntime_sniper, 4183110 SteamLinuxRuntime_4, 228980 "Steamworks Shared";
# 241100 Steam Controller Configs (aga's workshop manifest). Not read from a manifest (known IDs): 1070560/1391110 SLR
# scout/soldier, 1826330 EAC runtime, 1161040 BattlEye runtime; older numbered Protons are caught by the installdir.
# Anchored (round-5 audit): SLR dirs seen on DESK and DESK_A 2026-12-01 are SteamLinuxRuntime_4 and _sniper; scout is
# "SteamLinuxRuntime", soldier "SteamLinuxRuntime_soldier" (known names).
{
  toolDirRe = ''^(Proton - Experimental|Proton Hotfix|Proton [0-9]+\.[0-9]+( \(Beta\))?|Proton EasyAntiCheat Runtime|Proton BattlEye Runtime|SteamLinuxRuntime(_[a-z0-9]+)?)$'';
  toolIds = [ "1493710" "2180100" "2805730" "3658110" "1628350" "4183110" "1070560" "1391110" "1826330" "1161040" ];
  warnDirRe = ''^(Steamworks Shared|Steam Controller Configs)$'';
  warnIds = [ "228980" "241100" ];
}
