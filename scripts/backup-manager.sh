#!/usr/bin/env bash
#
# backup-manager.sh - Unified backup system for NixOS workstations
#
# Usage:
#   backup-manager.sh                                    # Interactive menu
#   backup-manager.sh --auto --target nfs --job home     # Automated (systemd)
#   backup-manager.sh --auto --target nfs --job windows  # DESK_W11: Windows-side configs (see backup_windows)
#   backup-manager.sh --status                           # Show last snapshots
#   backup-manager.sh --init --target nfs                # Initialize repos
#   backup-manager.sh --dry-run --target nfs --job home  # Preview
#

set -euo pipefail

# ============================================================================
# CONFIGURATION
# ============================================================================

HOSTNAME=$(hostname)
# Overridable for a second user on a shared machine (AINF-617, DESK_A akunito): the wrapper is
# owner-only (0700, owner = the machine's main user), so that job runs the plain binary on its own home,
# with its own key and its own repo next to the owner's.
RESTIC_BIN="${BACKUP_RESTIC_BIN:-/run/wrappers/bin/restic}"
RESTIC_PASSWORD_FILE="${BACKUP_PASSWORD_FILE:-$HOME/myScripts/restic.key}"
HOME_REPO="${BACKUP_HOME_REPO:-home.restic}"
LOG_SCRIPT="$HOME/myScripts/rotateLogFile.sh"

# Paths
NFS_BASE="/mnt/NFS_Backups"

# AINF-629: restic rest-server on the NAS (--append-only, --private-repos). Set by restic.nix
# when homeBackupRestEnable: URL = http://<nas-tailnet-ip>:<port>, USER = this job's login.
# Repos live under /<login>/ (private repos refuse any other prefix). Append-only refuses
# forget/prune, so retention runs on the NAS (restic-rest-prune); only stale locks are cleared here.
REST_URL="${BACKUP_REST_URL:-}"
REST_USER="${BACKUP_REST_USER:-}"
REST_PASSWORD_FILE="${BACKUP_REST_PASSWORD_FILE:-$HOME/myScripts/restic-rest.pass}"
SKIP_RETENTION=false
# Extra global restic flags for the backup command (rest: wait out the NAS prune's exclusive lock).
EXTRA_BACKUP_ARGS=()
USB_MOUNT="/mnt/EXT"
USB_UUID="7f2b8cd8-a8ec-4a38-949a-33fc13da926d"

# Homelab connection (for homelab backup job)
HOMELAB_USER="akunito"
HOMELAB_HOST="192.168.8.80"
HOMELAB_PATH="/mnt/DATA_4TB"

# Excludes for home directory backup
HOME_EXCLUDES=(
  ".cache"
  ".local/share/Trash"
  ".local/share/baloo"
  ".local/share/dolphin"
  ".local/share/kactivitymanagerd"
  ".local/share/recently-used.xbel"
  # Steam: exclude the regenerable bulk but KEEP userdata/ (Steam Cloud saves +
  # per-game configs) and config/. Previously the whole `.local/share/Steam` tree
  # was excluded, which silently dropped every Steam save from the backup.
  # NOTE: steamapps/compatdata (Proton prefixes) stays excluded — it's regenerable,
  # but that means a game saving ONLY inside its prefix (no Steam Cloud) is not
  # covered; symlink such save dirs into ~/GameSaves like the Lutris prefix does
  # (scripts/redirect-game-saves.sh).
  ".local/share/Steam/steamapps/common"
  ".local/share/Steam/steamapps/compatdata"
  ".local/share/Steam/steamapps/shadercache"
  ".local/share/Steam/steamapps/workshop"
  ".local/share/Steam/steamapps/downloading"
  ".local/share/Steam/steamapps/temp"
  ".local/share/Steam/compatibilitytools.d"
  ".local/share/Steam/ubuntu12_32"
  ".local/share/Steam/ubuntu12_64"
  ".local/share/Steam/linux32"
  ".local/share/Steam/linux64"
  ".local/share/Steam/steamrt32"
  ".local/share/Steam/steamrt64"
  ".local/share/Steam/package"
  ".local/share/Steam/depotcache"
  ".local/share/Steam/appcache"
  ".local/share/Steam/steamui"
  ".local/share/Steam/config/avatarcache"
  ".local/share/Steam/config/librarycache"
  ".local/share/bottles"
  ".local/share/containers"
  # Rootless docker (DESK/X13 since AINF-407): image layers and the build cache are
  # re-pulled; 27 GB of containerd blobs went into every home snapshot (2026-10-14).
  # volumes/ (dev DBs) and containers/ stay in.
  ".local/share/docker/containerd"
  ".local/share/docker/buildkit"
  ".local/share/docker/tmp"
  ".local/share/suyu"
  ".var"
  ".lmstudio/models"
  ".claude/debug"
  ".claude/telemetry"
  "Downloads"
  "Games"
  "tmp"
  # Stale one-off backup artifacts (found on LAPTOP_A during the 2026-07-30 audit):
  # ~/.maintenance is 34 GB of Dec-2024 manual backups (Backups/, bak.gz, restored/)
  # and ~/.config copy is a Mar-2025 manual copy. Backing up old backups to the NAS
  # is pure double-storage. Harmless no-ops on machines that don't have them.
  ".maintenance"
  ".config copy"
  ".tldrc"
  # Gaming runtimes — re-downloadable, not user data (game SAVES live in ~/GameSaves,
  # which is NOT excluded). Steam/bottles already excluded above.
  ".local/share/lutris"              # Lutris wine/Proton runners + runtime (re-fetched)
  ".local/share/umu"                 # umu-launcher Proton builds (re-fetched)
  ".local/share/wine-pins/umu-xdg"   # Steam Runtime of the wine-pins umu (re-fetched); pin prefixes and the patched GE-Proton copies are KEPT
  ".local/share/monsters-and-memories/mnm"  # Monsters & Memories game files (~9 GB, re-downloaded by its launcher); prefix in .local/share/mnm is KEPT
  "Jackify/downloaded_mod_lists"     # modlist archives (re-downloaded by Jackify)
  ".local/share/PrismLauncher/libraries"  # Minecraft libs (re-fetched); worlds in instances/ are KEPT
  ".local/share/PrismLauncher/assets"
  ".local/share/PrismLauncher/meta"
  ".local/share/PrismLauncher/cache"
  # Nextcloud sync folders — already backed up on the Nextcloud SERVER (see the
  # server-side nextcloud.restic), so backing up the local client copy to the NAS
  # is redundant double-storage.
  "Nextcloud"
  ".config/Nextcloud"
  ".local/share/Nextcloud"
  # Chromium-family browser CACHES (Vivaldi/Chromium). Bookmarks, Preferences,
  # History, Extensions and Local Storage are all KEPT — only regenerable caches
  # are dropped. Worth it twice over: "Service Worker" alone was 806 MB on DESK_A,
  # and these churn on every browsing session, so each backup would otherwise add
  # a fresh GB of dead blobs to the restic repo forever.
  ".config/vivaldi/*/Service Worker"
  ".config/vivaldi/*/GPUCache"
  ".config/vivaldi/*/Code Cache"
  ".config/vivaldi/*/Shared Dictionary"
  ".config/vivaldi/GrShaderCache"
  ".config/vivaldi/ShaderCache"
  ".config/vivaldi/component_crx_cache"
  ".config/vivaldi/extensions_crx_cache"
  ".config/chromium/*/Service Worker"
  ".config/chromium/*/GPUCache"
  ".config/chromium/*/Code Cache"
  ".config/chromium/*/Shared Dictionary"
  ".config/chromium/GrShaderCache"
  ".config/chromium/ShaderCache"
  ".config/chromium/component_crx_cache"
  ".config/chromium/extensions_crx_cache"
  # Zen Browser (Firefox fork) profile lives in ~/.zen — KEPT, since it holds
  # extensions, history, logins, workspaces and the Sine mods. Only the
  # re-downloadable blobs are dropped: the DRM/codec plugins Gecko refetches on
  # demand (~23 MB) and the CRLite/cert revocation state it rebuilds from the
  # network. Site data under storage/ is deliberately NOT excluded — that is
  # real per-site state (IndexedDB/localStorage), not cache.
  ".zen/*/gmp-widevinecdm"
  ".zen/*/gmp-gmpopenh264"
  ".zen/*/security_state"
  ".zen/*/minidumps"
  ".zen/*/crashes"
  ".zen/*/datareporting"
  ".zen/*/saved-telemetry-pings"
)

# Retention policies per job type
RETENTION_HOME="--keep-daily 7 --keep-weekly 4 --keep-monthly 3"
RETENTION_HOMELAB="--keep-daily 5 --keep-weekly 2 --keep-monthly 1"

# Windows-side configs (DESK_W11 = NixOS-WSL inside Windows 11). Everything is
# read through the drvfs view of C:. The registry-only pieces (Windhawk mods +
# settings, taskbar prefs) and the winget package list are exported into
# WINDOWS_STAGING first, so a reinstall is: winget import + reg import + copy.
# WINDOWS_USER may be set in the environment; otherwise it is asked to Windows.
WINDOWS_USER="${WINDOWS_USER:-}"
WINDOWS_STAGING_REL="AppData/Local/w11-backup"
RETENTION_WINDOWS="--keep-daily 7 --keep-weekly 4 --keep-monthly 3"
# Relative to /mnt/c/Users/$WINDOWS_USER unless they start with /mnt/c
WINDOWS_INCLUDES=(
  "AppData/Local/w11-backup"                                                   # reg exports + winget list (staging)
  ".glzr"                                                                      # GlazeWM/Zebar state (config itself lives in the repo)
  "AppData/Local/Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState"  # Windows Terminal settings + state
  "Documents/ShareX"                                                            # hotkeys, actions, uploaders
  "AppData/Local/Microsoft/PowerToys"                                           # PowerToys modules
  "AppData/Local/Packages/Microsoft.CommandPalette_8wekyb3d8bbwe/LocalState"   # Command Palette hotkey + extensions
  "AppData/Roaming/zen/Profiles"                                                # Zen profiles (Sine, mods, prefs)
  "AppData/Local/Vivaldi/User Data"                                             # Vivaldi profile: sessions, prefs, bookmarks
  "AppData/Roaming/Telegram Desktop"                                            # tdata = logged-in session
  "AppData/Roaming/obsidian"                                                    # vault list + app settings
  "AppData/Roaming/DBeaverData"                                                 # connections
  "/mnt/c/ProgramData/Windhawk"                                                 # mod sources + engine state
  "/mnt/c/Program Files (x86)/Steam/userdata"                                   # Steam Cloud saves + per-game configs
)
# Regenerable bulk (restic --exclude globs, absolute after expansion)
WINDOWS_EXCLUDES=(
  "Documents/ShareX/Screenshots"
  "Documents/ShareX/Logs"
  "Documents/ShareX/Backup"
  "AppData/Roaming/zen/Profiles/*/cache2"
  "AppData/Roaming/zen/Profiles/*/startupCache"
  "AppData/Roaming/zen/Profiles/*/shader-cache"
  "AppData/Roaming/zen/Profiles/*/minidumps"
  "AppData/Roaming/zen/Profiles/*/crashes"
  "AppData/Roaming/zen/Profiles/*/datareporting"
  "AppData/Roaming/zen/Profiles/*/saved-telemetry-pings"
  "AppData/Local/Vivaldi/User Data/*/Cache"
  "AppData/Local/Vivaldi/User Data/*/Code Cache"
  "AppData/Local/Vivaldi/User Data/*/GPUCache"
  "AppData/Local/Vivaldi/User Data/*/DawnGraphiteCache"
  "AppData/Local/Vivaldi/User Data/*/DawnWebGPUCache"
  "AppData/Local/Vivaldi/User Data/*/Service Worker"
  "AppData/Local/Vivaldi/User Data/GrShaderCache"
  "AppData/Local/Vivaldi/User Data/ShaderCache"
  "AppData/Local/Vivaldi/User Data/GraphiteDawnCache"
  "AppData/Local/Vivaldi/User Data/component_crx_cache"
  "AppData/Roaming/Telegram Desktop/tdata/user_data*"
  "AppData/Roaming/Telegram Desktop/tdata/emoji"
  "/mnt/c/ProgramData/Windhawk/Engine/Symbols"
)

# Color output (disabled in --auto mode)
COLOR_ENABLED=true
COLOR_RESET="\033[0m"
COLOR_RED="\033[0;31m"
COLOR_GREEN="\033[0;32m"
COLOR_YELLOW="\033[0;33m"
COLOR_BLUE="\033[0;34m"

# ============================================================================
# UTILITY FUNCTIONS
# ============================================================================

log() {
  if [ "$COLOR_ENABLED" = true ]; then
    echo -e "${COLOR_BLUE}[INFO]${COLOR_RESET} $*"
  else
    echo "[INFO] $*"
  fi
}

log_error() {
  if [ "$COLOR_ENABLED" = true ]; then
    echo -e "${COLOR_RED}[ERROR]${COLOR_RESET} $*" >&2
  else
    echo "[ERROR] $*" >&2
  fi
}

log_success() {
  if [ "$COLOR_ENABLED" = true ]; then
    echo -e "${COLOR_GREEN}[SUCCESS]${COLOR_RESET} $*"
  else
    echo "[SUCCESS] $*"
  fi
}

log_warning() {
  if [ "$COLOR_ENABLED" = true ]; then
    echo -e "${COLOR_YELLOW}[WARNING]${COLOR_RESET} $*"
  else
    echo "[WARNING] $*"
  fi
}

check_dependencies() {
  local missing=()

  if [ ! -x "$RESTIC_BIN" ]; then
    missing+=("restic (wrapper not found at $RESTIC_BIN)")
  fi

  if [ ! -f "$RESTIC_PASSWORD_FILE" ]; then
    missing+=("restic password file ($RESTIC_PASSWORD_FILE)")
  fi

  if [ -n "$REST_USER" ] && [ ! -f "$REST_PASSWORD_FILE" ]; then
    missing+=("rest-server password file ($REST_PASSWORD_FILE)")
  fi

  if ! command -v sshfs >/dev/null 2>&1; then
    missing+=("sshfs")
  fi

  if [ ${#missing[@]} -gt 0 ]; then
    log_error "Missing dependencies:"
    for dep in "${missing[@]}"; do
      log_error "  - $dep"
    done
    exit 1
  fi
}

# ============================================================================
# REPOSITORY MANAGEMENT
# ============================================================================

ensure_repo_initialized() {
  local repo_path="$1"
  local repo_name="$2"

  export RESTIC_REPOSITORY="$repo_path"
  export RESTIC_PASSWORD_FILE

  # Yoga 2026-10-10..23: 21 of 25 runs were Persistent catch-ups fired right after resume,
  # before wifi/Tailscale were up. The automount answered from the client cache, this
  # `-d` test failed on the (existing) repo, and the script tried mkdir + `restic init`
  # on it — only a Permission denied stopped it. Probe the repo's config with retries
  # and never init while the target may simply be unreachable.
  local parent; parent="$(dirname "$repo_path")"
  local i=0
  until timeout 20 stat "$repo_path/config" >/dev/null 2>&1; do
    i=$((i + 1))
    if [ "$i" -ge 6 ]; then break; fi
    log "Repository not reachable yet ($repo_name), retry $i/5 in 10s..."
    sleep 10
  done
  if ! timeout 20 stat "$repo_path/config" >/dev/null 2>&1; then
    if ! timeout 20 ls "$parent/.." >/dev/null 2>&1; then
      log_warning "Backup target unavailable (NFS stale or server offline): $repo_name — skipping this run"
      exit 75  # EX_TEMPFAIL: SuccessExitStatus in restic.nix, so the unit does not show as failed
    fi
    if [ -d "$repo_path" ]; then
      log_error "Repository directory exists but config is unreadable: $repo_path — refusing to init"
      exit 1
    fi
    log "Repository does not exist: $repo_name"
    log "Creating parent directory..."
    mkdir -p "$parent"
    log "Initializing repository: $repo_name"
    $RESTIC_BIN init
    log_success "Repository initialized: $repo_name"
  else
    # Check if it's a valid repo
    if ! $RESTIC_BIN cat config >/dev/null 2>&1; then
      log_warning "Directory exists but is not a valid restic repository: $repo_name"
      log "Initializing repository: $repo_name"
      $RESTIC_BIN init
      log_success "Repository initialized: $repo_name"
    fi
  fi
}

run_retention() {
  local repo_path="$1"
  local retention_policy="$2"

  export RESTIC_REPOSITORY="$repo_path"
  export RESTIC_PASSWORD_FILE

  # A laptop suspended mid-backup leaves a lock behind and every later run then
  # dies here (X13, lock from 2026-09-05 found 2026-09-11). `unlock` without
  # --remove-all only drops locks whose process is gone: safe to run every time.
  $RESTIC_BIN unlock >/dev/null 2>&1 || log_warning "could not clear stale locks on $repo_path"

  log "Running retention policy on $repo_path"
  # shellcheck disable=SC2086
  $RESTIC_BIN forget $retention_policy --prune
}

# ============================================================================
# TARGET MANAGEMENT (NFS, USB)
# ============================================================================

ensure_nfs_mount() {
  # mountpoint -q returns true for automount placeholders even when NAS is
  # unreachable, so we must verify actual accessibility with a timeout.
  log "Verifying NFS accessibility at $NFS_BASE"
  # Wait for the NFS server itself (catch-up runs start before the network is back).
  # The automount placeholder also answers findmnt (SOURCE "systemd-1"), so filter by fstype;
  # touch the path first so a not-yet-mounted automount gets triggered.
  # Server from the mount unit, BEFORE touching the path: a boot catch-up run (YOGA 2026-10-24, 10 s
  # after boot) fired the automount before tailscale was up, the request left over the LAN with the
  # 192.168.8.x source the NAS exports do not list → "access denied by server", exit 1.
  local server; server="$(findmnt -no SOURCE -t nfs4,nfs "$NFS_BASE" 2>/dev/null | head -1 | cut -d: -f1)"
  [ -n "$server" ] || server="$(systemctl show -P What "$(systemd-escape -p --suffix=mount "$NFS_BASE")" 2>/dev/null | cut -d: -f1)"
  if [ -n "$server" ]; then
    local w=0
    case "$server" in 100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
      until ip route get "$server" 2>/dev/null | grep -q "dev tailscale0"; do
        w=$((w + 5))
        if [ "$w" -gt 120 ]; then
          log_warning "no tailscale route to NFS server $server after 120s — skipping this run"
          exit 75
        fi
        sleep 5
      done ;;
    esac
    timeout 20 stat "$NFS_BASE" >/dev/null 2>&1 || true
    w=0
    until ping -c1 -W2 "$server" >/dev/null 2>&1; do
      w=$((w + 5))
      if [ "$w" -gt 120 ]; then
        log_warning "NFS server $server unreachable for 120s — skipping this run"
        exit 75
      fi
      sleep 5
    done
  fi
  if timeout 20 stat "$NFS_BASE" >/dev/null 2>&1 && \
     timeout 10 ls "$NFS_BASE" >/dev/null 2>&1; then
    log_success "NFS accessible at $NFS_BASE"
    return 0
  else
    log_error "NFS not accessible at $NFS_BASE (NAS offline or mount failed)"
    return 1
  fi
}

# Rest target: same reachability rules as NFS (tailnet route first, then the server), exit 75
# when the NAS is asleep or unreachable. The password goes to restic through the environment,
# never on a command line.
ensure_rest_target() {
  if [ -z "$REST_URL" ] || [ -z "$REST_USER" ]; then
    log_error "rest target needs BACKUP_REST_URL and BACKUP_REST_USER (homeBackupRestEnable in restic.nix)"
    return 1
  fi
  local hostport="${REST_URL#*://}"; hostport="${hostport%%/*}"
  local host="${hostport%:*}" port="${hostport##*:}"
  [ "$port" != "$hostport" ] || port=80
  local w=0
  case "$host" in 100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*)
    until ip route get "$host" 2>/dev/null | grep -q "dev tailscale0"; do
      w=$((w + 5))
      if [ "$w" -gt 120 ]; then
        log_warning "no tailscale route to rest-server $host after 120s — skipping this run"
        exit 75
      fi
      sleep 5
    done ;;
  esac
  w=0
  # shellcheck disable=SC2016  # $1/$2 expand in the child bash, on purpose
  until timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null; do
    w=$((w + 5))
    if [ "$w" -gt 120 ]; then
      log_warning "rest-server $host:$port unreachable for 120s — skipping this run"
      exit 75
    fi
    sleep 5
  done
  # Explicit checks: callers run this as `ensure_rest_target || exit 1`, which turns set -e off in here.
  RESTIC_REST_USERNAME="$REST_USER"
  if ! RESTIC_REST_PASSWORD="$(cat "$REST_PASSWORD_FILE")" || [ -z "$RESTIC_REST_PASSWORD" ]; then
    log_error "cannot read the rest-server password from $REST_PASSWORD_FILE (missing, unreadable or empty)"
    return 1
  fi
  export RESTIC_REST_USERNAME RESTIC_REST_PASSWORD
  SKIP_RETENTION=true
  EXTRA_BACKUP_ARGS=(--retry-lock 30m)
  log_success "rest-server reachable at $host:$port (login $REST_USER)"
}

# restic exit codes of `cat config`: 0 = repo usable, 10 = repository does not exist (restic >= 0.17),
# 12 = wrong repo key, 1 = anything else (the server answers 401 for a wrong login AND for a path
# outside /<login>/). Only an explicit --init creates a repo (allow_init=init): rest-server cannot tell
# a missing repo from a typo in the repo name, so an automatic init would silently start a new,
# empty history next to the real one. --auto fails instead; the backup-age alert (AINF-631) catches it.
ensure_rest_repo_initialized() {
  local repo="$1" repo_name="$2" allow_init="${3:-}"
  export RESTIC_REPOSITORY="$repo"
  export RESTIC_PASSWORD_FILE
  local rc=0
  $RESTIC_BIN cat config >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    10)
      if [ "$allow_init" != "init" ]; then
        log_error "rest repository $repo_name does not exist at $repo — create it once with: backup-manager.sh --init --target rest (refusing to init from --auto)"
        exit 1
      fi
      log "Initializing repository: $repo_name"
      $RESTIC_BIN init
      log_success "Repository initialized: $repo_name" ;;
    *)
      log_error "rest repository $repo_name not usable (restic exit $rc)"
      exit 1 ;;
  esac
}

ensure_usb_mount() {
  if mountpoint -q "$USB_MOUNT" 2>/dev/null; then
    log "USB already mounted at $USB_MOUNT"
    return 0
  fi

  log "Mounting LUKS-encrypted USB drive"
  log_warning "This requires sudo password for cryptsetup and mount"

  # Find device by UUID
  local device
  device=$(blkid -U "$USB_UUID" 2>/dev/null || true)

  if [ -z "$device" ]; then
    log_error "USB device with UUID $USB_UUID not found"
    log_error "Is the drive connected?"
    return 1
  fi

  log "Found device: $device"

  # Open LUKS
  if [ ! -e /dev/mapper/external_backup ]; then
    sudo cryptsetup open "$device" external_backup
  fi

  # Mount
  sudo mkdir -p "$USB_MOUNT"
  sudo mount /dev/mapper/external_backup "$USB_MOUNT"

  log_success "USB mounted at $USB_MOUNT"
}

cleanup_usb() {
  if mountpoint -q "$USB_MOUNT" 2>/dev/null; then
    log "Unmounting USB drive"
    sudo umount "$USB_MOUNT"
    sudo cryptsetup close external_backup
    log_success "USB unmounted"
  fi
}

# ============================================================================
# BACKUP JOBS
# ============================================================================

backup_home() {
  local repo_path="$1"
  local dry_run="${2:-false}"

  export RESTIC_REPOSITORY="$repo_path"
  export RESTIC_PASSWORD_FILE

  log "Starting home directory backup"
  log "Source: $HOME"
  log "Repository: $repo_path"

  # Build exclude arguments
  local exclude_args=()
  for pattern in "${HOME_EXCLUDES[@]}"; do
    exclude_args+=("--exclude" "$HOME/$pattern")
  done

  # The Nextcloud client's sync roots, whatever they are called. HOME_EXCLUDES
  # only knows "Nextcloud"; Aga's is ~/Sync, so 2.3 of her 4.5 GB backup was a
  # second copy of what the server-side nextcloud.restic already holds (found
  # 2026-09-30). Read from the client config rather than excluding "Sync" by
  # name: on other machines ~/Sync is a Syncthing folder with no server copy.
  local nc_cfg="$HOME/.config/Nextcloud/nextcloud.cfg" nc_paths nc_path
  if [ -f "$nc_cfg" ]; then
    nc_paths=$(sed -n 's/^.*\\localPath=//p' "$nc_cfg")
    while IFS= read -r nc_path; do
      nc_path="${nc_path%/}"
      if [ -n "$nc_path" ] && [ "$nc_path" != "$HOME" ] && [ "$nc_path" != "/" ]; then
        exclude_args+=("--exclude" "$nc_path")
        log "Excluding Nextcloud sync root: $nc_path"
      fi
    done <<NCEOF
$nc_paths
NCEOF
  fi

  # Backup command
  local backup_cmd=(
    "$RESTIC_BIN" "${EXTRA_BACKUP_ARGS[@]}" backup
    "$HOME"
    "${exclude_args[@]}"
    --tag "home"
    --tag "$HOSTNAME"
    --host "$HOSTNAME"
  )

  if [ "$dry_run" = true ]; then
    backup_cmd+=("--dry-run")
  fi

  if "${backup_cmd[@]}"; then
    log_success "Home directory backup completed"

    if [ "$dry_run" = false ]; then
      if [ "$SKIP_RETENTION" = true ]; then
        # Append-only server: forget/prune would be refused; the NAS runs them.
        $RESTIC_BIN unlock >/dev/null 2>&1 || log_warning "could not clear stale locks on $repo_path"
      else
        run_retention "$repo_path" "$RETENTION_HOME"
      fi

      # Rotate log if script exists
      if [ -x "$LOG_SCRIPT" ]; then
        "$LOG_SCRIPT" >/dev/null 2>&1 || true
      fi
    fi

    return 0
  else
    log_error "Home directory backup failed"
    return 1
  fi
}

backup_windows() {
  local repo_path="$1"
  local dry_run="${2:-false}"

  export RESTIC_REPOSITORY="$repo_path"
  export RESTIC_PASSWORD_FILE

  if [ -z "$WINDOWS_USER" ]; then
    WINDOWS_USER=$(/mnt/c/Windows/System32/cmd.exe /c "echo %USERNAME%" 2>/dev/null | tr -d '\r\n' || true)
  fi
  local win_home="/mnt/c/Users/$WINDOWS_USER"
  if [ -z "$WINDOWS_USER" ] || [ ! -d "$win_home" ]; then
    log_error "Windows profile not found (WINDOWS_USER='$WINDOWS_USER', $win_home)"
    return 1
  fi
  log "Starting Windows configs backup for $WINDOWS_USER"
  log "Repository: $repo_path"

  # --- staging: registry + winget list (Windows paths for the Windows tools) ---
  local staging="$win_home/$WINDOWS_STAGING_REL"
  local staging_win="C:\\Users\\$WINDOWS_USER\\${WINDOWS_STAGING_REL//\//\\}"
  mkdir -p "$staging"
  local reg="/mnt/c/Windows/System32/reg.exe"
  "$reg" export "HKLM\\SOFTWARE\\Windhawk" "$staging_win\\windhawk.reg" /y >/dev/null 2>&1 \
    && log "  exported Windhawk registry (mods + settings)" \
    || log_warning "  Windhawk registry export failed"
  "$reg" export "HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced" "$staging_win\\explorer-advanced.reg" /y >/dev/null 2>&1 \
    && log "  exported Explorer/taskbar prefs" \
    || log_warning "  Explorer prefs export failed"
  local winget="$win_home/AppData/Local/Microsoft/WindowsApps/winget.exe"
  if [ -x "$winget" ]; then
    "$winget" export -o "$staging_win\\winget-installed.json" --accept-source-agreements >/dev/null 2>&1 \
      && log "  exported winget package list" \
      || log_warning "  winget export failed"
  fi

  # --- include / exclude lists ---
  local include_args=() exclude_args=() path
  for path in "${WINDOWS_INCLUDES[@]}"; do
    [[ "$path" == /mnt/c/* ]] || path="$win_home/$path"
    if [ -e "$path" ]; then
      include_args+=("$path")
    else
      log "  skip (absent): $path"
    fi
  done
  for path in "${WINDOWS_EXCLUDES[@]}"; do
    [[ "$path" == /mnt/c/* ]] || path="$win_home/$path"
    exclude_args+=("--exclude" "$path")
  done
  if [ ${#include_args[@]} -eq 0 ]; then
    log_error "Nothing to back up (no include path exists)"
    return 1
  fi

  local backup_cmd=(
    "$RESTIC_BIN" "${EXTRA_BACKUP_ARGS[@]}" backup
    "${include_args[@]}"
    "${exclude_args[@]}"
    --tag "windows"
    --tag "$HOSTNAME"
    --host "$HOSTNAME"
  )
  if [ "$dry_run" = true ]; then
    backup_cmd+=("--dry-run")
  fi

  # restic exits 3 when some files could not be read but the snapshot was saved.
  # With Vivaldi/Zen/Telegram open that is every run (LOCK files, Cookies,
  # Sessions are held exclusively by the browser) — a warning, not a failure.
  local rc=0
  "${backup_cmd[@]}" || rc=$?
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; then
    if [ "$rc" -eq 3 ]; then
      log_warning "Windows configs backup completed with unreadable files (apps open) — snapshot saved"
    else
      log_success "Windows configs backup completed"
    fi
    if [ "$dry_run" = false ]; then
      if [ "$SKIP_RETENTION" = true ]; then
        $RESTIC_BIN unlock >/dev/null 2>&1 || log_warning "could not clear stale locks on $repo_path"
      else
        run_retention "$repo_path" "$RETENTION_WINDOWS"
      fi
    fi
    return 0
  else
    log_error "Windows configs backup failed (restic exit $rc)"
    return 1
  fi
}

backup_homelab() {
  local repo_path="$1"
  local dry_run="${2:-false}"

  export RESTIC_REPOSITORY="$repo_path"
  export RESTIC_PASSWORD_FILE

  log "Starting homelab DATA_4TB backup"
  log "Repository: $repo_path"

  # Create SSHFS mount
  local sshfs_mount="/tmp/homelab_sshfs_$$"
  mkdir -p "$sshfs_mount"

  log "Mounting homelab via SSHFS"
  if ! sshfs "$HOMELAB_USER@$HOMELAB_HOST:$HOMELAB_PATH" "$sshfs_mount" -o reconnect,ServerAliveInterval=15; then
    log_error "Failed to mount homelab via SSHFS"
    rmdir "$sshfs_mount"
    return 1
  fi

  # Backup command
  local backup_cmd=(
    "$RESTIC_BIN" backup
    "$sshfs_mount"
    --tag "homelab"
    --tag "$HOSTNAME"
    --host "$HOSTNAME"
  )

  if [ "$dry_run" = true ]; then
    backup_cmd+=("--dry-run")
  fi

  local backup_result=0
  if "${backup_cmd[@]}"; then
    log_success "Homelab DATA_4TB backup completed"

    if [ "$dry_run" = false ]; then
      run_retention "$repo_path" "$RETENTION_HOMELAB"
    fi
  else
    log_error "Homelab DATA_4TB backup failed"
    backup_result=1
  fi

  # Cleanup
  log "Unmounting SSHFS"
  fusermount -u "$sshfs_mount" 2>/dev/null || umount "$sshfs_mount" 2>/dev/null || true
  rmdir "$sshfs_mount"

  return $backup_result
}

# ============================================================================
# STATUS & INITIALIZATION
# ============================================================================

show_status() {
  local repos=(
    "$NFS_BASE/$HOSTNAME/$HOME_REPO:home_nfs"
    "$USB_MOUNT/restic/$HOSTNAME/$HOME_REPO:home_usb"
    "$USB_MOUNT/restic/$HOSTNAME/homelab_DATA.restic:homelab_usb"
  )

  export RESTIC_PASSWORD_FILE

  echo "==============================================="
  echo "  Backup Status - $HOSTNAME"
  echo "==============================================="
  echo ""

  for repo_info in "${repos[@]}"; do
    IFS=: read -r repo_path repo_label <<< "$repo_info"

    if [ ! -d "$repo_path" ]; then
      printf "  %-20s: %s\n" "$repo_label" "Not initialized"
      continue
    fi

    export RESTIC_REPOSITORY="$repo_path"

    if ! $RESTIC_BIN cat config >/dev/null 2>&1; then
      printf "  %-20s: %s\n" "$repo_label" "Invalid repository"
      continue
    fi

    local last_snapshot
    last_snapshot=$($RESTIC_BIN snapshots --json 2>/dev/null | jq -r 'sort_by(.time) | last | .time // empty' 2>/dev/null || true)

    if [ -n "$last_snapshot" ]; then
      local timestamp
      timestamp=$(date -d "$last_snapshot" +%s 2>/dev/null || echo "0")
      local now
      now=$(date +%s)
      local age_seconds=$((now - timestamp))
      local age_hours=$((age_seconds / 3600))
      local age_days=$((age_seconds / 86400))

      local age_str
      if [ $age_days -gt 0 ]; then
        age_str="${age_days}d ago"
      elif [ $age_hours -gt 0 ]; then
        age_str="${age_hours}h ago"
      else
        age_str="<1h ago"
      fi

      local formatted_date
      formatted_date=$(date -d "$last_snapshot" "+%Y-%m-%d %H:%M" 2>/dev/null || echo "$last_snapshot")

      printf "  %-20s: %s (%s)\n" "$repo_label" "$formatted_date" "$age_str"
    else
      printf "  %-20s: %s\n" "$repo_label" "No backups"
    fi
  done

  echo ""
}

init_repos() {
  local target="$1"

  check_dependencies

  if [ "$target" = "nfs" ]; then
    ensure_nfs_mount || exit 1

    ensure_repo_initialized "$NFS_BASE/$HOSTNAME/$HOME_REPO" "home_nfs"

    log_success "NFS repositories initialized (home)"
  elif [ "$target" = "usb" ]; then
    ensure_usb_mount || exit 1

    ensure_repo_initialized "$USB_MOUNT/restic/$HOSTNAME/$HOME_REPO" "home_usb"
    ensure_repo_initialized "$USB_MOUNT/restic/$HOSTNAME/homelab_DATA.restic" "homelab_usb"

    log_success "USB repositories initialized (home, homelab)"
    cleanup_usb
  elif [ "$target" = "rest" ]; then
    ensure_rest_target || exit 1
    ensure_rest_repo_initialized "rest:${REST_URL%/}/$REST_USER/$HOME_REPO" "home_rest" init
    log_success "rest-server repository initialized (home)"
  else
    log_error "Unknown target: $target (use 'nfs', 'usb' or 'rest')"
    exit 1
  fi
}

# ============================================================================
# INTERACTIVE MENU
# ============================================================================

show_menu() {
  check_dependencies

  # Check mount status
  local nfs_status="not mounted"
  local usb_status="not mounted"

  if mountpoint -q "$NFS_BASE" 2>/dev/null; then
    nfs_status="mounted"
  fi

  if mountpoint -q "$USB_MOUNT" 2>/dev/null; then
    usb_status="mounted"
  fi

  clear
  echo "==============================================="
  echo "  Backup Manager - $HOSTNAME"
  echo "==============================================="
  show_status
  echo ""
  echo "  Jobs:"
  echo "    1) Home directory    2) Homelab DATA_4TB"
  echo "    3) All backups"
  echo ""
  echo "  Target:"
  echo "    a) NFS ($NFS_BASE)  [$nfs_status]"
  echo "    b) USB ($USB_MOUNT)          [$usb_status]"
  echo "    c) Both"
  echo ""
  echo "  Other:  s) Status  i) Init repos  q) Quit"
  echo ""

  read -rp "Select option: " choice

  case "$choice" in
    1)
      read -rp "Target (a=NFS, b=USB, c=Both): " target
      case "$target" in
        a)
          ensure_nfs_mount && backup_home "$NFS_BASE/$HOSTNAME/$HOME_REPO"
          ;;
        b)
          ensure_usb_mount && backup_home "$USB_MOUNT/restic/$HOSTNAME/$HOME_REPO" && cleanup_usb
          ;;
        c)
          ensure_nfs_mount && backup_home "$NFS_BASE/$HOSTNAME/$HOME_REPO"
          ensure_usb_mount && backup_home "$USB_MOUNT/restic/$HOSTNAME/$HOME_REPO" && cleanup_usb
          ;;
        *)
          log_error "Invalid target"
          ;;
      esac
      ;;
    2)
      ensure_nfs_mount && backup_homelab "$NFS_BASE/$HOSTNAME/homelab_DATA.restic"
      ;;
    3)
      read -rp "Target (a=NFS, b=USB, c=Both): " target
      case "$target" in
        a)
          ensure_nfs_mount
          backup_home "$NFS_BASE/$HOSTNAME/$HOME_REPO"
          backup_homelab "$NFS_BASE/$HOSTNAME/homelab_DATA.restic"
          ;;
        b)
          ensure_usb_mount
          backup_home "$USB_MOUNT/restic/$HOSTNAME/$HOME_REPO"
          cleanup_usb
          ;;
        c)
          ensure_nfs_mount
          backup_home "$NFS_BASE/$HOSTNAME/$HOME_REPO"
          backup_homelab "$NFS_BASE/$HOSTNAME/homelab_DATA.restic"
          ensure_usb_mount
          backup_home "$USB_MOUNT/restic/$HOSTNAME/$HOME_REPO"
          cleanup_usb
          ;;
        *)
          log_error "Invalid target"
          ;;
      esac
      ;;
    s)
      show_status
      read -rp "Press Enter to continue..."
      show_menu
      ;;
    i)
      read -rp "Target (a=NFS, b=USB): " target
      case "$target" in
        a)
          init_repos "nfs"
          ;;
        b)
          init_repos "usb"
          ;;
        *)
          log_error "Invalid target"
          ;;
      esac
      read -rp "Press Enter to continue..."
      show_menu
      ;;
    q)
      exit 0
      ;;
    *)
      log_error "Invalid option"
      sleep 2
      show_menu
      ;;
  esac

  read -rp "Press Enter to continue..."
  show_menu
}

# ============================================================================
# CLI INTERFACE
# ============================================================================

parse_args() {
  local mode=""
  local target=""
  local job=""
  local dry_run=false

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --auto)
        mode="auto"
        COLOR_ENABLED=false
        shift
        ;;
      --status)
        mode="status"
        shift
        ;;
      --init)
        mode="init"
        shift
        ;;
      --target)
        target="$2"
        shift 2
        ;;
      --job)
        job="$2"
        shift 2
        ;;
      --dry-run)
        dry_run=true
        shift
        ;;
      *)
        log_error "Unknown argument: $1"
        exit 1
        ;;
    esac
  done

  # A rest repo is a NEW repo with its own key (AINF-629/609: the NFS-era key was shared between
  # machines), so the rest target defaults to restic-rest.key, never the NFS repos' restic.key.
  if [ "$target" = "rest" ] && [ -z "${BACKUP_PASSWORD_FILE:-}" ]; then
    RESTIC_PASSWORD_FILE="$HOME/myScripts/restic-rest.key"
  fi

  if [ "$mode" = "status" ]; then
    show_status
    exit 0
  elif [ "$mode" = "init" ]; then
    if [ -z "$target" ]; then
      log_error "--init requires --target (nfs, usb or rest)"
      exit 1
    fi
    init_repos "$target"
    exit 0
  elif [ "$mode" = "auto" ]; then
    if [ -z "$target" ] || [ -z "$job" ]; then
      log_error "--auto requires --target and --job"
      exit 1
    fi

    check_dependencies

    # Determine repository path
    local repo_path=""
    if [ "$target" = "nfs" ]; then
      ensure_nfs_mount || exit 1

      case "$job" in
        home)
          repo_path="$NFS_BASE/$HOSTNAME/$HOME_REPO"
          ensure_repo_initialized "$repo_path" "home_nfs"
          backup_home "$repo_path" "$dry_run"
          ;;
        windows)
          repo_path="$NFS_BASE/$HOSTNAME/windows.restic"
          ensure_repo_initialized "$repo_path" "windows_nfs"
          backup_windows "$repo_path" "$dry_run"
          ;;
        homelab)
          log_error "Homelab backups are not supported on NFS target (use USB for homelab)"
          log_error "Reason: TrueNAS already has ZFS snapshots of homelab DATA_4TB"
          exit 1
          ;;
        *)
          log_error "Unknown job: $job (NFS: home or windows; homelab only on USB)"
          exit 1
          ;;
      esac
    elif [ "$target" = "rest" ]; then
      ensure_rest_target || exit 1

      case "$job" in
        home)
          repo_path="rest:${REST_URL%/}/$REST_USER/$HOME_REPO"
          ensure_rest_repo_initialized "$repo_path" "home_rest"
          backup_home "$repo_path" "$dry_run"
          ;;
        windows)
          repo_path="rest:${REST_URL%/}/$REST_USER/windows.restic"
          ensure_rest_repo_initialized "$repo_path" "windows_rest"
          backup_windows "$repo_path" "$dry_run"
          ;;
        *)
          log_error "Unknown job: $job (rest: home or windows)"
          exit 1
          ;;
      esac
    elif [ "$target" = "usb" ]; then
      ensure_usb_mount || exit 1

      case "$job" in
        home)
          repo_path="$USB_MOUNT/restic/$HOSTNAME/$HOME_REPO"
          ensure_repo_initialized "$repo_path" "home_usb"
          backup_home "$repo_path" "$dry_run"
          ;;
        homelab)
          repo_path="$USB_MOUNT/restic/$HOSTNAME/homelab_DATA.restic"
          ensure_repo_initialized "$repo_path" "homelab_usb"
          backup_homelab "$repo_path" "$dry_run"
          ;;
        *)
          log_error "USB target supports 'home' and 'homelab' jobs (vps only on NFS)"
          exit 1
          ;;
      esac

      cleanup_usb
    else
      log_error "Unknown target: $target (use nfs, usb or rest)"
      exit 1
    fi

    exit 0
  else
    # Interactive mode (no arguments)
    show_menu
  fi
}

# ============================================================================
# MAIN
# ============================================================================

if [ $# -eq 0 ]; then
  # Interactive mode
  show_menu
else
  # CLI mode
  parse_args "$@"
fi
