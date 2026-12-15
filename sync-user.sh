#!/bin/sh

# Script to synchronize user (home-manager) configuration

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# Read active profile
if [ -f "$SCRIPT_DIR/.active-profile" ]; then
    ACTIVE_PROFILE=$(cat "$SCRIPT_DIR/.active-profile")
else
    echo "Error: .active-profile not found. Run install.sh first."
    exit 1
fi

# Install and build home-manager configuration
# --impure: same safeguard as install.sh — if a profile ever reads a machine-local file
# kept out of the repo, pure mode makes it silently evaluate to empty (AINF-626).
# Build on the VPS when this machine has a builder (nixRemoteBuildEnable); unreachable → ask.
# AINF-663: an inherited builders line (a Daneel worker's per-run NIX_CONFIG for DESK_A) never reaches a dotfiles build: with the VPS
# unreachable nothing is appended after it and the decrypted closure would land in that builder's world-readable store (audit 2026-12-14).
NIX_CONFIG=$(printf '%s\n' "${NIX_CONFIG:-}" | grep -Ev '^[[:space:]]*builders[[:space:]]*=' || true)
export NIX_CONFIG
RB_RC=0
NIX_CONFIG_REMOTE=$(sh "$SCRIPT_DIR/scripts/remote-build-preflight.sh" sudo) || RB_RC=$?
if [ -n "$NIX_CONFIG_REMOTE" ]; then
  export NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG
}$NIX_CONFIG_REMOTE"
elif [ "$RB_RC" = 3 ]; then
  read -r -p "VPS builder unreachable. Build locally? [y/N] " _rb
  case "$_rb" in y|Y) ;; *) echo "Aborted."; exit 1 ;; esac
fi
home-manager switch --flake $SCRIPT_DIR#$ACTIVE_PROFILE --show-trace --impure
rc=$?
# The posthook ends in `exit 0`, so running it last used to turn a failed build
# ("Cannot build ...-home-manager-generation.drv") into exit 0 with nothing applied
# (DESK, twice, 2026-10-15). Stop here and hand back home-manager's code.
if [ "$rc" -ne 0 ]; then
    printf '\033[31msync-user.sh: home-manager switch FAILED (exit %s): the new generation was NOT applied\033[0m\n' "$rc" >&2
    exit "$rc"
fi

# 2026-10-21, AINF-437: 199 profile generations in a week (2 per run) kept /nix/store at 296 GB; root's nix-gc never sees XDG user profiles.
nix-env --delete-generations +5 >/dev/null 2>&1 || printf '\033[33msync-user.sh: warning: pruning user profile generations failed (ignored)\033[0m\n' >&2
home-manager expire-generations "-7 days" >/dev/null 2>&1 || printf '\033[33msync-user.sh: warning: expiring Home Manager generations failed (ignored)\033[0m\n' >&2

$SCRIPT_DIR/sync-posthook.sh
