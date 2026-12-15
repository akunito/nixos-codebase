#!/usr/bin/env bash
# Test of user/app/claude-code/claude-sync.sh (AINF-664..667) against the real hub shell of system/app/claude-sync-hub.nix, on one machine.
# REAL: the script, the hub's forced command (built by nix), rsync, git, flock, jq. STUBBED: ssh (runs the hub shell locally, and breaks on demand),
# claude (writes down how it was started), systemctl, systemd-run, notify-send. Two machines (A, B) = two HOMEs. Nothing here touches ~/.claude or a hub.
# Usage: bash scripts/tests/claude-sync-test.sh [-k] [CASE...]     -k keeps the work directory
# shellcheck disable=SC2016  # checks and stubs are evaluated later
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
keep=0; [ "${1:-}" = -k ] && { keep=1; shift; }
TOP=$(mktemp -d /tmp/cs-test.XXXXXX) || exit 2
W=${TOP:?}/0
fails=0 passes=0 round=0 sleeper=
cleanup() {
  # Background processes of the script outlive it (setsid): the work directory goes only when they are gone.
  local i; for i in $(seq 50); do pgrep -f "${TOP:?}/" >/dev/null || break; sleep 0.1; done
  [ -n "$sleeper" ] && kill "$sleeper" 2>/dev/null
  if [ "$keep" = 1 ]; then echo "kept: $TOP"; else rm -rf -- "${TOP:?}"; fi
}
trap cleanup EXIT
ok() { passes=$((passes + 1)); echo "ok   $*"; }
ko() { fails=$((fails + 1)); echo "FAIL $*"; }
check() { # NAME COMMAND: true = ok
  local n=$1; shift
  if eval "$*"; then ok "$n"; else ko "$n  [$*]"; tail -n 12 "$W"/?/.local/state/claude-sync/log 2>/dev/null | sed 's/^/     | /'; fi
}

# ------------------------------------------------------------------------------------------------------------------ the hub
hub_keys="
  let f = builtins.getFlake \"git+file://$here\"; p = f.inputs.nixpkgs-stable.legacyPackages.x86_64-linux;
      m = import $here/system/app/claude-sync-hub.nix { config = { }; lib = p.lib; pkgs = p; userSettings.username = \"hubuser\";
            systemSettings = { claudeSyncHubEnable = true; claudeSyncHubKeys = [ \"key\" ]; claudeSyncSameHardware = [ [ \"A\" \"A_W11\" ] ]; }; };
  in p.writeText \"keys\" (toString m.content.users.users.hubuser.openssh.authorizedKeys.keys)"
# with a link: a garbage collection in the middle of a run took the hub shell away (2026-12-11, 40 red)
keys=$(nix build --impure --out-link "$TOP/keys" --print-out-paths --expr "$hub_keys") || exit 2
hubsh=$(sed -n 's/.*command="\([^"]*\)".*/\1/p' "$keys")
[ -x "$hubsh" ] || { echo "no hub shell: $hubsh" >&2; exit 2; }

# ------------------------------------------------------------------------------------------------------------------ stubs
stub=$TOP/stub; mkdir -p "$stub"
mk() { { printf '#!%s\n' "$(command -v bash)"; cat; } >"$stub/$1"; chmod +x "$stub/$1"; }
# Faults: lines of $W/fault, "MACHINE|* REGEX ACTION [ARG]"; the first that matches the command counts. Any ssh first waits $W/latency seconds.
mk ssh <<'STUB'
op=""
while [ $# -gt 0 ]; do
  case "$1" in -O) op=$2; shift 2 ;; -F|-i|-o|-p|-l) shift 2 ;; -*) shift ;; *) break ;; esac
done
shift
cmd="${*//\/home\/hubuser\//$W/hub/}"
[ -n "$op" ] && exit 255 # never a master: every call is its own connection
echo "$(date +%s.%N) $MACHINE $cmd" >>"$W/ssh.log"
case "$cmd" in rsync*|git-*) ;; *) timeout 0.2 cat >/dev/null ;; esac
[ -f "$W/latency" ] && sleep "$(cat "$W/latency")"
hub() { cd "$W/hub" && SSH_ORIGINAL_COMMAND="$cmd" HOME="$W/hub" "$W/hubsh"; }
while read -r m re action arg; do
  [ "$m" = '*' ] || [ "$m" = "$MACHINE" ] || continue
  [[ "$cmd" =~ $re ]] || continue
  echo "$action" >>"$W/hits"
  case "$action" in
    down) echo "ssh: connect to host hub port 22: Connection timed out" >&2; exit 255 ;;
    hang) sleep "$arg"; exit 255 ;;
    fail) exit "$arg" ;;
    wait) sleep "$arg" ;;
    # the answer stops after ARG bytes, as when the wifi goes in the middle of a transfer
    cut) hub | head -c "$arg"; exit 255 ;;
    reset) hub | head -c "$arg"; exit 1 ;;
    steal) hub; echo "B $(date +%s) held" >"$W/hub/claude-sync/leases/$arg"; exit 0 ;; # and right after it B opens the session
    mute) hub >/dev/null; exit 255 ;; # the hub did it and the answer is lost
    killing) pkill -KILL -f "$HOME/bin/claude-sync $arg" ;;
  esac
  break
done < <(cat "$W/fault" 2>/dev/null)
hub
STUB
mk systemctl <<'STUB'
cat "$W/systemd-state" 2>/dev/null || echo running
STUB
mk systemd-run <<'STUB'
while [[ "${1:-}" == --* ]]; do shift; done
exec "$@"
STUB
# a disk that is full or a kill: sed fails at making a session out of another, mv at putting the hub's copy in its place
mk sed <<STUB
[ -e "\$W/nosed" ] && [[ "\$1" == s/*-*/*-*/g ]] && { head -c 5 "\$2"; exit 4; }
exec $(command -v sed) "\$@"
STUB
mk mv <<STUB
[ -e "\$W/nomv" ] && [[ "\$*" == *.sync* ]] && exit 1
exec $(command -v mv) "\$@"
STUB
mk notify-send <<'STUB'
printf '%s\n' "$*" >>"$HOME/notified"
STUB
# How claude was started, one line per start. CLAUDE_TURNS: SessionStart, that many turns on the transcript of the session, Stop after each, SessionEnd.
mkdir -p "$TOP/real"
cat >"$TOP/real/claude" <<STUB
#!$(command -v bash)
printf '%s\n' "\$*" >>"\$HOME/started"
[ -n "\${CLAUDE_TURNS:-}" ] || exit 0
u=\${CLAUDE_ID:-}; [ -n "\$u" ] || for a; do [[ \$a =~ ^[0-9a-f]{8}-[0-9a-f-]{27}\$ ]] && u=\$a; done
for a; do [ "\$a" = --fork-session ] && u=\$(cat /proc/sys/kernel/random/uuid); done
j=\$HOME/.claude/projects/-p/\$u.jsonl
json="{\"session_id\":\"\$u\",\"source\":\"resume\",\"transcript_path\":\"\$j\",\"cwd\":\"\$HOME\"}"
printf '%s' "\$json" | "\$HOME/bin/claude-sync" hook-start >>"\$HOME/context"
for ((i = 0; i < CLAUDE_TURNS; i++)); do
  echo "{\"turn\":\"\$MACHINE \$i \$RANDOM\",\"sessionId\":\"\$u\"}" >>"\$j"
  printf '%s' "\$json" | "\$HOME/bin/claude-sync" hook-stop
  sleep "\${CLAUDE_PAUSE:-1}"
done
printf '%s' "\$json" | "\$HOME/bin/claude-sync" hook-end
STUB
chmod +x "$TOP/real/claude"

# machine NAME: a HOME with its own claude-sync, configured as claude-sync-pkg.nix does it
machine() {
  mkdir -p "$W/$1/bin" "$W/$1/run" "$W/$1/.claude/projects/-p" "$W/$1/.config/claude-sync"; : >"$W/$1/.config/claude-sync/key"
  {
    echo "#!$(command -v bash)"
    echo "set -u -o pipefail"
    printf '%s\n' 'HUB_USER=hubuser HUB_HOST=hub HUB_PORT=22 HUB_DIR=claude-sync RETENTION_DAYS=90' "MACHINE=$1 REAL_CLAUDE=$TOP/real/claude" \
      'export HUB_USER HUB_HOST HUB_PORT HUB_DIR MACHINE REAL_CLAUDE RETENTION_DAYS'
    cat "${CLAUDE_SYNC_SH:-$here/user/app/claude-code/claude-sync.sh}"
  } >"$W/$1/bin/claude-sync"
  chmod +x "$W/$1/bin/claude-sync"
}
on() { # on MACHINE COMMAND...
  local m=$1; shift
  (cd "$W/$m" && exec env -i HOME="$W/$m" PATH="$stub:$PATH" XDG_RUNTIME_DIR="$W/$m/run" W="$W" MACHINE="$m" DISPLAY=:none GIT_CONFIG_NOSYSTEM=1 \
    ${CLAUDE_TURNS:+CLAUDE_TURNS="$CLAUDE_TURNS"} ${CLAUDE_ID:+CLAUDE_ID="$CLAUDE_ID"} ${CLAUDE_PAUSE:+CLAUDE_PAUSE="$CLAUDE_PAUSE"} "$@")
}
cs() { local m=$1; shift; on "$m" "$W/$m/bin/claude-sync" "$@"; }

# Every case in a directory of its own: nothing is removed between them.
reset() {
  settle
  round=$((round + 1)); W=${TOP:?}/$round; HUB=$W/hub/claude-sync
  mkdir -p "$HUB"/{sessions,leases,heartbeat}; git init -q --bare -b main "$HUB/state.git"
  sed "s|/home/hubuser|$W/hub|g; s|logger -t claude-sync-shell|echo >>$W/denied|" "$hubsh" >"$W/hubsh"; chmod +x "$W/hubsh"
  machine A; machine B
}
# until everything the scripts left running in the background is done
settle() { local i; for i in $(seq 900); do pgrep -f "${TOP:?}/[0-9]+/[AB]/bin/claude-sync" >/dev/null || return 0; sleep 0.1; done; ko "background work of claude-sync ends"; }

uuid() { cat /proc/sys/kernel/random/uuid; }
local_() { echo "$W/$1/.claude/projects/-p/$2.jsonl"; }
hub_() { echo "$HUB/sessions/projects/-p/$1.jsonl"; }
turns() { # MACHINE UUID TEXT...: appends one line per text
  local f u; f=$(local_ "$1" "$2"); u=$2; shift 2
  local t; for t; do echo "{\"turn\":\"$t\",\"sessionId\":\"$u\"}" >>"$f"; done
}
lease() { echo "$2 $(($(date +%s) - ${4:-0})) $3" >"$HUB/leases/$1"; } # UUID MACHINE held|released [AGE]
to_hub() { # MACHINE UUID: the machine's copy is the hub's, as after a clean end there
  local h; h=$(hub_ "$2"); mkdir -p "$(dirname "$h")"; cp -p "$(local_ "$1" "$2")" "$h"
  lease "$2" "$1" released; echo "$1" | tee "${h%.jsonl}.owner" >"$W/$1/.claude/projects/-p/$2.owner"
}
lease_is() { [ "$(cut -d' ' -f1,3 "$HUB/leases/$1" 2>/dev/null)" = "$2" ]; } # UUID "MACHINE STATE"
started() { tail -n 1 "$W/$1/started" 2>/dev/null; }
logged() { grep -q -- "$2" "$W/$1/.local/state/claude-sync/log" "$W/$1/.local/state/claude-sync/events" 2>/dev/null; }

# ------------------------------------------------------------------------------------------------------------------ cases
case_664() { # shutdown: every lease released, also when something else holds the lock
  reset
  local us=() ps=() u i holder=
  for i in $(seq 13); do u=$(uuid); us+=("$u"); turns A "$u" "s$i-1" "s$i-2"; lease "$u" A held; done
  echo stopping >"$W/systemd-state"; echo 0.3 >"$W/latency"
  if [ "${1:-}" = busy ]; then
    mkdir -p "$W/A/.local/state/claude-sync"; flock "$W/A/.local/state/claude-sync/lock" sleep 4 & holder=$!; sleep 0.2
  fi
  local t0; t0=$(date +%s)
  for u in "${us[@]}"; do cs A bg-end "$(local_ A "$u")" "$W/A" & ps+=($!); done
  wait "${ps[@]}"
  local took=$(($(date +%s) - t0)) n=0 m=0
  [ -n "$holder" ] && wait "$holder"
  for u in "${us[@]}"; do lease_is "$u" "A released" && n=$((n + 1)); cmp -s "$(local_ A "$u")" "$(hub_ "$u")" && m=$((m + 1)); done
  check "664 ${1:-}: 13 sessions at shutdown, all leases released ($n, ${took}s)" "[ $n = 13 ] && [ $took -le 12 ]"
  check "664 ${1:-}: their transcripts are on the hub ($m)" "[ $m = 13 ]"
  check "664 ${1:-}: nothing left to the TTL" "! logged A 'left to its TTL'"
}
case_664busy() { case_664 busy; }

case_665() { # a fetch that fails must not let a stale local copy replace the hub's longer one
  reset
  local u; u=$(uuid); turns A "$u" one two; cp "$(local_ A "$u")" "$(local_ B "$u")"; turns B "$u" three four; to_hub B "$u"
  echo '* rsync.*--sender reset 40' >"$W/fault"
  CLAUDE_TURNS=1 cs A wrap -r "$u" 2>/dev/null; settle
  check "665: claude started" "[ -n \"\$(started A)\" ]"
  : >"$W/fault"; cs A sync >/dev/null 2>&1
  check "665: the hub still has the turns of B" "grep -q three $(hub_ "$u") && grep -q four $(hub_ "$u")"
  check "665: the turn of A is on the hub too" "grep -rq '\"A 0' $HUB/sessions/"
}

case_665short() { # a push of a transcript that is not an extension of the hub's is refused
  reset
  local u; u=$(uuid); turns A "$u" one two three; to_hub A "$u"
  sed -i '3d' "$(local_ A "$u")"; turns A "$u" "something else"; lease "$u" A held
  cs A push >/dev/null 2>&1
  check "665: a copy that is not an extension does not replace the hub's" "grep -q three $(hub_ "$u")"
}

case_665dir() { # the fetch brings the session's directory too
  reset
  local u; u=$(uuid); turns B "$u" one; to_hub B "$u"; mkdir -p "$HUB/sessions/projects/-p/$u/tool-results"; echo big >"$HUB/sessions/projects/-p/$u/tool-results/x"
  turns A "$u" one; truncate -s 5 "$(local_ A "$u")"
  cs A fetch "$(local_ A "$u")" >/dev/null 2>&1
  check "665: fetch brings <uuid>/" "[ -f $W/A/.claude/projects/-p/$u/tool-results/x ]"
}

case_667() { # the git state cannot be pushed: the lease is released all the same
  reset
  local u; u=$(uuid); turns A "$u" one; lease "$u" A held
  echo '* ^git-receive-pack fail 1' >"$W/fault"
  cs A bg-end "$(local_ A "$u")" "$W/A" 2>/dev/null; settle
  check "667: transcript on the hub" "cmp -s $(local_ A "$u") $(hub_ "$u")"
  check "667: lease released though the state push fails" "lease_is $u 'A released'"
  # no hub at the end: the session must stay on the renew timer's list
  reset; u=$(uuid); turns A "$u" one; lease "$u" A held
  mkdir -p "$W/A/.local/state/claude-sync/live"; echo "999999 1" >"$W/A/.local/state/claude-sync/live/$u"
  echo '* . down' >"$W/fault"; cs A bg-end "$(local_ A "$u")" "$W/A" 2>/dev/null; settle
  : >"$W/fault"; cs A renew 2>/dev/null; settle
  check "667: an end without hub is finished by the renew timer" "lease_is $u 'A released' && [ -f $(hub_ "$u") ]"
}

case_666() { # -r NAME and -r PATH fork like -r UUID; two forks have two names; the picker keeps its turns
  reset
  local u; u=$(uuid); turns A "$u" one
  echo "{\"type\":\"custom-title\",\"customTitle\":\"My Work\",\"sessionId\":\"$u\"}" >>"$(local_ A "$u")"; to_hub A "$u"; lease "$u" B held
  cs A wrap -r "$u" 2>/dev/null; local first; first=$(started A)
  check "666: -r UUID forks" "[[ '$first' == *--fork-session* ]]"
  cs A wrap -r "$u" 2>/dev/null
  check "666: a second fork has another name" "[ \"\$(started A)\" != '$first' ]"
  # claude looks a name up among the sessions of the directory it is started in
  local there=$W/A/.claude/projects/${W//[^A-Za-z0-9]/-}-A; mkdir -p "$there"; mv "$(local_ A "$u")" "$there/"
  cs A wrap -r "My Work" 2>/dev/null
  check "666: -r NAME forks" "[[ \"\$(started A)\" == *--fork-session* ]]"
  mv "$there/$u.jsonl" "$(local_ A "$u")"
  cs A wrap -r "$(local_ A "$u")" 2>/dev/null
  check "666: -r PATH forks" "[[ \"\$(started A)\" == *--fork-session* ]]"
  CLAUDE_ID=$u CLAUDE_TURNS=2 cs A wrap -r 2>/dev/null; settle
  check "666: turns written after the picker are on the hub, in a session of their own" "grep -rq '\"A 1' $HUB/sessions/ && ! grep -q '\"A 1' $(hub_ "$u")"
}


# A has an old copy of a session that B went on with and closed.
old_copy() {
  reset
  u=$(uuid); turns A "$u" one two; cp "$(local_ A "$u")" "$(local_ B "$u")"; turns B "$u" three four; to_hub B "$u"
  cp "$W/B/.claude/projects/-p/$u.owner" "$W/A/.claude/projects/-p/"
  # The pull of the wrapper, which would bring the new copy before any fetch, is skipped within 120 s of a good one.
  mkdir -p "$W/A/.local/state/claude-sync"; date +%s >"$W/A/.local/state/claude-sync/last-ok"
}
on_hub() { if [ "${2:-}" = -l ]; then grep -rlF -- "$1" "$HUB/sessions"; else grep -rlF -- "$1" "$HUB/sessions" | wc -l; fi; } # TEXT [-l]
# wrapped NAME FORKED: one turn through the wrapper under the fault that is set; then the hub is back and everything syncs
wrapped() {
  local name=$1 forked=$2 t0 t1; t0=$(date +%s)
  CLAUDE_TURNS=3 cs A wrap -r "$u" 2>/dev/null; t1=$(($(date +%s) - t0))
  [ ! -s "$W/fault" ] || check "$name: it did go wrong" "[ -s $W/hits ]"
  check "$name: claude starts (${t1}s)" "[ \$(wc -l <$W/A/started) = 1 ] && [ $t1 -le ${3:-62} ]"
  if [ "$forked" = fork ]; then
    check "$name: forked" "[[ \"\$(started A)\" == *--fork-session* ]] && logged A 'fork $u reason=fetch_failed'"
  else check "$name: not forked" "[[ \"\$(started A)\" != *--fork-session* ]] && ! logged A 'fork $u'"; fi
  settle; : >"$W/fault"
  cs A renew 2>/dev/null; cs A sync >/dev/null 2>&1; cs A sync >/dev/null 2>&1; settle
  check "$name: what B wrote is on the hub, whole" "cmp -s $(local_ B "$u") <(head -c \$(stat -c %s $(local_ B "$u")) $(hub_ "$u"))"
  check "$name: what A wrote is on the hub, once and together" "[ \$(on_hub '\"A 0') = 1 ] && [ \$(on_hub '\"A 2') = 1 ] && [ \"\$(on_hub '\"A 0' -l)\" = \"\$(on_hub '\"A 2' -l)\" ]"
  check "$name: nothing is held" "! grep -q held $HUB/leases/*"
}
case_d33() {
  local u
  old_copy; wrapped "no fault" local
  check "no fault: A goes on where B left it" "grep -q four $(local_ A "$u") && ! logged A reason="
  old_copy; echo '* . down' >"$W/fault"; wrapped "no hub" local
  old_copy; echo '* --sender.-logD.*files-from hang 60' >"$W/fault"; wrapped "slow transfer" local
  old_copy; echo '* --sender.-logD.*files-from reset 40' >"$W/fault"; wrapped "cut in the transfer" fork
  check "cut in the transfer: lease released" "lease_is $u 'A released'"
  old_copy; echo '* ^rsync deny 0' >"$W/fault"; sed -i 's/deny/fail/; s/ 0$/ 1/' "$W/fault"; wrapped "no listing" local
  old_copy; echo '* ^lease fail 1' >"$W/fault"; wrapped "no lease answer" local
  old_copy; echo '* ^lease.acquire mute' >"$W/fault"; wrapped "the answer to acquire is lost" local
  old_copy; echo '* --sender.-ntr killing fetch' >"$W/fault"; wrapped "fetch is killed" local
  old_copy; echo '* ^lease.acquire killing wrap-plan' >"$W/fault"; wrapped "wrap-plan is killed" local
  # a wrap-plan with a bug in it
  old_copy; sed -i 's/^wrap_plan() {$/&\n  echo "${no_such_variable}"/' "$W/A/bin/claude-sync"; wrapped "wrap-plan is broken" local
}
case_d33lock() { # somebody holds the lock for longer than everybody's patience
  local u; old_copy; mkdir -p "$W/A/.local/state/claude-sync"
  flock "$W/A/.local/state/claude-sync/lock" sleep 70 & local holder=$!; sleep 0.2
  CLAUDE_SYNC_SLOW=1 wrapped "lock busy" local 115; wait "$holder"
}

case_push() { # what a push never does
  local u
  # behind the hub, lease ours: nothing to push, and no new session out of it
  old_copy; lease "$u" A released; sed -i 's/.*/&/' "$(local_ A "$u")"; cs A push >/dev/null 2>&1
  check "push, behind: the hub is untouched" "cmp -s $(local_ B "$u") $(hub_ "$u")"
  check "push, behind: no session is made of it" "[ \$(ls $W/A/.claude/projects/-p/*.jsonl | wc -l) = 1 ]"
  check "push, behind: the hub's copy is here now" "cmp -s $(local_ A "$u") $(hub_ "$u")"
  # no lease answer, our name still in .owner
  old_copy; echo A >"$W/A/.claude/projects/-p/$u.owner"; turns A "$u" mine; echo '* ^lease fail 1' >"$W/fault"; cs A push >/dev/null 2>&1
  check "push, no lease answer: nothing pushed" "cmp -s $(local_ B "$u") $(hub_ "$u")"
  # the same, when B has opened it and not written yet: there is nothing new on the hub to give it away
  reset; u=$(uuid); turns A "$u" one; to_hub A "$u"; mkdir -p "$W/A/.local/state/claude-sync/seen"
  cs A fetch "$(local_ A "$u")" >/dev/null; lease "$u" B held; turns A "$u" mine; echo '* ^lease fail 1' >"$W/fault"; cs A push >/dev/null 2>&1
  check "push, no lease answer, B has it open: nothing pushed" "! grep -q mine $(hub_ "$u")"
  # B opens it between our reading of the leases and our push
  reset; u=$(uuid); turns A "$u" one; to_hub A "$u"; turns A "$u" mine; echo "* ^lease.list steal $u" >"$W/fault"; cs A push >/dev/null 2>&1
  check "push, B opens it meanwhile: nothing pushed" "! grep -q mine $(hub_ "$u")"
  # the listing does not answer
  old_copy; lease "$u" A held; turns A "$u" mine; echo '* --sender fail 1' >"$W/fault"; cs A push >/dev/null 2>&1
  check "push, no listing: nothing pushed" "cmp -s $(local_ B "$u") $(hub_ "$u")"
  # claude wrote a last line after SessionEnd
  reset; u=$(uuid); turns A "$u" one; to_hub A "$u"; turns A "$u" last; cs A push >/dev/null 2>&1
  check "push, a tail after the end: on the hub, lease released" "cmp -s $(local_ A "$u") $(hub_ "$u") && lease_is $u 'A released'"
  # the same, but B has it open by now
  reset; u=$(uuid); turns A "$u" one; to_hub A "$u"; lease "$u" B held; turns A "$u" last; cs A push >/dev/null 2>&1
  check "push, a tail, but B has it: not pushed" "! grep -q last $(hub_ "$u")"
  # unchanged: one lease list, one listing, no transfer
  reset; u=$(uuid); turns A "$u" one; lease "$u" A held; cs A push >/dev/null 2>&1; : >"$W/ssh.log"; turns A "$u" two; cs A push >/dev/null 2>&1
  check "push: an extension needs no transfer from the hub" "! grep -q -- '--sender.-logD.*files-from' $W/ssh.log && cmp -s $(local_ A "$u") $(hub_ "$u")"
}
case_live() { # opened in the picker while B has it: however many turns, one session comes out of it, and its name is the machine's
  local u; old_copy; lease "$u" B held; cp "$(local_ B "$u")" "$(local_ A "$u")"
  CLAUDE_ID=$u CLAUDE_TURNS=4 cs A wrap -r 2>/dev/null; settle; cs A sync >/dev/null 2>&1; settle
  check "live: one session of its own, not four" "[ \$(on_hub '\"A 0') = 1 ] && [ \$(ls $HUB/sessions/projects/-p/*.jsonl | wc -l) = 2 ]"
  check "live: B's session is as B left it" "cmp -s $(local_ B "$u") $(hub_ "$u")"
  check "live: it has a name" "grep -rq 'customTitle.*\[A\]' $HUB/sessions"
  check "live: logged with its reason" "logged A 'diverged $u reason=lease_lost'"
}
case_busy() { # the fork starts from all that the other machine has pushed
  local u; old_copy; lease "$u" B held; cs A wrap -r "$u" 2>/dev/null
  check "busy: forked, from the newest copy" "[[ \"\$(started A)\" == *--fork-session* ]] && grep -q four $(local_ A "$u")"
}
case_pullkilled() { # a pull was killed after rsync put the hub's copy over a diverged local one
  local u; old_copy; mkdir -p "$W/A/.local/state/claude-sync/replaced/projects/-p"; turns A "$u" precious; mv "$(local_ A "$u")" "$W/A/.local/state/claude-sync/replaced/projects/-p/"
  cp "$(local_ B "$u")" "$(local_ A "$u")"; cs A pull >/dev/null 2>&1
  check "pull killed: the replaced turns are kept" "grep -rq precious $W/A/.claude/projects"
}
case_reopened() { # closed and opened again at once on the same machine: the end of the first must not free the second
  reset; local u; u=$(uuid); turns A "$u" one; lease "$u" A held
  local l=$W/A/.local/state/claude-sync/live/$u; mkdir -p "${l%/*}"; echo "999999 1" >"$l"
  echo '* ^rsync.*--server.-[a-z]*l wait 2' >"$W/fault"
  cs A bg-end "$(local_ A "$u")" "$W/A" 2>/dev/null & local p=$!; sleep 1
  sleep 600 & sleeper=$!; echo "$sleeper $(sed 's/.*) //' /proc/$sleeper/stat | cut -d' ' -f20)" >"$l"; wait "$p"; settle
  check "reopened: lease held, session still marked open" "lease_is $u 'A held' && [ -f $l ]"
  kill "$sleeper"; sleeper=
}
# A claude that says SessionEnd for UUID and takes SECONDS more to go.
closing() { on A "$TOP/closing/claude" "$1" "$2"; }
mkdir -p "$TOP/closing"
cat >"$TOP/closing/claude" <<STUB
#!$(command -v bash)
l=\$HOME/.local/state/claude-sync/live/\$1; mkdir -p "\${l%/*}"
[ -n "\${OTHER:-}" ] || echo "\$\$ \$(sed 's/.*) //' /proc/\$\$/stat | cut -d' ' -f20)" >"\$l"
printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s"}' "\$1" "\$HOME/.claude/projects/-p/\$1.jsonl" "\$HOME" | "\$HOME/bin/claude-sync" hook-end
sleep "\$2"
STUB
chmod +x "$TOP/closing/claude"
# A claude that has UUID open until FILE exists, with all its hooks.
mkdir -p "$TOP/pane"
cat >"$TOP/pane/claude" <<STUB
#!$(command -v bash)
hook() { printf '{"session_id":"%s","source":"resume","transcript_path":"%s","cwd":"%s"}' "\$1" "\$HOME/.claude/projects/-p/\$1.jsonl" "\$HOME" | "\$HOME/bin/claude-sync" "\$2" >/dev/null; }
hook "\$1" hook-start; : >"\$2.open"
until [ -e "\$2" ]; do sleep 0.1; [ -e "\$2.stop" ] && { hook "\$1" hook-stop; mv "\$2.stop" "\$2.stopped"; }; done
hook "\$1" hook-end
STUB
chmod +x "$TOP/pane/claude"
until_() { local i; for i in $(seq 300); do [ -e "$1" ] && return 0; sleep 0.1; done; ko "$1 in 30 s"; }
panes() { # two claudes with the same new session open: $u, $W/p1 and $W/p2
  reset; u=$(uuid); turns A "$u" one; lease "$u" A held; l=$W/A/.local/state/claude-sync/live/$u
  on A "$TOP/pane/claude" "$u" "$W/p1" & until_ "$W/p1.open"
  on A "$TOP/pane/claude" "$u" "$W/p2" & until_ "$W/p2.open"; settle
}
case_twopanes2() { # whichever of the two is closed first, and what a pane of before the upgrade has in live/
  local u l first other
  for first in p1 p2; do
    other=p1; [ $first = p1 ] && other=p2
    panes; : >"$W/$first"; sleep 0.5; settle; cs A renew 2>/dev/null; settle
    check "two panes, $first closed: the other one keeps the session" "lease_is $u 'A held' && [ -s $l ]"
    mkdir -p "$HUB/sessions/projects/-p"; cp "$(local_ A "$u")" "$(hub_ "$u")"; echo '{"turn":"theirs"}' >>"$(hub_ "$u")"; touch -d '+1 hour' "$(hub_ "$u")"; cs A pull >/dev/null 2>&1
    check "two panes, $first closed: no pull touches its transcript" "! grep -q theirs $(local_ A "$u")"
    : >"$W/$other"; sleep 0.5; settle
    check "two panes, both closed: released" "lease_is $u 'A released' && [ ! -f $l ]"
  done
  panes; sed -i 1d "$l"; : >"$W/p1.stop"; until_ "$W/p1.stopped"; settle; : >"$W/p2"; sleep 0.5; settle
  check "two panes, one of them not in live/: its next turn puts it there" "lease_is $u 'A held' && [ -s $l ]"
  : >"$W/p1"; sleep 0.5; settle
}
case_stuck() { # what a killed pull left cannot be put back: the pull says which file it is
  local u r; old_copy; r=$W/A/.local/state/claude-sync/replaced/projects; mkdir -p "$r/-gone"; turns A "$u" precious; mv "$(local_ A "$u")" "$r/-gone/"
  cs A pull >/dev/null 2>&1; local rc=$?
  check "killed pull, its project gone: back in place, and the pull goes on" "[ $rc = 0 ] && grep -q precious $W/A/.claude/projects/-gone/$u.jsonl && grep -q four $(local_ A "$u")"
  old_copy; r=$W/A/.local/state/claude-sync/replaced/projects; mkdir -p "$r/-p"; turns A "$u" precious; mv "$(local_ A "$u")" "$r/-p/"; cp "$(local_ B "$u")" "$(local_ A "$u")"
  : >"$W/nosed"; cs A pull >/dev/null 2>&1
  check "pull blocked: the log says by which file" "logged A 'blocked by .*/$u.jsonl'"
  echo 1 >"$W/A/.local/state/claude-sync/first-fail"; cs A pull >/dev/null 2>&1
  check "pull blocked for hours: the notice names the file, not the hub" "grep -q $u.jsonl $W/A/notified && ! grep -q unreachable $W/A/notified"
  mkdir -p "$W/x"; mv "$W/nosed" "$W/x/"; cs A pull >/dev/null 2>&1
  check "and once it can be kept, it goes on" "[ ! -e $W/A/.local/state/claude-sync/stuck ] && [ ! -d ${r%/projects} ]"
}
case_late() { # the pull takes all its time and then the lease does not answer
  local u t0 took; old_copy; echo 0 >"$W/A/.local/state/claude-sync/last-ok"; printf '%s\n' '* rsync.*--sender hang 90' '* ^lease.acquire wait 30' >"$W/fault"
  t0=$(date +%s); cs A wrap -r "$u" 2>/dev/null; took=$(($(date +%s) - t0))
  check "late: claude starts within its 60 s (${took}s)" "[ $took -lt 60 ] && [ -n \"\$(started A)\" ] && [ \$(grep -c hang $W/hits) -ge 1 ]"
}
case_ctrlc() { # Ctrl-C, or the pane closed, in the middle of a long fetch: claude does not start, and the lease is not left behind
  local u p s; for s in INT HUP; do old_copy; echo '* --sender.-logD.*files-from wait 6' >"$W/fault"
  on A env --default-signal=INT setsid -w "$W/A/bin/claude-sync" wrap -r "$u" 2>/dev/null & p=$!
  local i; for i in $(seq 100); do lease_is "$u" 'A held' && break; sleep 0.1; done; sleep 0.3
  # as the terminal does it: to everything in the foreground
  kill -$s -- "-$(pgrep -f "bash $W/A/bin/claude-sync wrap -r" | head -1 | xargs ps -o pgid= -p | tr -d ' ')"; wait "$p"; settle
  check "SIG$s while fetching: claude does not start, the lease is free" "[ -z \"\$(started A)\" ] && lease_is $u 'A released'"; done
}
case_twopanes() { # the same session open twice, and one of them is closed
  reset; local u l; u=$(uuid); turns A "$u" one; lease "$u" A held; l=$W/A/.local/state/claude-sync/live/$u; mkdir -p "${l%/*}"
  sleep 600 & sleeper=$!; echo "$sleeper $(sed 's/.*) //' /proc/$sleeper/stat | cut -d' ' -f20)" >"$l"
  on A env OTHER=1 "$TOP/closing/claude" "$u" 0; settle
  check "two panes: the other one keeps the lease and its mark" "lease_is $u 'A held' && grep -q '^$sleeper ' $l"
  kill "$sleeper"; sleeper=
}
case_kept() { # kept once, the rest failed; by the next try another machine has gone on with what was kept
  local u k; old_copy; lease "$u" A held; turns A "$u" precious; dead "$u"; : >"$W/nomv"; cs A renew 2>/dev/null; settle
  k=$(basename "$(grep -rl --include='*.jsonl' customTitle.*'\[A\]' "$W/A/.claude/projects")" .jsonl)
  mkdir -p "$W/x"; cp "$(local_ A "$k")" "$(local_ B "$k")"; turns B "$k" mine; to_hub B "$k"; lease "$k" B held
  mv "$W/nomv" "$W/x/"; cs A renew 2>/dev/null; settle; cs A sync >/dev/null 2>&1; settle
  check "kept: what another machine wrote in it stays" "[ -n '$k' ] && grep -q mine $(hub_ "$k")"
  # the same content, kept by two machines
  old_copy; turns A "$u" precious; cp "$(local_ A "$u")" "$(local_ B "$u")"; turns A "$u" x; sed -i '$d' "$(local_ A "$u")"; printf '{"turn":"other"}\n' >"$(hub_ "$u")"; echo 0 >"$W/A/.local/state/claude-sync/last-ok"
  cs A fetch "$(local_ A "$u")"; cs B fetch "$(local_ B "$u")"
  check "kept: two machines, two sessions" "[ \$(cat <(basename -a $W/A/.claude/projects/-p/*.jsonl) <(basename -a $W/B/.claude/projects/-p/*.jsonl) | sort -u | wc -l) = 3 ]"
}
case_waiting() { # closed, and opened again while its end waits for the lock
  reset; local u l p holder; u=$(uuid); turns A "$u" one; lease "$u" A held; l=$W/A/.local/state/claude-sync/live/$u; mkdir -p "${l%/*}"
  flock "$W/A/.local/state/claude-sync/lock" sleep 4 & holder=$!; sleep 0.2
  closing "$u" 0; sleep 1.5
  sleep 600 & sleeper=$!; echo "$sleeper $(sed 's/.*) //' /proc/$sleeper/stat | cut -d' ' -f20)" >"$l"; wait "$holder"; settle
  check "reopened while waiting: lease held, session still marked open" "lease_is $u 'A held' && [ -f $l ]"
  kill "$sleeper"; sleeper=
}
case_slowexit() { # claude said SessionEnd and its process is still there
  reset; local u l; u=$(uuid); turns A "$u" one; lease "$u" A held; l=$W/A/.local/state/claude-sync/live/$u; mkdir -p "${l%/*}"
  closing "$u" 8 & local p=$!; sleep 5; settle
  check "slow exit: the session is closed all the same" "kill -0 $p && lease_is $u 'A released' && [ ! -f $l ]"; wait "$p"
}
dead() { mkdir -p "$W/A/.local/state/claude-sync/live"; echo "0 0" >"$W/A/.local/state/claude-sync/live/$1"; }
case_retry() { # what fails is tried again, and what is tried again is not done twice
  local u i
  reset; u=$(uuid); turns A "$u" one; lease "$u" A held; echo '* ^lease.release fail 1' >"$W/fault"
  cs A bg-end "$(local_ A "$u")" "$W/A" 2>/dev/null; settle; : >"$W/fault"; cs A renew 2>/dev/null
  check "retry: a release that failed" "lease_is $u 'A released'"
  reset; u=$(uuid); turns A "$u" one; lease "$u" A held; dead "$u"; touch -d '3 days ago' "$W/A/.local/state/claude-sync/live/$u" "$(local_ A "$u")"; cs A renew 2>/dev/null
  check "retry: after a weekend off" "lease_is $u 'A released' && [ -f $(hub_ "$u") ]"
  # diverged, and the copy of it cannot be written
  old_copy; lease "$u" A held; turns A "$u" precious; dead "$u"; : >"$W/nosed"; cs A renew 2>/dev/null; settle
  check "no space: the local turns are still here" "grep -q precious $(local_ A "$u") && cmp -s $(local_ B "$u") $(hub_ "$u")"
  mkdir -p "$W/x"; mv "$W/nosed" "$W/x/"; cs A renew 2>/dev/null; settle
  check "no space, then space: kept, once, and B's on the hub" "[ \$(on_hub precious) = 1 ] && cmp -s $(local_ B "$u") $(hub_ "$u") && lease_is $u 'A released'"
  # the copy can, the hub's cannot be put in its place
  old_copy; lease "$u" A held; turns A "$u" precious; dead "$u"; : >"$W/nomv"; for i in 1 2 3; do cs A renew 2>/dev/null; done
  mkdir -p "$W/x"; mv "$W/nomv" "$W/x/"; cs A renew 2>/dev/null; cs A sync >/dev/null 2>&1; settle
  check "no install, three times: one session out of it" "[ \$(on_hub precious) = 1 ] && [ \$(grep -rl precious $W/A/.claude/projects --include='*.jsonl' | wc -l) = 1 ]"
  # the same in a pull
  old_copy; mkdir -p "$W/A/.local/state/claude-sync/replaced/projects/-p"; turns A "$u" precious; mv "$(local_ A "$u")" "$W/A/.local/state/claude-sync/replaced/projects/-p/"; cp "$(local_ B "$u")" "$(local_ A "$u")"
  : >"$W/nosed"; cs A pull >/dev/null 2>&1
  check "no space in a pull: still here" "grep -rq precious $W/A/.local/state/claude-sync/replaced"
  # leased again to push a tail, and then the hub is gone
  reset; u=$(uuid); turns A "$u" one; to_hub A "$u"; turns A "$u" last; cs A pubkey >/dev/null
  printf '%s\n' '* --sender.-ntr.* wait 0' >"$W/fault"; echo '* --server.-vl?ogD fail 1' >>"$W/fault"; echo '* ^rsync.--server.-[a-zA-Z]*l fail 1' >>"$W/fault"; cs A push >/dev/null 2>&1
  check "retry: a window push that fails gives the lease back" "lease_is $u 'A released' && ! grep -q last $(hub_ "$u") && [ -s $W/hits ]"
}
case_firstrun() { # no seen/ yet: what is on the hub as it is here is neither leased nor sent
  reset; local u i; for i in 1 2 3 4 5; do u=$(uuid); turns A "$u" one; to_hub A "$u"; done
  cs A push >/dev/null 2>&1
  check "first run: no lease renewed, nothing sent" "! grep -q 'lease renew\|lease release' $W/ssh.log && ! grep -q 'rsync --server -[a-zA-Z]*l.*sessions/$' $W/ssh.log"
  : >"$W/ssh.log"; cs A push >/dev/null 2>&1
  check "second run: not even a listing" "! grep -q -- '--sender' $W/ssh.log"
}
case_refused() { # open here and diverged from the hub: compared once, not at every turn
  local u; old_copy; echo '* ^lease.acquire mute' >"$W/fault"; CLAUDE_TURNS=4 cs A wrap -r "$u" 2>/dev/null; settle
  check "refused: one transfer while open, one at the end" "[ \$(grep -c -- '--sender.-logD.*files-from' $W/ssh.log) -le 2 ]"
}
case_shutdownsettle() { # one that has to be compared first must not cost the others their time
  old_copy; local a=$u i us=(); lease "$a" A held; for i in 1 2 3 4; do u=$(uuid); us+=("$u"); turns A "$u" one; lease "$u" A held; done
  echo stopping >"$W/systemd-state"; echo '* --sender.-logD.*files-from hang 30' >"$W/fault"
  local ps=(); for u in "$a" "${us[@]}"; do cs A bg-end "$(local_ A "$u")" "$W/A" & ps+=($!); done; wait "${ps[@]}"
  local n=0; for u in "${us[@]}"; do lease_is "$u" 'A released' && n=$((n + 1)); done
  check "shutdown: the others are released ($n of 4)" "[ $n = 4 ]"
}
case_outlive() { # a fetch must not go on after wrap gave up on it: claude has the transcript open by then
  local u; old_copy; turns B "$u" five; to_hub B "$u"; mkdir -p "$W/A/.local/state/claude-sync"
  flock "$W/A/.local/state/claude-sync/lock" sleep 44 & local holder=$!; sleep 0.2; echo '* --sender.-logD.*files-from wait 25' >"$W/fault"
  cs A wrap -r "$u" 2>/dev/null; cp "$(local_ A "$u")" "$W/then"; sleep 15; wait "$holder"
  check "outlive: the transcript does not change after claude started" "cmp -s $W/then $(local_ A "$u")"
}
case_restore() { # boot: ten panes, ten claude --resume
  local fault us i u p t0 took
  for fault in '' '* . down' '* . wait 1'; do
    reset; us=()
    for i in $(seq 10); do u=$(uuid); us+=("$u"); turns A "$u" one; lease "$u" A held; done
    cs A push >/dev/null 2>&1; for u in "${us[@]}"; do lease "$u" A released; done
    : >"$W/ssh.log"; echo "$fault" >"$W/fault"; echo 0 >"$W/A/.local/state/claude-sync/last-ok"
    t0=$(date +%s); local -a ps=(); for u in "${us[@]}"; do cs A wrap --resume "$u" 2>/dev/null & ps+=($!); sleep 0.2; done; wait "${ps[@]}"; took=$(($(date +%s) - t0))
    check "restore, hub '${fault:-ok}': ten claudes (${took}s)" "[ \$(sort -u $W/A/started | wc -l) = 10 ] && [ $took -le 25 ]"
    [ "$fault" != '* . down' ] || check "restore, no hub: the ten do not each try a pull" "[ \$(grep -c ' ping' $W/ssh.log) -le 3 ]"
    check "restore, hub '${fault:-ok}': no fork, no transfer of a transcript" "! grep -q fork $W/A/started && ! grep -q -- '--sender.-logD.*files-from' $W/ssh.log"
  done
}
case_unknown() { # closed on B a moment ago, never seen here, and the last pull is fresh
  reset; local u; u=$(uuid); turns B "$u" one; to_hub B "$u"; mkdir -p "$W/A/.local/state/claude-sync"; date +%s >"$W/A/.local/state/claude-sync/last-ok"
  cs A wrap -r "$u" 2>/dev/null
  check "unknown here: brought before claude starts" "cmp -s $(local_ B "$u") $(local_ A "$u")"
}
case_stdin() { # a prompt on stdin is claude's
  reset; local u; u=$(uuid); turns A "$u" one; to_hub A "$u"
  sed -i '2i cat >"$HOME/prompt"' "$TOP/real/claude"
  echo "the prompt" | cs A wrap -p -r "$u" 2>/dev/null; sed -i '2d' "$TOP/real/claude"
  check "stdin reaches claude" "grep -qx 'the prompt' $W/A/prompt"
}
case_audit() {
  reset; cs A help >/dev/null; printf '%s\n' "$(date +%s) fork x reason=explicit" "$(date +%s) fork y reason=explicit" "$(date +%s) diverged z reason=stale: kept" "$(date +%s) lease q left to its TTL" "5 fork old reason=stale" >"$W/A/.local/state/claude-sync/events"
  check "audit counts by reason, and only these days" "[ \"\$(cs A audit | tail -n +2 | sed 's/^ *//' | tr '\n' ';')\" = '1 diverged reason=stale;1 lease left to its TTL;2 fork reason=explicit;' ]"
}

all="664 664busy 665 665short 665dir 667 666 d33 push live busy pullkilled reopened restore unknown stdin audit waiting slowexit twopanes twopanes2 stuck ctrlc kept retry firstrun refused shutdownsettle"
[ -n "${CLAUDE_SYNC_SLOW:-}" ] && all="$all d33lock outlive late" # a minute each
for c in ${*:-$all}; do "case_$c"; done
settle
echo "$passes passed, $fails failed"
[ "$fails" = 0 ]
