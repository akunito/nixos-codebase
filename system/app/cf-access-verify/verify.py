#!/usr/bin/env python3
# Cloudflare Access JWT verifier behind nginx auth_request (system/app/cf-access-verify.nix). The origin re-checks the
# identity Access already checked, so the public vhost stays closed if the Access application is deleted or opened.
# Contract with nginx: 204 + X-Auth-User = allow; anything else denies (401 bad/missing token, 403 email not allowed,
# 503 no usable JWKS — nginx turns that into 500). Never log tokens or emails: journald is shipped off-host (AINF-498).
import json
import math
import os
import re
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import jwt
from cryptography.hazmat.primitives.asymmetric.rsa import RSAPublicKey
from jwt.algorithms import RSAAlgorithm

LEEWAY = 30            # s, on exp/nbf/iat
MAX_TOKEN = 8192
MAX_JWKS = 65536
REFETCH_MIN = 60       # an unknown kid triggers at most one JWKS fetch per minute
REFRESH = 3600
RETRY = 60
MAX_AGE = 86400        # keys not re-confirmed by a fetch for a day are dropped: a long JWKS outage denies everything
TEAM_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,62}")
SAFE_PATH = re.compile(r"[^A-Za-z0-9/._~%-]")


def log(msg):
    print(msg, file=sys.stderr, flush=True)


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **kw):  # the JWKS integrity rests on TLS to the team domain: follow nothing
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


class Verifier:
    def __init__(self, team, aud, users, certs_url=None, mono=time.monotonic):
        if not isinstance(team, str) or not TEAM_RE.fullmatch(team):
            raise ValueError("team domain must be the <team> of <team>.cloudflareaccess.com")
        if not isinstance(aud, str) or not aud.strip():
            raise ValueError("aud is empty: refusing to start")
        if not isinstance(users, dict) or not users or not all(
                isinstance(k, str) and k.isascii() and "@" in k and isinstance(v, str) and v for k, v in users.items()):
            raise ValueError("users must map at least one ASCII email to a local user name")
        self.iss = f"https://{team}.cloudflareaccess.com"
        self.certs = certs_url or self.iss + "/cdn-cgi/access/certs"
        self.aud = aud.strip()
        # ASCII-only, lower() exact: casefold/NFKC would let U+212A KELVIN SIGN, U+017F long s or ß variants match.
        self.users = {k.strip().lower(): v for k, v in users.items()}
        self.mono = mono
        self.keys = {}
        self.fetched = -math.inf
        self.tried = -math.inf
        self.lock = threading.Lock()

    def fetch(self):
        with self.lock:
            now = self.mono()
            if now - self.tried < REFETCH_MIN:
                return False
            self.tried = now
        try:
            req = urllib.request.Request(self.certs, headers={"User-Agent": "cf-access-verify", "Accept": "application/json"})
            with _OPENER.open(req, timeout=5) as r:
                if r.status != 200:
                    raise ValueError(f"HTTP {r.status}")
                body = r.read(MAX_JWKS + 1)
            if len(body) > MAX_JWKS:
                raise ValueError("JWKS too large")
            keys = {}
            for j in json.loads(body).get("keys", []):
                if (not isinstance(j, dict) or j.get("kty") != "RSA" or j.get("alg", "RS256") != "RS256"
                        or j.get("use", "sig") != "sig" or not isinstance(j.get("kid"), str) or not j["kid"]):
                    continue
                k = RSAAlgorithm.from_jwk(j)
                if isinstance(k, RSAPublicKey) and k.key_size >= 2048:
                    keys[j["kid"]] = k
            if not keys:
                raise ValueError("no usable RSA key")
        except Exception as e:  # noqa: BLE001 — any failure keeps the old set until MAX_AGE
            log(f"JWKS fetch failed: {type(e).__name__}: {str(e)[:120]}")
            return False
        with self.lock:
            self.keys = keys
            self.fetched = self.mono()
        return True

    def _key(self, kid):
        with self.lock:
            if self.mono() - self.fetched >= MAX_AGE:
                return None, False
            return self.keys.get(kid), True

    def key_for(self, kid):
        k, fresh = self._key(kid)
        if k is None:
            self.fetch()
            k, fresh = self._key(kid)
        return k, fresh

    def check(self, token):
        """-> (status, local user or None, reason)."""
        if not token:
            return 401, None, "no-token"
        if len(token) > MAX_TOKEN:
            return 401, None, "too-long"
        try:
            hdr = jwt.get_unverified_header(token)
        except jwt.PyJWTError:
            return 401, None, "malformed"
        if hdr.get("alg") != "RS256":
            return 401, None, "alg"
        kid = hdr.get("kid")
        if not isinstance(kid, str) or not kid:
            return 401, None, "no-kid"
        key, fresh = self.key_for(kid)
        if key is None:
            return (401, None, "unknown-kid") if fresh else (503, None, "no-jwks")
        try:
            claims = jwt.decode(token, key, algorithms=["RS256"], audience=self.aud, issuer=self.iss, leeway=LEEWAY,
                                options={"require": ["exp", "iat", "iss", "aud"], "verify_signature": True})
        except jwt.ExpiredSignatureError:
            return 401, None, "expired"
        except jwt.ImmatureSignatureError:
            return 401, None, "not-yet-valid"
        except jwt.InvalidAudienceError:
            return 401, None, "aud"
        except jwt.InvalidIssuerError:
            return 401, None, "iss"
        except jwt.InvalidSignatureError:
            return 401, None, "signature"
        except jwt.MissingRequiredClaimError:
            return 401, None, "missing-claim"
        except jwt.PyJWTError as e:
            return 401, None, "invalid-" + type(e).__name__
        email = claims.get("email")
        if not isinstance(email, str) or not email:
            return 403, None, "no-email"  # service tokens carry common_name, not email
        user = self.users.get(email.lower()) if email.isascii() else None
        if user is None:
            return 403, None, "email-not-allowed"
        return 204, user, "ok"

    def refresher(self, ok):
        while True:
            time.sleep(REFRESH if ok else RETRY)
            ok = self.fetch()


class DenyLog:
    """At most PER_MIN denial lines a minute; the next line carries how many were dropped."""
    PER_MIN = 30

    def __init__(self):
        self.lock = threading.Lock()
        self.window = 0
        self.n = 0
        self.dropped = 0

    def __call__(self, status, reason, method, path):
        with self.lock:
            w = int(time.monotonic() // 60)
            if w != self.window:
                self.window, self.n = w, 0
            if self.n >= self.PER_MIN:
                self.dropped += 1
                return
            self.n += 1
            extra = f" (+{self.dropped} not logged)" if self.dropped else ""
            self.dropped = 0
        log(f"DENY {status} {reason} {method} {path}{extra}")


def make_handler(verifier, deny):
    class Handler(BaseHTTPRequestHandler):
        server_version = "cf-access-verify"
        sys_version = ""

        def answer(self):
            if self.path != "/verify":
                status, user, reason = 404, None, "path"
            else:
                status, user, reason = verifier.check(self.headers.get("Cf-Access-Jwt-Assertion", "").strip())
            if status != 204:
                # The line ends up in a Telegram HTML message: nothing outside this set is ever logged.
                orig = SAFE_PATH.sub("?", self.headers.get("X-Original-URI", "")[:80])
                meth = re.sub(r"[^A-Z]", "?", self.headers.get("X-Original-Method", "")[:10])
                deny(status, reason, meth or "-", orig or "-")
            self.send_response(status)
            if user:
                self.send_header("X-Auth-User", user)
            self.send_header("Content-Length", "0")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()

        do_GET = do_HEAD = do_POST = do_PUT = do_PATCH = do_DELETE = do_OPTIONS = answer

        def log_message(self, *a):
            pass

    return Handler


def load(env):
    """Verifier + port from the environment and the LoadCredential file; any problem raises ValueError."""
    try:
        with open(os.path.join(env["CREDENTIALS_DIRECTORY"], "config"), "rb") as f:
            cfg = json.load(f)
        if not isinstance(cfg, dict):
            raise ValueError("config is not a JSON object")
        port = int(env["CFV_PORT"])
        if not 0 < port < 65536:
            raise ValueError("CFV_PORT out of range")
        return Verifier(env["CFV_TEAM"], cfg.get("aud", ""), cfg.get("users", {})), port
    except ValueError:
        raise
    except (OSError, KeyError, TypeError) as e:
        raise ValueError(f"{type(e).__name__}: {str(e)[:120]}") from None


def main():
    try:
        v, port = load(os.environ)
    except ValueError as e:  # json.JSONDecodeError is a ValueError
        log(f"config refused: {str(e)[:200]}")
        sys.exit(2)  # RestartPreventExitStatus in the unit: stays failed, the alert timer reports it
    ok = v.fetch()
    if not ok:
        log("no JWKS at start: every request is denied until a fetch succeeds")
    threading.Thread(target=v.refresher, args=(ok,), daemon=True).start()
    srv = ThreadingHTTPServer(("127.0.0.1", port), make_handler(v, DenyLog()))
    srv.daemon_threads = True
    log(f"listening on 127.0.0.1:{port}, iss {v.iss}")
    srv.serve_forever()


if __name__ == "__main__":
    main()
