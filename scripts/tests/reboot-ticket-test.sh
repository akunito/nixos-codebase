#!/usr/bin/env bash
# Tests of AINF-637 phase 5 (docs/akunito/plans/lock-rollout.md §5) on a fake machine, nothing real is reached:
#   signal     scripts/reboot-signal.sh on fake booted/profile systems: same → nothing; kernel bump → kernel,modules + the
#              deploy note; initrd-only / firmware-only → no reason, note "next boot picks up"; params; rootless dockerd
#              running ≠ configured → docker-restart; fallback boot (booted == profile == old) → nothing; blocked lock
#              until the phase moves on (fallback: last-deploy names it, written after this boot, booted == profile);
#              since = profile link mtime
#   reconcile  scripts/reboot-ticket.py against one stub server (Prometheus query API, Plane API v1, infra-bot relay):
#              1 h hold, open (Todo, due +7 d, one Telegram line), steady state = zero Plane calls, update in place
#              without Telegram, close only on a fresh sample from a newer boot (comment names the booted kernel),
#              stale sample (NAS asleep) never closes but may open, rollback-then-flip-back noise, need gone without
#              a reboot → Cancelled after the hold, human-moved ticket → one comment and never closed, human-closed →
#              never reopened for that need, adoption of the hand-made AINF-639/640 tickets (marker added, title and
#              due kept, no Telegram) + one overdue line, Plane down mid-run (comment/patch/create-response-lost
#              resume without repeats or duplicates), Telegram retry, blocked lock → [deploy] ticket, Prometheus/Plane down
#              → rc 0 + status.json errors, search limit 1000 (a full page refused), update keeps human text outside the
#              begin/end block, once-per-boot sweep closing a pre-boot hand-made ticket nobody adopted
# Usage: scripts/tests/reboot-ticket-test.sh   (exit 0 = all pass)
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
SIG=${SIG_BODY:-$here/scripts/reboot-signal.sh}; REC=${REC_BODY:-$here/scripts/reboot-ticket.py}
[ "$(id -u)" != 0 ] || { echo "run as a normal user"; exit 2; }
W=$(mktemp -d "${TMPDIR:-/tmp}/reboot-ticket-test.XXXXXX"); W=$(cd "$W" && pwd -P); export W
SRV=""
trap 'kill "$SRV" 2>/dev/null; rm -rf "$W"' EXIT
pass=0; fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: got '$2' want '$3'"; fi; }
has() { if printf '%s' "$2" | grep -qF -- "$3"; then pass=$((pass+1)); else fail=$((fail+1)); echo "  FAIL $1: '$3' not in: $(printf '%s' "$2" | tr '\n' '|' | cut -c1-400)"; fi; }
export TZ=Europe/Warsaw

# ---------------------------------------------------------------------------------------------------------------- signal
echo "signal"
S=$W/store
mksys() { # name kernel-version kernel-id initrd-id firmware-id params
    local d=$S/sys-$1; mkdir -p "$d" "$S/kernel-$3" "$S/modules-$3/lib/modules/$2" "$S/initrd-$4" "$S/firmware-$5"
    ln -sfn "$S/kernel-$3" "$d/kernel"; ln -sfn "$S/modules-$3" "$d/kernel-modules"; ln -sfn "$S/initrd-$4" "$d/initrd"
    ln -sfn "$S/firmware-$5" "$d/firmware"; printf '%s' "$6" > "$d/kernel-params"
}
mksys OLD 6.12.119 k119 i1 f1 "root=fstab loglevel=4"
mksys NEW 6.12.120 k120 i2 f2 "root=fstab loglevel=4"
mksys INITRD 6.12.119 k119 i9 f1 "root=fstab loglevel=4"
mksys FW 6.12.119 k119 i1 f9 "root=fstab loglevel=4"
mksys PARAMS 6.12.119 k119 i1 f1 "root=fstab loglevel=4 quiet"
mkdir -p "$S/moby-A/libexec/docker" "$S/moby-B/libexec/docker" "$S/docker-B/bin" "$W/n"
: > "$S/moby-A/libexec/docker/dockerd"; : > "$S/moby-B/libexec/docker/dockerd"; ln -sfn "$S/moby-B/libexec/docker/dockerd" "$S/docker-B/bin/dockerd"
sig() { # booted profile [extra env…] — mode from $MODE
    ln -sfn "$S/sys-$1" "$W/n/booted"; ln -sfn "$S/sys-${CUR:-$1}" "$W/n/current"; ln -sfn "$S/sys-$2" "$W/n/profile"; shift 2
    env REBOOT_STORE="$S" REBOOT_BOOTED="$W/n/booted" REBOOT_CURRENT="$W/n/current" REBOOT_PROFILE="$W/n/profile" REBOOT_PROFILE_NAME=NAS_PROD REBOOT_BTIME=1000 \
        REBOOT_NOW=5000 REBOOT_LOCK_STATUS="$W/n/ls.json" REBOOT_LAST_DEPLOY="$W/n/ld.json" "$@" bash "$SIG" "${MODE:-prom}"
}
lbl() { printf '%s\n' "$1" | sed -n "s/^nixos_reboot_state{.*$2=\"\([^\"]*\)\".*/\1/p"; }
o=$(sig OLD OLD); ok "same: reasons" "$(lbl "$o" reasons)" ""; has "same: kernel 0" "$o" 'nixos_reboot_required{reason="kernel"} 0'
ok "same: no docker series without a configured package" "$(printf '%s' "$o" | grep -c docker-restart)" 0
ok "same: note empty" "$(MODE=note sig OLD OLD)" ""
o=$(sig OLD NEW); ok "bump: reasons" "$(lbl "$o" reasons)" "kernel,modules"
ok "bump: kernels" "$(lbl "$o" booted_kernel) $(lbl "$o" configured_kernel)" "6.12.119 6.12.120"
has "bump: initrd pending too" "$o" 'nixos_boot_pending{part="initrd"} 1'
ok "bump: value = write time" "$(printf '%s\n' "$o" | sed -n 's/^nixos_reboot_state{.*} //p')" 5000
ok "bump: profile label" "$(lbl "$o" profile)" NAS_PROD
ok "bump: note" "$(MODE=note sig OLD NEW)" "reboot required: kernel 6.12.119 → 6.12.120 (Plane ticket after it holds 1 h)"
o=$(sig OLD INITRD); ok "initrd only: no reason" "$(lbl "$o" reasons)" ""; has "initrd only: pending" "$o" 'nixos_boot_pending{part="initrd"} 1'
ok "initrd only: note" "$(MODE=note sig OLD INITRD)" "next boot picks up a new initrd (no reboot needed for it)"
o=$(sig OLD FW); ok "firmware only: no reason" "$(lbl "$o" reasons)" ""
ok "firmware only: note" "$(MODE=note sig OLD FW)" "next boot picks up a new firmware (no reboot needed for it)"
ok "params: reason" "$(lbl "$(sig OLD PARAMS)" reasons)" "params"
ok "fallback boot (booted == profile == old): nothing" "$(lbl "$(sig OLD OLD)" reasons)" ""
o=$(sig OLD OLD REBOOT_DOCKERD_PKG="$S/docker-B" REBOOT_DOCKERD_EXE="$S/moby-A/libexec/docker/dockerd (deleted)")
ok "docker: running ≠ configured" "$(lbl "$o" reasons)" "docker-restart"; has "docker: series" "$o" 'nixos_reboot_required{reason="docker-restart"} 1'
ok "docker: labels" "$(lbl "$o" docker_running) $(lbl "$o" docker_configured)" "A@moby-A B@moby-B"
o=$(sig OLD OLD REBOOT_DOCKERD_PKG="$S/docker-B" REBOOT_DOCKERD_EXE="$S/moby-B/libexec/docker/dockerd")
ok "docker: same binary" "$(lbl "$o" reasons)" ""
o=$(sig OLD OLD REBOOT_DOCKERD_PKG="$S/docker-B" REBOOT_DOCKERD_EXE="")
ok "docker: daemon down is not a restart" "$(lbl "$o" reasons)" ""
echo '{"lock_sha":"L1aaaaaaaaaa","phase":"blocked","ts":900}' > "$W/n/ls.json"; echo '{"lock_sha":"L0","ts":800}' > "$W/n/ld.json"
ok "blocked: reported" "$(lbl "$(sig OLD OLD)" blocked_lock)" "L1aaaaaaaaaa"
ok "blocked: install.sh -b staged it (writes no last-deploy), still on the old boot" "$(lbl "$(sig OLD NEW)" blocked_lock)" "L1aaaaaaaaaa"
ok "blocked: rebooted into it, no run without -b yet" "$(lbl "$(sig NEW NEW)" blocked_lock)" "L1aaaaaaaaaa"
echo '{"lock_sha":"L1aaaaaaaaaa","ts":950}' > "$W/n/ld.json"
ok "blocked: last-deploy names the lock but predates this boot → still blocked" "$(lbl "$(sig NEW NEW)" blocked_lock)" "L1aaaaaaaaaa"
echo '{"lock_sha":"L1aaaaaaaaaa","ts":1500}' > "$W/n/ld.json"
ok "blocked: run without -b after the boot, phase write failed → cleared by last-deploy" "$(lbl "$(sig NEW NEW)" blocked_lock)" ""
ok "blocked: same, but the running system is not the profile's (switch refused again) → blocked" "$(lbl "$(sig OLD NEW)" blocked_lock)" "L1aaaaaaaaaa"
ok "blocked: the running system is the profile's without a reboot (later switch activated it) → cleared" "$(lbl "$(CUR=NEW sig OLD NEW)" blocked_lock)" ""
echo '{"lock_sha":"L1aaaaaaaaaa","phase":"deployed","ts":900}' > "$W/n/ls.json"
ok "deployed phase: not blocked" "$(lbl "$(sig OLD OLD)" blocked_lock)" ""
ln -sfn "$S/sys-NEW" "$W/n/profile"; touch -h -d @4242 "$W/n/profile"
ok "since = profile link mtime" "$(lbl "$(env REBOOT_STORE="$S" REBOOT_BOOTED="$W/n/booted" REBOOT_PROFILE="$W/n/profile" REBOOT_LOCK_STATUS=/nonexistent bash "$SIG" prom)" since)" 4242

# ------------------------------------------------------------------------------------------------------------- reconcile
echo "reconcile"
cat > "$W/stub.py" <<'PY'
import datetime, json, os, re, sys, urllib.parse, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
W = os.environ["W"]; P = "ea5c0b30-a3ab-4ab3-bd11-a4b47d3d7171"
GROUP = {"69bc01c0-6337-4cc0-a1c5-17f83509b178": "unstarted", "f0ce952c-3f08-4fe7-b140-a3569b66fc32": "completed",
         "304b2d52-b3ef-4819-abd2-ad4174d5065f": "cancelled", "bbdd25b0-0de1-4d98-a599-d86e6ccdba10": "started"}
def ld(n, d):
    try: return json.load(open(f"{W}/{n}"))
    except FileNotFoundError: return d
def sv(n, v): json.dump(v, open(f"{W}/{n}", "w"), indent=1)
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, obj):
        b = json.dumps(obj).encode(); self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def fault(self, m):
        """plane.failon: lines "<before|after> METHOD regex"; the first match is consumed (one failure each)."""
        try: lines = open(f"{W}/plane.failon").read().splitlines()
        except FileNotFoundError: return None
        for i, l in enumerate(lines):
            when, meth, rx = l.split(" ", 2)
            if meth == m and re.search(rx, self.path):
                del lines[i]; open(f"{W}/plane.failon", "w").write("\n".join(lines)); return when
        return None
    def handle_any(self, m):
        u = urllib.parse.urlparse(self.path); q = urllib.parse.parse_qs(u.query)
        n = int(self.headers.get("Content-Length") or 0); body = json.loads(self.rfile.read(n) or b"{}") if n else None
        if u.path == "/api/v1/query":
            if os.path.exists(f"{W}/prom.down"): return self.out(503, {"status": "error"})
            assert q["query"][0] == "last_over_time(nixos_reboot_state[2d])", q
            return self.out(200, {"status": "success", "data": {"resultType": "vector", "result": ld("prom.json", [])}})
        if u.path == "/deploy":
            if os.path.exists(f"{W}/relay.down"): return self.out(502, {"error": "telegram"})
            with open(f"{W}/tg.log", "a") as f: f.write(body["text"] + "\n")
            return self.out(200, {"ok": True})
        if self.headers.get("X-API-Key") != "test-key": return self.out(401, {})
        with open(f"{W}/calls.log", "a") as f: f.write(f"{m} {u.path}\n")
        if os.path.exists(f"{W}/plane.down"): return self.out(503, {})
        when = self.fault(m)
        if when == "before": return self.out(500, {})
        items = ld("plane.json", {}); base = "/api/v1/workspaces/ws"
        if m == "GET" and u.path == base + "/work-items/search/":
            s = q["search"][0].lower(); assert q.get("project_id") == [P]
            open(f"{W}/search.limit", "w").write(q.get("limit", ["10"])[0])
            if os.path.exists(f"{W}/search.flood"):
                return self.out(200, {"issues": [{"id": str(uuid.uuid4()), "name": q["search"][0] + f" old {n}", "sequence_id": n, "project_id": P}
                                                 for n in range(int(q["limit"][0]))]})
            r = [{"id": i, "name": t["name"], "sequence_id": t["sequence_id"], "project_id": P, "project__identifier": "AINF"}
                 for i, t in items.items() if s in t["name"].lower()]
            return self.out(200, {"issues": r[:int(q.get("limit", ["10"])[0])]})
        mm = re.fullmatch(base + f"/projects/{P}/work-items/(?:([0-9a-f-]+)/)?(comments/)?", u.path)
        if not mm: return self.out(404, {})
        tid, com = mm.groups()
        res = None
        if m == "POST" and not tid:
            tid = str(uuid.uuid4()); seq = max([t["sequence_id"] for t in items.values()] + [640]) + 1
            now = float(open(f"{W}/now").read())
            items[tid] = {"id": tid, "sequence_id": seq, "name": body["name"], "description_html": body["description_html"],
                          "state": body["state"], "target_date": body.get("target_date"), "priority": body.get("priority"), "comments": [],
                          "created_at": datetime.datetime.fromtimestamp(now, datetime.timezone.utc).isoformat()}
            res = items[tid]
        elif tid not in items: return self.out(404, {})
        elif com and m == "POST": items[tid]["comments"].append(body["comment_html"]); res = {"id": "c"}
        elif m == "PATCH": items[tid].update(body); res = items[tid]
        elif m == "GET":
            t = dict(items[tid])
            if q.get("expand") == ["state"]: t["state"] = {"id": t["state"], "group": GROUP[t["state"]]}
            res = t
        sv("plane.json", items)
        if when == "after": return self.out(500, {})
        return self.out(200, res)
    def do_GET(self): self.handle_any("GET")
    def do_POST(self): self.handle_any("POST")
    def do_PATCH(self): self.handle_any("PATCH")
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(f"{W}/port", "w").write(str(s.server_address[1]))
s.serve_forever()
PY
python3 -I "$W/stub.py" & SRV=$!
for _ in $(seq 50); do [ -s "$W/port" ] && break; sleep 0.1; done
PORT=$(cat "$W/port")
printf 'PLANE_BASE_URL=http://127.0.0.1:%s\nPLANE_WORKSPACE_SLUG=ws\nPLANE_API_KEY=test-key\n' "$PORT" > "$W/plane.env"
echo '{"NAS_PROD": "<ol><li>NAS checklist</li></ol>", "VPS_PROD": "<ol><li>VPS checklist</li></ol>"}' > "$W/checklists.json"
TODO=69bc01c0-6337-4cc0-a1c5-17f83509b178; DONE=f0ce952c-3f08-4fe7-b140-a3569b66fc32
CANC=304b2d52-b3ef-4819-abd2-ad4174d5065f; INPROG=bbdd25b0-0de1-4d98-a599-d86e6ccdba10
T0=$(date -d '2026-12-03 18:00' +%s)
NOW=$T0
reset() { rm -rf "$W/rs" "$W/tg.log" "$W/calls.log" "$W/plane.json" "$W/plane.failon" "$W/plane.down" "$W/relay.down" "$W/prom.down" "$W/search.flood"; mkdir -p "$W/rs"; echo '[]' > "$W/prom.json"; }
# sample PROFILE reasons booted configured ts since boot [blocked] — appended to prom.json (several = several series)
sample() {
    python3 -I - "$W/prom.json" "$@" <<'PY'
import json, sys
f, prof, reasons, bk, ck, ts, since, boot = sys.argv[1:9]
blocked = sys.argv[9] if len(sys.argv) > 9 else ""
d = json.load(open(f))
d.append({"metric": {"__name__": "nixos_reboot_state", "profile": prof, "reasons": reasons, "booted_kernel": bk, "configured_kernel": ck,
          "modules_id": "m" + ck, "docker_running": "", "docker_configured": "", "blocked_lock": blocked, "boot_time": boot, "since": since},
          "value": [float(ts), ts]})
json.dump(d, open(f, "w"))
PY
}
setp() { echo '[]' > "$W/prom.json"; sample "$@"; }
run() { echo "$NOW" >"$W/now"; REBOOT_TICKET_NOW=$NOW CREDENTIALS_DIRECTORY=/nonexistent python3 -I "$REC" --prom "http://127.0.0.1:$PORT" --relay "http://127.0.0.1:$PORT/deploy" \
        --plane-env "$W/plane.env" --state-dir "$W/rs" --checklists "$W/checklists.json" --profiles NAS_PROD,VPS_PROD --fail-after "${FAIL_AFTER:-1e12}" > "$W/out" 2>&1; echo $?; }
ncalls() { [ -f "$W/calls.log" ] && wc -l < "$W/calls.log" | tr -d ' ' || echo 0; }
writes() { grep -cE '^(POST|PATCH)' "$W/calls.log" 2>/dev/null || true; }
searches() { grep -c 'search/' "$W/calls.log" 2>/dev/null || true; }
errs() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["errors"])' "$W/rs/status.json"; }
tgn() { [ -f "$W/tg.log" ] && wc -l < "$W/tg.log" | tr -d ' ' || echo 0; }
pj() { python3 -I -c 'import json,os,sys; d=json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}; exec(sys.argv[2])' "$W/plane.json" "$1"; }
only() { pj 'print(len(d))'; }
field() { pj "t=[x for x in d.values() if x['name'].startswith('$1')]; print(t[-1]['$2'] if t else '-')"; }
ncom() { pj "t=[x for x in d.values() if x['name'].startswith('$1')]; print(len(t[-1]['comments']) if t else '-')"; }

# --- hold, open, steady, update, close
reset
setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW - 60)) $((NOW - 1800)) $((NOW - 86400))
ok "hold: rc" "$(run)" 0; ok "hold: no Plane call" "$(ncalls)" 0; has "hold: logged" "$(cat "$W/out")" "holding"
NOW=$((T0 + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((T0 - 1800)) $((T0 - 86400))
ok "open: rc" "$(run)" 0
ok "open: one ticket" "$(only)" 1
ok "open: title" "$(field '[reboot] NAS_PROD' name)" "[reboot] NAS_PROD: kernel 6.12.119 → 6.12.120"
ok "open: Todo" "$(field '[reboot] NAS_PROD' state)" "$TODO"
ok "open: due +7 d" "$(field '[reboot] NAS_PROD' target_date)" "2026-12-10"
has "open: checklist in body" "$(field '[reboot] NAS_PROD' description_html)" "NAS checklist"
has "open: marker in body" "$(field '[reboot] NAS_PROD' description_html)" "reboot-ticket: key=reboot:NAS_PROD sig="
ok "open: one Telegram line" "$(tgn)" 1
has "open: Telegram names ticket + due" "$(cat "$W/tg.log")" "→ AINF-641, due 2026-12-10"
c=$(ncalls); NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW - 60)) $((T0 - 1800)) $((T0 - 86400))
ok "steady: rc" "$(run)" 0; ok "steady: zero Plane calls" "$(ncalls)" "$c"; ok "steady: no Telegram" "$(tgn)" 1
NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.121 $((NOW - 60)) $((NOW - 600)) $((T0 - 86400))
ok "update: rc" "$(run)" 0
ok "update: still one ticket" "$(only)" 1
ok "update: title in place" "$(field '[reboot] NAS_PROD' name)" "[reboot] NAS_PROD: kernel 6.12.119 → 6.12.121"
ok "update: no Telegram" "$(tgn)" 1; ok "update: calls GET+PATCH" "$(tail -2 "$W/calls.log" | cut -d' ' -f1 | tr '\n' ' ')" "GET PATCH "
c=$(ncalls); NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.121 6.12.121 $((NOW - 7200)) $((NOW - 600)) $((NOW - 900))
ok "stale cleared sample: rc" "$(run)" 0; ok "stale cleared sample never closes" "$(ncalls)" "$c"
setp NAS_PROD "" 6.12.121 6.12.121 $((NOW - 30)) $((NOW - 600)) $((NOW - 900))
ok "close: rc" "$(run)" 0
ok "close: Done" "$(field '[reboot] NAS_PROD' state)" "$DONE"
has "close: comment names the booted kernel" "$(pj "print(list(d.values())[0]['comments'])")" "into kernel 6.12.121"
ok "close: no Telegram" "$(tgn)" 1
c=$(ncalls); NOW=$((NOW + 1800)); ok "after close: rc" "$(run)" 0; ok "after close: zero calls" "$(ncalls)" "$c"

# --- NAS asleep: a stale sample still opens (the state cannot change while asleep)
reset; NOW=$T0
setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW - 36000)) $((NOW - 40000)) $((NOW - 90000))
ok "asleep open: rc" "$(run)" 0; ok "asleep: ticket opened from the last sample" "$(only)" 1
# --- a boot older than the ticket + need gone = rolled back: Cancelled only after the hold
NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.119 6.12.119 $((NOW - 30)) $((NOW - 900)) $((NOW - 90000))
c=$(ncalls); ok "rolled back (young): rc" "$(run)" 0; ok "rolled back (young): no call" "$(ncalls)" "$c"
NOW=$((NOW + 3600)); setp NAS_PROD "" 6.12.119 6.12.119 $((NOW - 30)) $((NOW - 4500)) $((NOW - 93600))
ok "rolled back (held): rc" "$(run)" 0; ok "rolled back: Cancelled" "$(field '[reboot] NAS_PROD' state)" "$CANC"
has "rolled back: comment" "$(pj "print(list(d.values())[0]['comments'])")" "no longer required"
# the same need comes back after the state file was lost: a ticket the BOT closed is not a decision
rm -f "$W/rs/state.json"; NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 4000)) $((NOW - 95000))
ok "bot-closed + state lost: rc" "$(run)" 0; ok "bot-closed + state lost: new ticket" "$(only) $(tgn)" "2 2"

# --- rollback-then-flip-back noise: the hold restarts on every flip of the profile
reset; NOW=$T0
setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 300)) $((NOW - 90000)); run >/dev/null
NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.119 6.12.119 $((NOW)) $((NOW - 600)) $((NOW - 90000)); run >/dev/null
NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 1500)) $((NOW - 90000)); run >/dev/null
ok "flip noise: no ticket, no write (one sweep search for that boot)" "$(writes) $(searches) $(tgn)" "0 1 0"
NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 3300)) $((NOW - 90000)); run >/dev/null
ok "flip noise: still holding at 55 min" "$(ncalls)" 1
NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 5100)) $((NOW - 90000)); run >/dev/null
ok "flip noise: opened once held" "$(only) $(tgn)" "1 1"

# --- fallback boot: booted == profile == old after the rollback → nothing at all
reset; NOW=$T0; setp NAS_PROD "" 6.12.119 6.12.119 $((NOW)) $((NOW - 9000)) $((NOW - 600))
ok "fallback boot: rc" "$(run)" 0; ok "fallback boot: no ticket, no write, one sweep search" "$(writes) $(searches) $(tgn)" "0 1 0"
NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.119 6.12.119 $((NOW)) $((NOW - 9000)) $((T0 - 600)); run >/dev/null
ok "sweep: once per boot" "$(ncalls)" 1

# --- human-moved ticket: never closed, one comment
reset; NOW=$T0
setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 9000)) $((NOW - 90000)); run >/dev/null
pj "t=list(d.values())[0]; t['state']='$INPROG'; json.dump(d, open(sys.argv[1],'w'))"
NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.120 6.12.120 $((NOW)) $((NOW - 9000)) $((NOW - 600))
ok "moved: rc" "$(run)" 0; ok "moved: state kept" "$(field '[reboot] NAS_PROD' state)" "$INPROG"
ok "moved: one comment" "$(ncom '[reboot] NAS_PROD')" 1; has "moved: says left to you" "$(pj "print(list(d.values())[0]['comments'])")" "left to you"
c=$(ncalls); NOW=$((NOW + 1800)); run >/dev/null; ok "moved: forgotten (no call)" "$(ncalls)" "$c"

# --- human-closed while still needed: never reopened for that need, a new kernel is a new ticket
reset; NOW=$T0
setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 9000)) $((NOW - 90000)); run >/dev/null
pj "t=list(d.values())[0]; t['state']='$CANC'; json.dump(d, open(sys.argv[1],'w'))"
NOW=$(date -d '2026-12-11 09:00' +%s); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((T0 - 9000)) $((T0 - 90000))
ok "human-closed: rc" "$(run)" 0; ok "human-closed: no overdue line" "$(tgn)" 1; ok "human-closed: not reopened" "$(only)" 1
c=$(ncalls); NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((T0 - 9000)) $((T0 - 90000)); run >/dev/null
ok "human-closed: decided, zero calls" "$(ncalls)" "$c"
NOW=$((NOW + 7200)); setp NAS_PROD kernel,modules 6.12.119 6.12.121 $((NOW)) $((NOW - 4000)) $((T0 - 90000)); run >/dev/null
ok "human-closed: new kernel → new ticket" "$(only) $(tgn)" "2 2"
# state lost: our closed ticket with the same need is found through its marker
rm -f "$W/rs/state.json"; pj "t=[x for x in d.values() if x['sequence_id']==642][0]; t['state']='$CANC'; json.dump(d, open(sys.argv[1],'w'))"
NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.121 $((NOW)) $((NOW - 5800)) $((T0 - 90000)); run >/dev/null
ok "state lost: closed marker = decided, nothing opened" "$(only) $(tgn)" "2 2"

# --- adoption of the hand-made AINF-639/640 (opened 2026-12-02, Todo, due 2026-12-09)
reset; NOW=$T0
python3 -I - "$W/plane.json" <<PY
import json, sys
d = {"f9a71fef-57ae-471b-9cef-1ee5b2a57539": {"id": "f9a71fef-57ae-471b-9cef-1ee5b2a57539", "sequence_id": 639, "name": "[reboot] NAS_PROD: kernel 6.12.119 → 6.12.120 (lock 348d45ed, deployed 2026-12-02)",
       "description_html": "<div><p>hand-made NAS text</p></div>", "state": "$TODO", "target_date": "2026-12-09", "priority": "medium", "comments": [], "created_at": "2026-12-02T16:45:00+01:00"},
     "8d164bd2-3211-41c2-91b8-74ae62df5793": {"id": "8d164bd2-3211-41c2-91b8-74ae62df5793", "sequence_id": 640, "name": "[reboot] VPS_PROD: kernel 6.18.65 → 6.18.66 (lock 348d45ed, deployed 2026-12-02)",
       "description_html": "<div><p>hand-made VPS text</p></div>", "state": "$TODO", "target_date": "2026-12-09", "priority": None, "comments": [], "created_at": "2026-12-02T16:47:00+01:00"},
     "aaaaaaaa-0000-0000-0000-000000000001": {"id": "aaaaaaaa-0000-0000-0000-000000000001", "sequence_id": 600, "name": "[reboot] NAS_PROD: kernel 6.12.100 → 6.12.101",
       "description_html": "<p>old, done</p>", "state": "$DONE", "target_date": "2026-11-01", "priority": None, "comments": []}}
json.dump(d, open(sys.argv[1], "w"))
PY
echo '[]' > "$W/prom.json"
sample NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW - 20)) "$(date -d '2026-12-02 16:37' +%s)" "$(date -d '2026-11-28 17:00' +%s)"
sample VPS_PROD kernel,modules 6.18.65 6.18.66 $((NOW - 20)) "$(date -d '2026-12-03 16:48' +%s)" "$(date -d '2026-11-28 18:00' +%s)"
ok "adopt: rc" "$(run)" 0
ok "adopt: no new ticket" "$(only)" 3
ok "adopt: no Telegram" "$(tgn)" 0
ok "adopt: titles kept" "$(field '[reboot] NAS_PROD: kernel 6.12.119' name)" "[reboot] NAS_PROD: kernel 6.12.119 → 6.12.120 (lock 348d45ed, deployed 2026-12-02)"
ok "adopt: due kept" "$(field '[reboot] VPS_PROD' target_date)" "2026-12-09"
has "adopt: hand text kept" "$(field '[reboot] VPS_PROD' description_html)" "hand-made VPS text"
has "adopt: marker added" "$(field '[reboot] VPS_PROD' description_html)" "reboot-ticket: key=reboot:VPS_PROD sig="
ok "adopt: no POST" "$(grep -c '^POST' "$W/calls.log")" 0
c=$(ncalls); NOW=$((NOW + 1800)); ok "adopt steady: rc" "$(run)" 0; ok "adopt steady: zero calls" "$(ncalls)" "$c"
NOW=$(date -d '2026-12-10 09:07' +%s); sed -i "s/\"value\": \[[0-9.]*, \"[0-9]*\"\]/\"value\": [$NOW, \"$NOW\"]/g" "$W/prom.json"
ok "overdue: rc" "$(run)" 0; ok "overdue: one line per node" "$(tgn)" 2
has "overdue: text" "$(cat "$W/tg.log")" "AINF-639 overdue since 2026-12-09"
NOW=$((NOW + 1800)); run >/dev/null; ok "overdue: sent once" "$(tgn)" 2
# Diego reboots the VPS: closed with the booted kernel, the NAS ticket stays
NOW=$((NOW + 1800)); echo '[]' > "$W/prom.json"
sample NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW - 7200)) "$(date -d '2026-12-02 16:37' +%s)" "$(date -d '2026-11-28 17:00' +%s)"
sample VPS_PROD "" 6.18.66 6.18.66 $((NOW - 20)) "$(date -d '2026-12-03 16:48' +%s)" $((NOW - 600))
ok "adopted close: rc" "$(run)" 0; ok "adopted close: VPS Done" "$(field '[reboot] VPS_PROD' state)" "$DONE"
ok "adopted close: NAS still Todo" "$(field '[reboot] NAS_PROD: kernel 6.12.119' state)" "$TODO"
has "adopted close: comment" "$(pj "print(d['8d164bd2-3211-41c2-91b8-74ae62df5793']['comments'])")" "into kernel 6.18.66"

# --- Plane down mid-run
reset; NOW=$T0; setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 9000)) $((NOW - 90000))
touch "$W/plane.down"; ok "plane down: rc 0 (a failed unit would count against a deploy)" "$(run)" 0; ok "plane down: status.json errors (Plane + no VPS sample)" "$(errs)" 2; ok "plane down: nothing sent" "$(tgn)" 0; rm -f "$W/plane.down"
echo 'after POST /work-items/$' > "$W/plane.failon"
ok "create response lost: rc 0" "$(run)" 0; ok "create response lost: ticket exists" "$(only)" 1; ok "create response lost: no Telegram yet" "$(tgn)" 0
NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((T0 - 9000)) $((T0 - 90000))
ok "create response lost: resumed rc" "$(run)" 0; ok "create response lost: no duplicate" "$(only)" 1; ok "create response lost: announced once" "$(tgn)" 1
NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.120 6.12.120 $((NOW)) $((T0 - 9000)) $((NOW - 600))
echo 'before POST /comments/$' > "$W/plane.failon"
ok "comment fails: rc 0" "$(run)" 0; ok "comment fails: still Todo" "$(field '[reboot] NAS_PROD' state)" "$TODO"
echo 'before PATCH /work-items/[0-9a-f-]+/$' > "$W/plane.failon"
ok "patch fails: rc 0" "$(run)" 0; ok "patch fails: one comment" "$(ncom '[reboot] NAS_PROD')" 1
ok "resume: rc" "$(run)" 0; ok "resume: only the missing VPS sample left as an error" "$(errs)" 1; ok "resume: Done" "$(field '[reboot] NAS_PROD' state)" "$DONE"; ok "resume: still one comment" "$(ncom '[reboot] NAS_PROD')" 1

# --- Telegram retry
reset; NOW=$T0; setp VPS_PROD kernel,modules 6.18.65 6.18.66 $((NOW)) $((NOW - 9000)) $((NOW - 90000))
touch "$W/relay.down"; ok "relay down: rc 0" "$(run)" 0; ok "relay down: ticket opened" "$(only)" 1; ok "relay down: nothing sent" "$(tgn)" 0
c=$(ncalls); NOW=$((NOW + 1800)); run >/dev/null; ok "relay still down: kept" "$(tgn)" 0; ok "relay down: no Plane call" "$(ncalls)" "$c"
rm -f "$W/relay.down"; NOW=$((NOW + 1800)); run >/dev/null; ok "relay back: sent once" "$(tgn)" 1
NOW=$((NOW + 1800)); run >/dev/null; ok "relay back: not repeated" "$(tgn)" 1

# --- blocked lock → [deploy] ticket, no hold; closes when the node no longer reports it
reset; NOW=$T0; setp NAS_PROD "" 6.12.119 6.12.119 $((NOW)) $((NOW - 60)) $((NOW - 90000)) 0123456789abcdef
ok "blocked: rc" "$(run)" 0; ok "blocked: title" "$(field '[deploy] NAS_PROD' name)" "[deploy] NAS_PROD: lock 01234567 needs a boot-mode deploy"
has "blocked: -b workflow" "$(field '[deploy] NAS_PROD' description_html)" "-s -b"; ok "blocked: Telegram" "$(tgn)" 1
NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.120 6.12.120 $((NOW)) $((NOW - 60)) $((NOW - 600))
ok "blocked cleared: rc" "$(run)" 0; ok "blocked cleared: Done" "$(field '[deploy] NAS_PROD' state)" "$DONE"

# --- Prometheus down: nothing decided, rc 1
reset; touch "$W/prom.down"; ok "prometheus down: rc 0" "$(run)" 0; ok "prometheus down: no Plane call" "$(ncalls)" 0; ok "prometheus down: status.json errors" "$(errs)" 1

# --- a permanent failure: rc 0 for transient errors, rc 1 once the last clean run is older than 24 h
reset; NOW=$T0; echo '[]' > "$W/prom.json"; sample NAS_PROD "" 6.12.119 6.12.119 $((NOW)) $((NOW - 9000)) $((NOW - 600))
sample VPS_PROD "" 6.18.66 6.18.66 $((NOW)) $((NOW - 9000)) $((NOW - 600))
ok "clean run: rc 0, no error" "$(FAIL_AFTER=86400 run)|$(errs)" "0|0"
touch "$W/prom.down"; NOW=$((NOW + 23 * 3600)); ok "down 23 h: rc 0" "$(FAIL_AFTER=86400 run)" 0
NOW=$((NOW + 2 * 3600)); ok "down 25 h: rc 1" "$(FAIL_AFTER=86400 run)" 1
rm -f "$W/prom.down"; setp NAS_PROD "" 6.12.119 6.12.119 $((NOW)) $((NOW - 9000)) $((NOW - 600))
ok "no sample for VPS_PROD counts as an error" "$(FAIL_AFTER=86400 run)|$(errs)" "1|1"
sample VPS_PROD "" 6.18.66 6.18.66 $((NOW)) $((NOW - 9000)) $((NOW - 600)); ok "both reporting again: rc 0" "$(FAIL_AFTER=86400 run)|$(errs)" "0|0"
reset; NOW=$T0; touch "$W/prom.down"; ok "first run ever failing: rc 0 (24 h from the first run)" "$(FAIL_AFTER=86400 run)" 0

# --- search: limit 1000; a full page is refused (no ticket, rc 0)
reset; NOW=$T0; setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 9000)) $((NOW - 90000))
run >/dev/null; ok "search asks for 1000" "$(cat "$W/search.limit")" 1000
reset; touch "$W/search.flood"; setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 9000)) $((NOW - 90000))
ok "search full: rc 0" "$(run)" 0; ok "search full: no ticket" "$(only) $(writes) $(tgn)" "0 0 0"; has "search full: logged" "$(cat "$W/out")" "hit its limit (1000)"

# --- update keeps what a human wrote outside the bot's block (also after the editor re-serialised the tags)
reset; NOW=$T0; setp NAS_PROD kernel,modules 6.12.119 6.12.120 $((NOW)) $((NOW - 9000)) $((NOW - 90000)); run >/dev/null
pj "t=list(d.values())[0]; t['description_html']='<p>human top</p>'+t['description_html'].replace('<p><code>reboot-ticket-begin','<p class=\"x\"><code class=\"y\">reboot-ticket-begin')+'<p>human bottom</p>'; json.dump(d, open(sys.argv[1],'w'))"
NOW=$((NOW + 1800)); setp NAS_PROD kernel,modules 6.12.119 6.12.121 $((NOW)) $((NOW - 9000)) $((NOW - 90000)); run >/dev/null
dd=$(field '[reboot] NAS_PROD' description_html)
ok "block update: human text kept, block replaced once" "$(printf '%s' "$dd" | grep -o 'human top\|human bottom\|6\.12\.121\|reboot-ticket-begin' | sort | uniq -c | tr -s ' ' | tr '\n' ',')" " 3 6.12.121, 1 human bottom, 1 human top, 1 reboot-ticket-begin,"
ok "block update: old kernel gone from the body" "$(printf '%s' "$dd" | grep -c '<code>6.12.120</code>')" 0

# --- the node was rebooted before any run adopted the hand-made ticket: closed by the sweep, no Telegram
reset; NOW=$T0
python3 -I - "$W/plane.json" <<PY
import json, sys
d = {"f9a71fef-57ae-471b-9cef-1ee5b2a57539": {"id": "f9a71fef-57ae-471b-9cef-1ee5b2a57539", "sequence_id": 639, "name": "[reboot] NAS_PROD: kernel 6.12.119 → 6.12.120 (lock 348d45ed, deployed 2026-12-02)",
       "description_html": "<div><p>hand-made NAS text</p></div>", "state": "$TODO", "target_date": "2026-12-09", "priority": "medium", "comments": [], "created_at": "2026-12-02T16:45:00.123456+01:00"},
     "bbbbbbbb-0000-0000-0000-000000000002": {"id": "bbbbbbbb-0000-0000-0000-000000000002", "sequence_id": 650, "name": "[reboot] NAS_PROD: something opened after the boot",
       "description_html": "<p>later</p>", "state": "$TODO", "target_date": "2026-12-20", "priority": None, "comments": [], "created_at": "2026-12-03T12:00:00+01:00"}}
json.dump(d, open(sys.argv[1], "w"))
PY
setp NAS_PROD "" 6.12.120 6.12.120 $((NOW - 30)) "$(date -d '2026-12-02 16:37' +%s)" "$(date -d '2026-12-03 10:00' +%s)"
ok "sweep: rc" "$(run)" 0
ok "sweep: AINF-639 Done" "$(field '[reboot] NAS_PROD: kernel 6.12.119' state)" "$DONE"
has "sweep: closing comment with the booted kernel" "$(ncom '[reboot] NAS_PROD: kernel 6.12.119')|$(pj "print(d['f9a71fef-57ae-471b-9cef-1ee5b2a57539']['comments'])")" "1|"
has "sweep: comment text" "$(pj "print(d['f9a71fef-57ae-471b-9cef-1ee5b2a57539']['comments'])")" "into kernel 6.12.120"
ok "sweep: ticket opened after the boot untouched" "$(field '[reboot] NAS_PROD: something' state)" "$TODO"
ok "sweep: no Telegram" "$(tgn)" 0
c=$(ncalls); NOW=$((NOW + 1800)); setp NAS_PROD "" 6.12.120 6.12.120 $((NOW - 30)) "$(date -d '2026-12-02 16:37' +%s)" "$(date -d '2026-12-03 10:00' +%s)"; run >/dev/null
ok "sweep: not repeated for the same boot" "$(ncalls)" "$c"

echo "reboot-ticket-test: $pass passed, $fail failed"
[ "$fail" = 0 ]
