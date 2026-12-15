"""Build-time tests for infra-bot's /svc (run from infra-bot.nix checkPhase).
No network: svc_run and send are replaced."""
import importlib.util
import sys

sys.path.insert(0, ".")
spec = importlib.util.spec_from_file_location("infra_bot", "infra-bot.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

m.SVC_NAMES = ["calibre", "romm", "akucraft-survival"]
m.SVC_SSH_TARGET = "u@h"
m.ADMIN_USER_IDS = {"1"}

# parse: only configured names and known states survive
assert m.svc_parse_list("calibre running\nromm stopped\nevil running\ncalibre\nakucraft-survival absent\nromm exploded") == {
    "calibre": "running", "romm": "stopped", "akucraft-survival": "absent"}

calls = []
replies = {("list",): (True, "calibre running\nromm stopped\nakucraft-survival absent"),
           ("status", "calibre"): (True, "calibre running"),
           ("status", "romm"): (True, "romm stopped"),
           ("status", "akucraft-survival"): (True, "akucraft-survival absent")}


def fake_run(args, timeout=30):
    calls.append(tuple(args))
    return replies[tuple(args)]


sent = []
m.svc_run = fake_run
m.send = lambda text, thread=None, reply_to=None, reply_markup=None: (sent.append((text, reply_markup)) or {"message_id": 7})

out = m.cmd_svc([], user="2")
assert "🟢 calibre" in out and "⚪ romm" in out and "▫️ akucraft-survival" in out, out
assert m.cmd_svc(["list"], user="2") == out

# /svc only lists now and points at the new commands, without reaching ssh
calls.clear()
assert m.cmd_svc(["start", "romm"], user="1") == "Use /start romm" and not calls
assert m.cmd_svc(["restart", "romm"], user="1").startswith("usage") and not calls

# /start and /stop: stubs for the worker, which runs inline here
edits = []
m.edit = lambda mid, text, reply_markup=None: edits.append(text)


class InlineThread:
    def __init__(self, target, daemon=None):
        self.target = target

    def start(self):
        self.target()


m.threading.Thread = InlineThread
m.SVC_ALIASES = {"emulators": "romm"}
m.SVC_LINKS = {"romm": "https://rom.example"}
m.SVC_STOP_CONFIRM = {"akucraft-survival"}
act = m.cmd_svc_action

# admin gate and closed list come before anything reaches the node
calls.clear()
assert "admins" in act("start", ["romm"], user="2") and not calls
assert "Unknown service" in act("start", ["../../etc"], user="1") and not calls
assert "Unknown service" in act("stop", ["jellyfin"], user="1") and not calls
assert act("start", ["a", "b"], user="1").startswith("usage") and not calls

# no-op requests send nothing to the node beyond status
sent.clear(); m.PENDING.clear()
assert "already running" in act("start", ["calibre"], user="1")
assert "already stopped" in act("stop", ["romm"], user="1")
assert "not installed" in act("start", ["akucraft-survival"], user="1")
assert not sent and not m.PENDING

# no name: buttons only for admins, only what the action applies to
assert "romm (emulators)" in act("start", [], user="2") and not sent
assert act("start", [], user="1") is None
assert [b["callback_data"] for r in sent[-1][1]["inline_keyboard"] for b in r] == ["svcgo:start:romm"]
assert act("stop", [], user="1") is None
assert [b["callback_data"] for r in sent[-1][1]["inline_keyboard"] for b in r] == ["svcgo:stop:calibre"]

# alias, no confirmation, link on success, busy cleared
replies[("start", "romm")] = (True, "")
sent.clear(); edits.clear()
assert act("start", ["EMULATORS"], user="1") is None
assert ("start", "romm") in calls and not m.PENDING and not m.SVC_BUSY
assert "🟢" in edits[-1] and "https://rom.example" in edits[-1], edits

# in flight: a second request does not reach compose
m.SVC_BUSY.add("romm"); calls.clear()
assert "in progress" in act("start", ["romm"], user="1") and not calls
m.SVC_BUSY.clear()

# failed start with containers up is yellow, with none is red
replies[("start", "romm")] = (False, "dependency failed")
replies[("status", "romm")] = (True, "romm running")
m.svc_confirmed({"action": "start", "name": "romm", "user": "1", "message_id": 7})
assert edits[-1].startswith("🟡") and "/stop romm" in edits[-1], edits
replies[("status", "romm")] = (True, "romm stopped")
m.svc_confirmed({"action": "start", "name": "romm", "user": "1", "message_id": 7})
assert edits[-1].startswith("🔴") and "dependency failed" in edits[-1] and not m.SVC_BUSY, edits

# stop: at once, except the confirm list
replies[("stop", "calibre")] = (True, "")
assert act("stop", ["calibre"], user="1") is None and edits[-1].startswith("⚪") and not m.PENDING
replies[("status", "akucraft-survival")] = (True, "akucraft-survival running")
calls.clear(); sent.clear()
assert act("stop", ["akucraft-survival"], user="1") is None
assert ("stop", "akucraft-survival") not in calls and len(m.PENDING) == 1
p = next(iter(m.PENDING.values()))
assert (p["kind"], p["action"], p["name"], p["user"]) == ("svc", "stop", "akucraft-survival", "1")
assert sent[-1][1]["inline_keyboard"][0][0]["callback_data"].startswith("svc:")
m.PENDING.clear()

# buttons: toast for a non-admin before ssh, junk rejected, admin takes the command path
toasts = []
real_telegram = m.telegram
m.telegram = lambda method, timeout=20, **kw: toasts.append(kw.get("text"))
calls.clear()
m.handle_callback({"id": "q", "data": "svcgo:start:romm", "from": {"id": 2}, "message": {"message_id": 9}})
assert toasts[-1].startswith("⛔") and not calls
m.handle_callback({"id": "q", "data": "svcgo:start:../x", "from": {"id": 1}, "message": {"message_id": 9}})
assert toasts[-1] == "expired" and not calls
m.handle_callback({"id": "q", "data": "svcgo:start:calibre", "from": {"id": 1}, "message": {"message_id": 9}})
assert toasts[-1] == "on it…" and ("status", "calibre") in calls
assert "already running" in sent[-1][0]
m.telegram = real_telegram

# unreachable node: asleep inside the window, red outside it
m.svc_run = lambda args, timeout=30: (False, "ssh: connect timed out")
m.in_sleep_window = lambda now=None: True
assert "asleep" in m.cmd_svc([], user="2")
m.in_sleep_window = lambda now=None: False
assert "cannot reach" in m.cmd_svc([], user="2")
assert m.svc_states() is None
print("infra-bot /svc /start /stop tests: ok")

# ---- /ai: status for everyone, set = admins + closed preset list + confirm
m.AI_HOST = "nas"
ST = {"preset": "model-a-256k", "state": "loaded",
      "gpu": {"vram_used_mb": 22016, "vram_total_mb": 24576, "util_pct": 0, "temp_c": 36},
      "presets": [{"id": "off", "label": "Off", "vram_est": "0 GB"},
                  {"id": "model-b", "label": "Model B", "vram_est": "~22 GB"},
                  {"id": "model-a-256k", "label": "Model A", "vram_est": "22.0 GB"}]}
GATE = {"loaded": "model-a-256k", "grace_s": 300.0, "inflight": {}, "idle_s": {"model-a-256k": 30.0}, "queue": []}
m.ai_fetch = lambda: (ST, GATE)
sent.clear(); m.PENDING.clear()
assert m.cmd_ai([], user="2") is None and len(sent) == 1
out, kb = sent[0]
assert "▶ <code>model-a-256k</code>" in out and "VRAM 21.5/24 GB" in out and "used 30 s ago" in out, out
assert [b["callback_data"] for row in kb["inline_keyboard"] for b in row] == ["aiset:off", "aiset:model-b"], kb
sent.clear()
assert "admins" in m.cmd_ai(["set", "model-b"], user="2") and not sent
assert "Unknown preset" in m.cmd_ai(["set", "../x"], user="1") and not sent
assert "already the preset" in m.cmd_ai(["set", "model-a-256k"], user="1") and not sent
assert m.cmd_ai(["set", "model-b"], user="1") is None and len(sent) == 1
assert "used 30 s ago" in sent[0][0] and sent[0][1]["inline_keyboard"][0][0]["callback_data"].startswith("ai:")
p = next(iter(m.PENDING.values()))
assert (p["kind"], p["name"], p["user"]) == ("ai", "model-b", "1")
# a preset button = /ai set: non-admins get a toast, admins a confirmation
answers = []
m.telegram = lambda method, timeout=20, **kw: answers.append(kw.get("text"))
sent.clear(); m.PENDING.clear()
m.handle_callback({"id": "q", "data": "aiset:model-b", "from": {"id": 2}, "message": {"message_id": 9}})
assert answers[-1].startswith("⛔") and not sent and not m.PENDING, answers
m.handle_callback({"id": "q", "data": "aiset:model-b", "from": {"id": 1}, "message": {"message_id": 9}})
assert answers[-1] == "confirm below" and len(sent) == 1 and len(m.PENDING) == 1
m.handle_callback({"id": "q", "data": "aiset:model-a-256k", "from": {"id": 1}, "message": {"message_id": 9}})
assert "already the preset" in answers[-1] and "<b>" not in answers[-1], answers
GATE.update(idle_s={"model-a-256k": 900.0})
assert m.ai_busy(GATE) == ""
GATE.update(inflight={"model-a-256k": 2})
assert m.ai_busy(GATE) == "2 request(s) running on model-a-256k"
m.ai_fetch = lambda: (None, None)
m.in_sleep_window = lambda now=None: True
assert "asleep" in m.cmd_ai([], user="2")
m.in_sleep_window = lambda now=None: False
assert "does not answer" in m.cmd_ai(["set", "model-b"], user="1")
print("infra-bot /ai tests: ok")


# ---------------------------------------------------------------------------
# /lost + stale nodes (AINF-496): no sudo, no Telegram
# ---------------------------------------------------------------------------
import json as _json
NOW = 2_000_000_000
DAY = 86400
hs_nodes_data = [
    {"id": 1, "name": "nixosaku", "user": "DESK", "online": True, "last_seen": NOW - 100 * DAY},
    {"id": 2, "name": "pixel-9a", "user": "Android_Akunito", "online": False, "last_seen": NOW - 8 * DAY},
    {"id": 3, "name": "android-aga", "user": "Android_Aga", "online": False, "last_seen": NOW - 32 * DAY},
    {"id": 4, "name": "nixosaga", "user": "Laptop_Aga", "online": False, "last_seen": NOW - 42 * DAY},
    {"id": 5, "name": "edge", "user": "X", "online": False, "last_seen": NOW - 30 * DAY},
    {"id": 6, "name": "vps-prod", "user": "VPS_PROD", "online": True, "last_seen": NOW},
]
hs_calls = []


def fake_hs(args, timeout=30):
    hs_calls.append(tuple(args))
    if args == ["list"]:
        return True, _json.dumps(hs_nodes_data)
    return True, f"{args[0]} {args[1]}: ok"


m.hs_run = fake_hs
m.HS_ADMIN = True
m.STALE_DAYS = 30
m.STALE_IGNORE = {"nixosaga"}
# online excluded even if old, ignore list honoured, exactly-30-days not stale, 32 days stale
st = m.stale_nodes(hs_nodes_data, now=NOW)
assert [n["name"] for n in st] == ["android-aga"], st
text, kb = m.stale_report(now=NOW)
assert "android-aga" in text and kb["inline_keyboard"][0][0]["callback_data"] == "hsx:3", (text, kb)
m.STALE_IGNORE = set()
assert [n["name"] for n in m.stale_nodes(hs_nodes_data, now=NOW)] == ["nixosaga", "android-aga"]

# admin gate on the command and on the buttons; nothing reaches the wrapper for a non-admin
hs_calls.clear()
assert m.cmd_lost(["pixel-9a"], user="2").startswith("⛔") and not hs_calls
answers = []
m.telegram = lambda method, timeout=20, **kw: answers.append(kw.get("text"))
m.handle_callback({"data": "hsx:3", "from": {"id": 2}, "id": "q", "message": {"message_id": 9}})
assert answers[-1].startswith("⛔") and not hs_calls
m.handle_callback({"data": "hsu:3", "from": {"id": 2}, "id": "q", "message": {"message_id": 9}})
assert not any(c[0] == "restore" for c in hs_calls)

# confirm flow: /lost asks, Cancel does nothing, Yes expires, Undo restores; kind hs never hits the restart branch
sent.clear(); edits.clear()
assert m.cmd_lost(["pixel-9a"], user="1") is None
nonce = [k for k, v in m.PENDING.items() if v.get("kind") == "hs"][-1]
m.handle_callback({"data": f"hs:{nonce}:no", "from": {"id": 1}, "id": "q"})
assert not any(c[0] == "expire" for c in hs_calls) and "cancelled" in edits[-1]
assert m.cmd_lost(["2"], user="1") is None
nonce = [k for k, v in m.PENDING.items() if v.get("kind") == "hs"][-1]
m.handle_callback({"data": f"hs:{nonce}:yes", "from": {"id": 1}, "id": "q"})
assert ("expire", "2") in hs_calls and "Expire <b>pixel-9a</b> done" in edits[-1], edits[-1]
m.handle_callback({"data": "hsu:2", "from": {"id": 1}, "id": "q", "message": {"message_id": 9}})
assert ("restore", "2") in hs_calls
# a stale confirmation is refused
assert m.cmd_lost(["android-aga"], user="1") is None
nonce = [k for k, v in m.PENDING.items() if v.get("kind") == "hs"][-1]
m.PENDING[nonce]["created"] -= m.CONFIRM_TTL + 1
before = len([c for c in hs_calls if c[0] == "expire"])
m.handle_callback({"data": f"hs:{nonce}:yes", "from": {"id": 1}, "id": "q"})
assert len([c for c in hs_calls if c[0] == "expire"]) == before and "expired" in edits[-1]
# unknown name → usage with the node list, no action
assert m.cmd_lost(["nope"], user="1").startswith("usage")
print("hs tests ok")

# /secnews relay (AINF-533): only SECNEWS_IPS, alerts vs weekly topic, node header prepended
import io, json as _json
class FakeReq(m.Handler):
    def __init__(self, host, body, ip="100.64.0.5"):
        self.path = "/secnews"; self.client_address = (ip, 1)
        raw = _json.dumps(body).encode()
        self.headers = {"Content-Length": str(len(raw))}; self.rfile = io.BytesIO(raw); self.out = []
        self._host = host
    def _caller(self): return self.client_address[0], self._host
    def _json(self, code, obj): self.out.append((code, obj))
m.NODE_MAP = {"nixosaku": "desk", "yoga": "yoga"}
m.THREAD_ALERTS, m.THREAD_WEEKLY = "11", "22"
posted = []
m.send = lambda text, thread=None, reply_to=None, reply_markup=None: posted.append((text, thread)) or {"message_id": 1}
r = FakeReq("nixosaku", {"text": "<b>x</b>"}); r.do_POST()
assert r.out[-1][0] == 200 and posted[-1][1] == "11" and posted[-1][0].startswith("🛡️ <b>secnews</b> · desk"), (r.out, posted)
r = FakeReq("nixosaku", {"text": "w", "topic": "weekly"}); r.do_POST()
assert posted[-1][1] == "22"
n = len(posted)
r = FakeReq("yoga", {"text": "spoof"}, ip="100.64.0.16"); r.do_POST()
assert r.out[-1][0] == 403 and len(posted) == n
r = FakeReq("desk", {"text": "spoof by name"}, ip="100.64.0.30"); r.do_POST()  # a device named like a node
assert r.out[-1][0] == 403 and len(posted) == n
r = FakeReq("nixosaku", {"text": ""}); r.do_POST()
assert r.out[-1][0] == 400
print("secnews relay tests ok")

# /notify relay (AINF-703): plain text escaped by the bot, urgent -> Alerts topic, else Deploys; any tailnet peer
m.THREAD_DEPLOYS = "33"
def notify(host, body, ip="100.64.0.5"):
    r = FakeReq(host, body, ip=ip); r.path = "/notify"; r.do_POST(); return r.out[-1]
assert notify("nixosaku", {"title": "Login <needed>", "body": "a & <b>", "urgent": True, "hostname": "nixosaku"})[0] == 200
assert posted[-1] == ("🚨 <b>Login &lt;needed&gt;</b> · desk\na &amp; &lt;b&gt;", "11"), posted[-1]
assert notify("nixosaku", {"title": "t", "body": "b"})[0] == 200 and posted[-1] == ("🔔 <b>t</b> · desk\nb", "33"), posted[-1]
assert notify("nixosaku", {"title": "t", "body": "b", "urgent": "yes"})[0] == 200 and posted[-1][1] == "33"  # only JSON true is urgent
notify("nixosaku", {"title": "t", "body": "b", "hostname": "other"})
assert posted[-1][0].startswith("⚠️ <i>relayed by nixosaku, message claims other</i>"), posted[-1]
n = len(posted)
assert notify("nixosaku", {"title": "", "body": "b"})[0] == 400 and len(posted) == n
assert notify(None, {"title": "t"})[0] == 403 and len(posted) == n
assert len(notify("nixosaku", {"title": "x" * 999, "body": "y" * 9999})) and len(posted[-1][0]) < 3300
# urgent into Alerts only from SECNEWS_IPS; any other tailnet peer lands in Deploys
m.SECNEWS_IPS = {"100.64.0.5"}
assert notify("yoga", {"title": "t", "body": "b", "urgent": True}, ip="100.64.0.16")[0] == 200 and posted[-1][1] == "33", posted[-1]
assert notify("nixosaku", {"title": "t", "body": "b", "urgent": True})[0] == 200 and posted[-1][1] == "11"
# 3000 '&' -> 15000 escaped chars: capped after escaping, never a broken entity at the cut
assert notify("nixosaku", {"title": "&" * 300, "body": "&" * 3000})[0] == 200
t = posted[-1][0]
head, _, tail = t.partition("\n")
assert len(t) < 3400 and tail.endswith("&amp;") and len(tail) <= 3000 and "&am<" not in t, (len(t), tail[-10:])
assert head.count("&amp;") == 40, head.count("&amp;")
assert m.cut_escaped("ab&amp;cd", 5) == "ab" and m.cut_escaped("ab&amp;cd", 7) == "ab&amp;" and m.cut_escaped("abc", 5) == "abc"
# hostname claim capped
notify("nixosaku", {"title": "t", "body": "b", "hostname": "x" * 500})
assert "claims " + "x" * 64 + "</i>" in posted[-1][0], posted[-1][0][:120]
# non-object JSON -> 400 on every POST path
n = len(posted)
for path in ("/notify", "/deploy", "/secnews"):
    r = FakeReq("nixosaku", ["a"]); r.path = path; r.do_POST()
    assert r.out[-1][0] == 400 and len(posted) == n, (path, r.out)
print("notify relay tests ok")
