#!/usr/bin/env bash
# waybar-dotfiles-update.sh — "a new dotfiles lock is built and waiting" indicator (AINF-505 phase 2).
#   status --json  → waybar JSON (hidden when the deployed lock == the farm's lock for this profile)
#   deploy         → terminal: dotfiles-sync + install.sh for this machine's profile
# Source of truth: the farm's index.json (nginx-local, read-only) vs ~/.local/state/dotfiles/last-deploy.json
# written by install.sh. No git, no ssh agent: waybar runs as a user unit without SSH_AUTH_SOCK.
# AINF-637 (plan §3.6): class "unproven" instead of "ready" when the waiting rev moves the lock and the farm's rollout record
# (index.json "rollout", same fetch) is not "done" for that lock; the tooltip names the rings. Cost unchanged: one index
# fetch per 900 s interval or signal 10 (3.6 KB; DESK 2026-12-03: the plain URL fails at once, the --resolve retry 0.09 s).
set -u
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles/last-deploy.json"
FARM_URL=${DOTFILES_FARM_URL:-https://farm.local.akunito.com/index.json}
FARM_IP=${DOTFILES_FARM_IP:-100.64.0.6}
PROFILE=$(cat "$HOME/.dotfiles/.active-profile" 2>/dev/null || echo "")
TERM_BIN=${DOTFILES_TERMINAL:-kitty}

json_escape() { python3 -c 'import json,sys;print(json.dumps(sys.stdin.read().rstrip("\n")))'; }

fetch_index() {
    curl -sf -m 3 "$FARM_URL" 2>/dev/null && return 0
    # MagicDNS off on this node? ask the VPS by IP with the right vhost name
    local host; host=$(echo "$FARM_URL" | sed -E 's#https?://([^/]+)/.*#\1#')
    curl -sf -m 3 --resolve "$host:443:$FARM_IP" "$FARM_URL" 2>/dev/null
}

status_json() {
    local idx; idx=$(fetch_index) || { echo '{"text":"","class":"hidden","tooltip":"farm status unreachable"}'; return; }
    python3 - "$idx" "$STATE" "$PROFILE" <<'PY'
import json,sys,os,time
idx=json.loads(sys.argv[1]); state=sys.argv[2]; prof=sys.argv[3]
dep={}
if os.path.exists(state):
    try: dep=json.load(open(state))
    except Exception: dep={}
p=idx.get("profiles",{}).get(prof,{})
def out(text,cls,tip): print(json.dumps({"text":text,"class":cls,"tooltip":tip}))
if not p:
    out("","hidden",f"farm has no status for {prof}"); sys.exit()
# "up to date" = this machine runs the rev the farm last built; the tooltip says whether the lock moved
same = bool(dep.get("rev")) and dep.get("rev")==p.get("rev")
lock_moved = bool(p.get("lock_sha")) and dep.get("lock_sha")!=p.get("lock_sha")
when=time.strftime("%Y-%m-%d %H:%M",time.localtime(p.get("finished",0)))
depw=time.strftime("%Y-%m-%d %H:%M",time.localtime(dep.get("ts",0))) if dep.get("ts") else "never"
# a deploy that warned (e.g. fetched from the GitHub mirror because Gitea refused the key) explains why a click changed nothing
warn = f"\nlast deploy warned: {dep['status'][4:]}" if str(dep.get("status","")).startswith("warn") else ""
# proven = every gate ring confirmed or n/a for this lock (record "done"; a revert record names the earlier, proven lock)
r=idx.get("rollout") or {}
proven = not lock_moved or (r.get("lock_sha")==p.get("lock_sha") and r.get("state")=="done")
if proven:
    rollout=""
    # main went back to a proven lock after a failed ring (farm revert): a click here takes this machine back with it
    if lock_moved and r.get("mode")=="revert": rollout=f"\nmain REVERTED lock {((r.get('reverted') or {}).get('lock') or r.get('prev_lock_sha') or '')[:8]} (ring failed): this deploy goes back to {p.get('lock_sha','')[:8]}"
elif r.get("lock_sha")!=p.get("lock_sha"): rollout=f"\nlock {p.get('lock_sha','')[:8]}: UNPROVEN, no rollout record for it yet"
else:
    rings=r.get("rings") or {}; names=r.get("gate_rings") or sorted(rings)
    ph=", ".join(f"{n.replace('_PROD','')} {(rings.get(n) or {}).get('phase','pending')}" for n in names) or "no ring reported yet"
    rollout=f"\nlock {time.strftime('%m-%d',time.localtime(r.get('first_seen') or 0))}: UNPROVEN, {ph}"
    # the farm's rolling > 48 h mark (nix-farm rollout): the next rings wait for a human, never for a timeout
    st=r.get("stalled") or {}
    if st: rollout+=f"\nSTALLED {st.get('hours','?')} h: waiting on " + ", ".join(f"{n.replace('_PROD','')} {ph2}{' (cooldown)' if n in (st.get('cooldown') or []) else ''}" for n,ph2 in (st.get("missing") or {}).items())
if p.get("status")=="ok" and not same:
    out("󰚰","ready" if proven else "unproven",f"dotfiles {p.get('rev','')[:8]} built for {prof} at {when}{' — flake.lock changed' if lock_moved else ''}{rollout}\ndeployed: {dep.get('rev','?')[:8]} at {depw}{warn}\nclick: dotfiles-sync + install.sh")
elif p.get("status")=="failed" and not same:
    out("󰚰","failed",f"farm build of {prof} FAILED at {p.get('rev','')[:8]} ({when}) — see /var/lib/nix-farm/log on VPS_PROD")
else:
    out("","hidden",f"{prof} up to date ({dep.get('rev','?')[:8]})")
PY
}

case "${1:-status}" in
    status) status_json ;;
    deploy)
        exec "$TERM_BIN" --title "dotfiles deploy ($PROFILE)" -e bash -c '
            cd "$HOME/.dotfiles" || exit 1
            echo "== dotfiles-sync"; scripts/dotfiles-sync -C "$HOME/.dotfiles" || true
            echo; echo "== install.sh $PROFILE -s"; ./install.sh "$HOME/.dotfiles" "'"$PROFILE"'" -s
            pkill -RTMIN+10 waybar 2>/dev/null
            echo; read -r -p "done (exit $?) — Enter to close"'
        ;;
    *) echo "usage: $0 status [--json] | deploy"; exit 2 ;;
esac
