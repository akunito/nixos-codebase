---
id: user-modules.gaming
summary: Implementation details for Gaming on NixOS, covering Lutris/Bottles wrappers, Vulkan/RDNA 4 driver fixes, and Wine troubleshooting.
tags: [gaming, lutris, bottles, wine, vulkan, amd, rdna4, wrappers, antimicrox, controllers]
related_files:
  - user/app/games/games.nix
  - user/app/games/games-light.nix
  - user/app/games/games-heavy.nix
  - user/app/games/gaming-pins.nix
  - user/app/games/gaming-stack-pinned.nix
  - system/app/steam.nix
  - system/app/shared-steam-library.nix
  - user/app/games/steam-shared-library.nix
  - scripts/steam-shared-library-migrate.sh
  - system/app/gamemode.nix
  - system/hardware/opengl.nix
  - system/app/proton.nix
  - system/app/starcitizen.nix
---

# Gaming on NixOS

This module documents the gaming setup, specifically addressing compatibility issues with bleeding-edge AMD RDNA 4 hardware and NixOS's unique environment.

## Architecture Overview

The gaming stack consists of:
- **Lutris & Bottles**: Game managers installed via Home Manager.
- **Wine/Proton**: Compatibility layers.
- **Mesa (RADV)**: The open-source Vulkan driver for AMD.
- **Wrappers**: Custom `makeWrapper` logic injected into Lutris/Bottles to ensure correct driver discovery and environment variables.

## Module Structure

Gaming is split into 3 independent groups, each with its own flag:

```
user/app/games/
  games.nix          # Dispatcher (imported when gamesEnable=true)
  games-light.nix    # Light group (gamesLightEnable)
  games-heavy.nix    # Heavy/Proton group (protongamesEnable)

system/app/
  steam.nix          # Steam (steamPackEnable) — system-level
  gamemode.nix       # GameMode (gamemodeEnable) — system-level

user/app/gaming/
  mangohud.nix       # MangoHud overlay config (always with Sway)
  vkbasalt.nix       # vkBasalt post-processing config (vkbasaltEnable)
```

### Flag Reference

| Flag | Scope | Group | Contents |
|------|-------|-------|----------|
| `gamesEnable` | user | Master gate | Must be true for any gaming submodule |
| `gamesLightEnable` | user | Light | RetroArch (15+ cores), pegasus, supertuxkart, antimicrox, airshipper, qjoypad, pokefinder |
| `protongamesEnable` | user | Heavy | Bottles, Lutris, protonup-qt, Wine, Vulkan tools, AMD wrappers |
| `steamPackEnable` | user | Steam | Steam + gamescope + mangohud (system-level via `system/app/steam.nix`) |
| `gamemodeEnable` | system | System | Feral GameMode CPU/screensaver optimization |
| `dolphinEmulatorPrimehackEnable` | user | Light sub-flag | Dolphin Emulator with Primehack |
| `rpcs3Enable` | user | Light sub-flag | RPCS3 PS3 emulator |
| `GOGlauncherEnable` | user | Heavy sub-flag | Heroic Games Launcher |
| `starcitizenEnable` | user | Heavy sub-flag | RSI Launcher + kernel tweaks |
| `vkbasaltEnable` | user | Steam sub-flag | vkBasalt Vulkan post-processing (CAS sharpening). Opt-in per game via `ENABLE_VKBASALT=1` — see `gaming.bg3-linux-modding` |
| `winePinsEnable` / `winePin1Enable` | user | Independent (no `gamesEnable` gate) | Frozen Wine/GE-Proton pins next to the gaming Wine (`wpinN`, `wineN`, `wpinN-ge`) — see `user-modules.wine-pins` |

### Profile Examples

- **Full gaming (DESK)**: `gamesEnable + gamesLightEnable + protongamesEnable + steamPackEnable + gamemodeEnable`
- **Light + Steam (LAPTOP_X13)**: `gamesEnable + gamesLightEnable + steamPackEnable`
- **No gaming (VM/VPS)**: All flags false (defaults)

## RDNA 4 (RX 9000 Series) & Vulkan 1.4 Issues

**Problem:**
As of early 2026, Mesa's `radv` driver for RDNA 4 (gfx12) is functional but marks itself as "non-conformant/experimental". If `VK_LAYER_MESA_device_select` is active, it may crash applications or fail to find the driver entirely with `ERROR_INCOMPATIBLE_DRIVER`.

**Fix:**
We globally disable the device selection layer for gaming sessions in `user/app/games/games-heavy.nix`:

```nix
home.sessionVariables = {
  NODEVICE_SELECT = "1"; # Fix crash on RDNA 4 (disable VK_LAYER_MESA_device_select)
  AMD_VULKAN_ICD = "radv";
};
```

This variable is also reinforced in the Lutris/Bottles wrapper args.

## Wrappers (Lutris & Bottles)

Standard NixOS packages for Lutris and Bottles sometimes fail to propagate `VK_ICD_FILENAMES` or `XDG_DATA_DIRS` correctly when launched via D-Bus/Rofi, or isolate them too strictly in their FHS environments.

We wrap these binaries in `user/app/games/games-heavy.nix` to:
1.  **Inject ICD Paths**: Explicitly set `VK_ICD_FILENAMES` to point to `/run/opengl-driver/.../radeon_icd.*.json`.
2.  **Fix Python Protocol Buffers**: Set `PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION="python"` for Lutris.
3.  **Logging**: Redirect wrapper debug output to `~/.local/state/lutris-wrapper.log` for troubleshooting.

**Code Reference:**
See `amdWrapperArgs` in `user/app/games/games-heavy.nix`.

## Wine Troubleshooting

### "Found no drivers" / `ERROR_INCOMPATIBLE_DRIVER`
- **Cause**: RDNA 4 experimental driver status + `device_select` layer.
- **Fix**: Check `NODEVICE_SELECT=1` is set. Verify `vulkaninfo`.

### `wine: WINEARCH set to win64 but ... is a 32-bit installation`
- **Cause**: The default `~/.wine` prefix was created as 32-bit (likely by an old `winetricks` run or accident), but the game/Wine is 64-bit.
- **Fix**:
    ```bash
    # Backup old prefix
    mv ~/.wine ~/.wine32_legacy
    # Initialize fresh 64-bit prefix
    WINEARCH=win64 WINEPREFIX=~/.wine wineboot
    ```

### Game crashes instantly (Exit Code 13568)
- **Cause**: Missing dependencies (DirectX, VC++ Runtime) or "System Wine" (staging/bleeding-edge) incompatibility.
- **Fix 1 (Recommended)**: Use **GE-Proton** (Lutris-GE) as the runner in Lutris. It has game-specific patches pre-applied.
- **Fix 2 (Manual)**: Install core dependencies in the prefix:
    ```bash
    winetricks vcrun2022 d3dcompiler_47 dxvk
    ```

## Environment & D-Bus Activation

Many gaming issues (especially with Flatpaks or apps launched via keybindings) are caused by environment variables not being propagated to the D-Bus activation environment.

**Fix:**
In `user/wm/sway/swayfx-config.nix`, we explicitly import critical variables into the D-Bus and systemd environments:
```nix
command = "${pkgs.dbus}/bin/dbus-update-activation-environment --systemd WAYLAND_DISPLAY XDG_CURRENT_DESKTOP SWAYSOCK XDG_DATA_DIRS VK_ICD_FILENAMES NODEVICE_SELECT BOTTLES_IGNORE_SANDBOX";
```

### "Unsupported Environment" (Bottles)
If Bottles shows a warning about "Unsupported Environment" or "Sandboxed format", it can be silenced by overriding the package:
```nix
(pkgs.bottles.override { removeWarningPopup = true; })
```
We also set `BOTTLES_IGNORE_SANDBOX = "1"` in `home.sessionVariables` and the Sway session environment to ensure it runs correctly outside of Flatpak.

## AMDVLK vs RADV
We explicitly use **RADV** (Mesa).
- `amdvlk` package is deprecated/removed in Nixpkgs.
- `AMD_VULKAN_ICD="radv"` enforces this preference.

## Controller Mapping (antimicrox)

For mapping game controllers (joysticks, gamepads) to keyboard/mouse inputs (useful for older PC games that lack controller support):

- **Package**: `antimicrox` (installed via Home Manager in `user/app/games/games-light.nix`)
- **Use case**: Map controller buttons to keyboard keys for games without native controller support
- **Launch**: Run `antimicrox` from terminal or app launcher to configure mappings

**Example mappings:**
- D-pad → Arrow keys
- Analog stick → WASD
- Triggers → Mouse buttons
- Face buttons → Game-specific keys (Space, Enter, etc.)

## Pinned gaming stack (AINF-615)

`gamingStackPinEnable` (DESK, DESK_A for aga and akunito) gives every machine the same versions of what a game launch would otherwise download by itself. The Nix packages (Mesa, Wine, Lutris, umu-launcher, Bottles, Heroic, gamescope, MangoHud, Steam bootstrap) were already identical on DESK and DESK_A (same store paths, measured 2026-11-30): they move only with a `-u`, which goes to DESK first and waits for Diego's OK. What drifted were the runtime downloads: Lutris games on DESK ran Steam's Proton Experimental (updated by Steam) or `ge-proton` (the latest GE at every launch), and umu updated its Steam Linux Runtime at every launch (DESK 3.0.20261007, DESK_A 3.0.20261110).

| Piece | Pinned by | Where |
|---|---|---|
| GE-Proton | fetchzip + hash | `user/app/games/gaming-pins.nix` |
| umu runtime steamrt3 (sniper) | fetchurl + hash of Valve's versioned tarball | same file |
| Lutris Proton for games without a version, and new installs | `runners/wine/GE-Proton-pinned` link + wine runner default | `user/app/games/gaming-stack-pinned.nix` |
| Lutris runtime (dxvk/vkd3d for non-Proton runners) | `auto_update_runtime = False` in lutris.conf | same |
| umu runtime updates | `umu-run` and `heroic` wrappers default `UMU_RUNTIME_UPDATE` to `0` (`--set-default`: an explicit value from the caller wins; Lutris and Heroic never set one); HM activation installs the pinned tarball into `~/.local/share/umu/steamrt3` (atomic exchange, skipped while a game runs from it) | `games-heavy.nix`, `gaming-stack-pinned.nix` |
| Steam | the pinned GE-Proton is listed as a compat tool | `system/app/steam.nix` |

Not pinned: the Steam client, Steam's own Protons and Steam's runtime (Steam updates them itself), Bottles components (Bottles does not change an existing bottle's runner or DXVK by itself), Heroic's own Wine/Proton downloads. Known gap: Heroic shares `~/.local/share/umu/steamrt3` with Lutris but runs the UNWRAPPED umu-run (its FHS puts `/usr/bin` first, and the rootfs `/usr/bin/umu-run` is plain umu-launcher). The only protection there is `UMU_RUNTIME_UPDATE=0` inherited from the `heroic` wrapper; Heroic 2.22.4's spawn helper passes `process.env` on (read in its app.asar), but no Heroic game was configured to test it (DESK, DESK_A, 2026-11-30). If the runtime ever moves, the next HM activation puts the pinned one back. A game-level `ge-proton` counts as unset in Lutris 0.5.22 (`read_version_from_config`), so those games get `GE-Proton-pinned` too (DESK's Beyond Blue). Games that name another version (`Proton - Experimental`: 48 on DESK) keep it; `scripts/lutris-pin-proton.sh` (dry run by default, `--apply` with a backup) moves them to `GE-Proton-pinned`. The registry games on DESK_A use `PROTONPATH` = the pinned store path.

**Bump** (each big flake update, or on demand): `scripts/gaming-stack-bump.sh` shows pinned vs latest; `--proton GE-ProtonX-Y` and/or `--steamrt3 latest` compute the hashes (the Proton tarball is checked against the release's sha512 and must require steamrt3), `--write` edits `gaming-pins.nix`. One commit moves the set; deploy DESK first, run the smoke list, then DESK_A. Rollback = revert the commit and deploy. A pin that is no longer pinned anywhere is garbage-collected; the umu runtime of the new pin replaces the old one at the next HM activation (skipped while a game runs from it).

**Smoke list** (each launched to its title screen or main menu, screenshot): Trine 4 (the GE-Proton11-15 block corruption on RDNA4 shows here first), Stardew Valley, Pillars of Eternity, Clair Obscur (UE5 + VC++ runtime), Street Fighter 30th Anniversary, plus one Steam game started with the pinned GE-Proton.

## Pinned AMD GPU stack (AINF-616)

`amdgpuStackPinEnable` (system flag, meant for DESK and DESK_A) takes the kernel (amdgpu) and linux-firmware from the flake input `nixpkgs-amdgpu`, a fixed nixos release URL (26.11 since 2026-12-14) that `-u` never moves, so a lock update for anything else leaves the GPU kernel side alone and both machines boot the same store paths. The expected versions live in `system/hardware/amdgpu-stack-pins.nix`; eval fails when the input yields anything else. Without the flag the kernel is `linuxPackages_latest` of the UNSTABLE input (lib/defaults.nix) and jumps series on any `-u`.

Mesa/RADV is not pinned: it stays on the system's nixpkgs-stable (one flake.lock, so DESK and DESK_A already get the same store path) and is only gated: `mesaSeries` in the pins file, so a lock update that brings a new Mesa minor fails eval until accepted. Why not pin Mesa too: a Mesa from another rev puts its glibc, libdrm and LLVM into every GL/Vulkan process, 64 and 32 bit (Steam, Wine). Measured on DESK 2026-12-01: unstable apps built on glibc 2.44 (electron, Zen, Telegram, Lutris) already load the stable Mesa 26.1.8 (glibc 2.42, libdrm 2.4.133), so an older driver inside a newer process works; the reverse, a newer Mesa on the older base, failed to load (GLIBC_2.44 not found, 2026-10-13). Kernel and firmware share no userspace ABI, and the suspend/resume regressions on these cards came from that side (AINF-282 SMU suspend 6.17-7.0+, DMCUB resume wedge 7.1.x), which also needs a reboot to roll back. CPU microcode is rebuilt from the system's linux-firmware, so CPU fixes keep following the channel. A frozen kernel gets no security fixes until the next bump.

**Weekly check** (`amdgpuPinCheckEnable`, VPS_PROD, Saturday 10:00 after the Friday VPS deploy): `system/app/amdgpu-pin-check.nix` runs the bump script's `--json` report against the newest nixos channel release and, when a bump is recommended, opens ONE Plane ticket in AINF titled `[amdgpu-pin] bump recommended: …` (current pin vs lock vs channel, the reasons, the steps) plus one Telegram line in the Weekly topic. Recommended when: the system's release moved or Mesa left `mesaSeries` (the DESK/DESK_A eval already fails), the pinned series is gone from the channel (EOL), the channel kernel is >= 3 patch releases ahead, the channel linux-firmware is >= 60 days newer, or the pinned rev is >= 28 days old and the channel has anything newer (thresholds: `amdgpuPinCheck*` flags). State = versions (release, series, pinned and channel kernel/firmware, Mesa series), not nixpkgs revs. An open ticket whose state changed gets its title and marker line updated plus a comment with the new details (the description is otherwise left to the worker), without Telegram; a ticket closed for the same state is not reopened, so closing without a bump (say why) silences those versions until one of them moves. An empty or short Plane listing aborts the run instead of opening a duplicate. The check bakes in the pins of the DEPLOYED VPS commit, and runs sandboxed (ProtectSystem=strict, ProtectHome=tmpfs, private /tmp, cache in /var/cache/amdgpu-pin-check). Test by hand on the VPS: `amdgpu-pin-check --dry-run --set channel.kernel=7.3.9` (`--no-plane` skips the Plane read).

**Bump** (manual, from the ticket or on demand: when a fix or feature is worth it, when the system's release changes, or when a kernel CVE matters): `scripts/amdgpu-stack-bump.sh` prints pinned vs the lock's nixpkgs-stable vs the latest channel release, and how many patch releases the pinned kernel is behind; `--to lock|channel|<URL>` evaluates a rev (versions, cache.nixos.org hits, no downgrade, the system's release; after a release move of nixpkgs-stable it moves the pin and its `release` too), `--series 7_4` changes series on purpose, `--write` edits flake.nix + the pins file and runs `nix flake lock` (only that input moves). One commit; deploy DESK, reboot, smoke list, soak a few days with normal use and suspend cycles, then DESK_A. Rollback: pick the previous generation at boot now, revert the commit for good.

**Smoke list** after a kernel/firmware bump or a Mesa series accept, on each machine after the reboot:
- `uname -r` equals `kernelVersion` in the pins file; `readlink -f /run/current-system/firmware` and `/run/booted-system/firmware` match.
- `sudo cat /sys/kernel/debug/dri/*/amdgpu_firmware_info` (DMCUB, SMC, MES, PSP lines) recorded next to the previous values; `journalctl -k -b -p warning | grep -i amdgpu` has no new errors or ring timeouts.
- `vulkaninfo --summary`: RADV on the discrete card (Navi 48 DESK, Navi 44 DESK_A) with the expected Mesa; `glxinfo -B` (mesa-demos) on radeonsi; `vainfo` decodes.
- Suspend + resume three times (AINF-282), plus hibernate on DESK: desktop at normal FPS after resume (no DMCUB INBOX0 flood, no ~1 FPS), `gpu-mem-sampler` GTT back to baseline.
- DESK: LACT shows the undervolt applied (lactd active, offsets as before). DESK_A: Plasma/KWin session for aga and akunito.
- Steam starts (webhelper, the Mesa 26.2.4 breakage of 2026-10-13), one Steam game with Proton, plus the gaming smoke list above (Trine 4 first).
- A 32-bit Vulkan or GL title (Wine/Steam) and the ROCm OpenCL ICD (`clinfo`) if a compute job uses it.

## Shared game library (DESK_A, AINF-623)

Games can live once in `/home/games` (`/Games`) and every user gets every game in Lutris from a registry file named by `lutrisSharedLibraryRegistry` (none is set in this repo); prefixes and saves stay private in each home. Add a game by installing it there and adding a registry entry; never configure it for one user by hand. Flags: `docs/profile-feature-flags.md` (shared game library). Steam: next section.

## Shared Steam library (DESK_A, AINF-624)

`/home/games/SteamLibrary` is an extra Steam library in every gamers user's Steam (`sharedSteamLibraryEnable`). Install a game there (Steam asks which library at install) and both users see it as installed. Each Steam account still needs a licence: a game bought only on one account runs on the other only through Steam Families sharing (one player at a time per copy).

- **Per user**: Steam keeps a game's Proton prefix and shader cache inside the game's library (`steamapps/compatdata/<appid>`, `steamapps/shadercache/<appid>`). In each user's Steam namespace (the NixOS Steam FHS bubblewrap, also `steam-run`) those two dirs are bind-mounted from `~/.local/share/steam-shared-library/`, so saves, settings and caches never mix and Wine never sees a prefix owned by the other uid. Outside Steam they are empty, root-owned, immutable (`chattr +i`) dirs. Per-user Steam settings (Proton choice per game, launch options, cloud) live in each user's own Steam config.
- **Fail closed**: for a user who can write the library, the Steam wrapper (and `steam-run`) refuses to start, with a critical notification and the reason in `~/.local/state/steam-shared-library/refused.txt`, when `steamapps`, `compatdata` or `shadercache` there is missing, a symlink or not owned by root, or when a Steam tool sits in the shared library. That blocks Steam for BOTH users until fixed. Users outside gamers start Steam unchanged. Removing the library needs `chattr -i` on the two dirs first.
- **Steam tools stay per user**: Proton (incl. EAC/BattlEye runtimes) and the Steam Linux Runtime run every Proton game of the user whose Steam uses them, so a copy both accounts can write would let one tamper with all the other's games: Steam is refused. They are recognised by exact install folder (`Proton - Experimental`, `Proton Hotfix`, `Proton <N>.<M>` with optional ` (Beta)`, `Proton EasyAntiCheat Runtime`, `Proton BattlEye Runtime`, `SteamLinuxRuntime` with an optional `_<lowercase/digits>` suffix; a game such as "Proton Pulse" does not match). Steamworks Shared (228980, redistributable installers) and Steam Controller Configs (241100) are probably put next to the game by Steam, so refusing them would lock both users out after every install: they only warn (notification once per change, `~/.local/state/steam-shared-library/warning.txt` with the same move-back commands); Steam starts or appid (list in `system/app/shared-steam-library.nix`, the ones read from DESK's manifests marked). Keep library 0 (`~/.local/share/Steam`) as Steam's default (never "Make default" on the shared library; the HM activation only appends it).
- **Steam does install tools next to the game** (measured on DESK_A, 2026-12-01): launching a shared game whose tool the user has in no library (Proton - Experimental 1493710 and SteamLinuxRuntime_4 4183110 for UT GOTY) put the tool dir and its appmanifest into `/home/games/SteamLibrary`, owned by the installing user, group gamers, even with library 0 as default. The guard then refused Steam for both users. Moved back by hand (the two renames below): the guard passed, Steam did NOT re-download the tool, and the game ran with its prefix in the per-user bind.
- **Automatic move-back** (`steam-shared-tools-reclaim`, `system/app/steam-shared-tools-reclaim.sh`, Diego's option A: the ban stays, the fix is automatic): runs as the user at four points: in the Steam wrapper before the guard (the owner's own next start heals itself instead of being refused), after that user's Steam exits (a watcher on the wrapper's PID, which `exec`s bwrap), in `steam-shared-autoupdate-<user>` every 10 min (so the other user is unblocked within minutes even after a crash), and by hand (`steam-shared-tools-reclaim` is in PATH). `steam-run` goes through the same wrapper, so it also triggers a run and a watcher (harmless: nothing to do, or the same move). It handles only the tools whose appmanifest AND `common/<installdir>` are owned by that user (same matching as the guard, one definition in `system/app/shared-steam-library-tools.nix`; without these owner checks the other member could rename the other's items, since the library has no sticky bit), only while no Steam of ANY user runs (process names `steam`, `steamwebhelper`, `steamcmd`, `reaper`, `srt-bwrap`, `srt-logger`, `srt-client-cont`, `pressure-vessel*`… of any uid; its own wrapper's bash, whose name is also `steam`, is skipped; fails closed when `/proc` hides other users), and only when the tool is complete: StateFlags `4`, or `6` (installed, update pending: aga's SteamLinuxRuntime_sniper sits at 6 in normal use, and leaving it would block Steam for good) and no `steamapps/downloading/<appid>`. Nothing happens when that user never ran Steam (no library 0).
- **Move + sanitize** (Diego 2026-12-01): every file of a shared tool is writable by the other member (`rwxrwx---`, group gamers, default ACLs), who could also plant files, symlinks or hardlinks in it. So the tool is first renamed into `~/.local/state/steam-shared-library/staging/` (0700), then sanitized FIRST: `chmod -R go-w,g-s` (which also narrows the ACL mask), then `setfacl -bR`. Order matters: a process of the other member whose cwd or open directory sat inside the tool can still create entries after the rename (permission is checked on the inode, not the path) until the group write is gone, and chmod/setfacl skip symlinks, so checks run only after the sanitize: top level a real directory owned by the user (a tool swapped for a symlink fails here), every inode (symlinks too) owned by the user, no group/other write bit and no ACL left, no device/fifo/socket, no setuid/setgid file, symlinks only relative and resolving inside the tool, a hardlinked file only when all its links are inside (counted from numbers only, so a newline in a file name cannot forge it). Once these pass nobody else can create or rename anything in the tree; it is then renamed into `~/.local/share/Steam/steamapps/common/` + `steamapps/`. The manifest goes the same way (regular file, owned, one link, no group/other write, no ACL) and is read again after its sanitize: exactly one `installdir`, equal to the tool dir moved with it (plain name, tool regex), and exactly one `appid`, equal to its file name; the other member could have edited it between the scan and the move (e.g. `SteamLinuxRuntime_4/../../.ssh`), and such a manifest goes to `displaced/`. Every manifest read (the guard, the scan and the re-read: one reader, `system/app/steam-manifest-lib.sh`, so the guard refuses exactly what the move rejects, with a set-aside/rm hint) takes a regular file only (the opened inode must equal the lstat before and after: no swap to a symlink or FIFO), at most 64 KiB, no NUL or control byte, an `installdir` without any backslash, `/`, leading `.` or `..`, a numeric `appid`, and a strict line grammar: only `{`, `}`, `"key"` and `"key" "value"` lines (optional `\r`), no `"` or backslash in keys, a backslash in values only as the escaped pair `\\`; anything else (comments, unquoted tokens, `[$…]` conditions, `#include`/`#base`, a brace sharing a line) rejects the whole manifest, and `installdir`/`appid` must appear exactly once at the top level, keys compared case-insensitively (Valve KeyValues ignore key case and allow those forms, so Steam could otherwise read another `installdir` than this check). All real manifests checked accept: aga's 6 on DESK_A and akunito's 10 on DESK (2026-12-01; the escaped pair is needed by Steamworks Shared's install-script paths). Run-time items are not set aside only when not owned by the user, since aga's own `var/` is hers (pressure-vessel creates it as the player). Measured on aga's library 0 (2026-12-01): Proton - Experimental has 1899 symlinks, all relative and inside, no hardlinks; outside `var/`, SteamLinuxRuntime_4/_sniper symlinks are likewise relative and inside, while `var/tmp-*/` is pressure-vessel's per-run copy of the runtime (absolute symlinks to `/run/host`, `/etc`; 6045/7484 hardlinks into the platform `files/`). Run-time items are set aside BEFORE the sanitize (another user's file there would make `chmod` fail and discard a good tool) and never moved into library 0: SLR `var/`, and Proton's `dist.lock` (its FileLock, `filelock.py` opens it `O_CREAT`) and `__pycache__/` (bytecode of `filelock`/`steampipe_fixups`; a `.pyc` edited by the other member would run as this user), both measured on aga's Proton - Experimental. For `var/`: the SLR mtree lists `./var type=dir ignore optional` (not part of what Steam verifies), `_v2-entry-point` `mkdir -p`s it when it logs to a file, and `pressure-vessel-wrap` takes it as `--variable-dir`. Whether pressure-vessel recreates a missing `var/` at every start is NOT measured: **required hand test** after the first real move (start a Proton game that uses the moved SLR, check it runs and `var/` is back). All three real trees pass these checks (run read-only on DESK_A). A tool that fails any check goes to `displaced/`, not library 0, with the reason in `displaced.txt` and a critical notification; the shared library is then clear of it, so the guard lets Steam start (Steam installs the tool again next to the game and the next run moves that copy). Steam stays refused only while an item could not be moved at all (left in the shared library or in staging). Not detectable: content edited in place while the tool sat shared, and writes through any file descriptor the other member opened on a file of the tool before the sanitize finished (open descriptors keep their access after chmod); only a Steam "Verify" catches those (both users have sudo on DESK_A, accepted).
- **Library 0 already has it, or half of it**: library 0 has dir + manifest → the shared copy is set aside in `~/.local/state/steam-shared-library/displaced/<installdir>-<time>.<rand>/` (with `displaced.txt`, removed after 7 days). Library 0 has only the dir (Steam ignores a dir without manifest) or only the manifest (no files) → that library-0 half is set aside and the complete shared pair is installed (checked). A shared manifest whose dir is already in library 0 (an interrupted earlier run) completes library 0. Renames only (`mv -T --no-copy --update=none-fail`), nothing is deleted except displaced entries older than 7 days. Symlinked items and odd `installdir`s are left, as in the guard and the migration script.
- **Logs and robustness**: one line per action through `logger` in every trigger: `journalctl -t steam-shared-tools-reclaim` (as that user, or root). The timer unit runs it with a `-` ExecStart prefix, so a failed move never marks `steam-shared-autoupdate-<user>` failed (it does not show in `systemctl --failed`; the update-on-launch step after it still runs): look in that journal instead; `TimeoutStartSec=10min` bounds a stuck run. Manifests are read only as regular files (lstat), at most 64 KiB, under `timeout` (a FIFO named `appmanifest_*.acf` would hang the Steam start; the guard refuses Steam for a non-regular manifest). A manifest matched by a tool appid whose `installdir` is not a tool folder is left alone (an edited installdir must not move a game). "No Steam running" is re-checked before every rename, scoped: renames that touch the shared library need no Steam of ANY user; staging → library 0 or `displaced/` only touch this user's private dirs, which the other user's Steam never reads, so only this user's Steam stops them (a staging leftover is finished even while the other user plays). If Steam starts mid-run, the affected renames stop and the next run finishes what sits in staging through the same sanitize and checks, including a half-done set-aside of run-time files (resumed from `.tool-new`); a staging leftover that cannot be finished is set aside with a critical notification. While a run holds the lock or anything sits in the user's staging, the guard refuses that user's Steam (`steam-shared-tools-reclaim --busy`); the wrapper's own run waits up to 30 s for the lock. Displaced entries are made writable by the owner before the 7-day prune; one that still cannot be removed is logged once, not every 10 min. A non-critical notification says what moved.
- **Manual fallback** (the refusal prints it per tool): as the owner, with Steam closed in both sessions, run `steam-shared-tools-reclaim` (the same checked move) and read why in the journal. If it still leaves the tool (a download that never finished, a failed check), set the shared copy aside with the printed `mv -T --no-copy --update=none-fail … ~/.local/state/steam-shared-library/displaced/manual/…` commands: Steam then installs the tool again next to the game (deleting it does not help, Steam reinstalls it there), and the next run moves the complete one. Never move a shared tool into library 0 by hand: that skips the checks. Not covered automatically: a manifest owned by one user with the dir owned by the other (each run leaves it to the other owner): set it aside by hand. Test: `bash scripts/tests/steam-shared-tools-reclaim-test.sh` (fake library; the "other user's" files are owned by a real subuid through `unshare --map-auto`, no root).
- **protontricks** (and anything else that looks for prefixes from outside the Steam wrapper): nixpkgs protontricks finds prefixes with its Python code on the host, where the shared library's `compatdata` is the empty root-owned dir, and its own `steam-run` is built from plain `pkgs.steam` without the binds, so `protontricks <appid>` does NOT find prefixes of shared-library games. Use winetricks with `WINEPREFIX=~/.local/share/steam-shared-library/compatdata/<appid>/pfx` (and that Proton's wine), or try `steam-run protontricks <appid>` (runs the lookup inside the namespace; not tested). `scripts/redirect-game-saves.sh` takes that same `pfx` path.
- **Permissions** (measured with steamcmd on DESK_A, 2026-12-01): in the default-ACL tree Steam creates dirs 2770 and files 770, group gamers, with no chmod afterwards. The other user's Steam replaced files and the appmanifest the first user owned (unlink/rename, not in place), including a file narrowed to 0644. That is why `steamapps` has no sticky bit: with `+t` the other user's steamcmd reported success but left the appmanifest unwritten. Files moved in by hand or by installers are fixed by `shared-games-perms-<user>` (boot + daily) or by the migration script.
- **Two Steams at once** (fast user switching): no lock between two Steam clients on one library folder is known (not measured). Every game in the shared library is set to "update only when launched" (Diego 2026-12-01): `steam-shared-autoupdate-<user>` (system service + timer, 2 min after boot and every 10 min, running AS that user on their own appmanifests, after the tool move-back above) sets `AutoUpdateBehavior` to `1`, only while no Steam of any user runs, with an atomic replace that keeps owner and mode. Steam kept the value through a steamcmd validate + update (measured 2026-12-01). So the idle session's Steam does not update a game the other is playing; still never update or verify the same game from both sessions at once. A game just installed keeps Steam's default (`0`) until the first moment no Steam runs. The run is silent when there is nothing to do; it also detects `steamcmd`, and it changes nothing (logging "cannot see other uids") when `/proc` hides other users' processes (hidepid, ProtectProc), since it could not see the other user's Steam then.
- **Workshop**: `steamapps/workshop` is shared too: items one account subscribed can be removed by the other account's Steam when it syncs that game's workshop content to its own subscriptions (expected from how Steam manages workshop content, not measured). Games that rely on workshop mods are better kept per user.
- **Trust**: every gamers member can rewrite every file in the library: game binaries (they run as whoever starts the game), workshop content and the appmanifests. A forged appmanifest `installdir` such as `../../..` could make the other user's Steam write or delete (uninstall, validate) outside the library, as that user. Same trust model as the Lutris library (AINF-623): only Diego installs and updates shared games.
- **Proton**: per user and per game as before (Steam's Proton Experimental, or the pinned GE-Proton from AINF-615, the same build for both users).
- **Uninstall** from either account deletes the game files for both; the uninstalling user's prefix goes with it (Steam deletes `compatdata/<appid>` on uninstall: known Steam behaviour, not measured here), the other user's prefix stays in their home.
- **Moving an existing game in**: `scripts/steam-shared-library-migrate.sh`, run as the owner with that user's Steam closed and from a copy that user can read. For aga, from her own clone, once it has the commit: `sudo -u aga -H bash /home/aga/.dotfiles/scripts/steam-shared-library-migrate.sh` lists, `… <appid>` plans, `… --execute <appid>` moves. Renames on one filesystem only (`mv --no-copy`, every item checked); refuses symlinked items, odd `installdir`s and Steam tools. Before the first move it writes `~/.local/state/steam-shared-library/undo-<appid>-<time>.sh` (reverse renames + `setfacl --restore` of a dump taken before, so group, modes, setgid and ACLs come back; measured: tree identical after undo, also after a failure halfway). The prefix (with its `~/GameSaves` links) and shader cache go to `~/.local/share/steam-shared-library/`. Never use Steam's "Move install folder" for it.

## Game saves: one tree, synced (AINF-579)

Every prefix (Lutris/umu) and every Bottles bottle links its save folders into `~/GameSaves` (`LocalLow`, `Roaming`, `Documents`, `SavedGames`, plus per-game `Local/<Game>` for Unreal games such as Stray `Hk_project` and Clair Obscur `Sandfall`): run `scripts/redirect-game-saves.sh <prefix>` (dry run) / `--execute` on every new prefix or bottle; rules in `.claude/rules/gaming.md`. A game played from Bottles and from Lutris then reads the same saves (verified with Stray on DESK, 2026-11-30). `~/GameSaves` syncs two-way with the NAS through Unison (`gamesaves-sync`, every 10 min and at shutdown), one hub per person, so a save from DESK continues on DESK_A. Flags: `docs/profile-feature-flags.md` (game save sync).
