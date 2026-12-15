---
paths:
  - "user/app/games/**"
  - "system/app/proton.nix"
  - "system/app/starcitizen.nix"
  - "system/app/gamemode.nix"
  - "system/hardware/opengl.nix"
---

# Gaming Rules

Before making changes, read: `docs/user-modules/gaming.md`

## Architecture

### System Level
- `system/app/proton.nix`: Bottles overlay + `BOTTLES_IGNORE_SANDBOX` env var
- `system/app/starcitizen.nix`: Kernel tweaks for Star Citizen performance
- `system/hardware/opengl.nix`: Mesa/Vulkan driver configuration

### User Level (Home Manager)
- `user/app/games/games.nix`: Lutris, Bottles, Heroic, antimicrox + AMD wrappers

## Feature Flags

In profile configs (`profiles/*-config.nix`):
- `protongamesEnable`: Enable proton.nix (Bottles overlay)
- `starcitizenEnable`: Enable starcitizen.nix (kernel tweaks)
- `steamPackEnable`: Enable Steam via system module
- `amdgpuStackPinEnable` (AINF-616, system): kernel + linux-firmware from the fixed flake input `nixpkgs-amdgpu`, versions asserted in `system/hardware/amdgpu-stack-pins.nix`; Mesa stays on nixpkgs-stable, its series gated. Bump only with `scripts/amdgpu-stack-bump.sh` + the smoke list in `docs/user-modules/gaming.md` (Pinned AMD GPU stack)
- `gamingStackPinEnable` (AINF-615): GE-Proton + umu runtime pinned by hash in `user/app/games/gaming-pins.nix`, the same on DESK and DESK_A. Bump only with `scripts/gaming-stack-bump.sh` + the smoke list in the docs; without that flag's runner default, `ge-proton` means the latest GE at every launch
- `sharedSteamLibraryEnable` (AINF-624, system, DESK_A): `/home/games/SteamLibrary` in every gamers user's Steam; `compatdata`/`shadercache` there are per-user bind mounts inside Steam's namespace (`~/.local/share/steam-shared-library/`). Move games in only with `scripts/steam-shared-library-migrate.sh` (as the owner, from their own clone), never Steam's "Move install folder"; Steam tools stay per user (the wrapper refuses to start Steam otherwise; Steam does put a missing tool next to the game, measured 2026-12-01, and `steam-shared-tools-reclaim` moves it back to the owner's library 0 at the owner's Steam start/exit and every 10 min, through a private staging dir where it is checked and its ACLs/group write stripped; a tool failing a check goes to `displaced/`, never library 0; never move a shared tool into library 0 by hand; tool lists in `system/app/shared-steam-library-tools.nix`); protontricks does not see shared-library prefixes

## RDNA 4 / Vulkan Fixes

Critical environment variables for AMD RDNA 4 (RX 9000):
```nix
home.sessionVariables = {
  NODEVICE_SELECT = "1";     # Disable VK_LAYER_MESA_device_select (crashes)
  AMD_VULKAN_ICD = "radv";   # Force RADV driver
};
```

## Wrappers

Lutris and Bottles are wrapped with `makeWrapper` to inject:
- `VK_ICD_FILENAMES` pointing to radeon_icd.*.json
- `PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION="python"` for Lutris
- Debug logging to `~/.local/state/lutris-wrapper.log`

## Controller Mapping

- `antimicrox`: Maps gamepad buttons to keyboard/mouse for legacy games
- Installed in `user/app/games/games.nix`

## Common Issues

1. **"Found no drivers"**: Check `NODEVICE_SELECT=1` is set
2. **Bottles sandbox warning**: Ensure `BOTTLES_IGNORE_SANDBOX=1` in environment
3. **Wine arch mismatch**: Delete `~/.wine` and reinit with `WINEARCH=win64`

## Lutris save-protection hygiene

Context: on 2026-04-20 a `nix flake update` bumped `lutris` + `umu-launcher`
and the default wine prefix resolution changed, hiding Rimworld saves behind
a fresh empty prefix. Rule of thumb to prevent a repeat:

1. **Pin `game.prefix` in every Lutris yml** (`~/.local/share/lutris/games/*.yml`).
   Never rely on Lutris/umu defaults — they can change across updates.
   Audit with `scripts/pin-lutris-prefix.sh` (dry run) / `--fix` (to patch).
2. **Save dirs must be symlinks into `~/GameSaves/`**:
   - `<prefix>/drive_c/users/steamuser/AppData/LocalLow` → `~/GameSaves/LocalLow`
   - `<prefix>/drive_c/users/steamuser/AppData/Roaming`  → `~/GameSaves/Roaming`
   - `<prefix>/drive_c/users/steamuser/Documents`        → `~/GameSaves/Documents`
   - `<prefix>/drive_c/users/steamuser/Saved Games`      → `~/GameSaves/SavedGames` (since 2026-11-22; Pillars of Eternity saves there)
   - `<prefix>/drive_c/users/steamuser/AppData/Local/<Game>` → `~/GameSaves/Local/<Game>`, **per game only** (since 2026-11-30, AINF-579): Unreal games save there (`Hk_project` = Stray, `Sandfall` = Clair Obscur, `ItTakesTwo`, `SwGame`, `Indika`, `StreetFighterV`). Never link `AppData/Local` as a whole: it holds caches and launcher state. Every folder in `~/GameSaves/Local` is linked into every prefix the script runs on; add a new one with `--local <Game>`.
   **Before moving or renaming anything inside `~/GameSaves`**, list what points at it: `find ~ -xdev -type l -lname '*GameSaves*'`. Steam prefixes (`~/.local/share/Steam/steamapps/compatdata/<appid>/pfx`) link there too: on 2026-11-30 moving aga's `GameSaves/Larian Studios` into `Local/` left BG3's Steam link dangling until it was relinked.
   Use `scripts/redirect-game-saves.sh <prefix-path>` (dry run) / `--execute`. It also works on a Steam `compatdata/<appid>/pfx` and on a **Bottles bottle** (`~/.local/share/bottles/bottles/<bottle>`, user `steamuser`), so Bottles and Lutris share one save location. A prefix item is deleted only when it is a byte-identical subset of the GameSaves copy (at a different inode). An item that differs is a CONFLICT: it stays in place and that bucket is not linked. `--displace` moves the prefix copy to `~/.local/share/gamesaves-displaced/<ts>/…` and GameSaves wins. The DESK bottle's only conflicts (2026-11-30) were older copies.
3. **Why `~/GameSaves/`**: `scripts/backup-manager.sh` excludes `Games/` and
   `.local/share/bottles/` from restic (too bulky). `~/GameSaves/` has no
   exclude rule, so the 6-hour NAS backup covers all saves automatically.
4. **Automatic pre-update snapshot**: `install.sh` runs `home_backup.service`
   synchronously before `nix flake update` when the profile has
   `protongamesEnable = true`. Override with `BACKUP_BEFORE_UPDATE=0`.
5. **Adding a new game**: after Lutris creates the yml, re-run
   `scripts/pin-lutris-prefix.sh` and `scripts/redirect-game-saves.sh` for the
   new prefix (Lutris has no native "default prefix template" mechanism).
