#!/usr/bin/env bash
# Tests of scripts/nix-farm.sh against a fake machine: a bare origin repo in a temp dir, and nix, runuser, systemctl,
# chown, git-crypt, df, sleep, infra-notify as scripts over files there. Each case starts from a fresh farm + origin.
#   commit     the bot's lock commit is built like any head: per-profile status carries its rev and lock (AINF-637:
#              it was marked built by hand and every node waited for the farm, then skipped)
#   observe    FARM_COMMIT=0 commits nothing, restores the lock, publishes the candidate (id, base, saved lock)
#   manual     AINF-637 `candidate` (nix-farm-candidate-now, lock-rollout): never commits even with FARM_COMMIT=1, inputs
#              from FARM_CANDIDATE_INPUTS, exit code in FARM_RC_FILE (0 green, 3 lock unchanged, 1 red, 75 busy), no
#              Telegram on green or unchanged, `candidate-lock` prints the saved lock
#   stale      a failed profile blocks the commit; an older candidate's green files do not survive into this one
#   rebase     main moves during the build: the push is rebased and the tree that was pushed is the one built
#   human      a human changes flake.lock (or flake.nix) on main during the build: the bot aborts, main is the human's
#   force      main is rewritten (force push) during the build: the bot aborts and the removed commit stays removed
#   broken     the pushed (rebased) tree fails for a profile: no "all profiles ok", exit 1
#   lock       the flock serialises poll and weekly (poll skips, weekly gives up after FARM_LOCK_WAIT); a child that
#              outlives the run does not keep the lock; a lock file that cannot be opened is an error, not "busy"
#   guard      a disk guard refusing the build of the pushed commit does not fail the run; the poll builds it
#   dirty      a candidate lock left in the checkout by a killed weekly is not built into main's status
#   prune      the current candidate's roots survive KEEP pushes, an older candidate's roots go
#   concurrent the collector and builds write index.json / rollout.json at once: every read parses, no tmp left (unique
#              mkstemp tmp + rename for every writer)
#   rollout    AINF-637 record: bootstrap "done"; a human lock commit opens a record (prev lock saved, rings pending,
#              first_seen); n/a when a ring's toplevel did not move with the lock; the collector reads Prometheus phases
#              only for the record's lock and ts >= first_seen, latest series per ring, forward-only; a failed ring is
#              "would revert" (main untouched); done when every ring is confirmed/n/a; same-lock commits keep the record;
#              the weekly commit opens a "weekly" record; the collector never needs the checkout, RUNS while the farm
#              lock is held (own rollout lock, phase-6 audit) and skips only while another rollout writer holds that one;
#              it republishes a missing /run index (reboot), with or without a record; no rings = inert; bootstrap "done" only when the status files already name main's lock;
#              only FARM_ROLLOUT_GATE_RINGS decide "done"; a sample up to 600 s before first_seen counts (two clocks);
#              a corrupt record is logged and left alone, exit 0, one Telegram line per corrupt spell
#   informational  AINF-701: after done the non-gate rings already in the record keep moving (same lock/first_seen/
#              forward-only/n/a rules, failed recorded only: no would_revert, revert, stalled or Telegram); gate rings and
#              state never move; written + one log line only on a change, silent otherwise (no query without such a ring);
#              a bootstrap record (rings {}) and a ring missing from the record stay as they are; audit F1: a ring entry
#              {} or with a non-str phase is pending, no crash; F2: record values with "\nNOTIFY:" print as "?", send nothing
#   revert     AINF-637 phase 7 (FARM_REVERT=1): a failed gate ring of the bot's weekly lock → one lock-only commit on main
#              putting the previous lock back (on top of any human commit since), record mode revert/done, one Telegram
#              line, the lock listed as reverted and never committed again by weekly; never twice; refused (one line, final)
#              for a human lock, a main lock a human moved, a later human lock commit, a lock-rollout candidate's lock, a
#              missing prev.lock; a rejected push is retried within the run, then every FARM_REVERT_RETRY_SECS, one line on
#              the first failure and one on giving up; off = recorded only. Audit fixes: a hostile ring name in the record
#              runs nothing and is copied literally; a push that landed but answered with an error, or a record rewrite that
#              failed, is recognised on main (no second commit, record + `reverted` written); rings failing later join
#              would_revert (first ts kept); informational rings alone are not final (one line, a later gate ring reverts)
#   manual     AINF-705 `rollout revert LOCK`: only the record's lock named by >= 8 hex digits, revert flag and ring phases
#              ignored, a human's lock too; same commit subject (the poll recognises it after a lost record rewrite), record,
#              `reverted` and one Telegram line; refused (exit 1, nothing pushed) for a revert record, a moved main lock, a
#              later lock commit, a reverted or missing previous lock; 75 when the rollout lock stays held; a human record
#              whose commit is the built head (lock commit then another commit, or a merge) still reverts (audit)
#   forged     AINF-706: a phase sample counts for ring P only from P's own scrape (instance + job, FARM_ROLLOUT_INSTANCES):
#              confirmed/failed from another host or another job are ignored, the real ones still count, an unmapped ring
#              never counts, the stall line's cooldown comes only from the ring's own host
#   alerts     rolling past FARM_ROLLOUT_STALL_HOURS: "stalled" in the record and the index (missing rings, cooldown from
#              Prometheus) always, logged once per record; one Telegram line with FARM_ROLLOUT_ALERTS=1; a line when done
# Not covered: Gitea's server-side protection (a bare repo accepts anything), real nix evaluation and builds, the
# systemd units (timers, restartIfChanged), git-crypt, the io-pressure guard under real load.
# Usage: scripts/tests/nix-farm-test.sh   (exit 0 = all pass; BODY=path tests another body)
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
body=${BODY:-$here/scripts/nix-farm.sh}
W=$(mktemp -d)
export W
trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; echo "       last run: $(tail -3 "$W/out" 2>/dev/null | tr '\n' '|' | cut -c1-300)"; fi; }
fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$W/bin/$1"; chmod +x "$W/bin/$1"; }
REAL_PATH=$PATH

setup() { # fresh fake machine
    rm -rf "${W:?}"/*; mkdir -p "$W/bin" "$W/prom" "$W/farm" "$W/run"
    export FARM_ROLLOUT_STALL_HOURS=48   # the tests age records by 49 h; the default (54) is checked below
    export FARM_ROLLOUT_INSTANCES="P1=n1 P2=n2 P3=n3"   # AINF-706: ring → its own scrape (prom() labels P<k> as n<k>/n<k>_node)
    unset FARM_ROLLOUT_RINGS FARM_PROM_API FARM_ROLLOUT_GATE_RINGS FARM_REVERT FARM_ROLLOUT_ALERTS FARM_REVERT_RETRY_SECS FARM_REVERT_MAX_TRIES
    fake runuser 'shift 3; exec "$@"'
    fake systemctl 'exit 3'
    fake chown 'exit 0'
    fake git-crypt 'exit 0'
    fake sleep 'exit 0'
    fake df 'printf "Avail\n%sG\n" "$(cat "$W/df_free" 2>/dev/null || echo 500)"'
    fake infra-notify 'echo "$*" >>"$W/notify"'
    fake nix 'case "$1 ${2:-}" in
  "flake update") echo "$*" >>"$W/update_args"; src=""; while [ $# -gt 0 ]; do [ "$1" = --flake ] && src=$2; shift; done
    echo "lock $(cat "$W/next_lock")" >"$src/flake.lock"; exit 0 ;;
  "flake metadata") echo "{\"path\":\"\"}"; exit 0 ;;
  "store delete") n=$(cat "$W/del_fail" 2>/dev/null || echo 0)
    if [ "$n" -gt 0 ]; then echo $((n-1)) >"$W/del_fail"; exit 1; fi
    case "${3:-}" in "$W"/nixstore/*) rm -rf "$3" ;; esac; exit 0 ;;
  "path-info "*) exit 0 ;;
esac
if [ "$1" = build ]; then
  link=""; inst=""
  while [ $# -gt 0 ]; do case "$1" in --out-link) link=$2; shift ;; *"#nixosConfigurations."*) inst=$1 ;; esac; shift; done
  src=${inst%%#*}; p=${inst#*#nixosConfigurations.}; p=${p%%.*}
  lock=$(git -C "$src" hash-object flake.lock)
  echo "$p $(git -C "$src" rev-parse HEAD) $lock $(basename "$link")" >>"$W/builds"
  if [ -x "$W/on_build" ]; then "$W/on_build" "$p" "$(basename "$link")"; fi
  grep -qx "$p" "$W/fail_profiles" 2>/dev/null && exit 1
  out="$W/store/$p-${lock:0:8}"; grep -qx "$p" "$W/same_out" 2>/dev/null && out="$W/store/$p-fixed"; mkdir -p "$out"; ln -sfn "$out" "$link"; echo "$out"; exit 0
fi
exit 0'
    echo "full avg10=0.00 avg60=0.00 avg300=0.00 total=0" >"$W/psi"
    git init -q -b main "$W/seed"
    ( cd "$W/seed" && git config user.email t@t && git config user.name seed && echo "lock v1" >flake.lock && echo "{}" >flake.nix && echo a >a.txt && git add . && git commit -qm base )
    git clone -q --bare "$W/seed" "$W/origin.git"
    git config --file "$W/gitconfig" user.useConfigOnly true   # no identity: a farm commit/rebase without -c user.* fails here
    export PATH="$W/bin:$REAL_PATH" FARM_HOME="$W/farm" FARM_USER="$(id -un)" FARM_REPO="$W/origin.git" FARM_BRANCH=main \
        FARM_PROFILES="P1 P2" FARM_PROM_DIR="$W/prom" FARM_UPDATE_INPUTS=nixpkgs FARM_MIN_FREE_GB=50 FARM_GITCRYPT_KEY=/dev/null \
        FARM_NOTIFY="$W/bin/infra-notify" FARM_RUN_DIR="$W/run" FARM_IO_PSI="$W/psi" FARM_LOCK_WAIT=1 FARM_KEEP_REVS=3 \
        FARM_LOCK_FILE="$W/farm.lock" FARM_STORE_DIR="$W/nixstore" \
        FARM_COMMIT=0 GIT_CONFIG_GLOBAL="$W/gitconfig"
}
run() { bash "$body" "$@" >"$W/out" 2>&1; echo $?; }
idx() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2]))' "$W/farm/status/index.json" "$1" 2>&1 | tail -1; }
origin() { git -C "$W/origin.git" "$@"; }
push_human() { # $1 = file  $2 = content: a human commit straight on origin main
    rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && ( cd "$W/h" && git config user.email h@h && git config user.name human && echo "$2" >"$1" && git add "$1" && git commit -qm "human: $1" && git push -q origin main ); }
nbuilds() { wc -l <"$W/builds" 2>/dev/null || echo 0; }

echo "== commit: the bot's commit is deployable"
setup
ok "poll exit" "$(run poll)" 0
H0=$(origin rev-parse main)
ok "status rev = head" "$(idx 'd["profiles"]["P1"]["rev"]')" "$H0"
n=$(nbuilds); run poll >/dev/null
ok "a built head is not rebuilt" "$(nbuilds)" "$n"
echo v2 >"$W/next_lock"
ok "weekly exit" "$(FARM_COMMIT=1 run weekly)" 0
H1=$(origin rev-parse main); L2=$(origin rev-parse "$H1:flake.lock")
ok "main moved by exactly one commit" "$(origin rev-list --count "$H0..$H1")" 1
ok "only flake.lock changed" "$(origin diff --name-only "$H0" "$H1" | tr '\n' ' ')" "flake.lock "
ok "P1 rev = committed head (no poll needed)" "$(idx 'd["profiles"]["P1"]["rev"]')" "$H1"
ok "P1 lock_sha = committed lock" "$(idx 'd["profiles"]["P1"]["lock_sha"]')" "$L2"
ok "P2 rev = committed head" "$(idx 'd["profiles"]["P2"]["rev"]')" "$H1"
ok "last_rev = committed head" "$(idx 'd["last_rev"]')" "$H1"
ok "root of the committed head exists" "$([ -L "$W/farm/gcroots/P1/${H1:0:8}" ] && echo yes || echo no)" yes
ok "one Telegram line: committed" "$(grep -c 'committed' "$W/notify")" 1
n=$(nbuilds); run poll >/dev/null
ok "the committed head is not rebuilt by the poll" "$(nbuilds)" "$n"
ok "checkout left clean" "$(git -C "$W/farm/src" status --porcelain | wc -l)" 0

echo "== observe: FARM_COMMIT=0"
setup; run poll >/dev/null; H0=$(origin rev-parse main); echo v2 >"$W/next_lock"
ok "weekly exit" "$(run weekly)" 0
ok "main unchanged" "$(origin rev-parse main)" "$H0"
ok "worktree lock restored" "$(cat "$W/farm/src/flake.lock")" "lock v1"
ok "candidate lock saved" "$(cat "$W/farm/status/candidate/flake.lock")" "lock v2"
CID=$(idx 'd["candidate_meta"]["id"]')
ok "candidate id set" "$([ -n "$CID" ] && [ "$CID" != None ] && echo yes || echo no)" yes
ok "candidate base = main head" "$(idx 'd["candidate_meta"]["base"]')" "$H0"
ok "P1 candidate carries the id" "$(idx 'd["candidate"]["P1"]["cand"]')" "$CID"
ok "P1 candidate lock_sha = saved lock" "$(idx 'd["candidate"]["P1"]["lock_sha"]')" "$(git hash-object "$W/farm/status/candidate/flake.lock")"
ok "profiles still show the committed head" "$(idx 'd["profiles"]["P1"]["rev"]')" "$H0"
ok "candidate root named by id" "$([ -L "$W/farm/gcroots/P1/cand-$CID" ] && echo yes || echo no)" yes

echo "== manual: nix-farm candidate (lock-rollout)"
setup; run poll >/dev/null; H0=$(origin rev-parse main); echo v2 >"$W/next_lock"
ok "candidate exit 0" "$(FARM_COMMIT=1 FARM_CANDIDATE_INPUTS="nixpkgs stylix" FARM_RC_FILE="$W/rc" run candidate)" 0
ok "rc file 0" "$(cat "$W/rc")" 0
ok "never committed, even with FARM_COMMIT=1" "$(origin rev-parse main)" "$H0"
ok "inputs from FARM_CANDIDATE_INPUTS" "$(grep -c -- ' nixpkgs stylix$' "$W/update_args")" 1
ok "candidate lock saved" "$(cat "$W/farm/status/candidate/flake.lock")" "lock v2"
ok "meta: source manual, inputs requested and bumped" "$(idx '(d["candidate_meta"]["source"],d["candidate_meta"]["requested"],d["candidate_meta"]["inputs"])')" "('manual', 'nixpkgs stylix', 'nixpkgs stylix')"
ok "candidate-lock prints it" "$(bash "$body" candidate-lock 2>&1)" "lock v2"
ok "candidate published with its id" "$(idx 'd["candidate"]["P1"]["cand"]==d["candidate_meta"]["id"] and d["candidate"]["P1"]["status"]')" ok
ok "no Telegram on green" "$(cat "$W/notify" 2>/dev/null | wc -l)" 0
ok "worktree lock restored" "$(cat "$W/farm/src/flake.lock")" "lock v1"
echo v1 >"$W/next_lock"
ok "lock unchanged: exit 3" "$(FARM_RC_FILE="$W/rc" run candidate)|$(cat "$W/rc")" "3|3"
ok "unchanged: no Telegram" "$(cat "$W/notify" 2>/dev/null | wc -l)" 0
echo v3 >"$W/next_lock"; echo P2 >"$W/fail_profiles"
ok "red: exit 1, rc file 1" "$(FARM_RC_FILE="$W/rc" run candidate)|$(cat "$W/rc")" "1|1"
ok "red: one Telegram line, labelled manual" "$(grep -c 'nix-farm candidate (manual).*NOT committed' "$W/notify")" 1
rm -f "$W/fail_profiles"
# shellcheck disable=SC2097,SC2098 # the outer PATH is the real one on purpose (flock), the inner one the fakes'
PATH=$REAL_PATH flock "$W/farm.lock" -c "PATH='$PATH' FARM_RC_FILE='$W/rc' bash '$body' candidate >'$W/out' 2>&1; echo \$? >'$W/rc2'"
ok "busy: exit 75, rc file 75" "$(cat "$W/rc2")|$(cat "$W/rc")" "75|75"
echo v4 >"$W/next_lock"; run weekly >/dev/null
ok "a weekly candidate says so in meta (requested empty)" "$(idx '(d["candidate_meta"]["source"],d["candidate_meta"]["requested"],d["candidate_meta"]["inputs"])')" "('weekly', '', 'nixpkgs')"
ok "weekly without FARM_CANDIDATE_INPUTS still uses FARM_UPDATE_INPUTS" "$(FARM_CANDIDATE_INPUTS="x" run weekly >/dev/null; tail -1 "$W/update_args" | grep -c -- ' nixpkgs$')" 1

echo "== stale: a failed profile blocks the commit, old candidate files do not leak"
setup; run poll >/dev/null; H0=$(origin rev-parse main)
echo v2 >"$W/next_lock"; run weekly >/dev/null; OLD=$(idx 'd["candidate_meta"]["id"]')
echo v3 >"$W/next_lock"; echo P2 >"$W/fail_profiles"
ok "weekly exit 1" "$(FARM_COMMIT=1 run weekly)" 1
NEW=$(idx 'd["candidate_meta"]["id"]')
ok "new candidate id" "$([ "$NEW" != "$OLD" ] && echo yes || echo no)" yes
ok "main unchanged" "$(origin rev-parse main)" "$H0"
ok "P2 failed with this id" "$(idx '(d["candidate"]["P2"]["status"], d["candidate"]["P2"]["cand"])')" "('failed', '$NEW')"
ok "P2 failed entry names the lock" "$(idx 'bool(d["candidate"]["P2"]["lock_sha"])')" True
ok "P1 ok with this id (not last week's file)" "$(idx 'd["candidate"]["P1"]["cand"]')" "$NEW"
ok "Telegram: not committed" "$(grep -c 'NOT committed' "$W/notify")" 1
ok "worktree lock restored" "$(cat "$W/farm/src/flake.lock")" "lock v1"

echo "== rebase: main moves during the build"
setup; run poll >/dev/null; echo v2 >"$W/next_lock"
printf '#!/usr/bin/env bash\ncase "$2" in cand-*) [ -e "$W/pushed" ] || { touch "$W/pushed"; rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && cd "$W/h" && git config user.email h@h && git config user.name human && echo b >a.txt && git commit -qam "human: a.txt" && git push -q origin main; } ;; esac\n' >"$W/on_build"; chmod +x "$W/on_build"
ok "weekly exit" "$(FARM_COMMIT=1 run weekly)" 0
H1=$(origin rev-parse main)
ok "main = human commit + one lock commit on top" "$(origin log --format=%s -1 main~1)|$(origin diff --name-only main~1 main | tr '\n' ' ')" "human: a.txt|flake.lock "
ok "pushed tree has the human change" "$(origin show "$H1:a.txt")" b
ok "pushed tree has the new lock" "$(origin show "$H1:flake.lock")" "lock v2"
ok "the pushed tree is what the status describes" "$(idx 'd["profiles"]["P1"]["rev"]')" "$H1"
ok "it was really built (a build at that rev)" "$(grep -c "^P1 $H1 " "$W/builds")" 1

echo "== human: flake.lock changed on main during the build"
setup; run poll >/dev/null; echo v2 >"$W/next_lock"
printf '#!/usr/bin/env bash\ncase "$2" in cand-*) [ -e "$W/pushed" ] || { touch "$W/pushed"; rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && cd "$W/h" && git config user.email h@h && git config user.name human && echo "lock human" >flake.lock && git commit -qam "human: lock" && git push -q origin main; } ;; esac\n' >"$W/on_build"; chmod +x "$W/on_build"
ok "weekly exit 1" "$(FARM_COMMIT=1 run weekly)" 1
ok "main keeps the human lock" "$(origin show main:flake.lock)" "lock human"
ok "Telegram: human wins" "$(grep -c 'human wins' "$W/notify")" 1
ok "checkout left clean" "$(git -C "$W/farm/src" status --porcelain | wc -l)" 0

setup; run poll >/dev/null; echo v2 >"$W/next_lock"
printf '#!/usr/bin/env bash\ncase "$2" in cand-*) [ -e "$W/pushed" ] || { touch "$W/pushed"; rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && cd "$W/h" && git config user.email h@h && git config user.name human && echo "{ inputs = 1; }" >flake.nix && git commit -qam "human: flake.nix" && git push -q origin main; } ;; esac\n' >"$W/on_build"; chmod +x "$W/on_build"
ok "weekly exit 1 (flake.nix moved)" "$(FARM_COMMIT=1 run weekly)" 1
ok "main keeps the old lock" "$(origin show main:flake.lock)" "lock v1"
ok "main head is the human commit" "$(origin log --format=%s -1 main)" "human: flake.nix"

echo "== force: main rewritten during the build"
setup; push_human secret.txt s3cret; run poll >/dev/null; echo v2 >"$W/next_lock"
printf '#!/usr/bin/env bash\ncase "$2" in cand-*) [ -e "$W/pushed" ] || { touch "$W/pushed"; rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && cd "$W/h" && git config user.email h@h && git config user.name human && git reset -q --hard HEAD~1 && echo r >a.txt && git commit -qam "human: rewritten" && git push -q -f origin main; } ;; esac\n' >"$W/on_build"; chmod +x "$W/on_build"
ok "weekly exit 1" "$(FARM_COMMIT=1 run weekly)" 1
ok "the removed commit stays removed" "$(origin log --format=%s main | grep -c 'secret.txt')" 0
ok "main head is the rewrite" "$(origin log --format=%s -1 main)" "human: rewritten"
ok "Telegram: rewritten" "$(grep -c 'main was rewritten' "$W/notify")" 1

echo "== broken: the pushed tree fails for a profile"
setup; run poll >/dev/null; echo v2 >"$W/next_lock"
printf '#!/usr/bin/env bash\ncase "$2" in cand-*) [ -e "$W/pushed" ] || { touch "$W/pushed"; rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && cd "$W/h" && git config user.email h@h && git config user.name human && echo b >a.txt && git commit -qam "human: a.txt" && git push -q origin main; } ;; *) [ -e "$W/pushed" ] && echo P2 >"$W/fail_profiles" ;; esac\nexit 0\n' >"$W/on_build"; chmod +x "$W/on_build"
ok "weekly exit 1" "$(FARM_COMMIT=1 run weekly)" 1
H1=$(origin rev-parse main)
ok "lock is on main" "$(origin show "$H1:flake.lock")" "lock v2"
ok "P2 failed at the pushed head" "$(idx '(d["profiles"]["P2"]["status"], d["profiles"]["P2"]["rev"])')" "('failed', '$H1')"
ok "no 'all profiles ok' line" "$(grep -c 'all profiles ok' "$W/notify")" 0
ok "Telegram: failed on the pushed tree" "$(grep -c 'FAILED on the pushed tree' "$W/notify")" 1
ok "last_rev not advanced" "$([ "$(idx 'd["last_rev"]')" != "$H1" ] && echo yes || echo no)" yes

echo "== lock: one run at a time"
setup; run poll >/dev/null; push_human a.txt c; n=$(nbuilds)
PATH=$REAL_PATH flock "$W/farm.lock" -c "PATH='$PATH' bash '$body' poll >'$W/out' 2>&1; echo \$? >'$W/rc'"
ok "poll exit 0 while the lock is held" "$(cat "$W/rc")" 0
ok "poll built nothing" "$(nbuilds)" "$n"
ok "poll said why" "$(grep -c 'poll skipped' "$W/out")" 1
echo v2 >"$W/next_lock"
PATH=$REAL_PATH flock "$W/farm.lock" -c "PATH='$PATH' FARM_COMMIT=1 bash '$body' weekly >'$W/out' 2>&1; echo \$? >'$W/rc'"
ok "weekly gives up after FARM_LOCK_WAIT" "$(cat "$W/rc")" 1
ok "weekly touched nothing" "$(nbuilds)" "$n"
ok "Telegram: no candidate" "$(grep -c 'no candidate this week' "$W/notify")" 1
ok "poll builds once the lock is free" "$(run poll; nbuilds)" "0
$((n+2))"
# a child that outlives the run (git gc --auto detaches itself) must not keep the lock
REAL_SLEEP=$(PATH=$REAL_PATH command -v sleep)
printf '#!/usr/bin/env bash\n( "%s" 20 >/dev/null 2>&1 </dev/null & echo $! >>"$W/sleepers" )\nexit 0\n' "$REAL_SLEEP" >"$W/on_build"; chmod +x "$W/on_build"
push_human a.txt d; ok "poll exit" "$(run poll)" 0
ok "lock free after the run although a child is still alive" "$(PATH=$REAL_PATH flock -n "$W/farm.lock" true && echo free || echo held)" free
xargs -r kill <"$W/sleepers" 2>/dev/null; rm -f "$W/on_build"
push_human a.txt e; n=$(nbuilds)
ok "an unopenable lock file is an error" "$(FARM_LOCK_FILE=/nonexistent-dir/farm.lock run poll)" 1
ok "and it says so, not 'busy'" "$(grep -c 'cannot open the farm lock' "$W/out")|$(grep -c 'poll skipped' "$W/out")" "1|0"
ok "nothing was built without the lock" "$(nbuilds)" "$n"
ok "a missing run dir is not an error" "$(FARM_RUN_DIR="$W/nope" run poll)" 0
ok "the index was still written" "$(idx 'd["profiles"]["P1"]["status"]')" ok

echo "== guard: the build of the pushed commit is refused"
setup; run poll >/dev/null; echo v2 >"$W/next_lock"
printf '#!/usr/bin/env bash\n[ "$1" = P2 ] && case "$2" in cand-*) echo 1 >"$W/df_free" ;; esac\nexit 0\n' >"$W/on_build"; chmod +x "$W/on_build"
ok "weekly exit 0" "$(FARM_COMMIT=1 run weekly)" 0
H1=$(origin rev-parse main)
ok "lock committed" "$(origin show "$H1:flake.lock")" "lock v2"
ok "status not advanced by hand" "$([ "$(idx 'd["profiles"]["P1"]["rev"]')" != "$H1" ] && echo yes || echo no)" yes
ok "Telegram says the build is pending" "$(grep -c 'refused by the disk/io guard or a failed fetch' "$W/notify")|$(grep -c 'Nodes deploy from the cache' "$W/notify")" "1|0"
rm -f "$W/df_free" "$W/on_build"
ok "poll exit" "$(run poll)" 0
ok "the poll builds the committed head" "$(idx 'd["profiles"]["P1"]["rev"]')" "$H1"

echo "== dirty: leftovers of a killed weekly"
setup; run poll >/dev/null
echo "lock leftover" >"$W/farm/src/flake.lock"   # what a weekly killed mid-build leaves behind
push_human a.txt z
ok "poll exit" "$(run poll)" 0
H1=$(origin rev-parse main)
ok "status rev = head" "$(idx 'd["profiles"]["P1"]["rev"]')" "$H1"
ok "status lock = the committed lock, not the leftover" "$(idx 'd["profiles"]["P1"]["lock_sha"]')" "$(origin rev-parse "$H1:flake.lock")"
ok "checkout clean" "$(git -C "$W/farm/src" status --porcelain | wc -l)" 0
echo "lock leftover" >"$W/farm/src/flake.lock"; echo v2 >"$W/next_lock"
ok "weekly starts from a clean tree too" "$(run weekly)" 0
ok "candidate lock is the bumped one" "$(cat "$W/farm/status/candidate/flake.lock")" "lock v2"

echo "== prune: candidate roots"
setup; run poll >/dev/null; echo v2 >"$W/next_lock"; run weekly >/dev/null; C1=$(idx 'd["candidate_meta"]["id"]')
for i in 1 2 3 4; do push_human a.txt "c$i"; run poll >/dev/null; done
ok "KEEP head roots kept" "$(find "$W/farm/gcroots/P1" -type l ! -name 'cand-*' | wc -l)" 3
ok "current candidate root survives 4 pushes" "$([ -L "$W/farm/gcroots/P1/cand-$C1" ] && echo yes || echo no)" yes
echo v3 >"$W/next_lock"; run weekly >/dev/null; C2=$(idx 'd["candidate_meta"]["id"]')
ok "older candidate root removed" "$([ -e "$W/farm/gcroots/P1/cand-$C1" ] && echo yes || echo no)" no
ok "new candidate root present" "$([ -L "$W/farm/gcroots/P1/cand-$C2" ] && echo yes || echo no)" yes
FARM_CAND_KEEP_HOURS=0 run prune >/dev/null
ok "an expired candidate root is removed" "$([ -e "$W/farm/gcroots/P1/cand-$C2" ] && echo yes || echo no)" no

echo "== unreachable: origin refuses ls-remote"
setup; run poll >/dev/null; n=$(nbuilds)
ok "poll exit 0 with origin gone" "$(FARM_REPO="$W/nope.git" run poll)" 0
ok "it says so" "$(grep -c 'origin unreachable' "$W/out")" 1
ok "nothing built" "$(nbuilds)" "$n"
ok "no Telegram for a short outage" "$(grep -c unreachable "$W/notify" 2>/dev/null || echo 0)" 0
echo $(( $(date +%s) - 3600 )) >"$W/farm/status/unreachable_since"
ok "a long outage fails the unit" "$(FARM_REPO="$W/nope.git" run poll)" 1
ok "one Telegram line" "$(grep -c 'unreachable for' "$W/notify")" 1
FARM_REPO="$W/nope.git" run poll >/dev/null
ok "only one line while it lasts" "$(grep -c 'unreachable for' "$W/notify")" 1
ok "back: exit 0 and the state is cleared" "$(run poll)|$(ls "$W/farm/status" | grep -c unreachable)" "0|0"

echo "== status: the CLI prints one line per profile"
setup; run poll >/dev/null
ok "status exit" "$(run status)" 0
ok "status lines" "$(grep -cE '^P[12] +ok +[0-9a-f]{8} ' "$W/out")" 2

echo "== rollout: the lock rollout record (AINF-637 phase 3)"
rec() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(eval(sys.argv[2]))' "$W/farm/status/rollout/rollout.json" "$1" 2>&1 | tail -1; }
prom() { # $@ = "profile lock phase ts [instance[/job]]" series → a saved Prometheus query response; the scrape labels default
    # to the ring's own (P<k> → instance n<k>, job n<k>_node, FARM_ROLLOUT_INSTANCES); a 5th field = scraped elsewhere
    python3 -c 'import json,sys
def lab(a):
    i=a[4] if len(a)>4 else "n"+a[0][1:]; i,_,j=i.partition("/")
    return {"__name__":"nixos_autodeploy_lock_phase","profile":a[0],"lock":a[1],"phase":a[2],"instance":i,"job":j or i+"_node"}
print(json.dumps({"status":"success","data":{"resultType":"vector","result":[{"metric":lab(a.split()),"value":[0,a.split()[3]]} for a in sys.argv[1:]]}}))' "$@" >"$W/promq.json"; }
setup; run poll >/dev/null
ok "no rings: no record (inert)" "$([ -e "$W/farm/status/rollout/rollout.json" ] && echo yes || echo no)" no
ok "no rings: collector does nothing" "$(run rollout)|$(grep -c 'no rollout record' "$W/out")" "0|1"
setup; export FARM_ROLLOUT_RINGS="P1 P2"; run poll >/dev/null; L1=$(origin rev-parse main:flake.lock)
ok "no status files yet: the first lock is unproven, rolling" "$(rec '(d["state"],d["lock_sha"])')" "('rolling', '$L1')"
setup; run poll >/dev/null; push_human flake.lock "lock h0"; export FARM_ROLLOUT_RINGS="P1 P2"; run poll >/dev/null
ok "first record on a lock commit: rolling, prev = the status files' lock" "$(rec '(d["state"],d["prev_lock_sha"])')|$(cat "$W/farm/status/rollout/prev.lock" 2>/dev/null)" "('rolling', '$L1')|lock v1"
setup; echo P1 >"$W/same_out"; run poll >/dev/null   # built (and deployed) before the record existed
export FARM_ROLLOUT_RINGS="P1 P2 P3" FARM_PROM_API="file:$W/promq.json"; push_human a.txt pre
ok "poll exit" "$(run poll)" 0
L1=$(origin rev-parse main:flake.lock)
ok "bootstrap record: done when the status files already name main's lock" "$(rec '(d["state"],d["lock_sha"],d["mode"])')" "('done', '$L1', 'human')"
ok "bootstrap gate view in the index" "$(idx 'd["rollout"]["state"]')" "done"
T0=$(date +%s); push_human flake.lock "lock h1"; ok "poll exit" "$(run poll)" 0
L2=$(origin rev-parse main:flake.lock); H2=$(origin rev-parse main)
ok "human lock commit opens a record" "$(rec '(d["state"],d["lock_sha"],d["mode"],d["prev_lock_sha"],d["commit"])')" "('rolling', '$L2', 'human', '$L1', '$H2')"
ok "first_seen = when the farm saw it" "$(rec "d['first_seen']>=$T0")" True
ok "rings start pending" "$(rec '[d["rings"][p]["phase"] for p in ("P1","P2","P3")]')" "['pending', 'pending', 'pending']"
ok "previous lock file saved" "$(cat "$W/farm/status/rollout/prev.lock")" "lock v1"
ok "n/a inputs recorded" "$(rec '(d["base_out"]["P1"]==d["after_out"]["P1"], d["base_out"]["P2"]==d["after_out"]["P2"], "P3" in d["after_out"])')" "(True, False, False)"
FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0   # numeric even when the record is missing (old body)
ok "collector, Prometheus down: exit 0" "$(run rollout)" 0
ok "it says so" "$(grep -c 'Prometheus query failed' "$W/out")" 1
ok "P1 n/a (toplevel unchanged), P2/P3 pending" "$(rec '[d["rings"][p]["phase"] for p in ("P1","P2","P3")]')" "['n/a', 'pending', 'pending']"
prom "P2 $L2 blocked $((FS+5))" "P2 $L2 deployed $((FS+10))" "P3 $L2 deployed $((FS-700))" "P3 $L1 confirmed $((FS+20))" "P9 $L2 deployed $((FS+5))" "P1 $L2 failed $((FS-700))"
ok "collector exit" "$(run rollout)" 0
ok "latest series wins; too old, other lock, unknown ring ignored" "$(rec '[d["rings"][p]["phase"] for p in ("P1","P2","P3")]')" "['n/a', 'deployed', 'pending']"
ok "P2 ts = the deployed sample" "$(rec 'd["rings"]["P2"]["ts"]')" "$((FS+10))"
ok "published in the index without the internals" "$(idx '(d["rollout"]["rings"]["P2"]["phase"], "base_out" in d["rollout"])')" "('deployed', False)"
prom "P2 $L2 blocked $((FS+50))"
run rollout >/dev/null
ok "forward-only: a later lower phase does not undo deployed" "$(rec 'd["rings"]["P2"]["phase"]')" deployed
prom "P1 $L2 deployed $((FS+5))" "P2 $L2 deployed $((FS+10))" "P3 $L2 failed $((FS+30))"
ok "collector exit" "$(run rollout)" 0
ok "deployed does not undo n/a; failed is recorded" "$(rec '[d["rings"][p]["phase"] for p in ("P1","P2","P3")]')" "['n/a', 'deployed', 'failed']"
ok "would revert, recorded and logged" "$(rec '(d["would_revert"]["rings"],d["would_revert"]["to"]==d["prev_lock_sha"])')|$(grep -c 'WOULD REVERT' "$W/out")" "(['P3'], True)|1"
ok "no revert: main keeps the lock, nothing sent" "$(origin show main:flake.lock)|$(cat "$W/notify" 2>/dev/null | wc -l)" "lock h1|0"
ok "still rolling" "$(rec 'd["state"]')" rolling
push_human a.txt same-lock; run poll >/dev/null
ok "a commit with the same lock keeps the record" "$(rec '(d["lock_sha"],d["first_seen"],d["commit"])')" "('$L2', $FS, '$H2')"
push_human flake.lock "lock h2"; run poll >/dev/null; L3=$(origin rev-parse main:flake.lock); FS3=$(rec 'd["first_seen"]'); [[ "$FS3" =~ ^[0-9]+$ ]] || FS3=0
ok "next lock: new record, prev = the last one" "$(rec '(d["lock_sha"],d["prev_lock_sha"],"would_revert" in d)')" "('$L3', '$L2', False)"
prom "P2 $L3 confirmed $((FS3+1))" "P3 $L3 confirmed $((FS3+2))"
run rollout >/dev/null
ok "every ring confirmed or n/a: done" "$(rec 'd["state"]')|$(grep -c "lock ${L3:0:8} done" "$W/out")" "done|1"
python3 -c 'import shutil,sys;shutil.rmtree(sys.argv[1])' "$W/farm/src"
ok "collector without the checkout" "$(run rollout)" 0
# a done record logs nothing (AINF-701): the /run index the collector republishes is the proof that it ran
rm -f "$W/run/index.json"
# shellcheck disable=SC2097,SC2098 # flock runs from the real PATH; the inner shell gets the stubbed one
PATH=$REAL_PATH flock "$W/farm.lock" -c "PATH='$PATH' bash '$body' rollout >'$W/out' 2>&1; echo \$? >'$W/rc'"
ok "collector runs while the farm lock is held (a long build)" "$(cat "$W/rc")|$(grep -c 'collection skipped' "$W/out")|$([ -s "$W/run/index.json" ] && echo ran || echo skipped)" "0|0|ran"
# shellcheck disable=SC2097,SC2098 # flock runs from the real PATH; the inner shell gets the stubbed one
PATH=$REAL_PATH flock "$W/farm-rollout.lock" -c "PATH='$PATH' bash '$body' rollout >'$W/out' 2>&1; echo \$? >'$W/rc'"
ok "collector skips while another rollout writer holds the record lock" "$(cat "$W/rc")|$(grep -c 'rollout collection skipped' "$W/out")" "0|1"
rm -f "$W/run/index.json"; run rollout >/dev/null
ok "collector republishes a missing /run index (record done)" "$([ -s "$W/run/index.json" ] && echo yes || echo no)" yes
rm -f "$W/farm/status/rollout/rollout.json" "$W/run/index.json"; run rollout >/dev/null
ok "collector republishes a missing /run index (no record)" "$([ -s "$W/run/index.json" ] && echo yes || echo no)" yes
setup; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; push_human a.txt boot; run poll >/dev/null; L1=$(origin rev-parse main:flake.lock)
echo v2 >"$W/next_lock"
ok "weekly commit exit" "$(FARM_COMMIT=1 run weekly)" 0
H1=$(origin rev-parse main); L2=$(origin rev-parse main:flake.lock)
ok "the bot's commit opens a weekly record" "$(rec '(d["mode"],d["lock_sha"],d["commit"],d["prev_lock_sha"],d["state"])')" "('weekly', '$L2', '$H1', '$L1', 'rolling')"
run poll >/dev/null
ok "the poll does not reopen it as human" "$(rec 'd["mode"]')" weekly
setup; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2 P3" FARM_ROLLOUT_GATE_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"
push_human flake.lock "lock g1"; run poll >/dev/null; L2=$(origin rev-parse main:flake.lock); FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0
prom "P1 $L2 confirmed $((FS-300))" "P2 $L2 confirmed $((FS+1))"
run rollout >/dev/null
ok "clock skew: a sample 300 s before first_seen counts" "$(rec 'd["rings"]["P1"]["phase"]')" confirmed
ok "done once the gate rings are proven; P3 recorded only" "$(rec '(d["state"],d["rings"]["P3"]["phase"],d["gate_rings"])')" "('done', 'pending', ['P1', 'P2'])"
echo "== informational: rings that do not gate keep being collected after done (AINF-701)"
RF=$W/farm/status/rollout/rollout.json; I0=$(stat -c %i "$RF")   # every write is mkstemp + rename: a new inode
ok "done, nothing new: silent, record not rewritten" "$(run rollout)|$(grep -c 'rollout:' "$W/out")|$([ "$(stat -c %i "$RF")" = "$I0" ] && echo same || echo rewritten)" "0|0|same"
prom "P1 $L2 confirmed $((FS-300))" "P2 $L2 confirmed $((FS+1))" "P3 $L2 deployed $((FS+7200))" "P3 $L1 failed $((FS+9000))" "P3 $L2 failed $((FS-700))"
ok "P3 deploys a day later: recorded, one line, state done" "$(run rollout)|$(rec '(d["rings"]["P3"],d["state"])')|$(grep -c "P3 pending -> deployed for lock ${L2:0:8} (informational" "$W/out")" "0|({'phase': 'deployed', 'ts': $((FS+7200))}, 'done')|1"
ok "published in the index" "$(idx 'd["rollout"]["rings"]["P3"]["phase"]')" deployed
I1=$(stat -c %i "$RF")
ok "the next run: silent, record not rewritten" "$(run rollout)|$(grep -c 'rollout:' "$W/out")|$([ "$(stat -c %i "$RF")" = "$I1" ] && echo same || echo rewritten)" "0|0|same"
prom "P1 $L2 confirmed $((FS-300))" "P2 $L2 confirmed $((FS+1))" "P3 $L2 blocked $((FS+8000))"
ok "forward-only after done: a later lower phase does not undo deployed" "$(run rollout)|$(rec 'd["rings"]["P3"]["phase"]')|$([ "$(stat -c %i "$RF")" = "$I1" ] && echo same || echo rewritten)" "0|deployed|same"
prom "P1 $L2 failed $((FS+9000))" "P2 $L2 confirmed $((FS+1))" "P3 $L2 failed $((FS+9000))"
ok "P3 fails after done: recorded only (no would_revert, no revert, no line sent, main untouched, state done)" \
    "$(FARM_REVERT=1 FARM_ROLLOUT_ALERTS=1 run rollout)|$(rec '(d["rings"]["P3"]["phase"],d["state"],"would_revert" in d,"revert" in d,"stalled" in d)')|$(cat "$W/notify" 2>/dev/null | wc -l)|$(origin show main:flake.lock)" \
    "0|('failed', 'done', False, False, False)|0|lock g1"
ok "a gate ring is never moved after done (P1 stays confirmed)" "$(rec 'd["rings"]["P1"]["phase"]')" confirmed
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d.pop("gate_rings");json.dump(d,open(f,"w"))' "$RF"
ok "nor when the record does not list gate_rings (the config's gate rings count)" "$(run rollout)|$(rec '(d["rings"]["P1"]["phase"],"gate_rings" in d)')" "0|('confirmed', False)"
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["gate_rings"]=["P1","P2","P3"];d["rings"]["P3"]={"phase":"pending","ts":0};json.dump(d,open(f,"w"))' "$RF"
ok "a ring the record calls a gate ring is left alone" "$(run rollout)|$(rec 'd["rings"]["P3"]["phase"]')" "0|pending"
FARM_PROM_API="file:$W/nothing" run rollout >/dev/null
ok "no informational ring to follow: no Prometheus query" "$(grep -c 'Prometheus query failed' "$W/out")" 0
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["gate_rings"]=["P1","P2"];d["rings"].pop("P3");json.dump(d,open(f,"w"))' "$RF"
ok "a ring missing from a done record is not added" "$(run rollout)|$(rec '"P3" in d["rings"]')|$(grep -c 'collector failed' "$W/out")" "0|False|0"
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["rings"]["P3"]={"phase":"pending","ts":0};json.dump(d,open(f,"w"))' "$RF"
I2=$(stat -c %i "$RF")
ok "Prometheus down after done: silent, exit 0, record not rewritten" "$(FARM_PROM_API="file:$W/nothing" run rollout)|$(grep -c 'rollout:' "$W/out")|$(rec 'd["rings"]["P3"]["phase"]')|$([ "$(stat -c %i "$RF")" = "$I2" ] && echo same || echo rewritten)" "0|0|pending|same"
setup; echo P2 >"$W/same_out"; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2" FARM_ROLLOUT_GATE_RINGS="P1" FARM_PROM_API="file:$W/promq.json"
push_human flake.lock "lock g2"; run poll >/dev/null; L2=$(origin rev-parse main:flake.lock); FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0
prom "P1 $L2 confirmed $((FS+1))"; run rollout >/dev/null
prom "P1 $L2 confirmed $((FS+1))" "P2 $L2 deployed $((FS+7200))"
ok "n/a rule after done: a deployed sample does not undo n/a (unchanged toplevel)" "$(run rollout)|$(rec '(d["state"],d["rings"]["P2"]["phase"])')" "0|('done', 'n/a')"
prom "P1 $L2 confirmed $((FS+1))" "P2 $L2 failed $((FS+7300))"
ok "failed overrides n/a after done too" "$(run rollout)|$(rec '(d["state"],d["rings"]["P2"]["phase"],"would_revert" in d)')" "0|('done', 'failed', False)"
setup; echo P1 >"$W/same_out"; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2" FARM_ROLLOUT_GATE_RINGS="P1" FARM_PROM_API="file:$W/promq.json"; push_human a.txt boot; run poll >/dev/null
LB=$(origin rev-parse main:flake.lock); prom "P2 $LB deployed $(($(date +%s)+5))"
ok "a bootstrap record (rings {}) stays as it is" "$(rec '(d["state"],d["rings"])')|$(run rollout)|$(rec 'd["rings"]')|$(grep -c 'rollout:' "$W/out")" "('done', {})|0|{}|0"
echo "== collector: a ring entry without a phase; record values that try to reach Telegram (AINF-701 audit F1, F2)"
setup; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; push_human flake.lock "lock e1"; run poll >/dev/null
RF=$W/farm/status/rollout/rollout.json; LE=$(origin rev-parse main:flake.lock); FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0
recset() { python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));S="x\nNOTIFY:<b>spoof</b>";exec(sys.argv[2]);json.dump(d,open(f,"w"))' "$RF" "$1"; }
echo '{"data":{"result":[]}}' >"$W/promq.json"; recset 'd["rings"]["P1"]={}; d["rings"]["P2"]={"phase":["x"]}'; I3=$(stat -c %i "$RF")
ok "F1: rolling record, ring entries {} / non-str phase: pending, written, no crash" "$(run rollout)|$(rec '(d["rings"]["P1"],d["rings"]["P2"]["phase"])')|$(grep -c 'collector failed' "$W/out")|$([ "$(stat -c %i "$RF")" = "$I3" ] && echo same || echo rewritten)" "0|({'phase': 'pending', 'ts': 0}, 'pending')|0|rewritten"
recset 'd["rings"]["P1"]={"phase":S,"ts":0}; d["would_revert"]={"rings":[S],"ts":1,"to":S}; d["prev_lock_sha"]=S; d["mode"]=S'; rm -f "$W/notify"
prom "P1 $LE failed $((FS+5))"
ok "F2 rolling: record values print as '?', nothing sent" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(grep -cF 'P1 ? -> failed' "$W/out")|$(grep -cF "WOULD REVERT lock ${LE:0:8} to ? (? P1 failed)" "$W/out")|$(grep -c spoof "$W/out")|$(cat "$W/notify" 2>/dev/null | wc -l)" "0|1|1|0|0"
recset 'd["state"]="done"; d["gate_rings"]=["P1"]; d["rings"]["P2"]={"phase":S,"ts":0}'; prom "P2 $LE deployed $((FS+5))"
ok "F2 done: an informational ring's record phase prints as '?', nothing sent" "$(FARM_ROLLOUT_GATE_RINGS=P1 FARM_ROLLOUT_ALERTS=1 run rollout)|$(grep -cF 'P2 ? -> deployed' "$W/out")|$(grep -c spoof "$W/out")|$(cat "$W/notify" 2>/dev/null | wc -l)" "0|1|0|0"
recset 'd["state"]="rolling"; d.pop("gate_rings"); d["lock_sha"]="\nNOTIFY:"+"a"*32; d["mode"]=S; d["rings"]={"P1":{"phase":"confirmed","ts":1},"P2":{"phase":"confirmed","ts":1}}'
ok "F2: a forged lock / mode in the done line: one Telegram line, '?' for both" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(cat "$W/notify" 2>/dev/null | wc -l)|$(grep -cF 'lock ? (?) proven' "$W/notify")|$(grep -c 'spoof\|NOTIFY' "$W/out")" "0|1|1|0"
echo "== concurrent: the collector and a build publish the index at the same time (phase-6 re-audit)"
setup; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; echo '{"data":{"result":[]}}' >"$W/promq.json"
run poll >/dev/null; push_human flake.lock "lock c2"; H=$(origin rev-parse main)
python3 -c 'import json,sys,time
bad=n=0; t=time.time()
while time.time()-t<4:
    for f in sys.argv[1:]:
        try: json.load(open(f)); n+=1
        except FileNotFoundError: pass
        except Exception: bad+=1
open(sys.argv[1]+".reader","w").write("%d %d" % (bad,n))' "$W/run/index.json" "$W/farm/status/index.json" "$W/farm/status/rollout/rollout.json" &
for i in 1 2 3 4 5 6; do FARM_LOCK_WAIT=30 bash "$body" rollout >/dev/null 2>&1 & FARM_LOCK_WAIT=30 bash "$body" build "$H" >/dev/null 2>&1 & done
wait
ok "every read of index.json / rollout.json parsed" "$(cut -d' ' -f1 "$W/run/index.json.reader")" 0
ok "the reader did read" "$([ "$(cut -d' ' -f2 "$W/run/index.json.reader")" -gt 0 ] && echo yes || echo no)" yes
ok "no tmp file left behind" "$(find "$W/farm/status" "$W/run" -name '.*' | wc -l)" 0
ok "index names the lock" "$(idx 'd["profiles"]["P1"]["lock_sha"]==d["rollout"]["lock_sha"]')" True

echo "== rollout: suspect (second pass red, AINF-637 phase 4)"
setup; echo P1 >"$W/same_out"; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2 P3" FARM_ROLLOUT_GATE_RINGS="P1 P2 P3" FARM_PROM_API="file:$W/promq.json"
push_human flake.lock "lock s1"; run poll >/dev/null; L2=$(origin rev-parse main:flake.lock); FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0
prom "P1 $L2 suspect $((FS+20))" "P2 $L2 deployed $((FS+10))" "P2 $L2 suspect $((FS+20))" "P3 $L2 confirmed $((FS+30))"
run rollout >/dev/null
ok "suspect is recorded over deployed; it does not undo n/a" "$(rec '[d["rings"][p]["phase"] for p in ("P1","P2","P3")]')" "['n/a', 'suspect', 'confirmed']"
ok "a suspect ring holds done" "$(rec 'd["state"]')" rolling
prom "P2 $L2 deployed $((FS+40))"
run rollout >/dev/null
ok "suspect is not undone by a later deployed sample" "$(rec 'd["rings"]["P2"]["phase"]')" suspect
prom "P2 $L2 suspect $((FS+20))" "P2 $L2 confirmed $((FS+3620))"
run rollout >/dev/null
ok "suspect heals to confirmed → done" "$(rec '(d["rings"]["P2"]["phase"],d["state"])')" "('confirmed', 'done')"
setup; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; push_human flake.lock "lock c1"; run poll >/dev/null
echo '{"lock_sha": "abc", "rings": {'>"$W/farm/status/rollout/rollout.json"; cp "$W/farm/status/rollout/rollout.json" "$W/corrupt"
ok "corrupt record: collector exit 0" "$(run rollout)" 0
ok "logged and left alone" "$(grep -c 'unreadable' "$W/out")|$(cmp -s "$W/corrupt" "$W/farm/status/rollout/rollout.json" && echo same || echo changed)" "1|same"
ok "the index is still written" "$(idx 'd["profiles"]["P1"]["status"]')" ok
run rollout >/dev/null
ok "one Telegram line per corrupt spell" "$(grep -c 'rollout record .* unreadable' "$W/notify")" 1
echo '{"lock_sha":"abc","state":"done"}' >"$W/farm/status/rollout/rollout.json"; run rollout >/dev/null
ok "a readable record clears the stamp" "$([ -e "$W/farm/status/rollout/corrupt.alerted" ] && echo yes || echo no)" no
echo '{' >"$W/farm/status/rollout/rollout.json"; run rollout >/dev/null
ok "the next corrupt spell alerts again" "$(grep -c 'rollout record .* unreadable' "$W/notify")" 2

echo "== revert: automatic revert of the bot's weekly lock (AINF-637 phase 7)"
w_setup() { # farm with rings P1 P2, main at lock v1 built, then the bot's weekly commit of lock v2 (L1 → L2, H1 = bot commit)
    setup; run poll >/dev/null; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; echo '{"data":{"result":[]}}' >"$W/promq.json"
    push_human a.txt boot; run poll >/dev/null   # bootstrap record "done" for lock v1
    L1=$(origin rev-parse main:flake.lock); echo v2 >"$W/next_lock"; FARM_COMMIT=1 run weekly >/dev/null
    H1=$(origin rev-parse main); L2=$(origin rev-parse main:flake.lock); FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0
    : >"$W/notify"
}
w_setup; prom "P1 $L2 failed $((FS+5))"
ok "revert off: exit 0, recorded only" "$(run rollout)|$(grep -c 'recorded only (nixBuildFarmRevert off)' "$W/out")|$(origin rev-parse main)|$(cat "$W/notify" | wc -l)" "0|1|$H1|0"
ok "revert on: exit 0" "$(FARM_REVERT=1 run rollout)" 0
H2=$(origin rev-parse main)
ok "main: one commit on top of the bot's" "$(origin rev-list --count "$H1..$H2")|$(origin rev-parse "$H2^")" "1|$H1"
ok "it changes flake.lock only, back to the previous lock" "$(origin diff --name-only "$H1" "$H2" | tr '\n' ' ')|$(origin show main:flake.lock)" "flake.lock |lock v1"
ok "committed as nix-farm, message names locks and rings" "$(origin log -1 --format='%an|%s' main)" "nix-farm|flake.lock: automatic revert of ${L2:0:8} to ${L1:0:8} — ring(s) P1 failed (AINF-637)"
ok "record: revert, done, for the previous lock" "$(rec '(d["mode"],d["state"],d["lock_sha"],d["prev_lock_sha"],d["commit"],d["reverted"]["lock"],d["reverted"]["rings"])')" "('revert', 'done', '$L1', '$L2', '$H2', '$L2', ['P1'])"
ok "the revert record carries whether the lock it went back to was proven" "$(rec 'd["prev_state"]')" done
ok "published in the index" "$(idx '(d["rollout"]["mode"],d["rollout"]["reverted"]["lock"])')" "('revert', '$L2')"
ok "listed as reverted" "$(cut -d' ' -f1 "$W/farm/status/rollout/reverted")" "$L2"
ok "one Telegram line" "$(grep -c "lock ${L2:0:8} REVERTED to ${L1:0:8} on main (${H2:0:8}) — ring(s) P1 failed" "$W/notify")|$(cat "$W/notify" | wc -l)" "1|1"
ok "never twice: the next run commits nothing" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(cat "$W/notify" | wc -l)" "0|$H2|1"
ok "the farm checkout was never used for it" "$(git -C "$W/farm/src" rev-parse HEAD)|$(git -C "$W/farm/src" status --porcelain | wc -l)" "$H1|0"
ok "no scratch clone left" "$(find "$W/farm" -maxdepth 1 -name '.revert.*' | wc -l)" 0
run poll >/dev/null
ok "the poll builds the revert and keeps the record" "$(idx 'd["profiles"]["P1"]["rev"]')|$(rec '(d["mode"],d["lock_sha"])')" "$H2|('revert', '$L1')"
echo v2 >"$W/next_lock"
ok "weekly: the reverted lock is not committed again" "$(FARM_COMMIT=1 run weekly)|$(origin rev-parse main)|$(grep -c "${L2:0:8} is one that was reverted earlier" "$W/notify")" "0|$H2|1"
ok "weekly left the checkout clean" "$(git -C "$W/farm/src" status --porcelain | wc -l)" 0
echo v3 >"$W/next_lock"
ok "weekly: another lock is committed" "$(FARM_COMMIT=1 run weekly)|$(origin show main:flake.lock)|$(rec '(d["mode"],d["prev_lock_sha"],d["prev_state"])')" "0|lock v3|('weekly', '$L1', 'done')"
echo v4 >"$W/next_lock"; H3=$(origin rev-parse main)
ok "weekly never bumps over a rolling record (D1)" "$(FARM_COMMIT=1 run weekly)|$(origin rev-parse main)|$(grep -c 'is still rolling — no bump this week' "$W/out")|$(grep -c 'weekly lock bump skipped' "$W/notify" 2>/dev/null)" "0|$H3|1|1"
ok "the observation candidate is not affected" "$(run weekly)|$(grep -c 'still rolling' "$W/out")|$(cat "$W/farm/status/candidate/flake.lock")" "0|0|lock v4"
setup; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; run poll >/dev/null; push_human flake.lock "lock u1"; run poll >/dev/null
ok "a record opened over an unproven one says so (prev_state)" "$(rec '(d["mode"],d["prev_state"])')" "('human', 'rolling')"

w_setup; push_human a.txt after-bot; prom "P2 $L2 failed $((FS+5))"
ok "a human's unrelated commit since: reverted on top of it" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(origin show main:a.txt)|$(origin log -1 --format=%s main~1)" "0|lock v1|after-bot|human: a.txt"

w_setup; push_human flake.lock "lock human"; prom "P1 $L2 failed $((FS+5))"
ok "main's lock moved by a human before the poll saw it: refused" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(rec 'd["revert"]["status"]')" "0|lock human|refused"
ok "one line saying why" "$(grep -c "NOT reverted automatically: main's flake.lock is .* now, not ${L2:0:8} (a human moved it)" "$W/notify")" 1
ok "refused is final: no second line" "$(FARM_REVERT=1 run rollout)|$(cat "$W/notify" | wc -l)" "0|1"

w_setup; push_human flake.lock "lock human"; push_human flake.lock "lock v2"; prom "P1 $L2 failed $((FS+5))"
ok "the bot's lock re-committed by a human: refused" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(grep -c "not the record's" "$W/notify")" "0|lock v2|1"

setup; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; run poll >/dev/null; push_human flake.lock "lock h1"; run poll >/dev/null
LH=$(origin rev-parse main:flake.lock); HH=$(origin rev-parse main); FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0; prom "P1 $LH failed $((FS+5))"
ok "a human lock (mode human): refused, main untouched" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(grep -c 'committed by a human (record mode human)' "$W/notify")" "0|$HH|1"

w_setup; printf '{"id":"x","lock_sha":"%s","source":"manual","started":%s}\n' "$L2" "$(date +%s)" >"$W/farm/status/candidate/meta.json"; prom "P1 $L2 failed $((FS+5))"
ok "the lock of a lock-rollout candidate: refused" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(grep -c 'lock-rollout candidate' "$W/notify")" "0|$H1|1"

w_setup; export FARM_ROLLOUT_GATE_RINGS=P1; prom "P2 $L2 failed $((FS+5))"
ok "only an informational ring failed: no revert, one line, not final" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(grep -c 'failed on P2 only (rings that do not gate the rollout)' "$W/notify")|$(rec 'd["revert"]["status"]')" "0|$H1|1|informational"
WTS=$(rec 'd["would_revert"]["ts"]')
ok "said once" "$(FARM_REVERT=1 run rollout)|$(cat "$W/notify" | wc -l)" "0|1"
prom "P2 $L2 failed $((FS+5))" "P1 $L2 failed $((FS+9))"
ok "the gate ring fails later: the rings merge, first ts kept, and the revert happens" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(rec '(d["mode"],d["reverted"]["rings"])')|$(grep -c 'REVERTED' "$W/notify")" "0|lock v1|('revert', ['P2', 'P1'])|1"
ok "the would_revert ts was the first failure's" "$([ -n "$WTS" ] && [ "$WTS" != None ] && echo set)" set
unset FARM_ROLLOUT_GATE_RINGS
w_setup; prom "P1 $L2 failed $((FS+5))"; run rollout >/dev/null; WTS=$(rec 'd["would_revert"]["ts"]'); sleep_real=$(PATH=$REAL_PATH command -v sleep); "$sleep_real" 1
prom "P1 $L2 failed $((FS+5))" "P2 $L2 failed $((FS+9))"; run rollout >/dev/null
ok "a ring failing later joins would_revert, ts unchanged" "$(rec '(d["would_revert"]["rings"],d["would_revert"]["ts"])')" "(['P1', 'P2'], $WTS)"

w_setup; prom "P1 $L2 failed $((FS+5))"; run rollout >/dev/null
python3 - "$W/farm/status/rollout/rollout.json" "$W" <<'PY'
import json,sys
f,w=sys.argv[1:3]; d=json.load(open(f))
d["would_revert"]["rings"]+=["x'+__import__('os').system('touch %s/HACKED1')+'x" % w, "$(touch %s/HACKED2)" % w, "a b;touch %s/HACKED3" % w]
json.dump(d,open(f,"w"))
PY
HOSTILE=$(rec 'd["would_revert"]["rings"]')
ok "the forged names are in the record" "$(printf '%s' "$HOSTILE" | grep -o 'HACKED[0-9]' | tr '\n' ' ')" "HACKED1 HACKED2 HACKED3 "
ok "hostile ring names in the record: the revert happens, nothing runs" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(ls "$W" | grep -c HACKED)" "0|lock v1|0"
ok "the record keeps the hostile names literally" "$(rec 'd["reverted"]["rings"]')" "$HOSTILE"
ok "the commit message names only the gate ring" "$(origin log -1 --format=%s main)" "flake.lock: automatic revert of ${L2:0:8} to ${L1:0:8} — ring(s) P1 failed (AINF-637)"
w_setup; prom "P1 $L2 failed $((FS+5))"; run rollout >/dev/null
python3 - "$W/farm/status/rollout/rollout.json" "$W" <<'PY'
import json,sys
f,w=sys.argv[1:3]; d=json.load(open(f))
d["revert"]={"status":"failed","n":"a[$(touch %s/HACKED4)]" % w,"ts":"1+$(touch %s/HACKED5)" % w}; d["commit"]="$(touch %s/HACKED6)" % w
json.dump(d,open(f,"w"))
PY
ok "a forged commit / revert counter: no revert, no code, one line" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(ls "$W" | grep -c HACKED)|$(grep -c 'not a valid sha' "$W/notify")" "0|$H1|0|1"
ok "and only once" "$(FARM_REVERT=1 run rollout)|$(cat "$W/notify" | wc -l)" "0|1"

REAL_GIT=$(PATH=$REAL_PATH command -v git)
gitwrap() { # git as the farm sees it: a push that succeeds, then answers with an error ($W/push_lies) or locks the record dir ($W/lock_dir)
    printf '#!/usr/bin/env bash
"%s" "$@"; rc=$?
case " $* " in *" push "*) if [ "$rc" = 0 ] && [ -e "%s/push_lies" ]; then rm -f "%s/push_lies"; exit 1; fi
  if [ "$rc" = 0 ] && [ -e "%s/lock_dir" ]; then rm -f "%s/lock_dir"; chmod 555 "%s/farm/status/rollout"; fi ;; esac
exit $rc
' "$REAL_GIT" "$W" "$W" "$W" "$W" "$W" >"$W/bin/git"; chmod +x "$W/bin/git"; }
w_setup; prom "P1 $L2 failed $((FS+5))"; gitwrap; touch "$W/push_lies"
ok "the push lands but answers with an error: recognised in the same run" "$(FARM_REVERT=1 run rollout)|$(origin rev-list --count "$H1..main")|$(rec '(d["mode"],d["state"])')|$(cut -d' ' -f1 "$W/farm/status/rollout/reverted")" "0|1|('revert', 'done')|$L2"
ok "one REVERTED line, no FAILED line" "$(grep -c REVERTED "$W/notify")|$(grep -c FAILED "$W/notify")" "1|0"
w_setup; prom "P1 $L2 failed $((FS+5))"; gitwrap; touch "$W/lock_dir"
ok "pushed but the record rewrite fails: one line, nothing recorded" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(grep -c 'could not be rewritten' "$W/notify")|$([ -e "$W/farm/status/rollout/reverted" ] && echo listed || echo none)" "0|lock v1|1|none"
chmod 755 "$W/farm/status/rollout"
ok "the next run finds its revert on main: recorded, listed, no second commit" "$(FARM_REVERT=1 run rollout)|$(origin rev-list --count "$H1..main")|$(rec '(d["mode"],d["lock_sha"],d["reverted"]["lock"])')|$(cut -d' ' -f1 "$W/farm/status/rollout/reverted")|$(grep -c 'REVERTED' "$W/notify")" "0|1|('revert', '$L1', '$L2')|$L2|1"
run poll >/dev/null
ok "the poll does not reopen it as a human record for the previous lock" "$(rec '(d["mode"],d["lock_sha"])')" "('revert', '$L1')"
w_setup; prom "P1 $L2 failed $((FS+5))"; gitwrap; touch "$W/lock_dir"; FARM_REVERT=1 run rollout >/dev/null
ok "D2: the push landed, the rewrite failed: the record says pushing + the commit" "$(rec '(d["mode"],d["revert"]["status"],d["revert"]["commit"])')|$(origin show main:flake.lock)" "('weekly', 'pushing', '$(origin rev-parse main)')|lock v1"
chmod 755 "$W/farm/status/rollout"; H2=$(origin rev-parse main)
ok "D2: the poll (not the collector) records the revert instead of a human record" "$(run poll)|$(rec '(d["mode"],d["lock_sha"],d["prev_lock_sha"],d["commit"],d["reverted"]["lock"],d["prev_state"])')|$(cut -d' ' -f1 "$W/farm/status/rollout/reverted")" "0|('revert', '$L1', '$L2', '$H2', '$L2', 'done')|$L2"
ok "D2: one Telegram line says the poll found it" "$(grep -c 'REVERTED .* the poll found it on main' "$W/notify")" 1
ok "D2: the collector afterwards changes nothing" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(rec 'd["mode"]')" "0|$H2|revert"
w_setup; prom "P1 $L2 failed $((FS+5))"; gitwrap; touch "$W/lock_dir"; FARM_REVERT=1 run rollout >/dev/null; chmod 755 "$W/farm/status/rollout"
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d.pop("revert",None);json.dump(d,open(f,"w"))' "$W/farm/status/rollout/rollout.json"
ok "D2: no pushing mark (an older record): nix-farm's own revert commit is recognised" "$(run poll)|$(rec '(d["mode"],d["reverted"]["lock"])')" "0|('revert', '$L2')"
w_setup; push_human flake.lock "lock v1"
ok "D2: a human putting the previous lock back is a human record, not a revert" "$(run poll)|$(rec '(d["mode"],d["lock_sha"])')|$([ -e "$W/farm/status/rollout/reverted" ] && echo listed || echo none)" "0|('human', '$L1')|none"
rm -f "$W/bin/git"

w_setup; rm "$W/farm/status/rollout/prev.lock"; prom "P1 $L2 failed $((FS+5))"
ok "no saved previous lock: refused" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(grep -c 'saved previous lock is missing' "$W/notify")" "0|$H1|1"

mkhook() { # origin refuses pushes ($W/allow lets them through, $W/reject_once refuses only the first)
    printf '#!/bin/sh\n[ -e "%s/allow" ] && exit 0\ncount=$(cat "%s/rejects" 2>/dev/null || echo 0); echo $((count+1)) >"%s/rejects"\n[ -e "%s/reject_once" ] && [ "$count" -ge 1 ] && exit 0\nexit 1\n' "$W" "$W" "$W" "$W" >"$W/origin.git/hooks/pre-receive"; chmod +x "$W/origin.git/hooks/pre-receive"; }
w_setup; prom "P1 $L2 failed $((FS+5))"; mkhook
touch "$W/reject_once"
ok "a push rejected once: retried within the run" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(cat "$W/rejects")" "0|lock v1|2"
w_setup; prom "P1 $L2 failed $((FS+5))"; mkhook
ok "rejected 3x: failed, main untouched" "$(FARM_REVERT=1 run rollout)|$(origin rev-parse main)|$(rec '(d["revert"]["status"],d["revert"]["n"])')|$(cat "$W/rejects")" "0|$H1|('failed', 1)|3"
ok "one line on the first failure" "$(grep -c "revert of lock ${L2:0:8} FAILED: push rejected 3x" "$W/notify")" 1
ok "not retried inside FARM_REVERT_RETRY_SECS" "$(FARM_REVERT=1 run rollout)|$(cat "$W/rejects")" "0|3"
ok "retried after it, no second line" "$(FARM_REVERT=1 FARM_REVERT_RETRY_SECS=0 run rollout)|$(rec 'd["revert"]["n"]')|$(cat "$W/notify" | wc -l)" "0|2|1"
touch "$W/allow"
ok "the push goes through later: reverted" "$(FARM_REVERT=1 FARM_REVERT_RETRY_SECS=0 run rollout)|$(origin show main:flake.lock)|$(rec 'd["mode"]')|$(grep -c REVERTED "$W/notify")" "0|lock v1|revert|1"
w_setup; prom "P1 $L2 failed $((FS+5))"; mkhook
FARM_REVERT=1 run rollout >/dev/null
ok "gives up after FARM_REVERT_MAX_TRIES: one more line" "$(FARM_REVERT=1 FARM_REVERT_RETRY_SECS=0 FARM_REVERT_MAX_TRIES=2 run rollout)|$(rec 'd["revert"]["status"]')|$(grep -c 'given up after 2 tries' "$W/notify")" "0|gaveup|1"
ok "and then stays quiet" "$(FARM_REVERT=1 FARM_REVERT_RETRY_SECS=0 run rollout)|$(cat "$W/notify" | wc -l)|$(origin rev-parse main)" "0|2|$H1"
rm -f "$W/origin.git/hooks/pre-receive"

echo "== manual: nix-farm rollout revert LOCK (AINF-705)"
w_setup
ok "no lock named: refused, exit 1, main untouched" "$(run rollout revert)|$(grep -c 'name the lock to revert' "$W/out")|$(origin rev-parse main)" "1|1|$H1"
ok "another lock named: refused" "$(run rollout revert deadbeef)|$(grep -c "the record's lock is ${L2:0:8}, not deadbeef" "$W/out")|$(origin rev-parse main)" "1|1|$H1"
ok "not hex: refused" "$(run rollout revert "${L2:0:7}")|$(origin rev-parse main)" "1|$H1"
ok "unknown rollout subcommand: usage, exit 2" "$(run rollout bogus)|$(grep -c 'usage: nix-farm.sh rollout' "$W/out")" "2|1"
cp "$W/farm/status/rollout/rollout.json" "$W/rec.before"
ok "the record's lock, no ring failed, revert flag off: reverted, exit 0" "$(run rollout revert "${L2:0:8}")|$(origin show main:flake.lock)" "0|lock v1"
HM=$(origin rev-parse main)
ok "one lock-only commit by nix-farm, subject the poll recognises" "$(origin rev-list --count "$H1..$HM")|$(origin diff --name-only "$H1" "$HM" | tr '\n' ' ')|$(origin log -1 --format='%an|%s' main)" "1|flake.lock |nix-farm|flake.lock: automatic revert of ${L2:0:8} to ${L1:0:8} — manual revert, nix-farm rollout revert (AINF-705)"
ok "record: revert, done; listed reverted; published; one Telegram line" "$(rec '(d["mode"],d["state"],d["lock_sha"],d["reverted"]["lock"])')|$(cut -d' ' -f1 "$W/farm/status/rollout/reverted")|$(idx 'd["rollout"]["mode"]')|$(grep -c "lock ${L2:0:8} REVERTED to ${L1:0:8} on main (${HM:0:8}) — manual revert" "$W/notify")|$(cat "$W/notify" | wc -l)" "('revert', 'done', '$L1', '$L2')|$L2|revert|1|1"
ok "again for the same lock: refused (the record moved on), nothing pushed" "$(run rollout revert "${L2:0:8}")|$(origin rev-parse main)" "1|$HM"
ok "the revert record itself: refused" "$(run rollout revert "${L1:0:8}")|$(grep -c 'already a revert' "$W/out")|$(origin rev-parse main)" "1|1|$HM"
cp "$W/rec.before" "$W/farm/status/rollout/rollout.json"
ok "record rewrite lost: the poll recognises the manual revert on main (not a human record)" "$(run poll)|$(rec '(d["mode"],d["lock_sha"],d["reverted"]["lock"])')" "0|('revert', '$L1', '$L2')"
echo v2 >"$W/next_lock"
ok "weekly never re-commits the manually reverted lock" "$(FARM_COMMIT=1 run weekly)|$(origin rev-parse main)" "0|$HM"
setup; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; run poll >/dev/null; push_human flake.lock "lock h1"; run poll >/dev/null
LH=$(origin rev-parse main:flake.lock)
ok "a human's lock (mode human, never reverted automatically): reverted by hand" "$(run rollout revert "$LH")|$(origin show main:flake.lock)|$(rec '(d["mode"],d["reverted"]["lock"])')" "0|lock v1|('revert', '$LH')"
# Opus audit of AINF-705: a human record's commit is the head the poll built, not the lock commit
setup; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; run poll >/dev/null; push_human flake.lock "lock h1"; push_human a.txt after-lock; run poll >/dev/null
LH=$(origin rev-parse main:flake.lock); HA=$(origin rev-parse main)
ok "record commit = the built head, not the lock commit (premise)" "$(rec 'd["commit"]')|$(origin log -1 --format=%H main -- flake.lock | grep -cx "$HA")" "$HA|0"
ok "lock commit + an unrelated commit before the poll: manual revert works" "$(run rollout revert "$LH")|$(origin show main:flake.lock)|$(origin rev-parse main^)" "0|lock v1|$HA"
setup; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; run poll >/dev/null
rm -rf "$W/h"; git clone -q "$W/origin.git" "$W/h" && ( cd "$W/h" && git config user.email h@h && git config user.name human && git checkout -qb side \
    && echo "lock h1" >flake.lock && git commit -qam "lock on a branch" && git checkout -q main && echo x >b.txt && git add b.txt && git commit -qm other \
    && git merge -q --no-ff side -m "merge side" && git push -q origin main )
run poll >/dev/null; LH=$(origin rev-parse main:flake.lock); HM=$(origin rev-parse main)
ok "lock commit + merge (26.11: record at 4fb83290, lock commit 28c9e195): manual revert works" "$(rec '(d["mode"],d["commit"])')|$(run rollout revert "${LH:0:8}")|$(origin show main:flake.lock)|$(origin rev-parse main^)" "('human', '$HM')|0|lock v1|$HM"
setup; export FARM_ROLLOUT_RINGS="P1 P2" FARM_PROM_API="file:$W/promq.json"; run poll >/dev/null; push_human flake.lock "lock h1"; push_human a.txt after-lock; run poll >/dev/null
LH=$(origin rev-parse main:flake.lock); push_human flake.lock "lock h2"; push_human flake.lock "lock h1"; HL=$(origin rev-parse main)
ok "a later human flake.lock change (same lock again): refused" "$(run rollout revert "${LH:0:8}")|$(origin rev-parse main)|$(grep -c "not the record's" "$W/out")" "1|$HL|1"
w_setup; push_human flake.lock "lock human"
ok "main's lock moved by a human: refused, exit 1" "$(run rollout revert "${L2:0:8}")|$(origin show main:flake.lock)|$(grep -c "a human moved it" "$W/out")|$(cat "$W/notify" | wc -l)" "1|lock human|1|0"
w_setup; push_human flake.lock "lock human"; push_human flake.lock "lock v2"
ok "a later flake.lock commit on main: refused" "$(run rollout revert "${L2:0:8}")|$(origin rev-parse main:flake.lock)|$(grep -c "not the record's" "$W/out")" "1|$L2|1"
w_setup; echo "$L1 1" >>"$W/farm/status/rollout/reverted"
ok "the previous lock was itself reverted: refused" "$(run rollout revert "${L2:0:8}")|$(origin rev-parse main)|$(grep -c 'was itself reverted once' "$W/out")" "1|$H1|1"
w_setup; rm "$W/farm/status/rollout/prev.lock"
ok "no saved previous lock: refused" "$(run rollout revert "${L2:0:8}")|$(origin rev-parse main)|$(grep -c 'saved previous lock is missing' "$W/out")" "1|$H1|1"
w_setup
# shellcheck disable=SC2097,SC2098 # flock runs from the real PATH; the inner shell gets the stubbed one
PATH=$REAL_PATH flock "$W/farm-rollout.lock" -c "PATH='$PATH' FARM_ROLLOUT_LOCK_WAIT=1 bash '$body' rollout revert '${L2:0:8}' >'$W/out' 2>&1; echo \$? >'$W/rc'"
ok "waits for the rollout lock, then gives up with 75" "$(cat "$W/rc")|$(origin rev-parse main)" "75|$H1"

echo "== forged: a ring's phase counts only from its own scrape (AINF-706)"
w_setup; prom "P1 $L2 failed $((FS+5)) n2" "P2 $L2 confirmed $((FS+5)) n1" "P2 $L2 confirmed $((FS+6)) n2/monitoring_node" "P1 $L2 confirmed $((FS+6)) x1/n1_node"
ok "failed / confirmed from another host, or a matching instance under another job: ignored, no revert" "$(FARM_REVERT=1 run rollout)|$(rec '(d["rings"]["P1"]["phase"],d["rings"]["P2"]["phase"],"would_revert" in d,d["state"])')|$(origin rev-parse main)|$(cat "$W/notify" | wc -l)" "0|('pending', 'pending', False, 'rolling')|$H1|0"
prom "P1 $L2 confirmed $((FS+5))" "P2 $L2 confirmed $((FS+6))" "P1 $L2 failed $((FS+9)) n2" "P2 $L2 failed $((FS+9)) n1"
ok "the real samples count; a later forged failed does not override them" "$(FARM_REVERT=1 run rollout)|$(rec '(d["rings"]["P1"]["phase"],d["rings"]["P2"]["phase"],"would_revert" in d,d["state"])')|$(origin rev-parse main)" "0|('confirmed', 'confirmed', False, 'done')|$H1"
w_setup; prom "P1 $L2 failed $((FS+5))" "P1 $L2 confirmed $((FS+9)) n2"
ok "a real failed still reverts; a forged confirmed does not mask it" "$(FARM_REVERT=1 run rollout)|$(origin show main:flake.lock)|$(rec 'd["reverted"]["rings"]')" "0|lock v1|['P1']"
w_setup; prom "P1 $L2 confirmed $((FS+5))" "P2 $L2 confirmed $((FS+6))"
ok "a ring without an instance never counts (fail closed)" "$(FARM_ROLLOUT_INSTANCES="P1=n1" run rollout)|$(rec '(d["rings"]["P1"]["phase"],d["rings"]["P2"]["phase"],d["state"])')" "0|('confirmed', 'pending', 'rolling')"
w_setup; prom "P1 $L2 confirmed $((FS+5))"
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["first_seen"]-=49*3600;json.dump(d,open(f,"w"))' "$W/farm/status/rollout/rollout.json"
python3 -c 'import json;print(json.dumps({"data":{"result":[{"metric":{"profile":"P2","instance":"n1","job":"n1_node"},"value":[0,"1"]}]}}))' >"$W/promq.json.cooldown"
ok "stall line: another host's cooldown is not lent to the ring" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(rec 'd["stalled"]["cooldown"]')|$(grep -c 'waiting on P2 pending\.' "$W/notify")" "0|[]|1"

echo "== alerts: rolling > 48 h and done (AINF-637 phase 7)"
w_setup; prom "P1 $L2 confirmed $((FS+5))"
python3 -c 'import json,sys;f=sys.argv[1];d=json.load(open(f));d["first_seen"]-=49*3600;json.dump(d,open(f,"w"))' "$W/farm/status/rollout/rollout.json"
python3 -c 'import json;print(json.dumps({"data":{"result":[{"metric":{"profile":"P2","instance":"n2","job":"n2_node"},"value":[0,"1"]},{"metric":{"profile":"P1","instance":"n1","job":"n1_node"},"value":[0,"0"]}]}}))' >"$W/promq.json.cooldown"
ok "stalled: recorded and published, logged, no line without the flag" "$(run rollout)|$(rec '(d["stalled"]["hours"],d["stalled"]["missing"],d["stalled"]["cooldown"])')|$(idx 'd["rollout"]["stalled"]["missing"]')|$(cat "$W/notify" | wc -l)" "0|(49, {'P2': 'pending'}, ['P2'])|{'P2': 'pending'}|0"
ok "stalled is logged once per record, alerts or not" "$(run rollout)|$(grep -c 'still rolling after' "$W/out")" "0|0"
ok "with alerts: one line naming the ring and its cooldown" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(grep -c "lock ${L2:0:8} (weekly) still rolling after 49 h — waiting on P2 pending (cooldown stamp" "$W/notify")" "0|1"
ok "only once" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(cat "$W/notify" | wc -l)" "0|1"
rm -f "$W/promq.json.cooldown"; prom "P1 $L2 confirmed $((FS+5))" "P2 $L2 confirmed $((FS+6))"
ok "done: one line, stalled cleared" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(grep -c "lock ${L2:0:8} (weekly) proven — P1 confirmed, P2 confirmed; rollout done after 49 h" "$W/notify")|$(rec '"stalled" in d')" "0|1|False"
ok "done stays quiet afterwards" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(cat "$W/notify" | wc -l)" "0|2"
w_setup; prom "P1 $L2 confirmed $((FS+5))"
ok "rolling < 48 h: not stalled" "$(FARM_ROLLOUT_ALERTS=1 run rollout)|$(rec '"stalled" in d')|$(cat "$W/notify" | wc -l)" "0|False|0"
setup; export FARM_ROLLOUT_RINGS="P1" FARM_PROM_API="file:$W/promq.json"; run poll >/dev/null; push_human flake.lock "lock t1"; run poll >/dev/null
LT=$(origin rev-parse main:flake.lock); FS=$(rec 'd["first_seen"]'); [[ "$FS" =~ ^[0-9]+$ ]] || FS=0
prom "P1 $LT deployed $((FS+5))" "P1 $LT failed $((FS+5))"
ok "two phases of a ring in the same second: the higher rank wins" "$(run rollout)|$(rec 'd["rings"]["P1"]["phase"]')" "0|failed"

echo "== stall default"
setup; ok "default stall mark is 54 h (VPS Sunday retry confirms at ~48 h)" "$(sed -n 's/.*FARM_ROLLOUT_STALL_HOURS:-\([0-9]*\).*/\1/p' "$body")" 54
setup; mkdir -p "$W/nixstore"
ok "FARM_SOURCE_TRIES=0: poll still writes its metrics (no unbound alive)" "$(FARM_SOURCE_TRIES=0 run poll)|$(grep -c '^nix_farm_source_in_store 0' "$W/prom/"*.prom 2>/dev/null | tail -1 | cut -d: -f2)" "0|1"

echo "== decrypted source copies: retried before the leak gauge says 1 (VPS 2026-12-08: a node deploy's eval held it)"
leak() { grep '^nix_farm_source_in_store' "$W/prom/"*.prom 2>/dev/null | cut -d' ' -f2; }
s_setup() { setup; run poll >/dev/null; mkdir -p "$W/nixstore/aaa-source/secrets" "$W/nixstore/bbb-source"; echo x >"$W/nixstore/aaa-source/secrets/domains.nix"; echo "$1" >"$W/del_fail"; fake sleep 'echo "$1" >>"$W/slept"; exit 0'; push_human a.txt "src-$1"; }
s_setup 0
ok "deleted at once: gauge 0, no wait" "$(run poll)|$(leak)|$([ -e "$W/nixstore/aaa-source" ] && echo alive || echo gone)|$(grep -c . "$W/slept" 2>/dev/null || echo 0)" "0|0|gone|0"
ok "a -source without secrets is left alone" "$([ -e "$W/nixstore/bbb-source" ] && echo kept)" kept
s_setup 3
ok "held for 3 tries (a concurrent eval): gauge 0, waited 3 x 30 s" "$(run poll)|$(leak)|$([ -e "$W/nixstore/aaa-source" ] && echo alive || echo gone)|$(grep -cx 30 "$W/slept")|$(grep -c 'still alive' "$W/out")" "0|0|gone|3|0"
s_setup 99
ok "never deletable: gauge 1 after 10 tries, one warning, one Telegram line" "$(run poll)|$(leak)|$(grep -cx 30 "$W/slept")|$(grep -c 'still alive after 10 tries: '"$W"'/nixstore/aaa-source' "$W/out")|$(grep -c 'decrypted source copy still in /nix/store' "$W/notify")" "0|1|9|1|1"
s_setup 99
ok "FARM_SOURCE_TRIES=1: no wait" "$(FARM_SOURCE_TRIES=1 run poll)|$(leak)|$(grep -c . "$W/slept" 2>/dev/null || echo 0)" "0|1|0"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
