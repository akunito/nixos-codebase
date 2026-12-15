#!/usr/bin/env python3
"""reboot-ticket (AINF-637 phase 5, docs/akunito/plans/lock-rollout.md §5): one Plane ticket per node and need.

Runs every 30 min on VPS_PROD (system/app/reboot-ticket.nix, non-root, state in its StateDirectory). Reads
`last_over_time(nixos_reboot_state[2d])` from the local Prometheus (written every minute on each node by
scripts/reboot-signal.sh through host-health; 2 d so the sleeping NAS keeps its last value) and keeps, per profile:
  reboot:<P>  `[reboot] <P>: kernel A → B` while kernel / kernel-modules / kernel-params / rootless dockerd differ
  deploy:<P>  `[deploy] <P>: lock X needs a boot-mode deploy` while the lock phase is `blocked` (switch inhibitor)
Plane is called only on a transition (open, content change, overdue, close), never to poll: AINF-460, API listings
bloated Plane's activity log. Rules:
  - open only after the need has held HOLD on the node (sample time − profile link mtime: a deploy that is rolled back
    flips it for minutes); state Todo, target_date = today + DUE_DAYS, body = the node's checklist + a marker line
  - before opening, the open tickets whose title starts with the prefix are ADOPTED (search endpoint, then one GET per
    candidate): a hand-made one gets the marker appended, keeps its title, body and due date, and no Telegram
  - node rebooted before any run saw the need (no state for it, fresh sample, need gone): once per boot, the open
    `[reboot] <P>:` tickets created before that boot are closed with the closing comment (no Telegram)
  - content change before the reboot: title + the bot's begin/end block edited in place, text a human added outside
    the block kept (adopted, human-moved, or block not found: title + comment), no Telegram
  - close (comment naming the booted kernel, state Done) only on a fresh sample from a boot newer than the ticket and
    only while the ticket is in the state the bot left it; moved by a human → one comment, then forgotten; closed or
    cancelled by a human → that need is decided and nothing reopens it (a new kernel is a new need)
  - need gone without a reboot (profile rolled back) for HOLD → Cancelled with a comment
  - Telegram (infra-bot relay POST /deploy, Deploys topic; the bot holds the token): one line at open, one when
    overdue; a failed send stays queued in the state and is retried every run
Every Plane write is followed by a state save, so a run that dies half-way resumes without repeating a write.
Prometheus/Plane errors and a node without a sample in the lookback are logged and retried; the run exits 0 until
the last clean run is older than --fail-after (24 h), then 1, so the failed-unit alert fires for a permanent failure
(post-deploy-check ignores this unit, so a deploy's suite or second pass never counts it). status.json: last_run,
last_ok, errors.
Tests: scripts/tests/reboot-ticket-test.sh (stub Prometheus/Plane/relay; REBOOT_TICKET_NOW fixes the clock).
"""
import argparse, html, json, os, re, sys, time, urllib.parse, urllib.request
from datetime import date, datetime, timedelta

PROJECT = "ea5c0b30-a3ab-4ab3-bd11-a4b47d3d7171"  # AINF
TODO = "69bc01c0-6337-4cc0-a1c5-17f83509b178"
DONE = "f0ce952c-3f08-4fe7-b140-a3569b66fc32"
CANCELLED = "304b2d52-b3ef-4819-abd2-ad4174d5065f"
GROUP = {TODO: "unstarted", DONE: "completed", CANCELLED: "cancelled"}
MARK = "reboot-ticket:"
MARK_RE = re.compile(r"reboot-ticket: key=(\S+) sig=([^\s<]+)")
BEGIN = "reboot-ticket-begin"
# tolerant of the editor re-serialising <p>/<code> with attributes after a human edit in the UI
BLOCK_RE = re.compile(r"<p[^>]*>\s*<code[^>]*>reboot-ticket-begin</code>\s*</p>.*?<p[^>]*>\s*<code[^>]*>reboot-ticket: key=\S+ sig=[^\s<]+</code>\s*</p>", re.S)
SEARCH_LIMIT = 1000  # the fork's IssueSearchEndpoint: name__icontains, no pagination, [:limit] without a server cap
esc = html.escape


def log(msg):
    print(msg, flush=True)


class Plane:
    def __init__(self, env_file):
        e = {}
        with open(env_file) as f:
            for line in f:
                k, _, v = line.strip().partition("=")
                if k.startswith("PLANE_"):
                    e[k] = v.strip().strip('"').strip("'")
        self.base = f'{e["PLANE_BASE_URL"].rstrip("/")}/api/v1/workspaces/{e["PLANE_WORKSPACE_SLUG"]}'
        self.key = e["PLANE_API_KEY"]

    def call(self, method, path, body=None):
        req = urllib.request.Request(self.base + path, data=None if body is None else json.dumps(body).encode(), method=method,
                                     headers={"Content-Type": "application/json", "X-API-Key": self.key})
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.loads(r.read() or b"{}")

    def item(self, tid, rest=""):
        return f"/projects/{PROJECT}/work-items/{tid}/{rest}"

    def get(self, tid):
        t = self.call("GET", self.item(tid) + "?expand=state")
        st = t.get("state")
        sid, grp = (st.get("id"), st.get("group")) if isinstance(st, dict) else (st, GROUP.get(st, "unstarted"))
        return {"id": t.get("id") or tid, "name": t.get("name") or "", "seq": t.get("sequence_id"), "state": sid,
                "group": grp, "due": t.get("target_date"), "desc": t.get("description_html") or "", "created": t.get("created_at")}

    def search(self, prefix):
        """Titles containing prefix in AINF (name icontains, server side). A full page means it may be cut: refuse."""
        q = urllib.parse.urlencode({"search": prefix, "project_id": PROJECT, "limit": SEARCH_LIMIT})
        res = self.call("GET", f"/work-items/search/?{q}").get("issues")
        if not isinstance(res, list):
            raise RuntimeError("Plane search returned no list")
        if len(res) >= SEARCH_LIMIT:
            raise RuntimeError(f"Plane search for {prefix!r} hit its limit ({SEARCH_LIMIT}): refusing to decide on a cut list (archive old tickets)")
        return [r for r in res if (r.get("name") or "").startswith(prefix) and str(r.get("project_id")) == PROJECT]

    def create(self, body):
        return self.call("POST", f"/projects/{PROJECT}/work-items/", body)

    def patch(self, tid, body):
        return self.call("PATCH", self.item(tid), body)

    def comment(self, tid, text):
        return self.call("POST", self.item(tid, "comments/"), {"comment_html": text})


class Run:
    def __init__(self, a):
        self.a = a
        self.now = float(os.environ.get("REBOOT_TICKET_NOW") or time.time())
        self.today = datetime.fromtimestamp(self.now).date()
        self.path = os.path.join(a.state_dir, "state.json")
        try:
            with open(self.path) as f:
                self.st = json.load(f)
        except FileNotFoundError:
            self.st = {}
        self.st.setdefault("keys", {}); self.st.setdefault("decided", {}); self.st.setdefault("telegram", [])
        self.st.setdefault("known_closed", [])
        self.checklists = json.load(open(a.checklists)) if a.checklists else {}
        self._plane = None
        self.errors = 0

    @property
    def plane(self):
        if self._plane is None:
            self._plane = Plane(self.a.plane_env)
        return self._plane

    def save(self):
        tmp = self.path + ".tmp"
        with open(tmp, "w") as o:
            json.dump(self.st, o, indent=1, sort_keys=True); o.flush(); os.fsync(o.fileno())
        os.replace(tmp, self.path)

    def tg(self, text):
        self.st["telegram"].append({"text": text, "queued": int(self.now)})
        self.save()

    def flush_tg(self):
        left = []
        for m in self.st["telegram"]:
            if left:  # keep the order: once one fails, the rest wait for the next run
                left.append(m); continue
            try:
                req = urllib.request.Request(self.a.relay, data=json.dumps({"text": m["text"]}).encode(),
                                             headers={"Content-Type": "application/json"}, method="POST")
                urllib.request.urlopen(req, timeout=20).read()
                log(f"telegram sent: {m['text'][:120]}")
            except Exception as ex:
                log(f"telegram failed, kept for the next run: {ex}")
                left.append(m)
        if left != self.st["telegram"]:
            self.st["telegram"] = left; self.save()

    # ---- samples -------------------------------------------------------------------------------------------------
    def samples(self):
        q = urllib.parse.urlencode({"query": f"last_over_time(nixos_reboot_state[{self.a.lookback}])"})
        with urllib.request.urlopen(f"{self.a.prom}/api/v1/query?{q}", timeout=30) as r:
            d = json.load(r)
        if d.get("status") != "success":
            raise RuntimeError(f"prometheus: {d}")
        best = {}
        for s in d["data"]["result"]:
            m, v = s["metric"], float(s["value"][1])
            p = m.get("profile")
            if p and (p not in best or v > best[p]["ts"]):
                best[p] = {**m, "ts": v}
        return best

    # ---- what a key wants ----------------------------------------------------------------------------------------
    def want(self, kind, prof, s):
        """-> None (no need) or {sig, title, body, tg}."""
        if kind == "deploy":
            lock = s.get("blocked_lock") or ""
            if not lock:
                return None
            title = f"[deploy] {prof}: lock {lock[:8]} needs a boot-mode deploy"
            body = (f"<p>The deploy of flake.lock <code>{esc(lock[:12])}</code> on {esc(prof)} was refused by a switch inhibitor "
                    "(phase <code>blocked</code>): a live switch would break the running system, so it needs a boot-mode deploy and a reboot.</p>"
                    "<ol><li><code>ssh -A … \"cd ~/.dotfiles &amp;&amp; ./install.sh ~/.dotfiles " + esc(prof) + " -s -b\"</code> (stages the generation, nothing activated)</li>"
                    "<li>Reboot (checklist below), then <code>./install.sh ~/.dotfiles " + esc(prof) + " -s</code> again without <code>-b</code> (Home Manager + hooks).</li>"
                    "<li>This ticket closes itself once the node records the lock as <code>deployed</code>: the run without <code>-b</code> after the reboot does that "
                    "(<code>-b</code> itself writes neither the phase nor last-deploy.json), and so does any later deploy that activates this lock.</li></ol>")
            return {"sig": lock, "title": title, "body": body + self.checklist(prof), "tg": f"lock {lock[:8]} needs a boot-mode deploy"}
        reasons = [r for r in (s.get("reasons") or "").split(",") if r]
        if not reasons:
            return None
        bk, ck = s.get("booted_kernel") or "?", s.get("configured_kernel") or "?"
        parts = []
        if "kernel" in reasons or "modules" in reasons:
            parts.append(f"kernel {bk} → {ck}" if bk != ck else f"kernel modules rebuilt ({ck})")
        if "params" in reasons:
            parts.append("kernel params")
        if "docker-restart" in reasons:
            parts.append(f"docker restart ({s.get('docker_running') or '?'} → {s.get('docker_configured') or '?'})")
        what = ", ".join(parts)
        sig = "|".join([",".join(sorted(reasons)), bk, ck, s.get("modules_id") or "", s.get("docker_configured") or ""]).replace(" ", "_")
        rows = "".join(f"<li>{esc(r)}</li>" for r in reasons)
        body = (f"<p>{esc(prof)} runs kernel <code>{esc(bk)}</code>; its next boot (system profile) has <code>{esc(ck)}</code>. "
                f"What a reboot picks up:</p><ul>{rows}</ul>"
                "<p>A switch is not a reboot: kernel, initrd, LUKS unlock, ZFS module and GPU driver are proven only at the next boot. "
                "<code>docker-restart</code> alone: <code>systemctl --user restart docker</code> as the owner also clears it (bounces every container).</p>"
                "<p>This ticket closes itself (comment with the kernel actually booted) on the first sample after a reboot.</p>")
        return {"sig": sig, "title": f"[reboot] {prof}: {what}", "body": body + self.checklist(prof), "tg": what}

    def checklist(self, prof):
        c = self.checklists.get(prof)
        return f"<p><strong>Checklist for {esc(prof)}:</strong></p>{c}" if c else ""

    @staticmethod
    def marker(key, sig):
        return f"<p><code>{MARK} key={key} sig={esc(sig)}</code></p>"

    def block(self, key, w):
        return f"<p><code>{BEGIN}</code></p>" + w["body"] + self.marker(key, w["sig"])

    # ---- the reconciler ------------------------------------------------------------------------------------------
    def step(self, kind, prof, s):
        key = f"{kind}:{prof}"
        k = self.st["keys"].get(key)
        fresh = s is not None and self.now - s["ts"] <= self.a.fresh
        w = self.want(kind, prof, s) if s is not None else None
        hold = 0 if kind == "deploy" else self.a.hold
        held = s is not None and s["ts"] - float(s.get("since") or 0) >= hold
        if k is None:
            if w is None:
                if fresh:
                    self.st["decided"].pop(key, None)
                    if kind == "reboot" and self.st.setdefault("swept", {}).get(key) != s.get("boot_time"):
                        self.sweep(key, prof, s)
                return
            if self.st["decided"].get(key) == w["sig"]:
                return
            if not held:
                log(f"{key}: need seen, holding ({int(s['ts'] - float(s.get('since') or 0))} s of {hold})")
                return
            return self.open(key, kind, prof, w)
        if k.get("closing"):
            return self.close(key, k, k["closing"]["why"], k["closing"]["state"])
        if w is not None:
            if w["sig"] != k["sig"] and fresh and kind == "reboot" and float(s.get("boot_time") or 0) > k["opened"]:
                # rebooted since the ticket, and a new need already: that ticket's reboot happened → close it; the new
                # need opens its own ticket after the hold
                return self.close(key, k, f"rebooted at {self.fmt(s.get('boot_time'))} into kernel {s.get('booted_kernel')}", DONE)
            if w["sig"] != k["sig"]:
                self.update(key, k, w)
            return self.overdue(key, k, w)
        if not fresh:
            return  # e.g. the NAS asleep: nothing is closed on an old sample
        if kind == "reboot" and float(s.get("boot_time") or 0) > k["opened"]:
            return self.close(key, k, f"rebooted at {self.fmt(s.get('boot_time'))} into kernel {s.get('booted_kernel')}; the next boot matches the running system", DONE)
        if kind == "deploy":
            return self.close(key, k, "the lock is no longer blocked on the node (booted into it, or a later deploy activated it)", DONE)
        if held:  # need gone without a reboot: the profile went back to the booted system
            return self.close(key, k, "no longer required: the system profile is back on the booted system (deploy rolled back)", CANCELLED)

    @staticmethod
    def fmt(ts):
        try:
            return datetime.fromtimestamp(float(ts)).strftime("%Y-%m-%d %H:%M")
        except (TypeError, ValueError):
            return "?"

    def sweep(self, key, prof, s):
        """Once per boot with no need and no ticket in the state: open `[reboot] <P>:` tickets created before this boot
        were satisfied by it (e.g. a hand-made one the node was rebooted for before any run adopted it)."""
        p = self.plane
        boot = float(s.get("boot_time") or 0)
        for c in p.search(f"[reboot] {prof}:"):
            if c["id"] in self.st["known_closed"]:
                continue
            t = p.get(c["id"])
            if t["group"] not in ("completed", "cancelled"):
                try:
                    created = datetime.fromisoformat(t["created"].replace("Z", "+00:00")).timestamp()
                except (AttributeError, ValueError):
                    created = None
                if created is None or created >= boot:
                    continue
                seq = c.get("sequence_id")
                self.st["keys"][key] = {"id": t["id"], "seq": seq, "opened": created, "due": t["due"], "bot_state": t["state"],
                                        "sig": "", "origin": "adopted"}
                self.save()
                log(f"{key}: AINF-{seq} predates the boot that satisfied it: adopted and closed")
                self.close(key, self.st["keys"][key], f"rebooted at {self.fmt(boot)} into kernel {s.get('booted_kernel')}; the next boot matches the running system", DONE)
                continue
            self.st["known_closed"].append(c["id"])
        self.st["swept"][key] = s.get("boot_time"); self.save()

    def open(self, key, kind, prof, w):
        prefix = f"[{kind}] {prof}:"
        p = self.plane
        creating = self.st.setdefault("creating", {}).get(key)
        adopted = None
        for c in sorted(p.search(prefix), key=lambda c: c.get("sequence_id") or 0):
            if c["id"] in self.st["known_closed"]:
                continue
            t = p.get(c["id"])
            if t["group"] in ("completed", "cancelled"):
                m = MARK_RE.search(t["desc"])
                if m and m.group(1) == key and html.unescape(m.group(2)) == w["sig"]:
                    log(f"{key}: AINF-{c.get('sequence_id')} was closed for this exact need: decided, nothing opened")
                    self.st["decided"][key] = w["sig"]; self.st["creating"].pop(key, None); self.save()
                    return
                self.st["known_closed"].append(c["id"]); self.save()
                continue
            if adopted is None:
                adopted = (c, t)
            else:
                log(f"{key}: AINF-{c.get('sequence_id')} is another open {prefix} ticket (close it by hand)")
        if adopted:
            c, t = adopted
            seq = c.get("sequence_id")
            m = MARK_RE.search(t["desc"])
            mine = bool(m and m.group(1) == key)
            if not mine:
                p.patch(t["id"], {"description_html": t["desc"] + self.marker(key, w["sig"])})
            due = t["due"]
            if not due:
                due = (self.today + timedelta(days=self.a.due_days)).isoformat()
                p.patch(t["id"], {"target_date": due})
            self.st["keys"][key] = {"id": t["id"], "seq": seq, "opened": self.now, "due": due, "bot_state": t["state"],
                                    "sig": (html.unescape(m.group(2)) if mine else w["sig"]), "origin": "bot" if mine else "adopted"}
            self.st["creating"].pop(key, None)
            self.save()
            log(f"{key}: adopted AINF-{seq} ({'our marker' if mine else 'hand-made, marker added'}), due {due}")
            if mine and creating:  # our own create whose response was lost: it was never announced
                self.tg(f"🔁 <b>{esc(prof)} {kind}</b>: {esc(w['tg'])} → AINF-{seq}, due {due}")
            if self.st["keys"][key]["sig"] != w["sig"]:
                self.update(key, self.st["keys"][key], w)
            return
        due = (self.today + timedelta(days=self.a.due_days)).isoformat()
        self.st["creating"][key] = {"sig": w["sig"], "ts": int(self.now)}; self.save()
        d = p.create({"name": w["title"][:250], "description_html": self.block(key, w),
                      "state": TODO, "priority": "medium", "target_date": due})
        seq = d.get("sequence_id")
        self.st["keys"][key] = {"id": d["id"], "seq": seq, "opened": self.now, "due": due, "bot_state": TODO,
                                "sig": w["sig"], "origin": "bot"}
        self.st["creating"].pop(key, None)
        self.save()
        log(f"{key}: opened AINF-{seq}: {w['title']} (due {due})")
        self.tg(f"🔁 <b>{esc(prof)} {kind}</b>: {esc(w['tg'])} → AINF-{seq}, due {due}")

    def update(self, key, k, w):
        p = self.plane
        t = p.get(k["id"])
        if t["group"] in ("completed", "cancelled"):
            return self.human_closed(key, k)
        b = BLOCK_RE.search(t["desc"]) if t["state"] == k["bot_state"] and k["origin"] == "bot" else None
        if b:
            p.patch(k["id"], {"name": w["title"][:250], "description_html": t["desc"][:b.start()] + self.block(key, w) + t["desc"][b.end():]})
            log(f"{key}: AINF-{k['seq']} edited in place: {w['title']}")
        else:
            m = MARK_RE.search(t["desc"])
            if m and m.group(1) == key and t["state"] == k["bot_state"]:
                p.patch(k["id"], {"name": w["title"][:250], "description_html": t["desc"][:m.start()] + f"{MARK} key={key} sig={esc(w['sig'])}" + t["desc"][m.end():]})
            p.comment(k["id"], "<p><b>reboot-ticket update</b></p>" + w["body"])
            log(f"{key}: AINF-{k['seq']} {'adopted' if k['origin'] == 'adopted' else 'moved by a human'}: update as a comment")
        k["sig"] = w["sig"]; self.save()

    def overdue(self, key, k, w):
        if date.fromisoformat(k["due"]) >= self.today or k.get("overdue_sent") == k["due"]:
            return
        t = self.plane.get(k["id"])
        if t["group"] in ("completed", "cancelled"):
            return self.human_closed(key, k)
        if t["due"] and t["due"] != k["due"]:
            k["due"] = t["due"]; self.save()
            if date.fromisoformat(t["due"]) >= self.today:
                log(f"{key}: AINF-{k['seq']} due moved to {t['due']}")
                return
        k["overdue_sent"] = k["due"]; self.save()
        kind, prof = key.split(":", 1)
        self.tg(f"⏰ <b>{esc(prof)} {kind}</b>: AINF-{k['seq']} overdue since {k['due']} ({esc(w['tg'])})")

    def human_closed(self, key, k):
        log(f"{key}: AINF-{k['seq']} was closed by a human: decided, never reopened for this need")
        self.st["decided"][key] = k["sig"]
        self.st["known_closed"].append(k["id"])
        del self.st["keys"][key]; self.save()

    def close(self, key, k, why, state):
        p = self.plane
        k["closing"] = {"why": why, "state": state, **(k.get("closing") or {})}
        self.save()
        t = p.get(k["id"])
        if t["group"] in ("completed", "cancelled"):
            log(f"{key}: AINF-{k['seq']} already closed by a human; need gone")
        elif t["state"] != k["bot_state"]:
            if not k["closing"].get("commented"):
                p.comment(k["id"], f"<p>reboot-ticket: {esc(why)}. The ticket was moved by a human, so it is left to you.</p>")
            log(f"{key}: AINF-{k['seq']} moved by a human: commented, not closed")
        else:
            if not k["closing"].get("commented"):
                p.comment(k["id"], f"<p>reboot-ticket: {esc(why)}.</p>")
                k["closing"]["commented"] = True; self.save()
            # the marker is retired with the close: after a lost state file only a HUMAN closure reads as "decided"
            p.patch(k["id"], {"state": state, "description_html": t["desc"].replace(MARK + " key=", "reboot-ticket-closed: key=")})
            log(f"{key}: AINF-{k['seq']} closed ({'Done' if state == DONE else 'Cancelled'}): {why}")
        self.st["known_closed"].append(k["id"])
        del self.st["keys"][key]; self.save()

    def main(self):
        try:
            sm = self.samples()
        except Exception as ex:
            log(f"prometheus unreachable: {ex} — nothing decided, retried next run")
            self.errors += 1
            self.flush_tg()
            return self.status()
        for prof in self.a.profiles:
            s = sm.get(prof)
            if s is None:
                self.errors += 1  # a node that stopped reporting can never get its ticket
                log(f"{prof}: no nixos_reboot_state sample in {self.a.lookback}")
            for kind in ("reboot", "deploy"):
                try:
                    self.step(kind, prof, s)
                except Exception as ex:  # Plane down mid-run: the state holds what was done; the next run resumes
                    self.errors += 1
                    log(f"{kind}:{prof}: Plane call failed: {ex} — retried next run")
        self.st["known_closed"] = self.st["known_closed"][-200:]
        self.save()
        self.flush_tg()
        return self.status()

    def status(self):
        f = os.path.join(self.a.state_dir, "status.json")
        try:
            old = json.load(open(f))
        except Exception:
            old = {}
        first = old.get("first_run") or int(self.now)
        ok = int(self.now) if not self.errors else (old.get("last_ok") or first)
        st = {"last_run": int(self.now), "errors": self.errors, "last_ok": ok, "first_run": first,
              "telegram_pending": len(self.st["telegram"])}
        with open(f + ".tmp", "w") as o:
            json.dump(st, o)
        os.replace(f + ".tmp", f)
        if self.now - ok > self.a.fail_after:
            log(f"no clean run for {int((self.now - ok) / 3600)} h: exit 1 (failed-unit alert)")
            return 1
        return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--prom", default="http://127.0.0.1:9090")
    ap.add_argument("--relay", default="http://100.64.0.6:8765/deploy")
    ap.add_argument("--plane-env", default=os.path.join(os.environ.get("CREDENTIALS_DIRECTORY", "/run/credentials"), "plane"))
    ap.add_argument("--state-dir", default=os.environ.get("STATE_DIRECTORY", "/var/lib/reboot-ticket"))
    ap.add_argument("--checklists", help="JSON {profile: html}")
    ap.add_argument("--profiles", default="NAS_PROD,VPS_PROD")
    ap.add_argument("--hold", type=float, default=3600, help="seconds the need must hold on the node before a ticket")
    ap.add_argument("--due-days", type=int, default=7)
    ap.add_argument("--fresh", type=float, default=900, help="a sample older than this never closes a ticket")
    ap.add_argument("--lookback", default="2d")
    ap.add_argument("--fail-after", type=float, default=86400, help="exit 1 once the last clean run is older than this")
    a = ap.parse_args()
    a.profiles = [p for p in a.profiles.split(",") if p]
    os.makedirs(a.state_dir, exist_ok=True)
    sys.exit(Run(a).main())


if __name__ == "__main__":
    main()
