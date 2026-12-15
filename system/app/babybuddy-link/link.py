#!/usr/bin/env python3
# Baby Buddy "Login with Pocket ID" link service (AINF-572, design + Opus audit in
# docs/akunito/plans/babybuddy-pocketid-app-login.md). Stdlib only. Behind nginx-local:
#   GET/POST /link   gated by tinyauth (Remote-User = Pocket ID username)  -> mint a one-time code bound to the app's
#                    PKCE challenge; GET only renders a confirmation form (a drive-by GET must not mint codes),
#                    POST needs Origin == our origin + an HMAC form token.
#   POST /redeem     ungated, JSON {code, verifier} from the app -> rotates the device account's DRF token through
#                    the SECURITY DEFINER function public.akunito_rotate_device_token (role babybuddy-link, peer auth).
# Trusts Remote-User: the port must stay nginx-only (firewallLoopbackNginxOnlyPorts), bound to 127.0.0.1 only.
import base64
import hashlib
import hmac
import html
import json
import os
import re
import secrets
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

ORIGIN = os.environ["BB_ORIGIN"]
ACCOUNTS = json.loads(os.environ["BB_ACCOUNTS"])  # Pocket ID username -> Baby Buddy device account
PACKAGE = os.environ["BB_APP_PACKAGE"]
PSQL = os.environ["BB_PSQL"]
PORT = int(os.environ.get("BB_PORT", "3016"))
B64_43 = re.compile(r"[A-Za-z0-9_-]{43}")  # 32 bytes, base64url, no padding
TOKEN_RE = re.compile(r"[0-9a-f]{40}")
CODE_TTL, FORM_TTL, MAX_CODES, MAX_REDEEMS_PER_MIN = 120, 300, 10, 10
FORM_KEY = secrets.token_bytes(32)  # per process: a restart invalidates open forms and codes, by design
LOCK = threading.Lock()
CODES: dict[str, tuple[str, str, float]] = {}  # code -> (challenge, account, expires)
REDEEMS: list[float] = []

CSP = "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"
STYLE = ("body{font:17px/1.5 system-ui,sans-serif;max-width:32rem;margin:2rem auto;padding:0 16px;background:#fff;"
         "color:#111}@media (prefers-color-scheme:dark){body{background:#111;color:#eee}}"
         "a.b,button{display:inline-block;font:inherit;padding:.9rem 1.3rem;border:0;border-radius:.5rem;"
         "background:#2a6;color:#fff;text-decoration:none}")


def b64(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


def form_token(user: str, challenge: str, ts: int) -> str:
    return b64(hmac.new(FORM_KEY, f"{user}\0{challenge}\0{ts}".encode(), hashlib.sha256).digest())


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def page(title: str, body: str) -> str:
    return (f'<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" '
            f'content="width=device-width,initial-scale=1"><title>{title}</title><style>{STYLE}</style></head>'
            f"<body><h1>{title}</h1>{body}</body></html>")


def rotate(account: str) -> str | None:
    try:
        r = subprocess.run([PSQL, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-v", f"u={account}", "-d", "babybuddy"],
                           input="select public.akunito_rotate_device_token(:'u');\n",
                           capture_output=True, text=True, timeout=10)
    except subprocess.TimeoutExpired:
        log("rotate: psql timeout")
        return None
    key = r.stdout.strip()
    if r.returncode != 0 or not TOKEN_RE.fullmatch(key):
        log(f"rotate: failed rc={r.returncode} {r.stderr.strip()[:200]}")
        return None
    return key


class Handler(BaseHTTPRequestHandler):
    server_version = "bb-link"
    sys_version = ""
    timeout = 10

    def log_message(self, fmt, *args):  # never log request lines: codes travel in bodies, keep it that way
        pass

    def send(self, status: int, body: str, ctype: str = "text/html; charset=utf-8") -> None:
        data = body.encode()
        self.send_response(status)
        for k, v in (("Content-Type", ctype), ("Content-Length", str(len(data))), ("Cache-Control", "no-store"),
                     ("Referrer-Policy", "same-origin"), ("X-Content-Type-Options", "nosniff"),
                     ("Cross-Origin-Opener-Policy", "same-origin"), ("Content-Security-Policy", CSP)):
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def fail(self, status: int) -> None:
        self.send(status, page("Login failed", "<p>Go back to the app and try again.</p>"))

    def body(self, limit: int) -> bytes | None:
        try:
            n = int(self.headers.get("Content-Length", "-1"))
        except ValueError:
            return None
        if n < 0 or n > limit:
            return None
        return self.rfile.read(n)

    def account(self) -> tuple[str, str] | None:
        user = self.headers.get("Remote-User", "")
        return (user, ACCOUNTS[user]) if user in ACCOUNTS else None

    def do_GET(self):
        path, _, query = self.path.partition("?")
        if path != "/link":
            return self.fail(404)
        who = self.account()
        if who is None:
            return self.fail(404)
        challenge = (parse_qs(query).get("challenge") or [""])[0]
        if not B64_43.fullmatch(challenge):
            return self.fail(400)
        ts = int(time.time())
        tok = form_token(who[0], challenge, ts)
        self.send(200, page("Baby Buddy", (
            f"<p>Log this phone in as <b>{html.escape(who[1])}</b>? Any other phone logged in as that account "
            "will be logged out.</p>"
            '<form method="post" action="/android/link">'
            f'<input type="hidden" name="challenge" value="{challenge}">'
            f'<input type="hidden" name="ts" value="{ts}"><input type="hidden" name="t" value="{tok}">'
            "<button>Log in this phone</button></form>")))

    def do_POST(self):
        path = self.path.partition("?")[0]
        if path == "/link":
            return self.post_link()
        if path == "/redeem":
            return self.post_redeem()
        return self.fail(404)

    def post_link(self):
        who = self.account()
        if who is None:
            return self.fail(404)
        if self.headers.get("Origin") != ORIGIN:
            return self.fail(400)
        if not self.headers.get("Content-Type", "").startswith("application/x-www-form-urlencoded"):
            return self.fail(415)
        raw = self.body(2048)
        if raw is None:
            return self.fail(400)
        f = {k: v[0] for k, v in parse_qs(raw.decode("ascii", "replace")).items()}
        challenge, tok = f.get("challenge", ""), f.get("t", "")
        try:
            ts = int(f.get("ts", ""))
        except ValueError:
            return self.fail(400)
        if (not B64_43.fullmatch(challenge) or not B64_43.fullmatch(tok) or not 0 <= time.time() - ts <= FORM_TTL
                or not hmac.compare_digest(tok, form_token(who[0], challenge, ts))):
            return self.fail(400)
        now = time.time()
        with LOCK:
            for c in [c for c, (_, _, exp) in CODES.items() if exp < now]:
                del CODES[c]
            if len(CODES) >= MAX_CODES:
                return self.fail(429)
            code = b64(secrets.token_bytes(32))
            CODES[code] = (challenge, who[1], now + CODE_TTL)
        log(f"link: code minted for {who[1]} (by {who[0]})")
        intent = f"intent://login#Intent;scheme=akunito-babybuddy;package={PACKAGE};S.code={code};end"
        self.send(200, page("Baby Buddy", (
            "<p>Tap the button to finish logging in. It works for the next two minutes.</p>"
            f'<p><a class="b" href="{intent}">Open the app</a></p>')))

    def post_redeem(self):
        if not self.headers.get("Content-Type", "").startswith("application/json"):
            return self.send(415, "{}", "application/json")
        raw = self.body(512)
        try:
            req = json.loads(raw) if raw is not None else None
        except ValueError:
            req = None
        code = req.get("code") if isinstance(req, dict) else None
        verifier = req.get("verifier") if isinstance(req, dict) else None
        if not (isinstance(code, str) and isinstance(verifier, str)
                and B64_43.fullmatch(code) and B64_43.fullmatch(verifier)):
            return self.send(400, "{}", "application/json")
        now = time.time()
        with LOCK:
            REDEEMS[:] = [t for t in REDEEMS if t > now - 60]  # failed redeems only: a stray client can't lock us out
            if len(REDEEMS) >= MAX_REDEEMS_PER_MIN:
                return self.send(429, "{}", "application/json")
            entry = CODES.pop(code, None)  # single use, popped before checking: a failed attempt burns the code
            ok = (entry is not None and entry[2] >= now
                  and hmac.compare_digest(b64(hashlib.sha256(verifier.encode()).digest()), entry[0]))
            if not ok:
                REDEEMS.append(now)
        if not ok:
            if entry is not None:
                log(f"redeem: refused for {entry[1]}")
            return self.send(400, "{}", "application/json")
        account = entry[1]
        key = rotate(account)
        if key is None:
            return self.send(500, "{}", "application/json")
        log(f"redeem: new token issued for {account}")
        self.send(200, json.dumps({"url": ORIGIN + "/", "api_key": key}), "application/json")


if __name__ == "__main__":
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
