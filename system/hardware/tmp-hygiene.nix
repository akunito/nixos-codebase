# /tmp hygiene for hosts whose /tmp lives on the root disk (not tmpfs). AINF-436.
# Measured on DESK 2026-10-21: /tmp held 47 GB / 903k files (Claude scratchpads 27 GB, orphan Wine
# prefixes from wine-ntkernel/wine-driver-bridge test scripts ~21 GB, /tmp/opencode 2.7 GB), root btrfs
# at 92 %; systemd-tmpfiles-clean took 14 s and 1 GB RAM walking it.
#
# Decisions:
# - The global /tmp age stays at systemd's 10d. A shorter global age was rejected: idle tmux/kitty
#   sockets (/tmp/tmux-1000, kitty listen_on), X lock files and Steam's /tmp/dumps must not be swept.
# - 3d age only on paths whose owner is known and recreates them: /tmp/claude-1000 (Claude Code
#   scratchpads; a live session keeps touching its files, so mtime/atime age is safe enough) and
#   /tmp/opencode.
# - No rule for /tmp/tmp.*: tmpfiles `e` accepts globs, but the mktemp default name is shared by every
#   program, so a short age there could wipe a long-running job's workdir. The leak is fixed in the
#   creating scripts instead (trap rm -rf on EXIT); the 10d global rule is the backstop.
# - cleanOnBoot: nothing on DESK keeps state in /tmp across boots (tmux-resurrect saves to ~/.tmux/resurrect);
#   resume from hibernate is not a boot, so it does not trigger.
# - Child rules are `R! DIR/*` (boot wipe) + `e DIR … 3d` (daily aging). Measured on DESK 2026-10-22 (systemd 258)
#   with REAL runs on a lab tree (the --dry-run output is wrong here, it prints "Would remove" for paths the
#   real run keeps): a path with its own line of ANY type, `e DIR` or a glob `e DIR/*`, is excluded from the
#   parent's `D! /tmp` boot wipe, so `e /tmp/claude-1000` survived three reboots and left 260k empty dirs
#   (tmpfiles-clean 5.5 s / 290 MB a day). `R!` + `e` on ONE path is a rejected duplicate line; `e DIR/*` warns
#   "already exists and is not a directory" for every plain file, twice per boot. `D DIR … 3d` without `!`
#   wiped every live Claude scratchpad during a deploy: NixOS activation runs systemd-tmpfiles-resetup with
#   `--create --remove` (no --boot), so only `!` lines are safe from it.
{ userSettings, ... }:
{
  boot.tmp.cleanOnBoot = true;

  systemd.tmpfiles.rules = [
    "R! /tmp/claude-1000/*"
    "e /tmp/claude-1000 - - - 3d"
    "R! /tmp/opencode/*"
    "e /tmp/opencode - - - 3d"
  ];
}
