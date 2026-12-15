# claude-sync — keep ~/.claude in step across machines through a hub on the VPS.
#
# Wrapped by claude-sync-pkg.nix, which prepends the configuration block
# (HUB_*, MACHINE, REAL_CLAUDE, RETENTION_DAYS, KEY) and the runtime PATH.
#
# Two channels, one hub (VPS_PROD, Tailscale only, dedicated restricted key):
#   state    git repo rooted at ~/.claude with a whitelist .gitignore:
#            projects/*/memory, skills, commands, plans, agents, CLAUDE.md,
#            history.jsonl. Merged; MEMORY.md + history.jsonl union-merge;
#            any other conflict is resolved by keeping BOTH versions
#            (hub copy as the file, local copy as <file>.conflict-<MACHINE>).
#   sessions rsync, additive, single writer per session UUID: transcripts
#            projects/<key>/<uuid>.jsonl + <uuid>/tool-results + tasks/<uuid>.
#            One writer per session = a lease on the hub (leases/<uuid>, flock
#            compare-and-set in claude-sync-shell). SessionStart takes it, Stop and
#            the 5-min renew timer keep it while claude runs, SessionEnd pushes
#            then releases. A closed session therefore resumes on any machine
#            under the same UUID; one still open elsewhere (lease renewed within
#            claudeSyncLeaseTtlSecs) is forked by the wrapper as "<title> [MACHINE]".
#            Same-hardware machines (DESK/DESK_W11) take each other's lease at once.
#            <uuid>.owner = last writer; only consulted when the hub has no lease
#            (sessions from before 2026-10-20) or cannot be asked.
#            Transcripts are append-only (measured 2026-10-20, 2.1.296: resume
#            keeps the old file as an exact prefix), so "old is a prefix of new"
#            separates a normal update from a divergence; a diverged local copy is
#            kept as its own resumable session (uuid rewritten, as --fork-session does).
#            The hub's copy is only ever replaced by an extension of it (S0, 2026-12-11): before a push the hub file
#            is listed, and unless it is the one this machine left or fetched last (seen/<uuid>) it is compared.
#            Lease history cannot replace that check: an acquire whose answer is lost still changes the holder.
#
# Claude ALWAYS starts: what `wrap` decides is computed in a child (wrap-plan) with a deadline; whatever happens to
# that child, wrap execs claude. Every fork and divergence is one line in $STATE_DIR/events with a reason: explicit
# (the session was open elsewhere) or stale | lease_lost | fetch_failed | offline_conflict. `claude-sync audit` counts.
#
# Subcommands
#   init            first run on a machine: key, repo, merge with hub, push
#   sync            commit + pull + push both channels (timer / manual)
#   pull | push     one direction only
#   status          what would sync, conflicts pending, hub reachability
#   pubkey          print this machine's hub public key
#   hook-start      Claude Code SessionStart hook (stdin JSON)
#   hook-stop       Claude Code Stop hook (stdin JSON) — background push
#   hook-end        Claude Code SessionEnd hook (stdin JSON) — 1.5 s budget!
#   renew           timer (5 min): renew leases of sessions open here, push+release dead ones
#   fetch PATH      bring one transcript up to the hub copy (divergence-checked). Exit: 0 local has all the hub has,
#                   10 not on the hub, 11 hub unreachable, 12 lock timeout, 13 transfer failed, 14 transfer failed and
#                   the hub's copy is longer
#   audit [DAYS]    forks by reason, divergences and leases left to their TTL (default 14 days)
#   wrap ARGS...    what the `claude` wrapper runs: pull, lease or fork, exec

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/claude-sync"
CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/claude-sync"
KEY="${KEY:-$CONF_DIR/key}"
LOG="$STATE_DIR/log"
LOCK="$STATE_DIR/lock"
LIVE_DIR="$STATE_DIR/live"   # <uuid> → "PID STARTTIME" of each claude process that has it open, a line each; "0 0" = none any more, and its lease not released yet
SEEN_DIR="$STATE_DIR/seen"   # <uuid> → "SIZE MTIME" of the hub's copy when this machine last left or fetched it there
ENDING_DIR="$STATE_DIR/ending" # shutdown: <uuid> → transcript, waiting for the next batch
EVENTS="$STATE_DIR/events"   # never truncated, unlike the log
UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
HUB="$HUB_USER@$HUB_HOST"
HUB_SESSIONS="$HUB_DIR/sessions"
HUB_HEARTBEAT="$HUB_DIR/heartbeat"
STATE_URL="ssh://$HUB_USER@$HUB_HOST:$HUB_PORT/home/$HUB_USER/$HUB_DIR/state.git"
# sessions modified within this window are candidates for a full push
PUSH_WINDOW_DAYS="${PUSH_WINDOW_DAYS:-3}"
# warn locally when no successful sync for this long while attempts were made
STALE_SECS="${STALE_SECS:-21600}"

mkdir -p "$STATE_DIR" "$CONF_DIR" "$LIVE_DIR" "$SEEN_DIR" "$ENDING_DIR" "$STATE_DIR/lost" "$STATE_DIR/refused" "$STATE_DIR/empty"
chmod 700 "$CONF_DIR"

# -F /dev/null: ignore ~/.ssh/config AND /etc/ssh/ssh_config. NixOS (programs.gnupg.agent.enableSSHSupport) puts
# `Match host * exec "gpg-connect-agent updatestartuptty"` there; at shutdown gpg-agent.service is already gone, so
# that exec auto-started a `gpg-agent --daemon` inside the pane's scope after its SIGTERM → SIGKILL only at the
# 90 s manager timeout, on every reboot (measured 2026-10-21: 92 s shutdowns), plus a ~9 s stall before the first ssh.
# ControlMaster=no + ControlPath: every call rides the master that probe_hub opens, or connects directly when there
# is none. AINF-467: one call = one login on the hub = ~13 journal lines there (sshd + pam + logind + scope); DESK
# made ~85 logins/h (6-8 per sync). A ControlPath over the 108-byte socket limit fails EVERY ssh, not only the
# mux, so it lives in the short per-user tmpfs; it must stay space-free (GIT_SSH_COMMAND / rsync -e are word-split).
MUX_DIR="${XDG_RUNTIME_DIR:-$STATE_DIR}"
MUX_SOCK="$MUX_DIR/claude-sync-mux-%C"
SSH_OPTS=(-F /dev/null -i "$KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=6
          -o ServerAliveInterval=10 -o ServerAliveCountMax=3
          -o StrictHostKeyChecking=accept-new -p "$HUB_PORT"
          -o ControlMaster=no -o "ControlPath=$MUX_SOCK")
export GIT_SSH_COMMAND="ssh ${SSH_OPTS[*]}"
RSYNC_SSH="ssh ${SSH_OPTS[*]}"

log() {
  local ts; ts=$(date '+%F %T')
  echo "$ts [$MACHINE] $*" >>"$LOG"
  # keep the log small
  if [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1000000 ]; then
    tail -n 2000 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
}

event() { log "$*"; echo "$(date +%s) $*" >>"$EVENTS"; }

notify() {
  # $1 summary, $2 body. Desktop toast when there is a display, always logged.
  log "NOTIFY: $1 — $2"
  if command -v notify-send >/dev/null 2>&1 && { [ -n "${WAYLAND_DISPLAY:-}" ] || [ -n "${DISPLAY:-}" ]; }; then
    notify-send -u normal -t 15000 -i dialog-warning "claude-sync: $1" "$2" || true
  fi
}

die() { echo "claude-sync: $*" >&2; log "ERROR: $*"; exit 1; }

git_state() { git -C "$CLAUDE_DIR" "$@"; }

hub_reachable() {
  ssh "${SSH_OPTS[@]}" "$HUB" ping >/dev/null 2>&1
}

# One probe before a batch of connections. A rejected key means the hub is not
# provisioned for this machine yet: automatic runs (hooks, timer, wrapper —
# CLAUDE_SYNC_AUTO=1) back off for 6 h so fail2ban on the VPS never sees a
# stream of failed logins. Manual `claude-sync sync|pull|push` always tries.
AUTH_BACKOFF_SECS=21600
probe_hub() {
  local out=""
  if ssh "${SSH_OPTS[@]}" -O check "$HUB" >/dev/null 2>&1; then
    # a master whose network went away only notices after ServerAlive's 30 s, at every start of claude (46 s measured in the VM)
    out=$(timeout 10 ssh "${SSH_OPTS[@]}" "$HUB" ping 2>&1) || { ssh "${SSH_OPTS[@]}" -O exit "$HUB" >/dev/null 2>&1; out=""; }
  fi
  if [[ "$out" != *pong* ]]; then
    # No master (or a dead one): remove leftovers — with an existing socket `ssh -M` prints "already exists,
    # disabling multiplexing" (harmless here: then it is just this ping). Callers hold the flock, no race.
    rm -f "$MUX_DIR"/claude-sync-mux-*
    # The ping opens the master: ControlPersist forks it into the background (stdio → /dev/null) and the ping runs
    # as its first client, so a failed mux never leaves a lingering connection. Master options go FIRST: the first
    # -o wins and SSH_OPTS says ControlMaster=no. ControlPersist 600 > the 5-min renew timer.
    # Own scope + default signals: bg-push/bg-end ignore HUP/TERM and that survives exec; a master born there would
    # sit in the tmux pane scope ignoring TERM until the scope's 15 s SIGKILL (the 2026-10-21 shutdown stall again),
    # and closing the pane would cut the push riding it.
    out=$( trap - HUP TERM INT
           case $(systemctl --user is-system-running 2>/dev/null) in running|degraded|starting)
             exec systemd-run --user --scope --quiet --collect \
               ssh -o ControlMaster=yes -o ControlPersist=600 "${SSH_OPTS[@]}" "$HUB" ping 2>&1 ;;
           esac
           exec ssh -o ControlMaster=yes -o ControlPersist=600 "${SSH_OPTS[@]}" "$HUB" ping 2>&1 ) || true
  fi
  case "$out" in
    *pong*) rm -f "$STATE_DIR/auth-failed"; return 0 ;;
    *"Permission denied"*)
      date +%s >"$STATE_DIR/auth-failed"
      log "hub: key not authorized — automatic runs back off ${AUTH_BACKOFF_SECS}s (add \`claude-sync pubkey\` to claudeSyncHubKeys)"
      return 2 ;;
    *) log "hub: unreachable (${out%%$'\n'*})"; return 1 ;;
  esac
}
backoff_active() {
  [ "${CLAUDE_SYNC_AUTO:-0}" = 1 ] || return 1
  local t; t=$(cat "$STATE_DIR/auth-failed" 2>/dev/null || echo 0)
  [ $(( $(date +%s) - t )) -lt "$AUTH_BACKOFF_SECS" ]
}

mark_ok()   { date +%s >"$STATE_DIR/last-ok"; rm -f "${STATE_DIR:?}/first-fail" "${STATE_DIR:?}/last-fail"; }
mark_fail() {
  local now; now=$(date +%s)
  echo "$now" >"$STATE_DIR/last-fail"
  [ -f "$STATE_DIR/first-fail" ] || echo "$now" >"$STATE_DIR/first-fail"
  local first; first=$(cat "$STATE_DIR/first-fail")
  if [ $((now - first)) -ge "$STALE_SECS" ] && [ ! -f "$STATE_DIR/stale-notified" ]; then
    if [ -f "$STATE_DIR/stuck" ]; then notify "no sessions come in" "For $(( (now - first) / 3600 )) h: $(cat "$STATE_DIR/stuck") blocks the pull (claude-sync log says why)."
    else notify "hub unreachable" "No sync with $HUB_HOST for $(( (now - first) / 3600 )) h. Memory and sessions are only local."; fi
    touch "$STATE_DIR/stale-notified"
  fi
}
clear_stale() { rm -f "$STATE_DIR/stale-notified"; }

# ---------------------------------------------------------------- state (git)

GITIGNORE_CONTENT='# claude-sync: everything is ignored unless whitelisted below.
*
!.gitignore
!.gitattributes
!CLAUDE.md
!history.jsonl
!projects/
projects/*
!projects/*/
projects/*/*
!projects/*/memory/
!projects/*/memory/**
!skills/
!skills/**
skills/synced/
!commands/
!commands/**
!plans/
!plans/**
!agents/
!agents/**
'
GITATTRIBUTES_CONTENT='# claude-sync: append-only files merge line-wise, never conflict.
projects/*/memory/MEMORY.md merge=union
history.jsonl merge=union
* -text
'

write_if_differs() {
  local path=$1 content=$2
  if [ ! -f "$path" ] || [ "$(cat "$path")" != "$(printf '%s' "$content")" ]; then
    printf '%s' "$content" >"$path"
  fi
}

ensure_repo() {
  mkdir -p "$CLAUDE_DIR"
  write_if_differs "$CLAUDE_DIR/.gitignore" "$GITIGNORE_CONTENT"
  write_if_differs "$CLAUDE_DIR/.gitattributes" "$GITATTRIBUTES_CONTENT"
  if [ ! -d "$CLAUDE_DIR/.git" ]; then
    git_state init -q -b main
    log "state repo created"
  fi
  git_state config user.name "$MACHINE"
  git_state config user.email "claude-sync@$MACHINE"
  git_state config merge.conflictStyle merge
  git_state config pull.rebase false
  git_state config gc.auto 256
  if git_state remote get-url hub >/dev/null 2>&1; then
    git_state remote set-url hub "$STATE_URL"
  else
    git_state remote add hub "$STATE_URL"
  fi
  untrack_synced_skills
}

# skills/synced/<org>_<account>/ is Claude Code's own per-machine download of the account's skills: every machine
# rewrites manifest.json (lastUpdated) and .last-complete-round (a round UUID) on each refresh, so syncing it made a
# keep-both conflict whenever two machines refreshed between syncs (all 4 conflicts in the state history up to
# 2026-12-07 were these files). Ignored since then (AINF-656); the untrack is idempotent because a machine still on
# the old script re-adds it until it is updated. Such a machine that merges the untrack has git delete the files it
# had not modified: Claude Code re-downloaded its own account's folder 11 s later (X13, 2026-12-07 15:34), so no
# restore here (one would also resurrect skills and other accounts' folders the harness dropped on purpose).
# The .conflict-* files there were only ever written by claude-sync itself.
untrack_synced_skills() {
  if git_state ls-files --error-unmatch -- skills/synced >/dev/null 2>&1; then
    git_state rm -r -q --cached -- skills/synced >/dev/null 2>&1 || true
  fi
  find "$CLAUDE_DIR/skills/synced" -name '*.conflict-*' -type f -delete 2>/dev/null || true
}

commit_local() {
  # Commit whatever the whitelist sees. Silent when clean.
  git_state add -A >/dev/null 2>&1 || true
  if ! git_state diff --cached --quiet 2>/dev/null; then
    git_state commit -q -m "$MACHINE $(date '+%F %H:%M')" >/dev/null 2>&1 || true
    log "state: committed local changes"
  elif ! git_state rev-parse --verify HEAD >/dev/null 2>&1; then
    git_state commit -q --allow-empty -m "$MACHINE init" >/dev/null 2>&1 || true
  fi
}

resolve_conflicts_keep_both() {
  # In a stopped merge: hub version becomes the file, local version is kept
  # alongside as <file>.conflict-<MACHINE>. Never loses either side.
  local f conflicted=() kept=()
  while IFS= read -r f; do conflicted+=("$f"); done < <(git_state diff --name-only --diff-filter=U)
  [ ${#conflicted[@]} -gt 0 ] || return 0
  for f in "${conflicted[@]}"; do
    if [[ $f == skills/synced/* ]]; then
      # Pushed by a machine still on the old script. ensure_repo untracked it here before this merge, so there is no
      # "ours": git has written the other machine's copy over this one; the harness rewrites it on its next refresh.
      git_state rm -q --cached -- "$f" >/dev/null 2>&1 || true
      continue
    fi
    kept+=("$f")
    if git_state show ":2:$f" >"$CLAUDE_DIR/$f.conflict-$MACHINE" 2>/dev/null; then :; fi
    if git_state show ":3:$f" >"$CLAUDE_DIR/$f" 2>/dev/null; then
      :
    else
      # deleted on the hub: keep our version as the file again
      cp -f "$CLAUDE_DIR/$f.conflict-$MACHINE" "$CLAUDE_DIR/$f" 2>/dev/null || true
    fi
    git_state add -f -- "$f" "$f.conflict-$MACHINE" >/dev/null 2>&1 || true
  done
  if [ ${#kept[@]} -eq 0 ]; then
    git_state commit -q -m "merge: untracked skills/synced on $MACHINE" >/dev/null 2>&1 || true
    return 0
  fi
  git_state commit -q -m "merge: kept both versions (${kept[*]}) on $MACHINE" >/dev/null 2>&1 || true
  notify "memory conflict" "Both versions kept: ${kept[*]} (+ .conflict-$MACHINE). Claude will merge them next session."
}

pull_state() {
  ensure_repo
  commit_local
  if ! git_state fetch -q hub main 2>>"$LOG"; then
    # empty hub repo is fine on first init
    if git_state ls-remote --exit-code hub >/dev/null 2>&1; then return 1; fi
    if git_state ls-remote hub >/dev/null 2>&1; then return 0; fi
    return 1
  fi
  if ! git_state rev-parse --verify hub/main >/dev/null 2>&1; then return 0; fi
  if git_state merge-base --is-ancestor hub/main HEAD 2>/dev/null; then return 0; fi
  local before; before=$(git_state rev-parse HEAD)
  if ! git_state merge -q --no-edit --allow-unrelated-histories hub/main >/dev/null 2>>"$LOG"; then
    resolve_conflicts_keep_both
    if git_state diff --name-only --diff-filter=U | grep -q .; then
      git_state merge --abort >/dev/null 2>&1 || true
      notify "memory merge failed" "Automatic merge aborted; run: claude-sync status"
      return 1
    fi
  fi
  [ "$(git_state rev-parse HEAD)" != "$before" ] && log "state: merged hub/main"
  return 0
}

push_state() {
  ensure_repo
  commit_local
  if git_state rev-parse --verify hub/main >/dev/null 2>&1 &&
     git_state merge-base --is-ancestor HEAD hub/main 2>/dev/null; then
    return 0 # nothing new
  fi
  if git_state push -q hub main 2>>"$LOG"; then
    log "state: pushed"
    return 0
  fi
  # non fast-forward: someone else pushed. Merge, then retry once.
  pull_state || return 1
  git_state push -q hub main 2>>"$LOG" && log "state: pushed after merge"
}

# ------------------------------------------------------------ sessions (rsync)

owner_of() { # $1 = path to <uuid>.jsonl
  local o="${1%.jsonl}.owner"
  [ -f "$o" ] && tr -d '[:space:]' <"$o" || true
}

owned_here() { # legacy rule (no lease on the hub): the last writer may write
  local o; o=$(owner_of "$1")
  [ -z "$o" ] || [ "$o" = "$MACHINE" ]
}

hub_lease() { # lease OP ... on the hub; stdout = its answer, rc != 0 = no answer (old hub, offline)
  # </dev/null: in the wrapper stdin is claude's (`echo prompt | claude -p -r UUID`)
  timeout "${LEASE_SECS:-20}" ssh "${SSH_OPTS[@]}" "$HUB" "lease $*" 2>>"$LOG" </dev/null
  local rc=$?
  # 124: the master's network went away, and it only notices after ServerAlive's 30 s. The next call must not wait on it too.
  # stop, not exit: whoever calls this need not hold the lock, and on a slow line somebody's push may be riding that master.
  [ $rc = 124 ] && timeout 2 ssh "${SSH_OPTS[@]}" -O stop "$HUB" >/dev/null 2>&1
  return $rc
}

# ---------------------------------------------------- live sessions (this machine)

claude_pid() { # nearest ancestor that is the claude binary (hooks run under sh -c)
  local p=$PPID comm
  while [ "${p:-0}" -gt 1 ]; do
    comm=$(cat "/proc/$p/comm" 2>/dev/null) || return 1
    case "$comm" in claude|.claude-wrapped) echo "$p"; return 0 ;; esac
    p=$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/$p/status" 2>/dev/null)
  done
  return 1
}
proc_start() { sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f20; }

live_alive() { # $1 = live file
  local pid st
  while read -r pid st; do [ -n "$st" ] && [ "$(proc_start "$pid")" = "$st" ] && return 0; done 2>/dev/null <"$1"
  return 1
}

open_here() { [ -f "$LIVE_DIR/$1" ] && live_alive "$LIVE_DIR/$1"; } # $1 uuid

live_set() { # UUID "PID STARTTIME" [out]: that claude has it open (out: no longer). Dead ones go too.
  local f="$LIVE_DIR/$1" t="$LIVE_DIR/.$1" pid st
  (
    flock -w 2 8
    {
      [ -f "$f" ] && while read -r pid st; do
        [ "$pid $st" != "$2" ] && [ -n "$st" ] && [ "$(proc_start "$pid")" = "$st" ] && echo "$pid $st"
      done <"$f"
      [ -n "${3:-}" ] || echo "$2"
    } >"$t"
    # a full disk: as it was is better than empty, which would end an open session
    [ -s "$t" ] || echo "0 0" >"$t" || exit
    mv -f "$t" "$f"
  ) 8>"$STATE_DIR/live.lock"
}

mark_live() { # $1 uuid. Prints uuids this same process had open before (/clear, /resume switch).
  local pid st f; pid=$(claude_pid) || return 0
  st=$(proc_start "$pid")
  for f in "$LIVE_DIR"/*; do
    [ -f "$f" ] && [ "${f##*/}" != "$1" ] || continue
    # dead, not removed: if its last push fails the renew timer still knows about it
    if grep -qxF "$pid $st" "$f"; then live_set "${f##*/}" "$pid $st" out; echo "${f##*/}"; fi
  done
  live_set "$1" "$pid $st"
}

lost_notify() { # $1 uuid $2 new holder — once per session
  [ -f "$STATE_DIR/lost/$1" ] && return 0
  touch "$STATE_DIR/lost/$1"
  log "lease: $1 lost to $2"
  notify "session taken over" "$1 is now written by $2. Turns written here become a session of their own when you exit. To go on at once: exit and claude -r $1 (forks it)."
}

# ------------------------------------------------------- titles, divergence

fork_title() { # $1 jsonl → "<title> [MACHINE]", "<title> [MACHINE 2]"... : never the same one twice (an earlier suffix is replaced)
  local t c n=1
  t=$(grep '"type":"custom-title"' "$1" 2>/dev/null | tail -1 | jq -r '.customTitle // empty' 2>/dev/null)
  [ -n "$t" ] || t=$(grep '"type":"ai-title"' "$1" 2>/dev/null | tail -1 | jq -r '.aiTitle // empty' 2>/dev/null)
  [ -n "$t" ] || t="session $(basename "$1" .jsonl | cut -c1-8)"
  t=$(sed -E 's/ \[[A-Z0-9_]+( [0-9]+)?\]$//' <<<"$t")
  c="$t [$MACHINE]"
  while grep -qxF -- "$c" "$STATE_DIR/fork-names" 2>/dev/null ||
        grep -qsF -- "\"customTitle\":$(jq -cn --arg t "$c" '$t')" "$(dirname "$1")"/*.jsonl; do n=$((n + 1)); c="$t [$MACHINE $n]"; done
  printf '%s\n' "$c" >>"$STATE_DIR/fork-names"
  printf '%s' "$c"
}

is_prefix() { # $1 is an exact prefix of $2 (or equal)
  local n; n=$(stat -c %s "$1" 2>/dev/null) || return 1
  [ "$n" -le "$(stat -c %s "$2" 2>/dev/null || echo -1)" ] && cmp -s -n "$n" "$1" "$2"
}

relation() { # $1 = local transcript, $2 = the hub's: same | ahead | behind | diverged (said of the local one)
  if is_prefix "$2" "$1"; then
    if [ "$(stat -c %s "$1")" = "$(stat -c %s "$2")" ]; then echo same; else echo ahead; fi
  elif is_prefix "$1" "$2"; then echo behind
  else echo diverged; fi
}

KEPT="" # the transcript save_diverged made last
save_diverged() { # $1 = local content the hub copy replaces, $2 = its place in ~/.claude, $3 = reason. rc != 0: not kept, and $1 must stay
  local old=$1 dst=$2 u nu dir title tmp
  u=$(basename "$dst" .jsonl); dir=$(dirname "$dst")
  # The same content always becomes the same session: what is tried again (a kill, a full disk) does not make another.
  # With the machine in it: two that keep the same content must not write one session.
  nu=$( { echo "$MACHINE $u"; cat "$old"; } | md5sum | sed -E 's/^(.{8})(.{4}).(.{3}).(.{3})(.{12}).*/\1-\2-4\3-8\4-\5/')
  [[ "$nu" =~ $UUID_RE ]] || return 1
  KEPT=$dir/$nu.jsonl
  # there already: by now another machine may have gone on with it, so it goes to the hub as any other session, not with this push
  [ -f "$KEPT" ] && { KEPT=""; return 0; }
  title=$(fork_title "$old")
  tmp=$dir/.$nu.tmp
  # the last line may be half written
  if ! { sed "s/$u/$nu/g" "$old" >"$tmp" && { [ -z "$(tail -c 1 "$tmp")" ] || echo >>"$tmp"; } &&
         jq -cn --arg t "$title" --arg s "$nu" '{type:"custom-title",customTitle:$t,sessionId:$s},{type:"agent-name",agentName:$t,sessionId:$s}' >>"$tmp" &&
         { [ ! -d "$dir/$u" ] || cp -rT "$dir/$u" "$dir/$nu"; } && echo "$MACHINE" >"$dir/$nu.owner" && mv -f "$tmp" "$KEPT"; }; then
    rm -f "${tmp:?}"; KEPT=""
    log "ERROR: $u diverged from the hub copy and the local version could not be kept; nothing replaced"
    return 1
  fi
  event "diverged $u reason=$3: local version kept as $nu ($title)"
  notify "session diverged" "$u: the hub copy has turns this machine never saw. Hub version installed; this machine's version kept as \"$title\" (claude -r $nu)."
}

check_replaced() { # $1 = rsync --backup-dir of a pull
  rm -f "$STATE_DIR/stuck"
  [ -d "$1" ] || return 0
  local old rel stuck=""
  while IFS= read -r old; do
    rel=${old#"$1"/}
    # killed between moving the old one away and putting the new one in its place (and its project may be gone since)
    [ -f "$CLAUDE_DIR/$rel" ] || { { mkdir -p "$(dirname "$CLAUDE_DIR/$rel")" && mv -f "$old" "$CLAUDE_DIR/$rel"; } || stuck=$old; continue; }
    case $(relation "$old" "$CLAUDE_DIR/$rel") in
      diverged)
        # the transcripts of subagents, in <uuid>/, are no sessions
        [[ "$(basename "$old" .jsonl)" =~ $UUID_RE ]] || continue
        save_diverged "$old" "$CLAUDE_DIR/$rel" stale || stuck=$old ;;
      ahead) mv -f "$old" "$CLAUDE_DIR/$rel" || stuck=$old ;; # the hub's file had a newer date and less in it
    esac
  done < <(find "$1" -name '*.jsonl' -type f)
  if [ -n "$stuck" ]; then
    echo "$stuck" >"$STATE_DIR/stuck"
    log "pull: blocked by $stuck: turns of this machine that a pull replaced, and that can neither go back nor be kept as a session (disk? permissions?)"
    return 1
  fi
  rm -rf "${1:?}"
}

file_key() { echo "$(stat -c %s "$1" 2>/dev/null) $(TZ=UTC date -r "$1" '+%Y/%m/%d-%H:%M:%S' 2>/dev/null)"; } # as hub_list says it
seen() { cat "$SEEN_DIR/$1" 2>/dev/null; }

hub_list() { # transcripts, relative → "SIZE MTIME PATH" of those the hub has; rc != 0 = no answer
  local out
  # -n against an empty directory: --list-only wants no --out-format, prints sizes with commas and dates in local time
  out=$(printf '%s\0' "$@" | TZ=UTC rsync -rtn --ignore-missing-args --from0 --files-from=- --out-format='%l %M %n' --timeout=30 \
        -e "$RSYNC_SSH" "$HUB:$HUB_SESSIONS/" "$STATE_DIR/empty/" 2>>"$LOG") || return
  grep '\.jsonl$' <<<"$out" || true
}

hub_copy() { # $1 = transcript, relative; $2 = directory to bring the hub's copy of the session to
  local d u; d=$(dirname "$1"); u=$(basename "$1" .jsonl)
  # --files-from takes -r out of -a. --copy-dest: only what differs from the local copy travels (transcripts reach 350 MB).
  printf '%s\0' "$1" "$d/$u" "tasks/$u" | rsync -a -r --ignore-missing-args --copy-dest="$CLAUDE_DIR" --timeout=60 \
    --from0 --files-from=- -e "$RSYNC_SSH" "$HUB:$HUB_SESSIONS/" "$2/" 2>>"$LOG" && [ -f "$2/$1" ]
}

install_copy() { # $1 = directory of hub_copy, $2 = transcript, relative
  local j=$CLAUDE_DIR/$2 d u; d=$(dirname "$2"); u=$(basename "$2" .jsonl)
  mkdir -p "$CLAUDE_DIR/$d" "$CLAUDE_DIR/tasks"
  # whole or not at all: this runs under the wrapper's deadline. And never under a claude that has it open.
  cp -p "$1/$2" "$j.sync" || return 1
  if open_here "$u"; then rm -f "${j:?}.sync"; return 1; fi
  mv -f "$j.sync" "$j" || return 1
  [ -d "$1/$d/$u" ] && rsync -a --update "$1/$d/$u" "$CLAUDE_DIR/$d/" 2>>"$LOG"
  [ -d "$1/tasks/$u" ] && rsync -a --update "$1/tasks/$u" "$CLAUDE_DIR/tasks/" 2>>"$LOG"
  return 0
}

hub_tmp() { # a directory for hub_copy; whoever calls holds the lock, so what lies there is of a call that was killed
  find "${STATE_DIR:?}" -mindepth 1 -path "${STATE_DIR:?}/fetch.*" -delete
  mktemp -d "$STATE_DIR/fetch.XXXXXX"
}

fetch_session() { # $1 = local jsonl. Content-based, unlike the --update pull: local ahead stays, divergence is kept.
  local j=$1 rel tmp u key
  rel=${j#"$CLAUDE_DIR"/}; u=$(basename "$j" .jsonl)
  key=$(hub_list "$rel") || return 11
  [ -n "$key" ] || return 10
  key=${key%" $rel"}
  # nothing on the hub that is not here: no transfer
  if [ -f "$j" ] && { [ "$key" = "$(seen "$u")" ] || [ "$key" = "$(file_key "$j")" ]; }; then echo "$key" >"$SEEN_DIR/$u"; return 0; fi
  tmp=$(hub_tmp) || return 13
  if ! hub_copy "$rel" "$tmp"; then
    rm -rf "${tmp:?}"
    [ "${key%% *}" -gt "$(stat -c %s "$j" 2>/dev/null || echo 0)" ] && return 14
    return 13
  fi
  local rc=0 how=behind
  [ ! -f "$j" ] || how=$(relation "$j" "$tmp/$rel")
  case $how in
    behind) install_copy "$tmp" "$rel" || rc=14 ;;
    diverged) { save_diverged "$j" "$j" stale && install_copy "$tmp" "$rel"; } || rc=14 ;;
  esac
  # only of what is really here: the next push trusts it
  [ $rc = 0 ] && file_key "$tmp/$rel" >"$SEEN_DIR/$u"
  rm -rf "${tmp:?}"
  return $rc
}

# What the hub has is not what this machine left there. After this: push it (0), nothing to push (1), do not push (2), ask again later (3).
SETTLE=1 # 0 at shutdown: comparing takes a transfer, and one long one would cost all the others their 12 s
settle_with_hub() { # $1 = jsonl, $2 = reason if it has to be kept as another session, $3 = "lost": another machine writes the session now
  local j=$1 rel tmp u rc=1
  KEPT=""
  rel=${j#"$CLAUDE_DIR"/}; u=$(basename "$j" .jsonl); tmp=$(hub_tmp) || return 3
  if ! hub_copy "$rel" "$tmp"; then rm -rf "${tmp:?}"; return 3; fi
  case "${3:-}$(relation "$j" "$tmp/$rel")" in
    same|ahead) rc=0 ;;
    lostsame) ;;
    behind|lostbehind) if open_here "$u"; then rc=2; else install_copy "$tmp" "$rel" || rc=3; fi ;;
    # One copy, when claude is gone: while it runs every turn would make another.
    *) if open_here "$u"; then rc=2; elif ! { save_diverged "$j" "$j" "$2" && install_copy "$tmp" "$rel"; }; then rc=3; fi ;;
  esac
  [ $rc -gt 1 ] || file_key "$tmp/$rel" >"$SEEN_DIR/$u"
  rm -rf "${tmp:?}"
  return $rc
}

session_paths() { # $1 = path to <uuid>.jsonl → relative paths to push
  local jsonl=$1 rel dir uuid
  rel=${jsonl#"$CLAUDE_DIR"/}
  dir=$(dirname "$rel"); uuid=$(basename "$rel" .jsonl)
  echo "$rel"
  echo "$dir/$uuid.owner"
  [ -d "$CLAUDE_DIR/$dir/$uuid" ] && echo "$dir/$uuid"
  [ -d "$CLAUDE_DIR/tasks/$uuid" ] && echo "tasks/$uuid"
  return 0
}

DONE=()  # sessions whose turns are all on the hub after push_sessions
LOST=()  # sessions another machine writes now
is_lost() { local u; for u in "${LOST[@]}"; do [ "$u" = "$1" ] && return 0; done; return 1; }
AGAIN=() # released, and leased again only to push what changed since
push_sessions() { # args: explicit jsonl paths; none = every owned session in the window that has something new
  local u rc; AGAIN=()
  push_sessions_ "$@"; rc=$?
  # the first that fails says that there is no hub: each of the others would cost its own timeout
  for u in "${AGAIN[@]}"; do open_here "$u" || hub_lease release "$MACHINE" "$u" >/dev/null || break; done
  return $rc
}
push_sessions_() {
  local -a jsonls=()
  if [ $# -gt 0 ]; then
    jsonls=("$@")
  else
    while IFS= read -r f; do jsonls+=("$f"); done < <(
      find "$CLAUDE_DIR/projects" -mindepth 2 -maxdepth 2 -name '*.jsonl' -mtime "-$PUSH_WINDOW_DAYS" 2>/dev/null)
  fi
  local list="$STATE_DIR/push-list"; : >"$list"
  DONE=(); LOST=()
  [ ${#jsonls[@]} -gt 0 ] || return 0
  # Who writes each session: explicit pushes (hooks) renew = keep or take the lease. The window push (timer) renews only
  # those of this machine with something new; what it had released (claude writes on a little after SessionEnd) it
  # releases again. No answer from the hub → no push: the .owner of a session says nothing about who writes it now.
  local -A holder=() state=() key=()
  local out a b c d j u k rc=0 foreign=0
  local -a us=() mine=() cand=() rels=()
  if [ $# -gt 0 ]; then
    for j in "${jsonls[@]}"; do u=$(basename "$j" .jsonl); [[ "$u" =~ $UUID_RE ]] && us+=("$u"); done
  else
    out=$(hub_lease list) || { log "sessions: no lease answer from the hub, not pushed"; return 1; }
    while read -r a b c d; do [ -n "$a" ] && { holder[$a]=$b; state[$a]=$d; }; done <<<"$out"
    for j in "${jsonls[@]}"; do
      u=$(basename "$j" .jsonl)
      [ "${holder[$u]:-}" = "$MACHINE" ] || { cand+=("$j"); continue; }
      [ "$(seen "$u")" = "$(file_key "$j")" ] || { mine+=("$j"); rels+=("${j#"$CLAUDE_DIR"/}"); }
    done
    # Not known to be on the hub, but is: at the first run after an upgrade that is all of them.
    if [ ${#mine[@]} -gt 0 ]; then
      out=$(hub_list "${rels[@]}") || { log "sessions: no listing from the hub, not pushed"; return 1; }
      while read -r a b c; do [ -n "$a" ] && key[$c]="$a $b"; done <<<"$out"
      for j in "${mine[@]}"; do
        u=$(basename "$j" .jsonl); k=$(file_key "$j")
        if [ "${key[${j#"$CLAUDE_DIR"/}]:-}" = "$k" ]; then echo "$k" >"$SEEN_DIR/$u"
        else cand+=("$j"); us+=("$u"); [ "${state[$u]}" = released ] && AGAIN+=("$u"); fi
      done
      key=()
    fi
    jsonls=("${cand[@]}")
  fi
  cand=(); rels=()
  if [ ${#us[@]} -gt 0 ]; then
    out=$(hub_lease renew "$MACHINE" "${us[@]}") || { log "sessions: no lease answer from the hub, not pushed"; return 1; }
    while read -r a b c; do
      case "$a" in
        ok) holder[$b]=$MACHINE ;;
        lost)
          holder[$b]=$c; [ $# -gt 0 ] && lost_notify "$b" "$c" ;;
      esac
    done <<<"$out"
  fi
  for j in "${jsonls[@]}"; do
    [ -f "$j" ] || continue
    u=$(basename "$j" .jsonl)
    if [ -n "${holder[$u]:-}" ]; then
      [ "${holder[$u]}" = "$MACHINE" ] || { foreign=$((foreign + 1)); LOST+=("$u"); continue; }
    else
      owned_here "$j" || { foreign=$((foreign + 1)); continue; } # no lease at all: from before leases
    fi
    cand+=("$j"); rels+=("${j#"$CLAUDE_DIR"/}")
  done
  [ "$foreign" -gt 0 ] && log "sessions: $foreign session(s) written by other machines, not pushed"
  [ ${#cand[@]} -gt 0 ] || return 0
  # Never over something this machine has not seen. From here to the end of the rsync the leases keep the others away.
  out=$(hub_list "${rels[@]}") || { log "sessions: no listing from the hub, not pushed"; return 1; }
  while read -r a b c; do [ -n "$a" ] && key[$c]="$a $b"; done <<<"$out"
  local -A before=()
  local -a push=()
  for j in "${cand[@]}"; do
    u=$(basename "$j" .jsonl); k=${key[${j#"$CLAUDE_DIR"/}]:-}
    if [ -n "$k" ] && [ "$k" != "$(seen "$u")" ] && [ "$k" != "$(file_key "$j")" ]; then
      # compared before, with the same outcome: while it is open here that stands, and comparing again moves 350 MB per turn
      if [ "$k" = "$(cat "$STATE_DIR/refused/$u" 2>/dev/null)" ] && open_here "$u"; then continue; fi
      if [ $SETTLE = 0 ]; then log "sessions: $u has to be compared with the hub's copy, not now"; rc=1; continue; fi
      settle_with_hub "$j" offline_conflict
      case $? in
        1) DONE+=("$u")
           [ -z "$KEPT" ] || push+=("$KEPT")
           KEPT=""
           continue ;;
        2) log "sessions: $u has other turns on the hub; not pushed while it is open here"
           echo "$k" >"$STATE_DIR/refused/$u"; continue ;;
        3) log "sessions: $u could not be compared with the hub's copy, not pushed"; rc=1; continue ;;
      esac
    fi
    push+=("$j")
  done
  [ ${#push[@]} -gt 0 ] || return $rc
  for j in "${push[@]}"; do
    u=$(basename "$j" .jsonl)
    echo "$MACHINE" >"${j%.jsonl}.owner"
    session_paths "$j" >>"$list"
    before[$u]=$(file_key "$j")
  done
  rsync -a -r --relative --partial --partial-dir=.rsync-partial --ignore-missing-args --timeout=90 --files-from="$list" \
       -e "$RSYNC_SSH" "$CLAUDE_DIR/" "$HUB:$HUB_SESSIONS/" 2>>"$LOG"
  a=$?
  # 24: a file of a session went away meanwhile (a tool result that claude cleaned up)
  [ $a = 0 ] || [ $a = 24 ] || return 1
  log "sessions: pushed ${#push[@]} session(s), $(wc -l <"$list") paths"
  rels=()
  for j in "${push[@]}"; do
    u=$(basename "$j" .jsonl); DONE+=("$u")
    if [ "$(file_key "$j")" = "${before[$u]}" ]; then echo "${before[$u]}" >"$SEEN_DIR/$u"; else rels+=("${j#"$CLAUDE_DIR"/}"); fi
  done
  # claude wrote on meanwhile: which of the two states is there now?
  if [ ${#rels[@]} -gt 0 ]; then
    out=$(hub_list "${rels[@]}") || out=""
    while read -r a b c; do [ -n "$a" ] && echo "$a $b" >"$SEEN_DIR/$(basename "$c" .jsonl)"; done <<<"$out"
  fi
  return $rc
}

pull_sessions() {
  # Additive: never deletes locally, never overwrites a newer local file
  # (the session open right now is always newer than the hub copy).
  # Excludes everything the git channel owns.
  # Sessions open on this machine are never touched (claude appends to them).
  # Replaced transcripts go to a backup dir first: not a prefix of the new one = diverged.
  mkdir -p "$CLAUDE_DIR/projects" "$CLAUDE_DIR/tasks"
  local ex="$STATE_DIR/pull-exclude" bak="$STATE_DIR/replaced" f rc=0
  # what a pull that was killed (its callers give it 45 s) had replaced but not looked at yet
  check_replaced "$bak" || return 1
  : >"$ex"
  for f in "$LIVE_DIR"/*; do [ -f "$f" ] && live_alive "$f" && echo "${f##*/}.jsonl" >>"$ex"; done
  rsync -a --update --timeout=90 --exclude='memory/' --exclude='.rsync-partial/' --exclude-from="$ex" \
    --backup --backup-dir="$bak" \
    -e "$RSYNC_SSH" "$HUB:$HUB_SESSIONS/" "$CLAUDE_DIR/" 2>>"$LOG" || rc=1
  check_replaced "$bak"
  return $rc
}

push_heartbeat() {
  local hb="$STATE_DIR/heartbeat"; mkdir -p "$hb"
  date '+%F %T' >"$hb/$MACHINE"
  rsync -a --timeout=30 -e "$RSYNC_SSH" "$hb/" "$HUB:$HUB_HEARTBEAT/" 2>>"$LOG" || true
}

# ------------------------------------------------------------------ composite

with_lock() { # $1 = -n (skip if busy), -w (wait) or -f (fetch: wait less than the wrapper's deadline) ; rest = command
  local mode=$1; shift
  exec 9>"$LOCK"
  if [ "$mode" = -n ]; then
    flock -n 9 || { log "busy, skipped: $*"; return 0; }
  elif [ "$mode" = -f ]; then
    flock -w 20 9 || { log "lock timeout: $*"; return 12; }
  else
    flock -w 120 9 || { log "lock timeout: $*"; return 1; }
  fi
  "$@"
}

do_pull() {
  local rc=0
  # Automatic pulls (wrapper, SessionStart hook) within 2 min of a successful one are skipped: the tmux restore
  # worker types ten `claude --resume` in a row and each would otherwise wait on the lock for up to 45 s.
  if [ "${CLAUDE_SYNC_AUTO:-0}" = 1 ] && [ "${CLAUDE_SYNC_FRESH:-0}" = 0 ]; then
    local ok; ok=$(cat "$STATE_DIR/last-ok" 2>/dev/null || echo 0)
    if [ $(( $(date +%s) - ok )) -lt 120 ]; then log "skip pull: last ok $(( $(date +%s) - ok ))s ago"; return 0; fi
    # no hub: ten panes restored at boot would otherwise queue on the lock, each for its own 6 s of ssh
    ok=$(cat "$STATE_DIR/last-fail" 2>/dev/null || echo 0)
    if [ $(( $(date +%s) - ok )) -lt 60 ]; then log "skip pull: failed $(( $(date +%s) - ok ))s ago"; return 1; fi
  fi
  if backoff_active; then log "skip pull: auth backoff"; return 1; fi
  probe_hub || { mark_fail; return 1; }
  pull_state || rc=1
  pull_sessions || rc=1
  if [ $rc = 0 ]; then mark_ok; clear_stale; else mark_fail; fi
  return $rc
}

# shellcheck disable=SC2120
do_push() { # optional explicit session jsonl
  local rc=0
  if backoff_active; then log "skip push: auth backoff"; return 1; fi
  probe_hub || { mark_fail; return 1; }
  push_state || rc=1
  push_sessions "$@" || rc=1
  push_heartbeat
  if [ $rc = 0 ]; then mark_ok; clear_stale; else mark_fail; fi
  return $rc
}

do_sync() {
  local rc=0
  do_pull || rc=1
  # shellcheck disable=SC2119
  do_push || rc=1
  return $rc
}

# --------------------------------------------------------------------- hooks

hook_json() { cat; } # stdin

json_get() { jq -r "$1 // empty" 2>/dev/null <<<"$2" || true; }

conflict_files() {
  find "$CLAUDE_DIR/projects" "$CLAUDE_DIR/skills" "$CLAUDE_DIR/commands" "$CLAUDE_DIR/plans" "$CLAUDE_DIR/agents" \
    -name '*.conflict-*' -type f -not -path "$CLAUDE_DIR/skills/synced/*" 2>/dev/null | sed "s|^$CLAUDE_DIR/||"
}

hook_start() {
  export CLAUDE_SYNC_AUTO=1
  local input; input=$(hook_json)
  local session_id source transcript
  session_id=$(json_get .session_id "$input")
  source=$(json_get .source "$input")
  transcript=$(json_get .transcript_path "$input")
  [[ "$session_id" =~ $UUID_RE ]] || session_id=""
  # live before the pull: the pull must not replace a transcript claude has open
  local prev=""
  [ -n "$session_id" ] && prev=$(mark_live "$session_id")
  # pull synchronously so memory is current before Claude reads it; bounded.
  timeout 45 "$0" pull >/dev/null 2>&1 || true
  # the session this process left (/clear, /resume switch): push it and let it go
  local p; for p in $prev; do setsid -f "$0" bg-end-id "$p" >/dev/null 2>&1 </dev/null || true; done

  local ctx=""
  # this machine writes the session from now on, unless another machine has it open
  # (the /resume picker, IDE or --bare bypass the wrapper, which would have forked)
  if [ -n "$session_id" ]; then
    local res; res=$(hub_lease acquire "$MACHINE" "$session_id") || res=""
    case "$res" in
      "ok "*) rm -f "$STATE_DIR/lost/$session_id" ;;
      "busy "*)
        local h age; read -r _ h age <<<"$res"
        ctx+="claude-sync WARNING: this session ($session_id) is open on $h (lease renewed ${age}s ago) and was resumed on $MACHINE without a fork. Turns written here stay out of it: when this claude exits they become a session of their own, \"<title> [$MACHINE]\". Tell the user; to go on in that session at once: exit and claude -r $session_id."$'\n'
        lost_notify "$session_id" "$h" ;;
      *)
        if [ "$source" = resume ] && [ -n "$transcript" ] && [ -f "$transcript" ] && ! owned_here "$transcript"; then
          ctx+="claude-sync WARNING: the hub could not be asked for this session's lease and its last writer is $(owner_of "$transcript"). Turns written here may not sync."$'\n'
        fi ;;
    esac
  fi
  local conflicts; conflicts=$(conflict_files)
  if [ -n "$conflicts" ]; then
    ctx+="claude-sync: memory conflicts pending. For each pair below, merge the .conflict-<machine> file into the base file (keep every fact, newest wins on contradictions), delete the .conflict file, and update MEMORY.md if needed:"$'\n'"$conflicts"$'\n'
  fi
  [ -n "$ctx" ] && printf '%s' "$ctx"
  return 0
}

hook_stop() {
  export CLAUDE_SYNC_AUTO=1
  local input; input=$(hook_json)
  local transcript sid; transcript=$(json_get .transcript_path "$input"); sid=$(json_get .session_id "$input")
  # sessions opened before this version (or with a failed SessionStart) join the renew timer here
  [[ "$sid" =~ $UUID_RE ]] && mark_live "$sid" >/dev/null
  # Background: Stop hooks may take long but the user is waiting for the prompt.
  setsid -f "$0" bg-push "$transcript" >/dev/null 2>&1 </dev/null || true
  return 0
}

hook_end() {
  # SessionEnd has a 1.5 s total budget: only fork and return.
  export CLAUDE_SYNC_AUTO=1
  local input; input=$(hook_json)
  local transcript cwd sid; transcript=$(json_get .transcript_path "$input"); cwd=$(json_get .cwd "$input"); sid=$(json_get .session_id "$input")
  # closed, whatever its process still does: opened again (also by this process, /resume and back) it gets a new mark
  # Only if it is this claude that has it open: the same session may be open in another pane.
  local pid; pid=$(claude_pid) || pid=0
  [[ "$sid" =~ $UUID_RE ]] && grep -qsxF "$pid $(proc_start "$pid")" "$LIVE_DIR/$sid" && live_set "$sid" "$pid $(proc_start "$pid")" out
  setsid -f "$0" bg-end "$transcript" "$cwd" >/dev/null 2>&1 </dev/null || true
  return 0
}

bg_push() { # $1 = transcript path (may be empty)
  # Closing the pane SIGTERMs the whole scope mid-rsync; ignore (inherited by ssh/rsync/git), the scope's
  # TimeoutStopSec=15s (tmux.nix drop-in) still bounds it.
  trap '' HUP TERM
  if [ -n "${1:-}" ] && [ -f "$1" ]; then
    with_lock -n do_push "$1"
  else
    with_lock -n do_push
  fi
}

release_if_done() { # $1 uuid: after push_sessions
  local u
  for u in "${DONE[@]}"; do
    [ "$u" = "$1" ] || continue
    [ "$(hub_lease release "$MACHINE" "$1")" = ok ] || return 1
    log "lease: released $1"
    return 0
  done
  return 1
}

end_session() { # $1 jsonl: push it, release its lease, and only then the rest (a state push that fails held leases before: AINF-667)
  local u rc=0; u=$(basename "$1" .jsonl)
  [ -f "$1" ] || { rm -f "${LIVE_DIR:?}/${u:?}"; return 0; }
  # opened again while this waited for the lock: not ours to close any more
  if open_here "$u"; then log "end: $u is open again"; return 0; fi
  # until it is released the renew timer knows about it, and tries again
  [ -f "$LIVE_DIR/$u" ] || echo "0 0" >"$LIVE_DIR/$u"
  if backoff_active; then return 1; fi
  probe_hub || { mark_fail; return 1; }
  push_sessions "$1" || rc=1
  if ! open_here "$u"; then
    if is_lost "$u"; then end_lost "$1"; else release_if_done "$u"; fi && ! open_here "$u" && rm -f "${LIVE_DIR:?}/${u:?}"
  fi
  push_state || rc=1
  push_heartbeat
  if [ $rc = 0 ]; then mark_ok; clear_stale; else mark_fail; fi
  return 0 # not 0: no hub
}

end_lost() { # $1 jsonl that another machine writes now: what was written here and is not there becomes a session of its own
  settle_with_hub "$1" lease_lost lost
  [ $? -le 1 ] || return 1
  [ -n "$KEPT" ] || return 0
  local j=$KEPT; KEPT=""
  push_sessions "$j" && release_if_done "$(basename "$j" .jsonl)"
  return 0
}

bg_end() { # $1 transcript, $2 cwd
  trap '' HUP TERM
  # Shutdown / logout: the Stop hook already pushed every turn, sway is gone (no notify) and the network is going
  # down. Only the transcript tail + the lease release matter (another machine may resume right away); bounded.
  if [ "$(systemctl --user is-system-running 2>/dev/null)" = stopping ]; then
    # KILL: TERM is ignored here and in what is started from here
    [ -n "${1:-}" ] && timeout -s KILL 12 "$0" bg-end-shutdown "$1"
    return 0
  fi
  sleep 1 # claude may still be writing its last lines
  if [ -n "${1:-}" ]; then with_lock -w end_session "$1" || true; else with_lock -w do_push || true; fi
  local cwd=${2:-}
  [ -n "$cwd" ] && [ -d "$cwd" ] || return 0
  [ "$(readlink -f "$cwd")" = "$(readlink -f "$CLAUDE_DIR")" ] && return 0
  git -C "$cwd" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  local top; top=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || return 0
  local dirty ahead=0
  dirty=$(git -C "$top" status --porcelain 2>/dev/null | wc -l)
  if git -C "$top" rev-parse --abbrev-ref '@{upstream}' >/dev/null 2>&1; then
    ahead=$(git -C "$top" rev-list --count '@{upstream}..HEAD' 2>/dev/null || echo 0)
  fi
  if [ "$dirty" -gt 0 ] || [ "$ahead" -gt 0 ]; then
    notify "unpushed work in $(basename "$top")" "$dirty uncommitted file(s), $ahead unpushed commit(s). The session is synced, the code is not."
  fi
}

bg_end_shutdown() { # $1 transcript: user manager stopping — push this transcript, release its lease, nothing else
  # first -o wins in OpenSSH. No mux here: the master's scope is being stopped too, a channel on it could die mid-push.
  SSH_OPTS=(-o ConnectTimeout=3 -o ControlPath=none "${SSH_OPTS[@]}")
  RSYNC_SSH="ssh ${SSH_OPTS[*]}"
  local u f n=0; u=$(basename "$1" .jsonl)
  [ -f "$1" ] || { rm -f "${LIVE_DIR:?}/${u:?}"; return 0; }
  # Every session ends at once. One by one, at 1-2 s each, half of them did not get the lock in time (AINF-664):
  # whoever gets it takes all that wait.
  echo "$1" >"$ENDING_DIR/.$u" && mv -f "$ENDING_DIR/.$u" "$ENDING_DIR/$u"
  sleep 0.3
  exec 9>"$LOCK"
  if ! flock -w 8 9; then
    [ -f "$ENDING_DIR/$u" ] || return 0 # whoever has the lock took it
    rm -f "${ENDING_DIR:?}/${u:?}"; event "lease $u left to its TTL: lock busy at shutdown"; return 0
  fi
  [ -f "$ENDING_DIR/$u" ] || return 0
  local -a jsonls=() us=()
  for f in "$ENDING_DIR"/*; do
    [ -f "$f" ] || continue
    jsonls+=("$(cat "$f")"); us+=("${f##*/}"); rm -f "${f:?}"
  done
  log "end(shutdown): ${us[*]}"
  SETTLE=0
  push_sessions "${jsonls[@]}" || log "end(shutdown): not everything could be pushed"
  for u in "${us[@]}"; do
    # what another machine writes now waits, dead, for the renew timer
    is_lost "$u" && continue
    ( if release_if_done "$u"; then rm -f "${LIVE_DIR:?}/${u:?}"; else event "lease $u left to its TTL: not pushed at shutdown"; fi ) &
    # sshd drops new connections at random from its tenth that is not logged in yet
    n=$((n + 1)); [ $((n % 4)) = 0 ] && wait
  done
  wait
}

bg_end_id() { # $1 uuid of a session this machine no longer has open
  local j; j=$(session_by_id "$1")
  if [ -n "$j" ]; then with_lock -w end_session "$j" || true; else rm -f "$LIVE_DIR/$1"; fi
}

do_renew() { # timer: keep the leases of open sessions, end the ones whose claude died
  local f u out a b c j
  local -a alive=() dead=()
  for f in "$LIVE_DIR"/*; do
    [ -f "$f" ] || continue
    u=${f##*/}
    if live_alive "$f"; then alive+=("$u"); else dead+=("$u"); fi
  done
  find "$ENDING_DIR" -type f -mmin +5 -delete 2>/dev/null
  [ ${#alive[@]} -gt 0 ] && (cd "$LIVE_DIR" && touch -- "${alive[@]}") # so that its age, below, counts from its claude's death
  [ $(( ${#alive[@]} + ${#dead[@]} )) -gt 0 ] || return 0
  if backoff_active; then return 1; fi
  probe_hub || return 1
  if [ ${#alive[@]} -gt 0 ] && out=$(hub_lease renew "$MACHINE" "${alive[@]}"); then
    while read -r a b c; do [ "$a" = lost ] && lost_notify "$b" "$c"; done <<<"$out"
  fi
  for u in "${dead[@]}"; do
    j=$(session_by_id "$u")
    [ -n "$j" ] || { rm -f "${LIVE_DIR:?}/${u:?}"; continue; }
    end_session "$j" || continue
    # the hub is there, and for a day it has not taken it: it is not going to
    if [ -n "$(find "$LIVE_DIR/$u" -mmin +1440 2>/dev/null)" ] && ! open_here "$u"; then
      rm -f "${LIVE_DIR:?}/${u:?}"
      notify "session not synced" "The last turns of $u could not be sent to the hub for a day. They are only on $MACHINE."
    fi
  done
  return 0
}

# ------------------------------------------------------------------ wrapper

project_key() { # cwd → ~/.claude/projects/<key>
  local k=$1
  printf '%s' "${k//[^A-Za-z0-9]/-}"
}

latest_session_here() {
  local key; key=$(project_key "$PWD")
  local dir="$CLAUDE_DIR/projects/$key"
  [ -d "$dir" ] || return 0
  find "$dir" -maxdepth 1 -name '*.jsonl' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-
}

session_by_id() { # $1 uuid → path or empty
  find "$CLAUDE_DIR/projects" -mindepth 2 -maxdepth 2 -name "$1.jsonl" 2>/dev/null | head -1
}

session_by_title() { # $1 = name → path of the only session of this directory that has it
  local dir j n=0 found=""
  dir="$CLAUDE_DIR/projects/$(project_key "$PWD")"
  while IFS= read -r j; do
    [ "$(grep '"type":"custom-title"' "$j" | tail -1 | jq -r '.customTitle // empty' 2>/dev/null)" = "$1" ] || continue
    found=$j; n=$((n + 1))
  done < <(grep -lF -- "\"customTitle\":$(jq -cn --arg t "$1" '$t')" "$dir"/*.jsonl 2>/dev/null)
  [ $n = 1 ] && echo "$found"
}

wrap() {
  # Claude always starts. All that can fail, hang or be wrong is in the child; nothing here may, under nounset too.
  local plan
  # --foreground: a pane that is closed takes the child along
  plan=$(timeout --foreground -k 2 60 "$0" wrap-plan "$@" </dev/null) || plan=""
  unset GIT_SSH_COMMAND # hub key + port 56777 must not leak into Claude's own git pushes
  case "$plan" in
    fork) exec "$REAL_CLAUDE" "$@" --fork-session ;;
    "fork "*) exec "$REAL_CLAUDE" "$@" --fork-session --name "${plan#fork }" ;;
  esac
  exec "$REAL_CLAUDE" "$@"
}

# What wrap-plan starts ends before wrap-plan's own deadline: a fetch that outlived it would change a transcript that claude has open by then.
bounded() { # SECONDS COMMAND...
  local s=$1 left=$((45 - SECONDS)); shift
  [ "$left" -ge 1 ] || return 124
  [ "$s" -le "$left" ] || s=$left
  # & and wait: a trap runs at once, and not when the command ends. wrap's timeout, having passed a signal on, kills us 2 s later.
  CLAUDE_SYNC_AUTO=1 timeout -k 1 "$s" "$@" >/dev/null 2>&1 &
  wait $!
}

# stdout: nothing (start as asked), "fork" or "fork NAME". Printed last, and in one go.
wrap_plan() {
  local -a args=("$@")
  local has_fork=0 has_name=0 target=""
  case "${1:-}" in
    --version|-v|--help|-h|mcp|plugin|config|doctor|update|install|agents|attach|logs|stop|kill|rm|setup-token|ultrareview|auth|login|logout) return 0 ;;
  esac
  local i
  for ((i = 0; i < ${#args[@]}; i++)); do
    case "${args[i]}" in
      --fork-session) has_fork=1 ;;
      -n|--name|--name=*) has_name=1 ;;
      -c|--continue) target=latest ;;
      -r|--resume) case "${args[i+1]:-}" in -*|"") ;; *) target="${args[i+1]}" ;; esac ;;
      --resume=*) target="${args[i]#--resume=}" ;;
    esac
  done
  bounded 45 "$0" pull || true
  [ $has_fork = 0 ] && [ -n "$target" ] || return 0
  local path=""
  if [ "$target" = latest ]; then path=$(latest_session_here)
  elif [[ "$target" =~ $UUID_RE ]]; then
    path=$(session_by_id "$target")
    if [ -z "$path" ]; then
      # never here before, and the pull above may have been skipped: it was closed on another machine a moment ago
      CLAUDE_SYNC_FRESH=1 bounded 45 "$0" pull || true
      path=$(session_by_id "$target")
    fi
  elif [[ "$target" == *.jsonl ]]; then path=$(session_by_id "$(basename "$target" .jsonl)")
  else path=$(session_by_title "$target"); fi
  [ -n "$path" ] || return 0
  local u res reason=""; u=$(basename "$path" .jsonl)
  [[ "$u" =~ $UUID_RE ]] || return 0
  # open in another claude on this machine: Claude's own business, no lease question
  if [ -f "$LIVE_DIR/$u" ] && live_alive "$LIVE_DIR/$u"; then return 0; fi
  # The lease first, the transcript then: the other way round another machine writes between the two.
  # The pane closed, or our deadline: nobody will open what was asked for.
  trap 'hub_lease release "$MACHINE" "$u" >/dev/null; exit 1' HUP TERM INT
  local left=$((55 - SECONDS)); [ $left -le 20 ] || left=20; [ $left -ge 1 ] || left=1
  res=$(LEASE_SECS=$left hub_lease acquire "$MACHINE" "$u") || res=""
  case "$res" in
    "ok "*)
      local prev=${res#ok }
      rm -f "${STATE_DIR:?}/lost/${u:?}"
      bounded 30 "$0" fetch "$path"
      local code=$?
      case $code in
        0|10)
          if [ "$prev" != - ] && [ "$prev" != "$MACHINE" ]; then
            echo "claude-sync: continuing session $u here (last written on $prev)" >&2
            log "wrapper: took over $u from $prev"
          fi ;;
        13|14)
          # the hub has, or may have, turns that are not here
          hub_lease release "$MACHINE" "$u" >/dev/null
          reason=fetch_failed
          echo "claude-sync: the hub's copy of $u could not be brought here → forking on $MACHINE" >&2 ;;
        # 11 no hub, 12 lock, 124 slow, anything else: go on with the copy here. Nothing on the hub is lost: it takes no push that is not an extension.
        *)
          log "wrapper: $u starts on the local copy (fetch: $code)"
          if [ "$prev" != - ] && [ "$prev" != "$MACHINE" ]; then
            event "old-copy $u: started without what $prev may have written last (fetch: $code)"
            echo "claude-sync: session $u was last written on $prev and its newest turns could not be brought here; if there are any, the turns from here become a session of their own" >&2
          fi ;;
      esac ;;
    "busy "*)
      local h age; read -r _ h age <<<"$res"
      # the fork starts from all there is
      bounded 30 "$0" fetch "$path" || true
      reason=explicit
      echo "claude-sync: session $u is open on $h (lease renewed ${age}s ago) → forking on $MACHINE" >&2 ;;
    *)
      log "wrapper: $u starts on the local copy (no lease answer)"
      owned_here "$path" || echo "claude-sync: the hub does not answer and session $u was last written on $(owner_of "$path"); if it goes on there meanwhile, the turns from here become a session of their own" >&2 ;;
  esac
  trap - HUP TERM INT
  [ -n "$reason" ] || return 0
  event "fork $u reason=$reason"
  if [ $has_name = 0 ]; then printf 'fork %s\n' "$(fork_title "$path")"; else echo fork; fi
}

cmd_audit() { # $1 = days
  local since; since=$(( $(date +%s) - ${1:-14} * 86400 ))
  echo "claude-sync on $MACHINE, last ${1:-14} days (asked for: reason=explicit; everything else should be 0)"
  [ -f "$EVENTS" ] || { echo "  no events"; return 0; }
  awk -v since="$since" '$1 >= since { k = $2; for (i = 3; i <= NF; i++) if ($i ~ /^reason=/) k = k " " $i; sub(/:$/, "", k); if ($2 == "lease") k = "lease left to its TTL"; n[k]++; any = 1 }
    END { for (k in n) printf "  %4d %s\n", n[k], k; if (!any) print "  no events" }' "$EVENTS" | sort
}

# --------------------------------------------------------------------- misc

ensure_key() {
  if [ ! -f "$KEY" ]; then
    ssh-keygen -q -t ed25519 -N '' -C "claude-sync@$MACHINE" -f "$KEY"
    chmod 600 "$KEY"
    log "generated hub key $KEY"
  fi
}

cmd_init() {
  ensure_key
  ensure_repo
  commit_local
  echo "claude-sync init on $MACHINE"
  echo "  public key: $(cat "$KEY.pub")"
  if ! hub_reachable; then
    echo "  hub $HUB_HOST not reachable with this key yet."
    echo "  Add the public key to claudeSyncHubKeys in the VPS profile, deploy, then run: claude-sync sync"
    return 1
  fi
  if with_lock -w do_sync; then echo "  synced with hub."; else echo "  sync had errors, see $LOG"; return 1; fi
}

cmd_status() {
  echo "machine:   $MACHINE"
  echo "hub:       $HUB:$HUB_PORT/$HUB_DIR"
  echo "key:       $KEY $([ -f "$KEY" ] && echo present || echo MISSING)"
  if hub_reachable; then echo "reachable: yes"; else echo "reachable: NO"; fi
  local ok; ok=$(cat "$STATE_DIR/last-ok" 2>/dev/null || echo 0)
  if [ "$ok" != 0 ]; then echo "last ok:   $(date -d "@$ok" '+%F %T')"; else echo "last ok:   never"; fi
  [ -f "$STATE_DIR/first-fail" ] && echo "failing since: $(date -d "@$(cat "$STATE_DIR/first-fail")" '+%F %T')"
  if [ -d "$CLAUDE_DIR/.git" ]; then
    echo "state:     $(git_state rev-parse --short HEAD 2>/dev/null || echo '-') ($(git_state log --oneline 2>/dev/null | wc -l) commits)"
    local dirty; dirty=$(git_state status --porcelain 2>/dev/null | wc -l)
    echo "uncommitted: $dirty file(s)"
    if git_state rev-parse --verify hub/main >/dev/null 2>&1; then
      echo "ahead/behind hub: $(git_state rev-list --count hub/main..HEAD 2>/dev/null)/$(git_state rev-list --count HEAD..hub/main 2>/dev/null)"
    fi
  else
    echo "state:     no repo (run claude-sync init)"
  fi
  local c; c=$(conflict_files)
  if [ -n "$c" ]; then echo "CONFLICTS pending:"; printf '  %s\n' "$c"; else echo "conflicts: none"; fi
  local -A lease=()
  local a b c d
  while read -r a b c d; do [ -n "$a" ] && lease[$a]="$b $d $(( $(date +%s) - c ))s"; done < <(hub_lease list || true)
  echo "sessions (last $PUSH_WINDOW_DAYS d): uuid, lease holder state age, last writer, size, open here"
  find "$CLAUDE_DIR/projects" -mindepth 2 -maxdepth 2 -name '*.jsonl' -mtime "-$PUSH_WINDOW_DAYS" 2>/dev/null | while read -r j; do
    local u; u=$(basename "$j" .jsonl)
    local open=""; [ -f "$LIVE_DIR/$u" ] && live_alive "$LIVE_DIR/$u" && open=" OPEN"
    echo "  $u lease=[${lease[$u]:-none}] writer=$(owner_of "$j" || true) $(du -h "$j" | cut -f1)$open"
  done
  echo "log:       $LOG"
}

cmd=${1:-help}; shift || true
# A session with its own CLAUDE_CONFIG_DIR (the REA sandbox: ~/.claude-rea, AINF-408)
# must never become a hub clone: ensure_repo would git-init it and pull_state would
# merge every machine's memory, skills and history into a session that reads hostile
# binaries. Run claude untouched and make every hook a no-op there.
if [ "$CLAUDE_DIR" != "$HOME/.claude" ]; then
  case "$cmd" in
    wrap) exec "$REAL_CLAUDE" "$@" ;;
    hook-start|hook-stop|hook-end|bg-push|bg-end|bg-end-shutdown|bg-end-id|renew|fetch|sync|pull|push|init|wrap-plan) exit 0 ;;
  esac
fi
case "$cmd" in
  init)       cmd_init ;;
  sync)       with_lock -w do_sync ;;
  pull)       with_lock -w do_pull ;;
  push)       with_lock -w do_push "$@" ;;
  status)     cmd_status ;;
  pubkey)     ensure_key; cat "$KEY.pub" ;;
  hook-start) hook_start ;;
  hook-stop)  hook_stop ;;
  hook-end)   hook_end ;;
  bg-push)    bg_push "$@" ;;
  bg-end)     bg_end "$@" ;;
  bg-end-id)  bg_end_id "$@" ;;
  bg-end-shutdown) bg_end_shutdown "$@" ;;
  renew)      with_lock -n do_renew ;;
  fetch)      with_lock -f fetch_session "$@" ;;
  wrap)       wrap "$@" ;;
  wrap-plan)  wrap_plan "$@" ;;
  audit)      cmd_audit "$@" ;;
  help|*)
    cat <<'EOH'
claude-sync — keep ~/.claude in step across machines through the VPS hub
  init      first run on a machine: key, repo, merge with hub, push
  sync      commit + pull + push both channels (what the timer runs)
  pull      hub → here (memory/config git merge, sessions additive)
  push      here → hub (sessions whose lease this machine holds)
  renew     renew leases of sessions open here; push + release dead ones (5-min timer)
  fetch J   bring one transcript up to the hub copy, keeping a diverged local copy
  status    hub reachability, pending conflicts, sessions with their leases
  audit [N] forks by reason, divergences and leases left to their TTL, last N days (14)
  pubkey    print this machine's hub public key
  hook-start | hook-stop | hook-end   Claude Code hooks (stdin JSON)
  wrap ARGS...   the `claude` wrapper: pull, take the lease or fork "<title> [MACHINE]", exec
EOH
    ;;
esac
