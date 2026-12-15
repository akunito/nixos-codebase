#!/usr/bin/env bash

# install.sh — the only way a node applies this repo (system + Home Manager). Run on the node itself
# (locally, over `ssh -A`, from deploy.sh, or by autoSystemDeploy's equivalent steps).
# Pipeline (AINF-505, docs/akunito/infrastructure/services/nix-build-farm.md "How a change reaches every
# node"): commit + push to origin (Gitea on VPS_PROD) → the farm builds every profile into the VPS cache →
# servers/laptops autoSystemDeploy on schedule, DESK via the waybar icon, or this script by hand.
# Git phase: align_remotes (from .dotfiles-remotes: origin = Gitea, github = read-only mirror) → fetch_main
# (origin, else the mirror with a red banner) → scripts/dotfiles-sync (fast-forward / lock-only rebuild,
# never reset/stash) → hardware-config regen → secret files → switch → Home Manager → last-deploy.json
# (read by the waybar icon and autoSystemDeploy). flake.lock belongs to the farm's weekly bump: `-u` only
# when bumping the lock by hand is the intent. Full rules: .claude/rules/deployment.md.

# set -x # enable for output debugging

# ======================================== Variables ======================================== #
# Color definitions
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
CYAN='\033[1;36m'
GRAY='\033[0;90m'

# Text formatting
BOLD='\033[1m'
RESET='\033[0m'

#
# Argument parsing
# - Supports: ./install.sh <path> <profile> [sudo_password] [-s|--silent] [-u|--update] [-d|--skip-docker] [-h|--skip-hardware] [-q|--quick] [-n|--no-git-update] [-b|--boot]
# - Also supports flags anywhere without breaking positional parsing.
#
# -b|--boot: Use `nixos-rebuild boot` instead of `switch`. Stages the new
#            system generation as the next boot target WITHOUT activating it
#            live. Required when nixos-rebuild reports a "switch inhibitor"
#            (e.g. dbus -> dbus-broker, kernel upgrade across major versions)
#            that would break the running session. Home Manager + post-sync
#            hooks are SKIPPED in boot mode — re-run install.sh after reboot
#            to apply them on the new generation.
#
# The checkout is always dirty during a deploy (install.sh itself regenerates hardware-configuration.nix), so
# nix's "Git tree … is dirty" says nothing: off for every nix call below (nixos-rebuild gets NIX_CONFIG through
# `sudo env`, home-manager inherits it; the sudo'd secret render passes --option itself).
# AINF-663: an inherited builders line (a Daneel worker's per-run NIX_CONFIG for DESK_A) never reaches a dotfiles build: with the VPS
# unreachable nothing is appended after it and the decrypted closure would land in that builder's world-readable store (audit 2026-12-14).
NIX_CONFIG=$(printf '%s\n' "${NIX_CONFIG:-}" | grep -Ev '^[[:space:]]*builders[[:space:]]*=' || true)
export NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG
}warn-dirty = false"
SILENT_MODE=false
UPDATE_FLAKE_LOCK=false
SKIP_DOCKER=false
SKIP_HARDWARE=false
FORCE_MODE=false
NO_GIT_UPDATE=false
BOOT_MODE=false
POSITIONAL_ARGS=()
for arg in "$@"; do
    case "$arg" in
        -s|--silent)
            SILENT_MODE=true
            ;;
        -u|--update)
            UPDATE_FLAKE_LOCK=true
            ;;
        -d|--skip-docker)
            SKIP_DOCKER=true
            ;;
        -h|--skip-hardware)
            SKIP_HARDWARE=true
            ;;
        -q|--quick)
            # Backward compatibility: -q sets both -d and -h
            SKIP_DOCKER=true
            SKIP_HARDWARE=true
            ;;
        -f|--force)
            FORCE_MODE=true
            ;;
        -n|--no-git-update)
            NO_GIT_UPDATE=true
            ;;
        -b|--boot)
            BOOT_MODE=true
            ;;
        *)
            POSITIONAL_ARGS+=("$arg")
            ;;
    esac
done

# Set SCRIPT_DIR based on first positional parameter or current directory
if [ ${#POSITIONAL_ARGS[@]} -gt 0 ]; then
    SCRIPT_DIR="${POSITIONAL_ARGS[0]}"
else
    SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
fi

# ======================================== Profile Management ======================================== #

# List available profiles (reads from unified flake.nix profiles map)
list_available_profiles() {
    local SCRIPT_DIR=$1
    echo -e "${CYAN}Available profiles:${RESET}"
    # Extract profile names from flake.nix profiles map
    grep -E '^\s+[A-Za-z][A-Za-z0-9_-]+ = \./profiles/' "$SCRIPT_DIR/flake.nix" 2>/dev/null | \
        sed 's/^\s*\([A-Za-z][A-Za-z0-9_-]*\).*/  - \1/' || echo "  (no profiles found)"
}

# Validate profile exists in unified flake.nix
validate_profile() {
    local SCRIPT_DIR=$1
    local PROFILE=$2

    # Check if profile is defined in unified flake.nix profiles map
    if ! grep -qE "^\s+${PROFILE} = \./profiles/" "$SCRIPT_DIR/flake.nix" 2>/dev/null; then
        echo -e "${RED}Error: Profile not found in flake.nix: ${PROFILE}${RESET}"
        echo -e "${YELLOW}Current directory: $SCRIPT_DIR${RESET}"
        echo ""
        list_available_profiles "$SCRIPT_DIR"
        exit 1
    fi
}

# Get profile directory from profile config file
get_profile_dir_from_flake() {
    local SCRIPT_DIR=$1
    local PROFILE=$2
    local PROFILE_CONFIG_FILE="$SCRIPT_DIR/profiles/${PROFILE}-config.nix"

    if [ -f "$PROFILE_CONFIG_FILE" ]; then
        local PROFILE_DIR=$(grep -oP 'profile = "\K[^"]+' "$PROFILE_CONFIG_FILE" | head -1)
        if [ -n "$PROFILE_DIR" ]; then
            echo "$PROFILE_DIR"
            return
        fi
    fi

    echo ""
}

# Safety check: verify current machine matches requested profile
verify_profile_machine_match() {
    local PROFILE=$1

    local CURRENT_ENV_PROFILE="${ENV_PROFILE:-}"

    # If ENV_PROFILE is set, it MUST match the requested profile
    if [ -n "$CURRENT_ENV_PROFILE" ] && [ "$CURRENT_ENV_PROFILE" != "$PROFILE" ]; then
        echo -e "${RED}ERROR: Profile mismatch!${RESET}"
        echo -e "  Requested profile: ${YELLOW}$PROFILE${RESET}"
        echo -e "  Current ENV_PROFILE: ${YELLOW}$CURRENT_ENV_PROFILE${RESET}"
        echo -e "${RED}Refusing to deploy $PROFILE on a machine configured as $CURRENT_ENV_PROFILE${RESET}"
        echo -e "${CYAN}If this is intentional (e.g., first install), use --force${RESET}"
        exit 1
    fi
}

# Set PROFILE based on second positional parameter, if missing, stop script
if [ ${#POSITIONAL_ARGS[@]} -gt 1 ]; then
    PROFILE="${POSITIONAL_ARGS[1]}"
else
    echo -e "${RED}Error: PROFILE parameter is required${RESET}"
    echo "Usage: $0 <path> <profile> [sudo_password] [-s|--silent] [-u|--update] [-d|--skip-docker] [-h|--skip-hardware] [-q|--quick] [-f|--force] [-n|--no-git-update]"
    echo "Example: $0 /path/to/repo DESK -s -u"
    echo "  -s|--silent: Silent mode (skip prompts, use defaults)"
    echo "  -u|--update: Update flake.lock (normally the build farm's weekly job; only when a manual lock bump is the intent)"
    echo "  -d|--skip-docker: Skip docker container handling AND stop_external_drives.sh's docker stop (keeps containers running)"
    echo "  -h|--skip-hardware: Skip hardware-configuration.nix generation (REFUSED if the committed config belongs to another machine — a fresh install on new hardware needs --force)"
    echo "  -q|--quick: Shorthand for -d -h (backward compatibility)"
    echo "  -f|--force: Bypass the ENV_PROFILE safety check AND the -h hardware-config check (first-time installs)"
    echo "  -n|--no-git-update: Skip repository update/fetch (useful after git-crypt unlock)"
    echo "Where DESK is a profile name defined in flake.nix"
    echo ""
    list_available_profiles "$SCRIPT_DIR"
    exit 1
fi

# AINF-445 (2026-10-21): whole-run deploy log with phase timestamps, kept per
# machine in $XDG_STATE_HOME/dotfiles (last 20). Process substitution leaves
# every command's own $? intact (a `| tee` pipe would not), and `read` prompts
# still work because stdin is untouched. tee -i: Ctrl-C must not kill the
# logger first, or every later echo dies of SIGPIPE. A log that cannot be
# created only disables logging, never the deploy. Side effect: nix sees a
# pipe instead of a TTY, so its progress bar becomes plain build lines.
DEPLOY_LOG=""
DEPLOY_LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles"
if mkdir -p "$DEPLOY_LOG_DIR" 2>/dev/null; then
    DEPLOY_LOG="$DEPLOY_LOG_DIR/deploy-$PROFILE-$(date +%Y%m%d-%H%M%S).log"
    if : >> "$DEPLOY_LOG" 2>/dev/null; then
        exec > >(tee -i -a "$DEPLOY_LOG") 2>&1
        # shellcheck disable=SC2012  # names are deploy-<PROFILE>-<stamp>.log, no whitespace
        ls -1t "$DEPLOY_LOG_DIR"/deploy-*.log 2>/dev/null | tail -n +21 | xargs -r rm -f -- 2>/dev/null || true
    else
        DEPLOY_LOG=""
    fi
fi
# Elapsed = bash $SECONDS since script start; printf %()T avoids a date fork.
phase() {
    printf '\n[phase %(%T)T +%ss] %s\n' -1 "$SECONDS" "$*"
}
deploy_log_close() {
    phase "install.sh exit $1"
    [ -n "$DEPLOY_LOG" ] && echo "Deploy log: $DEPLOY_LOG"
}
trap 'deploy_log_close $?' EXIT

# One deploy per checkout (AINF-509): shared with scripts/autoSystemDeploy.sh. A pid file created with
# noclobber, not flock on an fd: install.sh leaves long-lived children (sudo keepalive, waybar restarted by
# the posthook) that would inherit the fd and keep the lock after exit. Dead pid = stale, replaced.
DEPLOY_LOCK="$SCRIPT_DIR/.git/deploy.lock"
deploy_lock_take() {
    local holder pid i
    for i in 1 2; do
        if ( set -C; echo "$$ install.sh $(date +%s)" > "$DEPLOY_LOCK" ) 2>/dev/null; then return 0; fi
        holder=$(cat "$DEPLOY_LOCK" 2>/dev/null); pid=${holder%% *}
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            echo -e "\033[31m[deploy] another deploy is running on this checkout: ${holder% *} — not starting a second one\033[0m"
            exit 1
        fi
        rm -f "$DEPLOY_LOCK"
    done
    echo "[deploy] could not take $DEPLOY_LOCK"; exit 1
}
[ -d "$SCRIPT_DIR/.git" ] && deploy_lock_take && trap 'rc=$?; [ "$(cut -d" " -f1 "$DEPLOY_LOCK" 2>/dev/null)" = "$$" ] && rm -f "$DEPLOY_LOCK"; deploy_log_close $rc' EXIT
# Never log "$@": the 3rd positional argument may be the sudo password.
phase "start: profile $PROFILE silent=$SILENT_MODE update=$UPDATE_FLAKE_LOCK skip_docker=$SKIP_DOCKER skip_hw=$SKIP_HARDWARE force=$FORCE_MODE boot=$BOOT_MODE"

# Define sudo command based on mode
# Usage: $0 <path> <profile> [sudo_password] [-s|--silent]
if [ ${#POSITIONAL_ARGS[@]} -gt 2 ] && [ -n "${POSITIONAL_ARGS[2]}" ]; then
    SUDO_PASS="${POSITIONAL_ARGS[2]}"
    sudo_exec() {
        echo "$SUDO_PASS" | sudo -S "$@" 2>/dev/null
    }
    SUDO_CMD="sudo_exec"
else
    sudo_exec() {
        sudo "$@"
    }
    SUDO_CMD="sudo_exec"
fi
# AINF-717: hosts with agentSudoEnable ship dotfiles-deploy-root, NOPASSWD for one checkout + one profile; install.sh's own
# root steps then go through it ($RH) with no password. Not covered (no `sudo -v` ticket any more, their `sudo -n` fails):
# maintenance.sh prunes system generations through the helper's prune-generations, its gc/optimise stay with the
# nix-gc/nix-optimise timers; flatpak-reconcile.sh skips system-scope installs/removals (listing needs no root). Another
# host, checkout or profile, or a password given as argument: RH stays empty and the steps use $SUDO_CMD as before.
RH=""
ROOT_HELPER=/run/current-system/sw/bin/dotfiles-deploy-root
if [ -z "${SUDO_PASS:-}" ] && [ -x "$ROOT_HELPER" ] && sudo -n "$ROOT_HELPER" check "$(cd "$SCRIPT_DIR" && pwd -P)" "$PROFILE" 2>/dev/null; then
    RH="sudo -n $ROOT_HELPER"
fi

# Sudo keepalive state (optional)
SUDO_KEEPALIVE_PID=""

# ======================================== Log functions ======================================== #
# TODO: move it to different file for DRY


LOG_FILE="$SCRIPT_DIR/install.log"
MAX_LOG_FILES=3
MAX_LOG_SIZE=$((3 * 1024 * 1024))  # 3 MB

rotate_log() {
    if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE")" -gt "$MAX_LOG_SIZE" ]; then
        mv "$LOG_FILE" "${LOG_FILE}_$(date '+%Y-%m-%d_%H-%M-%S').old"
        # Clean up old rotated logs beyond MAX_LOG_FILES
        log_count=$(ls -1 "${LOG_FILE}_"*.old 2>/dev/null | wc -l)
        if [ "$log_count" -gt "$MAX_LOG_FILES" ]; then
            ls -1t "${LOG_FILE}_"*.old | tail -n +$((MAX_LOG_FILES + 1)) | xargs rm -f
        fi
    fi
}

log_task() {
    local task="$1"
    local output

    shift
    output=$("$@" 2>&1)

    while IFS= read -r line; do
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] $task | $line" | tee -a "$LOG_FILE"
    done <<< "$output"

    if [ $? -ne 0 ]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $task failed." | tee -a "$LOG_FILE"
    fi
}

# Rotate before appending, then start a new run section
rotate_log
echo "" >> "$LOG_FILE"
echo "================================================================================" >> "$LOG_FILE"
echo "[$(date '+%Y-%m-%d %H:%M:%S')] === install.sh started (profile: ${2:-unknown}) ===" >> "$LOG_FILE"
echo "================================================================================" >> "$LOG_FILE"

# Keep sudo timestamp alive while this script runs (prevents mid-run reprompts)
sudo_keepalive_start() {
    # Store parent PID explicitly (background subshells can have surprising $$ semantics)
    local parent_pid="$$"
    (
        while true; do
            sudo -n true 2>/dev/null || exit 0
            sleep 60
            kill -0 "$parent_pid" 2>/dev/null || exit 0
        done
    ) >/dev/null 2>&1 &  # must not hold the deploy-log pipe (or an ssh channel) open up to 60 s after exit
    SUDO_KEEPALIVE_PID="$!"
}

# ======================================== Functions ======================================== #

# Pre-installation validation checks
pre_install_checks() {
    local SCRIPT_DIR=$1
    local PROFILE=$2
    local ERRORS=0
    local WARNINGS=0
    
    echo -e "\n${CYAN}Running pre-installation checks...${RESET}"
    
    # Check Nix is installed
    if ! command -v nix &> /dev/null; then
        echo -e "${RED}✗ Error: Nix is not installed${RESET}"
        echo "  Please install Nix first: https://nixos.org/download.html"
        ERRORS=$((ERRORS + 1))
    else
        echo -e "${GREEN}✓ Nix is installed${RESET}"
    fi
    
    # Check profile exists in unified flake.nix
    if ! grep -qE "^\s+${PROFILE} = \./profiles/" "$SCRIPT_DIR/flake.nix" 2>/dev/null; then
        echo -e "${RED}✗ Error: Profile not found in flake.nix: ${PROFILE}${RESET}"
        ERRORS=$((ERRORS + 1))
    else
        echo -e "${GREEN}✓ Profile found in flake.nix: ${PROFILE}${RESET}"
    fi
    
    # Check profile directory exists
    local PROFILE_DIR=$(get_profile_dir_from_flake "$SCRIPT_DIR" "$PROFILE")
    if [ -n "$PROFILE_DIR" ]; then
        if [ ! -d "$SCRIPT_DIR/profiles/$PROFILE_DIR" ]; then
            echo -e "${YELLOW}⚠ Warning: Profile directory not found: profiles/$PROFILE_DIR${RESET}"
            WARNINGS=$((WARNINGS + 1))
        else
            echo -e "${GREEN}✓ Profile directory found: profiles/$PROFILE_DIR${RESET}"
        fi
    else
        echo -e "${YELLOW}⚠ Warning: Could not determine profile directory from flake file${RESET}"
        WARNINGS=$((WARNINGS + 1))
    fi
    
    # sudo -n failing is the normal case (askpass / ssh-agent sudo prompt later): information, not a warning
    if ! sudo -n true 2>/dev/null; then
        echo -e "${CYAN}• sudo will prompt (askpass / ssh agent) for the system rebuild${RESET}"
    else
        echo -e "${GREEN}✓ Sudo access available${RESET}"
    fi
    
    # Check if we're in a git repository
    if [ ! -d "$SCRIPT_DIR/.git" ]; then
        echo -e "${YELLOW}⚠ Warning: Not a git repository (or .git directory missing)${RESET}"
        WARNINGS=$((WARNINGS + 1))
    else
        echo -e "${GREEN}✓ Git repository detected${RESET}"
    fi
    
    # Check disk space (basic check)
    if command -v df &> /dev/null; then
        local AVAILABLE_SPACE=$(df "$SCRIPT_DIR" | tail -1 | awk '{print $4}')
        if [ "$AVAILABLE_SPACE" -lt 1048576 ]; then  # Less than 1GB in KB
            echo -e "${YELLOW}⚠ Warning: Low disk space (< 1GB available)${RESET}"
            WARNINGS=$((WARNINGS + 1))
        else
            echo -e "${GREEN}✓ Sufficient disk space available${RESET}"
        fi
    fi
    
    echo ""
    if [ $ERRORS -gt 0 ]; then
        echo -e "${RED}Pre-installation checks failed with $ERRORS error(s)${RESET}"
        exit 1
    elif [ $WARNINGS -gt 0 ]; then
        echo -e "${YELLOW}Pre-installation checks passed with $WARNINGS warning(s)${RESET}"
    else
        echo -e "${GREEN}Pre-installation checks passed ✓${RESET}"
    fi
    echo ""
}

# Get current system generation for rollback
get_current_generation() {
    # Use ls instead of nix-env to avoid needing sudo for the lock file
    local latest=$(ls /nix/var/nix/profiles/system-*-link 2>/dev/null | sort -V | tail -1 | grep -oP 'system-\K\d+' || echo "")
    echo "$latest"
}

# --- Infra Alerts deploy announcement (AINF-368) ---------------------------
# The deployed system ships `infra-notify` (system/app/infra-notify.nix) when
# infraNotifyEnable is set; the node itself posts the result + a post-deploy
# check to the 🚀 Deploys topic. Absent binary = silent no-op, never fatal.
INSTALL_START_TS=$(date +%s)
notify_deploy() {
    local status=$1 note=${2:-}
    local bin=/run/current-system/sw/bin/infra-notify
    [ -x "$bin" ] || return 0
    local commit; commit=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo "")
    local args=(deploy --status "$status" --profile "$PROFILE" \
        --duration "$(( $(date +%s) - INSTALL_START_TS ))" \
        --gen-before "${PRE_REBUILD_GENERATION:-}" --gen-after "$(get_current_generation)" \
        --commit "$commit" --by "${SUDO_USER:-$USER}" --via install.sh)
    [ -n "$DEPLOY_LOG" ] && note="${note:+$note — }log: $DEPLOY_LOG"
    [ -n "$note" ] && args+=(--note "$note")
    # the token file is root-only: through the helper (checks every field, profile/via fixed) or the cached sudo
    if [ -n "$RH" ]; then $RH notify-deploy "${args[@]:1}"; else $SUDO_CMD "$bin" "${args[@]}"; fi \
        || echo -e "${YELLOW}Warning: deploy announcement failed (non-fatal)${RESET}"
}

# Get current home-manager generation for verification
get_current_home_manager_generation() {
    # Extract the current generation ID from home-manager generations output
    home-manager generations 2>/dev/null | head -1 | grep -oP 'id \K\d+' || echo ""
}

# AINF-445 (2026-10-21): the HM CLI used to come from `nix run` of the
# flake-registry alias for HM's master branch: a tarball fetch on every deploy and a CLI unrelated to the
# pinned home-manager-stable/-unstable input. Now, in order:
#  1. the CLI of the current HM generation (programs.home-manager.enable is set
#     in every profiles/*/home.nix, so it is the pinned input's CLI; one lock
#     behind only right after a -u that moved the HM input — the CLI just builds
#     the flake's activationPackage and runs it, the modules always come from
#     the flake). Same binary sync-user.sh gets from PATH, but by explicit path
#     so system-basic-tools' nixpkgs `home-manager` in /run/current-system can
#     never win.
#  2. first install (no HM generation yet): the exact pinned input via
#     `nix run --inputs-from`, channel picked like lib/flake-base.nix does
#     (systemStable, or profile homelab/worklab). Measured on DESK: 14 s cold
#     (builds the small CLI derivation), no flake fetch.
# `home-manager switch` is kept rather than building activationPackage and
# running its activate: the activate script records the generation by itself
# (pinned HM modules/home-environment.nix: `nix-env --profile $genProfilePath
# --set`), but switch also does backups/news and stays identical to sync-user.sh.
resolve_home_manager_cmd() {
    local SCRIPT_DIR=$1 PROFILE=$2 hm channel
    for hm in "${XDG_STATE_HOME:-$HOME/.local/state}/nix/profiles/home-manager/home-path/bin/home-manager" \
              "/nix/var/nix/profiles/per-user/$USER/home-manager/home-path/bin/home-manager"; do
        if [ -x "$hm" ]; then
            HM_CMD=("$hm")
            return 0
        fi
    done
    channel=$(nix --extra-experimental-features "nix-command flakes" eval --raw --impure --expr "
      let c = import $SCRIPT_DIR/profiles/${PROFILE}-config.nix;
          s = c.systemSettings or {}; u = c.userSettings or {};
      in if (s.systemStable or u.systemStable or (builtins.elem (s.profile or \"\") [ \"homelab\" \"worklab\" ]))
         then \"stable\" else \"unstable\"" 2>/dev/null) || channel=""
    case "$channel" in stable|unstable) ;; *) channel=unstable ;; esac
    HM_CMD=(nix --extra-experimental-features "nix-command flakes" run --inputs-from "$SCRIPT_DIR" "home-manager-$channel" --)
}

# Check if rebuild was successful by verifying a new generation was created
check_rebuild_success() {
    local PRE_REBUILD_GEN=$1
    local POST_REBUILD_GEN=$(get_current_generation)
    
    # If we couldn't get pre-rebuild generation, assume success if post-rebuild exists
    if [ -z "$PRE_REBUILD_GEN" ]; then
        if [ -n "$POST_REBUILD_GEN" ]; then
            return 0  # Success - generation exists
        else
            return 1  # Failure - no generation
        fi
    fi
    
    # If generations are different, a new generation was created (success)
    if [ "$PRE_REBUILD_GEN" != "$POST_REBUILD_GEN" ]; then
        return 0  # Success - new generation created
    fi
    
    # If generations are the same, rebuild didn't create a new generation (failure)
    return 1  # Failure - no new generation
}

# Check if home-manager switch was successful by verifying a new generation was created
check_home_manager_success() {
    local PRE_SWITCH_GEN=$1
    local POST_SWITCH_GEN=$(get_current_home_manager_generation)
    
    # If we couldn't get pre-switch generation, assume success if post-switch exists
    if [ -z "$PRE_SWITCH_GEN" ]; then
        if [ -n "$POST_SWITCH_GEN" ]; then
            return 0  # Success - generation exists
        else
            return 1  # Failure - no generation
        fi
    fi
    
    # If generations are different, a new generation was created (success)
    if [ "$PRE_SWITCH_GEN" != "$POST_SWITCH_GEN" ]; then
        return 0  # Success - new generation created
    fi
    
    # If generations are the same, switch didn't create a new generation (failure)
    return 1  # Failure - no new generation
}

# Rollback to previous generation
rollback_system() {
    local SCRIPT_DIR=$1
    local SUDO_CMD=$2
    local PREVIOUS_GEN=$3
    
    echo -e "\n${RED}Installation failed, attempting rollback...${RESET}"
    
    if [ -n "$PREVIOUS_GEN" ]; then
        echo -e "${YELLOW}Rolling back to generation: $PREVIOUS_GEN${RESET}"
    else
        echo -e "${YELLOW}Rolling back to previous generation${RESET}"
    fi
    
    if if [ -n "$RH" ]; then $RH rollback; else $SUDO_CMD nixos-rebuild switch --rollback; fi 2>/dev/null; then
        echo -e "${GREEN}✓ Rollback successful${RESET}"
    else
        echo -e "${RED}✗ Rollback failed - manual intervention may be required${RESET}"
        echo "  If the running system misbehaves, boot the previous generation from the boot menu"
    fi
}

wait_for_user_input() {
    read -n 1 -s -r -p "Press any key to continue..."
}

# ==================== Boot-safety guards (anti-brick) ====================
# Docker overlay2/volume mounts captured into the system config make
# local-fs.target require them at boot -> "missing lowerdir" -> EMERGENCY
# MODE (DESK power-loss incident 2026-08-04, generations 849-851 unbootable).
# Two layers: validate the source file BEFORE building, and verify the
# built generation's real fstab AFTER building (catches poison from any
# source: git pull, manual edit, other modules).

# Layer 1: source-file check. Runs before every rebuild, including -h runs.
validate_hardware_config_safety() {
    local SCRIPT_DIR=$1
    local HW_CONFIG="$SCRIPT_DIR/system/hardware-configuration.nix"

    [ -f "$HW_CONFIG" ] || return 0

    local BAD
    BAD=$(grep -nE 'fileSystems\."/var/lib/docker/|fsType = "(overlay|autofs)"' "$HW_CONFIG" 2>/dev/null)
    if [ -n "$BAD" ]; then
        echo -e "\n${RED}✗ BOOT-SAFETY: system/hardware-configuration.nix contains runtime docker/overlay/autofs mounts:${RESET}"
        echo "$BAD" | head -10
        echo -e "${RED}  Building this WILL produce an UNBOOTABLE generation (emergency mode at next boot).${RESET}"
        echo -e "${YELLOW}  Fix: restore a clean version (git checkout -- system/hardware-configuration.nix)${RESET}"
        echo -e "${YELLOW}  or stop docker and re-run install.sh without -h to regenerate it.${RESET}"
        return 1
    fi
    return 0
}

# Layer 2: built-generation fstab check. The system profile's fstab is what
# systemd will actually mount at boot; overlay fstype or /var/lib/docker
# mountpoints there are guaranteed boot failures.
verify_generation_fstab_safety() {
    local SUDO_CMD=$1
    local FSTAB="/nix/var/nix/profiles/system/etc/fstab"

    [ -e "$FSTAB" ] || return 0

    local BAD
    BAD=$(awk '$1 !~ /^#/ && ($3 == "overlay" || $2 ~ /^\/var\/lib\/docker\//) {print}' "$FSTAB" 2>/dev/null)
    if [ -n "$BAD" ]; then
        echo -e "\n${RED}✗ BOOT-SAFETY: the new generation's fstab contains docker overlay mounts:${RESET}"
        echo "$BAD" | head -10
        echo -e "${RED}  This generation CANNOT boot (local-fs.target will fail -> emergency mode).${RESET}"
        return 1
    fi
    return 0
}

# Check if repository is behind remote
check_repo_behind_remote() {
    local SCRIPT_DIR=$1
    
    # Check if remote is configured
    if ! git -C "$SCRIPT_DIR" remote get-url origin >/dev/null 2>&1; then
        return 1  # No remote configured
    fi
    
    # Get current branch name
    local CURRENT_BRANCH=$(git -C "$SCRIPT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null)
    if [ -z "$CURRENT_BRANCH" ]; then
        return 1  # Cannot determine current branch
    fi
    
    # Fetch from origin (don't update local refs, just check)
    if ! git -C "$SCRIPT_DIR" fetch origin >/dev/null 2>&1; then
        return 1  # Network error or remote unreachable
    fi
    
    # Try to get remote branch (try common branch names)
    local REMOTE_BRANCH=""
    for branch in "$CURRENT_BRANCH" "main" "master"; do
        if git -C "$SCRIPT_DIR" rev-parse "origin/$branch" >/dev/null 2>&1; then
            REMOTE_BRANCH="origin/$branch"
            break
        fi
    done
    
    if [ -z "$REMOTE_BRANCH" ]; then
        return 1  # Cannot find remote branch
    fi
    
    # Check if local branch is behind remote
    local LOCAL_COMMIT=$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null)
    local REMOTE_COMMIT=$(git -C "$SCRIPT_DIR" rev-parse "$REMOTE_BRANCH" 2>/dev/null)
    
    if [ -z "$LOCAL_COMMIT" ] || [ -z "$REMOTE_COMMIT" ]; then
        return 1  # Cannot determine commit status
    fi
    
    # Check if local is behind remote
    if git -C "$SCRIPT_DIR" merge-base --is-ancestor "$LOCAL_COMMIT" "$REMOTE_COMMIT" 2>/dev/null; then
        if [ "$LOCAL_COMMIT" != "$REMOTE_COMMIT" ]; then
            return 0  # Behind remote
        fi
    fi
    
    return 1  # Up-to-date or ahead
}

# Check if repository has uncommitted changes
check_repo_dirty() {
    local SCRIPT_DIR=$1
    
    # Check if working tree is dirty
    if ! git -C "$SCRIPT_DIR" diff-index --quiet HEAD -- 2>/dev/null; then
        return 0  # Has uncommitted changes
    fi
    
    # Check if there are untracked files (optional - might be too strict)
    # For now, we only check committed changes
    
    return 1  # Clean working tree
}

# Safely update repository preserving local changes
update_repository_safe() {
    local SCRIPT_DIR=$1
    local SUDO_CMD=$2
    local HAS_CHANGES=false
    
    # Check if there are local changes
    if check_repo_dirty "$SCRIPT_DIR"; then
        HAS_CHANGES=true
    fi
    
    # Stash local changes if any
    if [ "$HAS_CHANGES" = true ]; then
        echo -e "${CYAN}Stashing local changes...${RESET}"
        git -C "$SCRIPT_DIR" stash >/dev/null 2>&1 || {
            echo -e "${YELLOW}⚠ Warning: Failed to stash local changes${RESET}"
        }
    fi
    
    # Pull from origin (use current branch's upstream)
    echo -e "${CYAN}Pulling latest changes from remote...${RESET}"
    if ! git -C "$SCRIPT_DIR" pull >/dev/null 2>&1; then
        echo -e "${RED}✗ Failed to pull from remote${RESET}"
        # Try to restore stash if we stashed
        if [ "$HAS_CHANGES" = true ]; then
            git -C "$SCRIPT_DIR" stash pop >/dev/null 2>&1 || true
        fi
        return 2
    fi
    
    # Apply stashed changes if any
    if [ "$HAS_CHANGES" = true ]; then
        echo -e "${CYAN}Applying local changes...${RESET}"
        if ! git -C "$SCRIPT_DIR" stash pop >/dev/null 2>&1; then
            echo -e "${YELLOW}⚠ Warning: Some local changes may have conflicts${RESET}"
            echo -e "${YELLOW}  Review the repository state manually${RESET}"
        fi
    fi

    return 0
}

# Check and update repository if needed
# --- AINF-505 phase 0: remotes manifest + fetch with GitHub fallback --------------------------------
# .dotfiles-remotes (committed) says where origin lives (Gitea on VPS_PROD) and which read-only mirror
# to fall back to (GitHub). Only .git/config is touched: safe for the shared DESK checkout and its
# worktrees. origin is only realigned once Gitea actually serves main (so this can be deployed before
# the repo exists there) — rollback is a commit of the manifest, not a command per machine.
read_remote_manifest() {
    local key=$1
    sed -n "s/^${key}=//p" "$SCRIPT_DIR/.dotfiles-remotes" 2>/dev/null | head -1
}

align_remotes() {
    [ -f "$SCRIPT_DIR/.dotfiles-remotes" ] || return 0
    local want_origin want_github want_push cur
    want_origin=$(read_remote_manifest origin); want_github=$(read_remote_manifest github); want_push=$(read_remote_manifest github_push)
    [ -n "$want_origin" ] || return 0
    cur=$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null || echo "")
    if [ "$cur" != "$want_origin" ]; then
        if GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=5' git -C "$SCRIPT_DIR" ls-remote --exit-code "$want_origin" refs/heads/main >/dev/null 2>&1; then
            git -C "$SCRIPT_DIR" remote set-url origin "$want_origin"
            echo -e "${CYAN}[git] remotes aligned: origin → $want_origin${RESET}"
        else
            echo -e "${YELLOW}[git] origin stays $cur ($want_origin not reachable or no main there yet)${RESET}"
        fi
    fi
    if [ -n "$want_github" ]; then
        if ! git -C "$SCRIPT_DIR" remote get-url github >/dev/null 2>&1; then
            git -C "$SCRIPT_DIR" remote add github "$want_github"
            echo -e "${CYAN}[git] remote github added (read-only mirror)${RESET}"
        elif [ "$(git -C "$SCRIPT_DIR" remote get-url github)" != "$want_github" ]; then
            git -C "$SCRIPT_DIR" remote set-url github "$want_github"
        fi
        if [ -n "$want_push" ]; then
            git -C "$SCRIPT_DIR" config remote.github.pushurl "$want_push"
        else
            git -C "$SCRIPT_DIR" config --unset remote.github.pushurl 2>/dev/null || true
        fi
    fi
}

# Fetch main from origin (2 retries), else from the github mirror; never fails the deploy.
# Sets GIT_FETCH_SOURCE (origin|github|none) for the banner and the deploy note.
GIT_FETCH_SOURCE=none
fetch_main() {
    local i err why="origin (Gitea) down"
    for i in 1 2 3; do
        if err=$(GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=5' git -C "$SCRIPT_DIR" fetch -q origin main 2>&1); then
            GIT_FETCH_SOURCE=origin; return 0
        fi
        # a key Gitea does not know is not an outage: say so (X13 2026-10-24: its own key was only on GitHub)
        case "$err" in *"Permission denied"*) why="origin (Gitea) refused this machine's SSH key — register it on Gitea (user or deploy key)"; break ;; esac
        sleep 2
    done
    if git -C "$SCRIPT_DIR" remote get-url github >/dev/null 2>&1 && \
       GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=5' git -C "$SCRIPT_DIR" fetch -q github main 2>/dev/null; then
        GIT_FETCH_SOURCE=github
        echo -e "${RED}==============================================================${RESET}"
        echo -e "${RED}  ${why^^}${RESET}"
        echo -e "${RED}  → read from the GitHub mirror (read-only,${RESET}"
        echo -e "${RED}  may lag <= 1 h). Do NOT push to GitHub; fix Gitea, then push origin.${RESET}"
        echo -e "${RED}==============================================================${RESET}"
        DEPLOY_WARN="${DEPLOY_WARN:+$DEPLOY_WARN; }git: $why, fetched from the github mirror"
        return 0
    fi
    echo -e "${YELLOW}[git] no remote reachable — deploying the local tree as is${RESET}"
    return 1
}

check_and_update_repository() {
    local SCRIPT_DIR=$1
    local SILENT_MODE=$2
    
    # Check if we're in a git repository
    if [ ! -d "$SCRIPT_DIR/.git" ]; then
        return 1  # Not a git repo, skip
    fi
    
    # Check if repository is behind remote
    if ! check_repo_behind_remote "$SCRIPT_DIR"; then
        return 1  # Up-to-date or cannot check, skip
    fi
    
    # Repository is behind remote
    local IS_DIRTY=false
    if check_repo_dirty "$SCRIPT_DIR"; then
        IS_DIRTY=true
    fi
    
    # Show status to user
    echo -e "\n${CYAN}Repository Status:${RESET}"
    echo -e "${YELLOW}  Local repository is behind remote${RESET}"
    if [ "$IS_DIRTY" = true ]; then
        echo -e "${YELLOW}  ⚠ Warning: You have uncommitted local changes${RESET}"
        echo -e "${CYAN}  Local changes will be preserved using git stash${RESET}"
    fi
    
    # Ask user if they want to update
    if [ "$SILENT_MODE" = true ]; then
        # Silent mode: default to NO update (safe)
        echo -e "${CYAN}Silent mode: Skipping repository update (default: NO)${RESET}"
        return 1
    fi
    
    echo -en "\n${CYAN}Update repository now? (y/N) ${RESET}"
    read -n 1 yn
    echo ""
    
    case $yn in
        [Yy]|[Yy][Ee][Ss])
            # User confirmed: update repository
            if update_repository_safe "$SCRIPT_DIR" "$SUDO_CMD"; then
                echo -e "${GREEN}✓ Repository updated successfully${RESET}"
                return 0
            else
                echo -e "${RED}✗ Repository update failed${RESET}"
                echo -e "${YELLOW}  Continuing with installation using current repository state${RESET}"
                return 2
            fi
            ;;
        *)
            # Default: Skip update (Enter, 'n', or anything else)
            echo -e "${CYAN}Skipping repository update${RESET}"
            return 1
            ;;
    esac
}


# Set active profile (unified flake.nix workflow)
# The unified flake.nix contains all profiles, so we just need to record which one to use
switch_flake_profile_nix() {
    local SCRIPT_DIR=$1
    local PROFILE=$2

    # Validate profile exists in unified flake.nix
    if ! grep -qE "^\s+${PROFILE} = \./profiles/" "$SCRIPT_DIR/flake.nix" 2>/dev/null; then
        echo -e "${RED}Error: Profile not found in flake.nix: ${PROFILE}${RESET}"
        echo -e "${YELLOW}Current directory: $SCRIPT_DIR${RESET}"
        list_available_profiles "$SCRIPT_DIR"
        exit 1
    fi

    # Save active profile name for backward compatibility and auto-update scripts
    # This enables --flake .#system alias to work
    echo "$PROFILE" > "$SCRIPT_DIR/.active-profile"
    echo -e "${GREEN}✓ Active profile set: $PROFILE${RESET}"
    echo -e "${CYAN}  Will build: nixosConfigurations.${PROFILE}${RESET}"
}

# Run a home_backup.service snapshot before touching flake.lock, so game saves
# and user state can be restored from the NAS if a package update breaks them
# (like the 2026-04-20 lutris/umu upgrade that hid Rimworld saves).
# Only runs when the profile has protongamesEnable = true. Opt out with
# BACKUP_BEFORE_UPDATE=0 for test runs.
pre_update_home_backup() {
    local SCRIPT_DIR=$1
    local PROFILE=$2
    local UPDATE_FLAKE_LOCK=$3

    [ "$UPDATE_FLAKE_LOCK" = true ] || return 0
    [ "${BACKUP_BEFORE_UPDATE:-1}" != "0" ] || { echo -e "${YELLOW}BACKUP_BEFORE_UPDATE=0, skipping pre-update home_backup${RESET}"; return 0; }

    local PROFILE_CFG="$SCRIPT_DIR/profiles/${PROFILE}-config.nix"
    if [ ! -f "$PROFILE_CFG" ]; then
        echo -e "${YELLOW}Profile config not found, skipping pre-update backup check: $PROFILE_CFG${RESET}"
        return 0
    fi

    if ! grep -qE '^\s*protongamesEnable\s*=\s*true' "$PROFILE_CFG"; then
        return 0
    fi

    if ! systemctl list-unit-files home_backup.service >/dev/null 2>&1; then
        echo -e "${YELLOW}home_backup.service not present, skipping pre-update backup${RESET}"
        return 0
    fi

    if ! timeout 10 stat /mnt/NFS_Backups >/dev/null 2>&1 || \
       ! timeout 10 ls /mnt/NFS_Backups >/dev/null 2>&1; then
        echo -e "${YELLOW}NAS not reachable at /mnt/NFS_Backups, skipping pre-update home_backup${RESET}"
        return 0
    fi

    echo -e "\n${CYAN}Running home_backup.service synchronously before flake update...${RESET}"
    # Must go through $SUDO_CMD. A bare `systemctl start` on a system unit is
    # authorised by polkit, which needs an interactive agent — absent over a
    # non-interactive `ssh -A` deploy, so it died with "Access denied ...
    # interactive authentication has not been enabled" and aborted the whole
    # run before the rebuild. Only profiles with protongamesEnable reach this
    # branch, which is why it never showed up on LAPTOP_A. (DESK_A, 2026-08-22)
    if if [ -n "$RH" ]; then $RH home-backup; else $SUDO_CMD systemctl start --wait home_backup.service; fi; then
        echo -e "${GREEN}✓ Pre-update backup completed${RESET}"
        return 0
    fi

    echo -e "${RED}✗ Pre-update backup failed${RESET}"
    echo -e "${YELLOW}  Check: journalctl -u home_backup.service -n 30${RESET}"
    echo -e "${YELLOW}  Aborting flake update. Set BACKUP_BEFORE_UPDATE=0 to bypass.${RESET}"
    exit 1
}

update_flake_lock() {
    local SCRIPT_DIR=$1
    local SILENT_MODE=$2
    local UPDATE_FLAKE_LOCK=$3

    if [ "$UPDATE_FLAKE_LOCK" = true ]; then
        echo -e "Updating flake.lock... "
        $SCRIPT_DIR/update.sh
        return 0
    fi
    if [ "$SILENT_MODE" = false ]; then
        echo -en "\n${CYAN}Do you want to update flake.lock ? (y/N) ${RESET} "
        read -n 1 yn
        echo " "
    else
        # Silent mode should follow the prompt default (N) unless explicitly chosen.
        yn="n"
    fi
    case $yn in
        [Yy]|[Yy][Ee][Ss])
            echo -e "Updating flake.lock... "
            $SCRIPT_DIR/update.sh
            ;;
    esac
}

# Generate hardware config for new system
set_environment() {
    local SCRIPT_DIR=$1
    local SUDO_CMD=$2
    local SILENT_MODE=$3

    $SCRIPT_DIR/set_environment.sh

    echo " " # To clean up color codes
}

# Call the Docker handling script
handle_docker() {
    local SCRIPT_DIR=$1
    local SILENT_MODE=$2
    $SCRIPT_DIR/handle_docker.sh "$SILENT_MODE"
    # Check if the Docker handling script was stopped by the user
    if [ $? -ne 0 ]; then
        echo "Main script stopped due to user decision in Docker handling script."
        exit 1
    fi
}

# Restart the rootless Docker daemon if the rebuild upgraded its binary.
# nixos-rebuild switch only restarts SYSTEM units; virtualisation.docker.rootless
# runs docker.service as a systemd USER unit, so after an upgrade the old daemon
# keeps running with stale state until manually restarted. Symptom (AINF, VPS_PROD
# 2026-08-03): daemon-level DNS breaks with
#   "lookup registry-1.docker.io on [::1]:53: i/o timeout"
# Runs even with -d/--skip-docker: -d avoids the long pre-rebuild container stop,
# while this is a brief post-rebuild bounce done ONLY when the binary changed
# (containers come back on their own via restart policies).
restart_rootless_docker_if_stale() {
    local SILENT_MODE=$1

    command -v docker >/dev/null 2>&1 || return 0
    # Only applies to rootless setups (user unit); rootful docker is a system
    # unit and gets restarted by nixos-rebuild itself.
    systemctl --user is-active --quiet docker 2>/dev/null || return 0

    local CLIENT_VER SERVER_VER
    CLIENT_VER=$(docker version --format '{{.Client.Version}}' 2>/dev/null)
    SERVER_VER=$(docker version --format '{{.Server.Version}}' 2>/dev/null)
    local STALE_REASON=""
    # If the daemon doesn't answer at all, a restart can only help; treat as drift.
    if [ -z "$SERVER_VER" ] || [ "$CLIENT_VER" != "$SERVER_VER" ]; then
        STALE_REASON="running ${SERVER_VER:-unresponsive}, installed ${CLIENT_VER:-unknown}"
    fi

    # The daemon's namespace pins /etc/static to the store path of the generation
    # it started under (rootlesskit --copy-up=/etc copies the symlink verbatim).
    # Once nix-gc removes that generation, resolv.conf/nsswitch/CA certs are all
    # dangling inside the daemon and every pull dies with `lookup ... on [::1]:53`.
    # A version match says nothing about this — check the link itself. The
    # trailing slash forces the symlink to be followed: an absolute (pinned)
    # target resolves against the host, a relative one (the GC-proof form set by
    # system/app/docker-rootless-maintenance.nix) inside the namespace.
    local DPID
    DPID=$(pgrep -u "$(id -u)" -x dockerd 2>/dev/null | head -1)
    if [ -n "$DPID" ] && [ -L "/proc/$DPID/root/etc/static" ] && [ ! -e "/proc/$DPID/root/etc/static/" ]; then
        STALE_REASON="${STALE_REASON:+$STALE_REASON; }its /etc/static points at a garbage-collected generation"
    fi

    [ -n "$STALE_REASON" ] || return 0

    echo ""
    echo -e "${YELLOW}Rootless Docker daemon is stale (${STALE_REASON}).${RESET}"
    echo -e "${YELLOW}A stale daemon breaks registry DNS (lookup on [::1]:53 timeouts) and TLS to registries.${RESET}"

    if [ "$SILENT_MODE" = false ]; then
        printf "Restart rootless Docker daemon now? Containers will briefly stop and auto-restart. (Y/n) "
        read yn
        case "$yn" in
            [Nn]*)
                echo -e "${YELLOW}Skipped. Run 'systemctl --user restart docker' manually before pulling images.${RESET}"
                return 0
                ;;
        esac
    fi

    echo -e "${CYAN}Restarting rootless Docker daemon...${RESET}"
    if systemctl --user restart docker; then
        sleep 5
        local NEW_VER
        NEW_VER=$(docker version --format '{{.Server.Version}}' 2>/dev/null)
        echo -e "${GREEN}✓ Rootless Docker restarted (server now ${NEW_VER:-unknown}); containers restarting via their restart policies${RESET}"
    else
        echo -e "${RED}Rootless Docker restart failed — check 'systemctl --user status docker'${RESET}"
    fi
}

# Generate hardware config for new system
generate_hardware_config() {
    local SCRIPT_DIR=$1
    local SUDO_CMD=$2
    local SILENT_MODE=$3

    run_script_to_stop_drives() {
        echo -e "Attempting to stop external drives ..."
        # Propagate -d/--skip-docker: stop_external_drives.sh otherwise runs
        # `docker stop` on every running container, which silently defeated the
        # flag's documented "keeps containers running" behaviour.
        if [ -n "$RH" ]; then $RH stop-drives "$SKIP_DOCKER"; else $SUDO_CMD env SKIP_DOCKER="$SKIP_DOCKER" $SCRIPT_DIR/stop_external_drives.sh; fi
        echo "Generating hardware configuration file..."
        # nixos-generate-config runs `btrfs` against every mount it sees; on WSL
        # the 9p/fuse mounts (/mnt/wslg/distro, /tmp/.X11-unix, ~/Nextcloud)
        # print "ERROR: not a btrfs filesystem" and the file is still correct; DESK prints "ERROR: Not a
        # Btrfs subvolume: Invalid argument" for its btrfs mounts that are not subvolumes (same harmless probe).
        # Drop only that line — anything else on stderr must stay visible.
        if [ -n "$RH" ]; then $RH hwconfig; else $SUDO_CMD nixos-generate-config --show-hardware-config; fi \
            2> >(grep -viE "^ERROR: (not a btrfs filesystem|not a btrfs subvolume)" >&2) \
            > $SCRIPT_DIR/system/hardware-configuration.nix
        # Clean up runtime mounts captured from the live system.
        # - autofs/NFS: managed by drives.nix + nfs_client.nix (duplicate attribute errors)
        # - /var/lib/docker/*: overlay2/volume mounts captured when docker is left
        #   running (-d/--skip-docker). Baking them in makes local-fs.target require
        #   them at boot -> lowerdir missing -> EMERGENCY MODE (DESK power-loss
        #   incident 2026-08-04, generations 844-851 unbootable).
        local HW_CONFIG="$SCRIPT_DIR/system/hardware-configuration.nix"
        if grep -qE 'fsType = "(autofs|overlay)"|fileSystems\."/var/lib/docker/' "$HW_CONFIG" 2>/dev/null; then
            echo "Cleaning up runtime (autofs/NFS/docker) entries from hardware-configuration.nix..."
            python3 -c "
import re, sys
with open('$HW_CONFIG', 'r') as f:
    content = f.read()
def keep(m):
    mountpoint, body = m.group(1), m.group(0)
    if mountpoint.startswith('/var/lib/docker/'):
        return '\n'
    if re.search(r'fsType = \"(?:autofs|nfs4?|overlay)\";', body):
        return '\n'
    return body
content = re.sub(
    r'\n  fileSystems\.\"([^\"]+)\" =\n    \{[^}]*?\};\n',
    keep, content)
with open('$HW_CONFIG', 'w') as f:
    f.write(content)
" 2>/dev/null || echo "Warning: Could not clean hardware-configuration.nix (python3 not available)"
            if grep -qE 'fsType = "(autofs|overlay)"|fileSystems\."/var/lib/docker/' "$HW_CONFIG" 2>/dev/null; then
                echo -e "${RED}ERROR: hardware-configuration.nix still contains runtime docker/autofs mounts.${RESET}"
                echo -e "${RED}Building with these WILL produce an unbootable generation. Aborting.${RESET}"
                exit 1
            fi
        fi
    }

    # Ask user if they want to generate hardware-configuration.nix
    if [ "$SILENT_MODE" = true ]; then
        echo "Silent mode enabled, running custom script ..."
        run_script_to_stop_drives
        return
    else 
        echo -e "\n${BLUE}Generating hardware-configuration.nix${RESET}  "
        echo -e "${BLUE}Additional mounted drives, ie NFS or docker overlayfs will generate issues. ${RESET}  "
        echo -e "${YELLOW}WARNING: You have to stop/unmount them before generating a new file ${RESET}  "
        echo -e "==== ${GREEN}[ENTER]    To run custom script to stop drives ${RESET}   (Recommended)"
        echo -e "==== ${CYAN}[0]        To stop script now ${RESET}   "
        echo -e "==== ${CYAN}[1]        To skip generating the file ? ${RESET}   "
        read -n 1 yn
        echo " "
        case "$yn" in
            [0])
                echo -e "Script stopped by user."
                exit 1
                ;;
            [1])
                echo -e "Skipping and not generating hardware-configuration.nix ..."
                ;;
            *)
                run_script_to_stop_drives
                ;;
        esac
    fi

    echo " " # To clean up color codes
}

# Ask user if they want to open hardware-configuration.nix
open_hardware_configuration_nix() {
    local SCRIPT_DIR=$1
    local SUDO_CMD=$2
    local SILENT_MODE=$3
    if [ "$SILENT_MODE" = false ]; then
        echo ""
        read -p "Do you want to open hardware-configuration.nix ? (y/N) " yn
    else
        yn="n"
    fi
    case $yn in
        [Yy]|[Yy][Ee][Ss])
            $SUDO_CMD nano $SCRIPT_DIR/system/hardware-configuration.nix
            ;;
    esac
}

# Generate SSH keys for SSH on BOOT
# SSH on boot is used to unlock encrypted drives by SSH
generate_root_ssh_keys_for_ssh_server_on_boot() {
    local SCRIPT_DIR=$1
    local SUDO_CMD=$2
    local SILENT_MODE=$3
    # Fast path: if the key already exists, skip prompting/generation
    if if [ -n "$RH" ]; then $RH initrd-key-present; else $SUDO_CMD mkdir -p /etc/secrets/initrd/ && $SUDO_CMD test -f /etc/secrets/initrd/ssh_host_rsa_key; fi 2>/dev/null; then
        echo -e "\nSSH on BOOT key already exists at /etc/secrets/initrd/ssh_host_rsa_key (skipping)"
        return
    fi
    # Ask user if they want to generate SSH keys for SSH on BOOT
    if [ "$SILENT_MODE" = false ]; then
        echo -e "\nOnly if didn't generate it previously on /etc/secrets/initrd"
        read -p "Do you want to generate SSH keys for SSH on BOOT ? (y/N) " yn
    else
        yn="n"
    fi
    case $yn in
        [Yy]|[Yy][Ee][Ss])
            $SUDO_CMD ssh-keygen -t rsa -N "" -f /etc/secrets/initrd/ssh_host_rsa_key
            ;;
    esac
}

maintenance_script() {
    local SCRIPT_DIR=$1
    local SILENT_MODE=$2

    # Always run maintenance automatically (quiet), then wait for completion.
    # If you want interactive maintenance, run maintenance.sh manually.
    echo "Running maintenance (quiet)..."
    $SCRIPT_DIR/maintenance.sh --silent --system-generations 8 --home-manager-generations 6 --user-generations 20d > /dev/null 2>&1 &
    MAINT_PID=$!

    wait "$MAINT_PID"
    MAINT_EXIT_CODE=$?

    if [ "$MAINT_EXIT_CODE" -eq 0 ]; then
        echo "Maintenance: OK (details: $SCRIPT_DIR/maintenance.log)"
    else
        echo -e "${YELLOW}Maintenance: ERROR (exit $MAINT_EXIT_CODE) (details: $SCRIPT_DIR/maintenance.log)${RESET}"
    fi
}

# Ending menu
ending_menu() {
    local SCRIPT_DIR=$1
    local SUDO_CMD=$2
    local SILENT_MODE=$3

    run_startup_services() {
        echo -e "Attempting to start services ..."
        echo -e "Running $SCRIPT_DIR/startup_services.sh ..."
        "$SCRIPT_DIR/startup_services.sh"
    }

    # Ask user if they want to generate hardware-configuration.nix
    if [ "$SILENT_MODE" = true ]; then
        # Silent mode should follow the prompt default (ENTER = no services).
        echo "Silent mode enabled (default: no startup services)."
        return
    fi

    echo -e "\n${BLUE}Ending menu${RESET}  "
    echo -e "==== ${GREEN}[ENTER]    To continue without services ${RESET}   "
    echo -e "==== ${CYAN}[1]        To startup services ${RESET}   "
    read -n 1 yn
    echo " "
    case "$yn" in
        [1])
            run_startup_services
            ;;
        *)
            # There is a sample of the script in ./stop_external_drives.sh if you want to copy it to ~/myScripts
            echo -e "Continue without starting services ..."
            ;;
    esac
    echo " " # To clean up color codes
}
# ======================================== Main Execution ======================================== #

# Check and update repository if needed (before validation to prevent conflicts)
# Skip if --no-git-update flag is set (useful after git-crypt unlock)
phase "git update"
if [ "$NO_GIT_UPDATE" = true ]; then
    echo -e "${CYAN}Skipping repository update (--no-git-update flag set)${RESET}"
    UPDATE_STATUS=1
else
    align_remotes
    fetch_main || true
    # system/hardware-configuration.nix is one tracked file that every node regenerates (dirty here) and DESK/DESK_W11
    # commit from time to time: a dirty copy makes dotfiles-sync's ff-only merge refuse, and the old HEAD gets deployed
    # (the old reset --hard chain hid this; AINF-509 audit). It is regenerated below anyway unless -h.
    if [ "$SKIP_HARDWARE" = false ] && ! git -C "$SCRIPT_DIR" diff --quiet -- system/hardware-configuration.nix 2>/dev/null; then
        git -C "$SCRIPT_DIR" checkout -- system/hardware-configuration.nix 2>/dev/null || true
    fi
    # AINF-505: integrate the farm's lock-only commits without touching anyone's uncommitted work
    # (ff-only / plumbing rebuild / banner — scripts/dotfiles-sync). Never resets, stashes or rebases.
    if [ "$GIT_FETCH_SOURCE" != none ] && [ -x "$SCRIPT_DIR/scripts/dotfiles-sync" ]; then
        "$SCRIPT_DIR/scripts/dotfiles-sync" -C "$SCRIPT_DIR" --remote "$GIT_FETCH_SOURCE" || true
    fi
    check_and_update_repository "$SCRIPT_DIR" "$SILENT_MODE"
    UPDATE_STATUS=$?
    # dotfiles-sync refuses rather than overwrite work (diverged, dirty path that main changes, edited flake.lock):
    # the deploy still goes ahead with the local tree (click semantics), but say it loudly — a remote caller must not
    # read exit 0 as "origin/main is deployed" (AINF-509).
    if [ "$GIT_FETCH_SOURCE" != none ] && ! git -C "$SCRIPT_DIR" merge-base --is-ancestor "refs/remotes/$GIT_FETCH_SOURCE/main" HEAD 2>/dev/null; then
        echo -e "${RED}[git] this checkout does NOT contain $GIT_FETCH_SOURCE/main ($(git -C "$SCRIPT_DIR" rev-parse --short "refs/remotes/$GIT_FETCH_SOURCE/main" 2>/dev/null)) — deploying the local tree; see the [sync] message above${RESET}"
        DEPLOY_WARN="${DEPLOY_WARN:+$DEPLOY_WARN; }git: checkout behind/diverged from $GIT_FETCH_SOURCE/main, local tree deployed"
    fi
    # dotfiles-sync only advances main: a checkout left on another branch (X13 sat on nixos-26.05 after the
    # 26.05 trial, 2026-10-24) silently redeploys the same rev on every click
    _branch=$(git -C "$SCRIPT_DIR" symbolic-ref -q --short HEAD || echo "(detached)")
    if [ "$_branch" != main ]; then
        echo -e "${RED}[git] checkout is on '$_branch', not main — updates from origin/main are not applied (git checkout main)${RESET}"
        DEPLOY_WARN="${DEPLOY_WARN:+$DEPLOY_WARN; }git: checkout on branch $_branch, not main"
    fi
fi
phase "git update done (status $UPDATE_STATUS, source ${GIT_FETCH_SOURCE:-none}, HEAD $(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null))"
# Continue with installation regardless of update status
# (update is optional, installation should proceed)

# Tighten permissions on decrypted secrets.
# `git-crypt unlock` writes the plaintext with the umask default (0644), which
# leaves live credentials world-readable in the working tree. Git only tracks
# the executable bit, so the mode has to be re-asserted here on every run.
harden_secret_permissions() {
    local dir="$1/secrets"
    [ -d "$dir" ] || return 0
    chmod 0700 "$dir" 2>/dev/null || true
    find "$dir" -type f \( -name '*.nix' -o -name '*.txt' \) \
        ! -name '*.template' -exec chmod 0600 {} + 2>/dev/null || true
}
harden_secret_permissions "$SCRIPT_DIR"

# Validate profile before starting
validate_profile "$SCRIPT_DIR" "$PROFILE"

# Safety check: prevent deploying wrong profile to wrong machine
if [ "$FORCE_MODE" = true ]; then
    echo -e "${YELLOW}Force mode: Skipping ENV_PROFILE safety check${RESET}"
else
    verify_profile_machine_match "$PROFILE"
fi

# Run pre-installation checks
pre_install_checks "$SCRIPT_DIR" "$PROFILE"

# Highlight detected hostname early (helps users understand profile-specific behavior)
HOSTNAME_DETECTED="$(hostname 2>/dev/null || echo unknown)"
echo -e "${BOLD}hostname detected:${RESET} ${MAGENTA}${HOSTNAME_DETECTED}${RESET}"

# Get current generation for potential rollback
CURRENT_GENERATION=$(get_current_generation)
if [ -n "$CURRENT_GENERATION" ]; then
    echo -e "${CYAN}Current system generation: $CURRENT_GENERATION${RESET}"
    echo -e "${CYAN}This will be used for rollback if installation fails${RESET}"
    echo ""
fi

# Pre-auth sudo once up-front (so we don't get prompts mid-run)
echo -e "\n${CYAN}Caching sudo credentials for this run...${RESET}"
if [ -n "$RH" ]; then
    echo -e "${CYAN}root steps through $ROOT_HELPER (NOPASSWD, AINF-717)${RESET}"
else
    if ! $SUDO_CMD -v 2>/dev/null; then
        echo -e "${RED}Error: sudo authentication failed${RESET}"
        exit 1
    fi
    sudo_keepalive_start
fi

# Repository update ran at the top (fetch_main + dotfiles-sync; never reset).

# Switch flake profile to the chosen one flake.<PROFILE>.nix
switch_flake_profile_nix $SCRIPT_DIR $PROFILE

# Copy additional environment files or projects to local/ folder (ignored by git)
set_environment $SCRIPT_DIR $SUDO_CMD $SILENT_MODE

# Generate SSH keys for SSH on BOOT
# SSH on boot is used to unlock encrypted drives by SSH
generate_root_ssh_keys_for_ssh_server_on_boot $SCRIPT_DIR $SUDO_CMD $SILENT_MODE

# Snapshot home directory to NAS before moving flake.lock (saves game saves etc.)
pre_update_home_backup $SCRIPT_DIR $PROFILE $UPDATE_FLAKE_LOCK

# Update flake.lock
update_flake_lock $SCRIPT_DIR $SILENT_MODE $UPDATE_FLAKE_LOCK

# Handle Docker containers (generate_hardware_config must be executed after this !)
# Skip with -d/--skip-docker to keep containers running during updates
if [ "$SKIP_DOCKER" = true ]; then
    echo -e "${CYAN}Skipping Docker handling (-d flag)${RESET}"
else
    handle_docker $SCRIPT_DIR $SILENT_MODE
fi

# Guard: -h keeps whatever hardware-configuration.nix is in the tree, and a
# checkout that came from main (or a reset/checkout of it) has the LAST machine that
# pushed it — that file thrashes between hosts by design, because install.sh is
# what rewrites it per machine. Combining the two builds a generation with
# another machine's disks: the initrd is rebuilt, the bootloader entry is
# replaced, services that depend on the real mounts fall over, and the next
# reboot finds no root filesystem. This happened to VPS_PROD on 2026-09-18
# (`-s -d -h` after a reset; generation had DESK's LUKS UUIDs and btrfs root).
#
# So when -h is used, the committed root device must be one this machine
# actually has. --force bypasses it for a first install on new hardware.
assert_hardware_config_matches_host() {
    local HW_CONFIG="$1/system/hardware-configuration.nix"
    [ -f "$HW_CONFIG" ] || return 0

    local TREE_ROOT
    TREE_ROOT=$(python3 -c "
import re, sys
s = open(sys.argv[1]).read()
m = re.search(r'fileSystems\.\"/\"\s*=\s*\{[^}]*?device\s*=\s*\"([^\"]+)\"', s, re.S)
print(m.group(1) if m else '')
" "$HW_CONFIG" 2>/dev/null)
    [ -n "$TREE_ROOT" ] || return 0

    local REAL_ROOT
    REAL_ROOT=$(findmnt -n -o SOURCE / 2>/dev/null | head -1)
    if [ "$TREE_ROOT" = "$REAL_ROOT" ] || [ -e "$TREE_ROOT" ]; then
        return 0
    fi

    echo -e "${RED}ABORTING: -h/--skip-hardware with another machine's hardware-configuration.nix${RESET}"
    echo -e "${YELLOW}  committed root device: $TREE_ROOT  (does not exist on this machine)${RESET}"
    echo -e "${YELLOW}  actual root device:    ${REAL_ROOT:-unknown}${RESET}"
    echo -e "${CYAN}  Building this would give the system another machine's disks and leave it unbootable.${RESET}"
    echo -e "${CYAN}  Re-run WITHOUT -h so the file is regenerated for this machine:${RESET}"
    echo -e "${CYAN}    $0 $SCRIPT_DIR $PROFILE -s -d${RESET}"
    echo -e "${CYAN}  (--force bypasses this check, e.g. a first install on new hardware.)${RESET}"
    exit 1
}

# Generate hardware config and check boot mode
# Skip with -h/--skip-hardware to avoid issues with docker volumes or when not needed
# AINF-490: 25.11 was EOL for four months while every deploy and the weekly auto-update kept
# "succeeding". Warn loudly (never fail) when channels.nixos.org has a newer stable than flake.nix.
CUR_STABLE=$(sed -n 's/.*nixpkgs-stable\.url *= *"nixpkgs\/nixos-\([0-9][0-9]\.[0-9][0-9]\)".*/\1/p' "$SCRIPT_DIR/flake.nix" 2>/dev/null | head -1)
if [ -n "$CUR_STABLE" ] && command -v curl >/dev/null 2>&1; then
    yy=${CUR_STABLE%%.*}; mm=${CUR_STABLE##*.}
    if [ "$mm" = "05" ]; then CANDS="$yy.11 $((yy + 1)).05"; else CANDS="$((yy + 1)).05 $((yy + 1)).11"; fi
    for c in $CANDS; do
        # The channel exists from branch-off as a beta and answers git-revision too (2026-12-01: every deploy said
        # "26.11 is released" while nixos-26.11 -> nixos-26.11beta598). Same rule as the AINF-602 alert: only a final
        # URL (redirects followed) of nixos-YY.MM.<number> counts as released.
        loc=$(curl -sIL -m 5 -o /dev/null -w '%{url_effective}' "https://channels.nixos.org/nixos-$c" 2>/dev/null) || loc=""
        if case "$loc" in */nixos-"$c".[0-9]*) true ;; *) false ;; esac; then
            echo -e "${RED}==============================================================${RESET}"
            echo -e "${RED}  NixOS $c is released but flake.nix is on nixos-$CUR_STABLE (EOL risk).${RESET}"
            echo -e "${RED}  Bump the channel for every profile: /maintenance-review, AINF-490.${RESET}"
            echo -e "${RED}==============================================================${RESET}"
            break
        fi
    done
fi

phase "hardware-config"
if [ "$SKIP_HARDWARE" = true ]; then
    if [ "$FORCE_MODE" != true ]; then
        assert_hardware_config_matches_host "$SCRIPT_DIR"
    fi
    echo -e "${CYAN}Skipping hardware-configuration.nix generation (-h flag)${RESET}"
else
    generate_hardware_config $SCRIPT_DIR $SUDO_CMD $SILENT_MODE
    open_hardware_configuration_nix $SCRIPT_DIR $SUDO_CMD $SILENT_MODE
fi

# The repo stays owned by the user for the whole run. It used to be chowned to
# root here (harden.sh) and back before Home Manager (soften.sh): every git in
# this directory by the user died with "dubious ownership" for the length of
# the rebuild, and a second deploy landing in that window failed (VPS_PROD,
# 2026-09-22). Root reads the flake fine either way — sudo exports SUDO_UID and
# git accepts the caller's files; the systemd weekly update adds its own
# safe.directory (autoSystemUpdate.sh). Retired 2026-09-22.

# Rebuild system
if [ "$BOOT_MODE" = true ]; then
    echo -e "\n${CYAN}Rebuilding system with flake (BOOT mode — staging for next reboot)...${RESET} "
else
    echo -e "\n${CYAN}Rebuilding system with flake...${RESET} "
fi
echo "  " # To clean up color codes

# Save generation before rebuild for rollback
PRE_REBUILD_GENERATION=$(get_current_generation)

# Attempt system rebuild with error handling
# Capture exit code but don't fail immediately - check if generation was created
# 
# Known nixos-rebuild switch exit codes:
# - 0: Complete success (configuration built and activated successfully)
# - 1: General failure (could be build failure, config error, or service activation issue)
# - 4: Partial success (system installed, but some services failed to start/restart)
# - 243: Credential-related failure (e.g., systemd-sysctl.service credential issues)
# - Other: Various errors (build failures, missing dependencies, etc.)
#
# Strategy: Trust exit code 0 as complete success. For non-zero codes, verify if a new
# generation was created to distinguish between complete failures and partial successes.
REBUILD_EXIT_CODE=0

# #region agent log
DEBUG_LOG_FILE="$SCRIPT_DIR/.cursor/debug.log"
debug_log() {
  # $1=hypothesisId $2=location $3=message $4=json_data_string
  python3 -c "import json,time,os; import sys; p='$DEBUG_LOG_FILE'; payload={'sessionId':'debug-session','runId':os.environ.get('DEBUG_RUN_ID','pre-fix'),'hypothesisId':sys.argv[1],'location':sys.argv[2],'message':sys.argv[3],'data':json.loads(sys.argv[4]) if sys.argv[4] else {},'timestamp':int(time.time()*1000)}; open(p,'a').write(json.dumps(payload)+'\n')" \
    "$1" "$2" "$3" "${4:-{}}" 2>/dev/null || true
}
export DEBUG_RUN_ID="${DEBUG_RUN_ID:-pre-fix}"
debug_log "A_parse_quote" "install.sh:rebuild" "preRebuildGeneration" "{\"generation\":\"$PRE_REBUILD_GENERATION\"}"
debug_log "A_parse_quote" "install.sh:rebuild" "nixos-rebuild starting" "{\"flake\":\"$SCRIPT_DIR#$PROFILE\"}"
# #endregion

if [ "$BOOT_MODE" = true ]; then
    NIXOS_REBUILD_OP="boot"
else
    NIXOS_REBUILD_OP="switch"
fi

# Boot-safety layer 1: refuse to build a config with runtime docker/overlay
# mounts (would create an unbootable generation). Runs regardless of -h.
if ! validate_hardware_config_safety "$SCRIPT_DIR"; then
    exit 1
fi

# AINF-503: materialise /etc/secrets on the target OUTSIDE the store. The option's
# JSON goes straight from `nix eval` stdout into the renderer (no store path, no log).
# See system/security/secret-files.nix and scripts/render-secret-files.py.
phase "secret files render"
if [ -n "$RH" ]; then
    $RH render-secrets
else
    $SUDO_CMD sh -c "nix --extra-experimental-features 'nix-command flakes' --option warn-dirty false eval --json --impure --expr '(builtins.getFlake \"git+file://$SCRIPT_DIR\").nixosConfigurations.\"$PROFILE\".config.homelab.secretFiles or { }' | '$(command -v python3)' '$SCRIPT_DIR/scripts/render-secret-files.py'"
fi || {
    echo -e "${RED}Secret files render failed — not rebuilding (services would start without their secrets)${RESET}"
    exit 1
}
phase "secret files render done"

# Probe DESK's harmonia cache before nix opens its first connection: a cold
# Tailscale relay loses the 5s connect-timeout race and nix ignores the cache
# for the ENTIRE build; a cache that is down costs ~20s of retries per nix
# invocation unless it is dropped from `substituters` for the run. The result
# is nix.conf lines, exported as NIX_CONFIG so home-manager's own nix processes
# get them too (a --option on nixos-rebuild never reached them). sudo strips
# the environment, hence `env`. See scripts/warm-binary-caches.sh.
NIX_CONFIG_PREFLIGHT=$(sh "$SCRIPT_DIR/scripts/warm-binary-caches.sh")
if [ -n "$NIX_CONFIG_PREFLIGHT" ]; then
    export NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG
}$NIX_CONFIG_PREFLIGHT"
fi

# Builds go to the VPS builder when this machine has one (nixRemoteBuildEnable): the deploy
# stops loading the desktop and nothing is published (the farm indexes only origin/main).
# Unreachable: interactive asks; -s (waybar click) builds locally and warns.
RB_RC=0
NIX_CONFIG_REMOTE=""
RB_URI=$(sh "$SCRIPT_DIR/scripts/remote-build-preflight.sh" --uri)
if [ -n "$RB_URI" ]; then
    # Probe here, with this script's sudo_exec (a function: password via -S in silent runs).
    if if [ -n "$RH" ]; then $RH probe-builder; else $SUDO_CMD timeout 15 nix store info --store "$RB_URI"; fi >/dev/null 2>&1; then
        NIX_CONFIG_REMOTE=$(sh "$SCRIPT_DIR/scripts/remote-build-preflight.sh" --config)
    else
        RB_RC=3
    fi
fi
NIX_CONFIG_LOCAL="${NIX_CONFIG:-}"
if [ -n "$NIX_CONFIG_REMOTE" ]; then
    export NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG
}$NIX_CONFIG_REMOTE"
    phase "remote build: VPS builder"
elif [ "$RB_RC" = 3 ]; then
    if [ "$SILENT_MODE" = true ]; then
        DEPLOY_WARN="${DEPLOY_WARN:+$DEPLOY_WARN; }VPS builder unreachable, built locally"
        phase "remote build: VPS unreachable, building locally"
    else
        read -r -p "VPS builder unreachable. Build locally? [y/N] " _rb
        case "$_rb" in y|Y) ;; *) echo "Aborted."; exit 1 ;; esac
    fi
fi

# $RH takes the nix.conf lines as arguments and keeps only the ones on its allowlist.
mapfile -t _nc <<< "${NIX_CONFIG:-}"
phase "nixos-rebuild $NIXOS_REBUILD_OP start"
if [ -n "$RH" ]; then $RH rebuild "$NIXOS_REBUILD_OP" -- "${_nc[@]}"; else $SUDO_CMD env NIX_CONFIG="${NIX_CONFIG:-}" nixos-rebuild $NIXOS_REBUILD_OP --flake $SCRIPT_DIR#$PROFILE --show-trace --impure; fi || REBUILD_EXIT_CODE=$?
phase "nixos-rebuild $NIXOS_REBUILD_OP end (exit $REBUILD_EXIT_CODE)"

# #region agent log
debug_log "A_parse_quote" "install.sh:rebuild" "nixos-rebuild finished" "{\"exitCode\":$REBUILD_EXIT_CODE}"
# #endregion

# Determine rebuild success based on exit code and generation check
if [ "$REBUILD_EXIT_CODE" -eq 0 ]; then
    # Exit code 0 = complete success - trust nixos-rebuild
    POST_REBUILD_GENERATION=$(get_current_generation)
    echo -e "\n${GREEN}✓ System rebuild successful${RESET}"
    if [ -n "$POST_REBUILD_GENERATION" ]; then
        echo -e "${CYAN}  New generation: $POST_REBUILD_GENERATION${RESET}"
    fi
    # #region agent log
    debug_log "A_parse_quote" "install.sh:rebuild" "rebuildSuccess" "{\"postGeneration\":\"$POST_REBUILD_GENERATION\"}"
    # #endregion
elif [ "$REBUILD_EXIT_CODE" -eq 4 ]; then
    # Exit code 4 = switch-to-configuration ran but some units failed to start/restart
    # The system configuration IS applied regardless (generation may or may not increment
    # if the closure is identical to the current one)
    POST_REBUILD_GENERATION=$(get_current_generation)
    echo -e "\n${YELLOW}⚠ System rebuild completed with warnings${RESET}"
    echo -e "${YELLOW}  Some services may have failed to start, but the system configuration was applied${RESET}"
    echo -e "${GREEN}  Current generation: $POST_REBUILD_GENERATION${RESET}"
    echo -e "${CYAN}  Review service logs if needed: journalctl -p err${RESET}"
    # #region agent log
    debug_log "A_parse_quote" "install.sh:rebuild" "rebuildPartialSuccess" "{\"exitCode\":$REBUILD_EXIT_CODE,\"postGeneration\":\"$POST_REBUILD_GENERATION\"}"
    # #endregion
else
    # Other exit codes (1, 243, etc.) - check if generation was created
    # This handles cases where rebuild partially succeeded despite non-zero exit code
    if check_rebuild_success "$PRE_REBUILD_GENERATION"; then
        POST_REBUILD_GENERATION=$(get_current_generation)
        echo -e "\n${YELLOW}⚠ System rebuild completed with warnings${RESET}"
        echo -e "${YELLOW}  Exit code: $REBUILD_EXIT_CODE, but new generation was created${RESET}"
        DEPLOY_WARN="rebuild exit $REBUILD_EXIT_CODE but a new generation was created"
        echo -e "${GREEN}  New generation: $POST_REBUILD_GENERATION${RESET}"
        echo -e "${CYAN}  The system configuration was applied, but some issues occurred${RESET}"
        echo -e "${CYAN}  Review the rebuild output above for details${RESET}"
        # #region agent log
        debug_log "A_parse_quote" "install.sh:rebuild" "rebuildNonzeroButGeneration" "{\"exitCode\":$REBUILD_EXIT_CODE,\"postGeneration\":\"$POST_REBUILD_GENERATION\"}"
        # #endregion
    else
        # No new generation was created - rebuild failed
        echo -e "\n${RED}System rebuild failed!${RESET}"
        echo -e "${RED}  Exit code: $REBUILD_EXIT_CODE (no new generation was created)${RESET}"
        echo -e "${YELLOW}  This indicates a complete failure during the rebuild process${RESET}"
        # #region agent log
        debug_log "A_parse_quote" "install.sh:rebuild" "rebuildFailureNoGeneration" "{\"exitCode\":$REBUILD_EXIT_CODE}"
        # #endregion
        # No new generation: a rollback here would go one generation further back than the one this run started from
        # (AINF-717 audit). Activation may still have partly run if the profile was ahead of the running system.
        echo -e "${YELLOW}  No new generation built (activation may have partly run if the profile was ahead)${RESET}"
        notify_deploy failed "rebuild failed (exit $REBUILD_EXIT_CODE), no new generation built (activation may have partly run if the profile was ahead)"
        exit 1
    fi
fi

# Boot-safety layer 2: verify the generation that was just built/staged.
# If its fstab is poisoned, roll back immediately so the boot default stays
# on a bootable generation, and delete the broken generation.
if ! verify_generation_fstab_safety "$SUDO_CMD"; then
    POISONED_GENERATION=$(get_current_generation)
    rollback_system "$SCRIPT_DIR" "$SUDO_CMD" "$PRE_REBUILD_GENERATION"
    if [ -n "$POISONED_GENERATION" ] && [ "$POISONED_GENERATION" != "$PRE_REBUILD_GENERATION" ]; then
        echo -e "${YELLOW}Deleting poisoned generation $POISONED_GENERATION...${RESET}"
        if [ -n "$RH" ]; then $RH delete-generation "$POISONED_GENERATION"; else $SUDO_CMD nix-env -p /nix/var/nix/profiles/system --delete-generations "$POISONED_GENERATION"; fi 2>/dev/null \
            && echo -e "${GREEN}✓ Poisoned generation removed${RESET}" \
            || echo -e "${RED}Could not delete generation $POISONED_GENERATION - remove it manually${RESET}"
        # Rewrite bootloader entries so the deleted generation disappears from the boot menu
        if [ -n "$RH" ]; then $RH boot-entries; else $SUDO_CMD /nix/var/nix/profiles/system/bin/switch-to-configuration boot; fi 2>/dev/null \
            || echo -e "${YELLOW}Warning: could not regenerate boot menu entries${RESET}"
    fi
    notify_deploy rollback "new generation had a poisoned fstab (docker overlay) — rolled back and deleted it"
    exit 1
fi

# Restart rootless Docker if the rebuild changed its binary (user unit —
# nixos-rebuild won't restart it). Not applicable in BOOT mode (new system
# isn't active yet, so no drift is observable).
if [ "$BOOT_MODE" != true ]; then
    restart_rootless_docker_if_stale $SILENT_MODE
fi

# In BOOT mode, the new system isn't running yet — Home Manager + post-sync
# hooks would activate against the OLD running system, which would either
# duplicate work or fail. Skip them; user must reboot then re-run install.sh
# (without -b) to apply HM and hooks on the new generation.
if [ "$BOOT_MODE" = true ]; then
    echo -e "\n${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
    echo -e "${YELLOW}BOOT mode: new system staged for next reboot.${RESET}"
    echo -e "${YELLOW}  Home Manager + post-sync hooks SKIPPED.${RESET}"
    echo -e "${YELLOW}  Reboot now, then re-run install.sh WITHOUT -b to apply them.${RESET}"
    echo -e "${YELLOW}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
    notify_deploy ok "boot mode: new system staged for the next reboot, home-manager skipped"
    echo -e "\n${CYAN}$(date '+%Y-%m-%d %H:%M:%S')${RESET} Installation script finished (BOOT mode)"
    exit 0
fi

# Install and build home-manager configuration
echo -e "\n${CYAN}Installing and building home-manager...${RESET} "

# Save generation before home-manager switch for verification
PRE_HOME_MANAGER_GENERATION=$(get_current_home_manager_generation)

# Attempt Home Manager install with error handling
# Capture exit code but don't fail immediately - check if generation was created
#
# Known home-manager switch exit codes:
# - 0: Complete success (configuration built and activated successfully)
# - 1: General failure (could be build failure, config error, or file conflict)
# - Other: Various errors (missing dependencies, download failures, etc.)
#
# Strategy: Trust exit code 0 as complete success. For non-zero codes, verify if a new
# generation was created to distinguish between complete failures and partial successes.
HOME_MANAGER_EXIT_CODE=0
# --impure, like the nixos-rebuild above: a safeguard. No HM setting reads a machine-local
# file today (Aga's Plane token moved to the run-time ~/.secrets/claude-mcp.env, 2026-11-30),
# but if one ever does, pure mode makes builtins.pathExists silently false and the setting
# evaluates empty, with no error to explain why the feature is missing (AINF-626).
# nixos-rebuild ran as root (always trusted); Home Manager runs as this user. Untrusted (nixTrustAdminUsers = false), the
# daemon drops `builders` but keeps max-jobs = 0 and HM fails "local builds are disabled": build HM locally instead.
if [ -n "$NIX_CONFIG_REMOTE" ] && ! sh "$SCRIPT_DIR/scripts/remote-build-preflight.sh" --user-trusted; then
    export NIX_CONFIG="$NIX_CONFIG_LOCAL"
    phase "remote build: nix-daemon does not trust $USER (or did not answer), Home Manager builds locally"
fi
resolve_home_manager_cmd "$SCRIPT_DIR" "$PROFILE"
phase "home-manager start (${HM_CMD[*]})"
"${HM_CMD[@]}" switch --flake $SCRIPT_DIR#$PROFILE --show-trace --impure || HOME_MANAGER_EXIT_CODE=$?
phase "home-manager end (exit $HOME_MANAGER_EXIT_CODE)"

# Determine home-manager switch success based on exit code and generation check
if [ "$HOME_MANAGER_EXIT_CODE" -eq 0 ]; then
    # Exit code 0 = complete success - trust home-manager
    POST_HOME_MANAGER_GENERATION=$(get_current_home_manager_generation)
    echo -e "\n${GREEN}✓ Home Manager installation successful${RESET}"
    if [ -n "$POST_HOME_MANAGER_GENERATION" ]; then
        echo -e "${CYAN}  New generation: $POST_HOME_MANAGER_GENERATION${RESET}"
    fi
else
    # Non-zero exit code - check if generation was created (partial success possible)
    if check_home_manager_success "$PRE_HOME_MANAGER_GENERATION"; then
        POST_HOME_MANAGER_GENERATION=$(get_current_home_manager_generation)
        echo -e "\n${YELLOW}⚠ Home Manager installation completed with warnings${RESET}"
        echo -e "${YELLOW}  Exit code: $HOME_MANAGER_EXIT_CODE, but new generation was created${RESET}"
        DEPLOY_WARN="${DEPLOY_WARN:+$DEPLOY_WARN; }home-manager exit $HOME_MANAGER_EXIT_CODE but a new generation was created"
        echo -e "${GREEN}  New generation: $POST_HOME_MANAGER_GENERATION${RESET}"
        echo -e "${CYAN}  The user configuration was applied, but some issues occurred${RESET}"
        echo -e "${CYAN}  Review the home-manager output above for details${RESET}"
    else
        # No new generation was created - home-manager switch failed
        echo -e "\n${RED}Home Manager installation failed!${RESET}"
        echo -e "${RED}  Exit code: $HOME_MANAGER_EXIT_CODE (no new generation was created)${RESET}"
        echo -e "${YELLOW}Note: System rebuild was successful, but Home Manager configuration failed${RESET}"
        echo -e "${YELLOW}You may need to fix Home Manager configuration and retry${RESET}"
        echo -e "${CYAN}Common issues: file conflicts, download failures, or configuration errors${RESET}"
        # Don't rollback system for Home Manager failures - system is still functional
        notify_deploy warn "system rebuilt OK, home-manager switch FAILED (exit $HOME_MANAGER_EXIT_CODE)"
        exit 1
    fi
fi

# Run post-sync hooks (restart desktop services like waybar, tray apps, etc.)
# The posthook self-detects the desktop environment; no-ops on headless/server profiles.
echo -e "\n${CYAN}Running post-sync hooks...${RESET}"
$SCRIPT_DIR/sync-posthook.sh

# Run maintenance script
maintenance_script $SCRIPT_DIR $SILENT_MODE
echo "  " # To clean up color codes

# Flatpak reconciliation (optional, profile baseline-driven)
# - Non-fatal: if anything fails, installation should still finish
# - Respects SILENT_MODE (script no-ops or logs only)
if [ -f "$SCRIPT_DIR/scripts/flatpak-reconcile.sh" ]; then
    # shellcheck disable=SC1090
    . "$SCRIPT_DIR/scripts/flatpak-reconcile.sh" || true
    if declare -F flatpak_reconcile >/dev/null 2>&1; then
        flatpak_reconcile || true
    fi
fi

# AINF-446 (2026-10-22): -u also refreshes flatpaks on hosts that have flatpak (DESK keeps it
# for Exodus, which must self-update). Non-interactive, never fatal; system scope needs sudo.
if [ "$UPDATE_FLAKE_LOCK" = true ] && command -v flatpak >/dev/null 2>&1; then
    phase "flatpak update"
    flatpak update --user -y --noninteractive || echo -e "${YELLOW}Warning: flatpak --user update failed (non-fatal)${RESET}"
    if [ -n "$RH" ]; then $RH flatpak-update; else $SUDO_CMD flatpak update --system -y --noninteractive; fi || echo -e "${YELLOW}Warning: flatpak --system update failed (non-fatal)${RESET}"
    phase "flatpak update done"
fi

# Install git hooks: every file in scripts/git-hooks/ (pre-commit + pre-merge-commit secret scan, pre-push gates), symlinked into .git/hooks
if [ -f "$SCRIPT_DIR/scripts/setup-hooks.sh" ]; then
    echo -e "\n${CYAN}Installing git hooks...${RESET}"
    bash "$SCRIPT_DIR/scripts/setup-hooks.sh"
fi

# Ending menu
ending_menu $SCRIPT_DIR $SUDO_CMD $SILENT_MODE

if [ -n "${DEPLOY_WARN:-}" ]; then
    notify_deploy warn "$DEPLOY_WARN"
else
    notify_deploy ok
fi

# AINF-637: a deploy that changed the lock reports this ring's phase "deployed" like autoSystemDeploy does, through the
# same writer (scripts/lock-phase.py: forward-only, lock-status.json + autodeploy_lock.prom). Only on a node that runs
# autoSystemDeploy now (its unit file; /var/lib/auto-deploy survives turning the flag off: X13 kept it until 2026-10-25),
# only when the new system is the running one (-b, or a switch an inhibitor refused, leaves the old one running: nothing
# proven), and before write_last_deploy, which replaces the lock it compares with. sudo never prompts here (-n, or the
# given password) and is bounded: the keepalive may have ended, and a waybar click must not block on it.
# Sudo by agent (pam_ssh_agent_auth in /etc/pam.d/sudo: VPS/NAS/X13/…) with a live agent socket: -S with stdin at EOF, not -n.
# `sudo -n` refuses before PAM runs whenever no timestamp is cached, so the agent is never asked and every remote install.sh
# left the ring phase unwritten (VPS 2026-12-14). sudo itself then never opens the tty or an askpass; an agent key that asks
# for confirmation (ssh-add -c, sk-*) may still wait, bounded by the timeout. If the agent does not authenticate, pam_unix
# reads EOF and sudo fails at once → the "not written" line below, as before. Hosts without the module keep -n (no PAM failure logged).
# Paths are overridable for scripts/tests/lock-phase-test.sh only.
write_lock_phase() {
    local st=${INSTALL_LOCK_STATE_DIR:-/var/lib/auto-deploy} prom=${INSTALL_LOCK_TEXTFILE_DIR:-/var/lib/prometheus-node-exporter/textfile}
    local py prev new out blk
    local -a run=(timeout 30 sudo -n)
    if [ ! -e "${INSTALL_AUTODEPLOY_UNIT:-/etc/systemd/system/autoSystemDeploy.service}" ] || [ ! -d "$st" ]; then return 0; fi
    py=$(command -v python3) || return 0
    [ "$(readlink -f "${INSTALL_CURRENT_SYSTEM:-/run/current-system}")" = "$(readlink -f "${INSTALL_SYSTEM_PROFILE:-/nix/var/nix/profiles/system}")" ] || return 0
    new=$(git -C "$SCRIPT_DIR" hash-object flake.lock 2>/dev/null) || return 0
    prev=$("$py" -c 'import json,sys;print(json.load(open(sys.argv[1])).get("lock_sha",""))' "$DEPLOY_LOG_DIR/last-deploy.json" 2>/dev/null || true)
    # `install.sh -b` already wrote this lock into last-deploy.json, so after the reboot the run without -b sees no lock
    # change: a ring left `blocked` for THIS lock is lifted here too (phase-6 re-audit: blocked never healed)
    blk=$("$py" -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d.get("lock_sha","") if d.get("phase")=="blocked" else "")' "$st/lock-status.json" 2>/dev/null || true)
    if [ -z "$new" ] || { [ "$new" = "$prev" ] && [ "$new" != "$blk" ]; }; then return 0; fi
    if [ "$(id -u)" = 0 ]; then run=(timeout 30); elif [ -n "${SUDO_PASS:-}" ] || { [ -S "${SSH_AUTH_SOCK:-}" ] && grep -q pam_ssh_agent_auth "${INSTALL_PAM_SUDO:-/etc/pam.d/sudo}" 2>/dev/null; }; then run=(timeout 30 sudo -S -p ""); fi
    if out=$({ [ -z "${SUDO_PASS:-}" ] || printf '%s\n' "$SUDO_PASS"; } | "${run[@]}" "$py" "$SCRIPT_DIR/scripts/lock-phase.py" "$st/lock-status.json" "$prom" "$PROFILE" "$new" deployed "$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null)" 2>&1); then
        echo "$out"
    else echo "lock phase not written (sudo would prompt, timed out or failed): ${out##*$'\n'}"; fi
}
write_lock_phase || true

# AINF-505: what this machine runs now — read by the waybar indicator and the fleet metrics.
write_last_deploy() {
    local f="$DEPLOY_LOG_DIR/last-deploy.json"
    mkdir -p "$DEPLOY_LOG_DIR" 2>/dev/null || return 0
    printf '{"profile":"%s","rev":"%s","lock_sha":"%s","generation":"%s","ts":%s,"status":"%s","source":"%s"}\n' \
        "$PROFILE" "$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null)" "$(git -C "$SCRIPT_DIR" hash-object flake.lock 2>/dev/null)" \
        "$(get_current_generation)" "$(date +%s)" "${DEPLOY_WARN:+warn}${DEPLOY_WARN:-ok}" "${GIT_FETCH_SOURCE:-none}" > "$f.tmp" && mv "$f.tmp" "$f"
    pkill -RTMIN+10 waybar 2>/dev/null || true
}
write_last_deploy

echo -e "\n${CYAN}$(date '+%Y-%m-%d %H:%M:%S')${RESET} Installation script finished"
