#!/usr/bin/env python3
# Offline tests for verify.py: local RSA keys, JWKS served on 127.0.0.1. Run by the Nix build of the verifier
# (cf-access-verify.nix), so a failing test fails the VPS build. Usage: python3 -I test_verify.py
import base64
import http.client
import json
import os
import sys
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import jwt  # noqa: E402
from cryptography.hazmat.primitives import serialization  # noqa: E402
from cryptography.hazmat.primitives.asymmetric import rsa  # noqa: E402
from jwt.algorithms import RSAAlgorithm  # noqa: E402

import verify  # noqa: E402

TEAM = "testteam"
ISS = f"https://{TEAM}.cloudflareaccess.com"
AUD = "a" * 64
EMAIL = "Diego@Example.com"
USERS = {"diego@example.com": "akunito"}


def key():
    return rsa.generate_private_key(public_exponent=65537, key_size=2048)


K1, K2, K_OTHER = key(), key(), key()


def jwk(priv, kid):
    d = json.loads(RSAAlgorithm.to_jwk(priv.public_key()))
    d.update(kid=kid, alg="RS256", use="sig")
    return d


class JWKS:
    """Mutable JWKS served over HTTP; counts fetches."""
    def __init__(self):
        self.doc = {"keys": [jwk(K1, "k1")]}
        self.status = 200
        self.hits = 0
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                outer.hits += 1
                b = json.dumps(outer.doc).encode()
                self.send_response(outer.status)
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)

            def log_message(self, *a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}/cdn-cgi/access/certs"


def claims(**over):
    now = int(time.time())
    c = {"aud": [AUD], "email": EMAIL, "exp": now + 600, "iat": now - 5, "nbf": now - 5, "iss": ISS,
         "type": "app", "sub": "x"}
    c.update(over)
    return {k: v for k, v in c.items() if v is not None}


def tok(c=None, priv=K1, kid="k1", alg="RS256", **hdr):
    h = {"kid": kid} if kid is not None else {}
    h.update(hdr)
    return jwt.encode(c or claims(), priv, algorithm=alg, headers=h)


def b64(d):
    return base64.urlsafe_b64encode(json.dumps(d).encode()).rstrip(b"=").decode()


class Clock:
    def __init__(self):
        self.t = 1000.0

    def __call__(self):
        return self.t


class VerifierTest(unittest.TestCase):
    def setUp(self):
        self.jwks = JWKS()
        self.clock = Clock()
        self.v = verify.Verifier(TEAM, AUD, USERS, certs_url=self.jwks.url, mono=self.clock)

    def tearDown(self):
        self.jwks.srv.shutdown()
        self.jwks.srv.server_close()

    def check(self, t):
        return self.v.check(t)

    def test_valid(self):
        self.assertEqual(self.check(tok()), (204, "akunito", "ok"))

    def test_valid_without_nbf_and_aud_as_string(self):
        self.assertEqual(self.check(tok(claims(nbf=None, aud=AUD)))[0], 204)

    def test_wrong_aud(self):
        self.assertEqual(self.check(tok(claims(aud=["b" * 64])))[:2], (401, None))
        self.assertEqual(self.check(tok(claims(aud=["b" * 64])))[2], "aud")

    def test_missing_aud(self):
        self.assertEqual(self.check(tok(claims(aud=None)))[0], 401)

    def test_aud_substring_is_not_enough(self):
        self.assertEqual(self.check(tok(claims(aud=[AUD + "x"])))[0], 401)
        self.assertEqual(self.check(tok(claims(aud=AUD[:-1])))[0], 401)

    def test_wrong_iss(self):
        self.assertEqual(self.check(tok(claims(iss="https://evil.cloudflareaccess.com")))[::2], (401, "iss"))
        self.assertEqual(self.check(tok(claims(iss=ISS + "/")))[::2], (401, "iss"))
        self.assertEqual(self.check(tok(claims(iss=None)))[0], 401)

    def test_expired(self):
        now = int(time.time())
        self.assertEqual(self.check(tok(claims(exp=now - verify.LEEWAY - 5)))[::2], (401, "expired"))
        self.assertEqual(self.check(tok(claims(exp=None)))[::2], (401, "missing-claim"))

    def test_nbf_future(self):
        now = int(time.time())
        self.assertEqual(self.check(tok(claims(nbf=now + verify.LEEWAY + 60)))[::2], (401, "not-yet-valid"))

    def test_iat_future_and_missing(self):
        now = int(time.time())
        self.assertEqual(self.check(tok(claims(iat=now + verify.LEEWAY + 60)))[::2], (401, "not-yet-valid"))
        self.assertEqual(self.check(tok(claims(iat=None)))[::2], (401, "missing-claim"))

    def test_leeway_accepts_small_skew(self):
        now = int(time.time())
        self.assertEqual(self.check(tok(claims(exp=now - 5, nbf=now + 10, iat=now + 10)))[0], 204)

    def test_alg_none(self):
        t = b64({"alg": "none", "typ": "JWT", "kid": "k1"}) + "." + b64(claims()) + "."
        self.assertEqual(self.check(t)[::2], (401, "alg"))
        t = b64({"alg": "None", "kid": "k1"}) + "." + b64(claims()) + "."
        self.assertEqual(self.check(t)[::2], (401, "alg"))

    def test_hs256_with_public_key_as_secret(self):
        pem = K1.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
        import hashlib
        import hmac
        h, p = b64({"alg": "HS256", "typ": "JWT", "kid": "k1"}), b64(claims())
        sig = base64.urlsafe_b64encode(hmac.new(pem, f"{h}.{p}".encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
        forged = f"{h}.{p}.{sig}"
        self.assertEqual(self.check(forged)[::2], (401, "alg"))
        # Second layer: even if the header check were gone, PyJWT with algorithms=["RS256"] refuses it.
        k, _ = self.v.key_for("k1")
        with self.assertRaises(jwt.PyJWTError):
            jwt.decode(forged, k, algorithms=["RS256"], audience=AUD, issuer=ISS)

    def test_rs256_header_hs256_signature(self):
        pem = K1.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo)
        import hashlib
        import hmac
        h, p = b64({"alg": "RS256", "kid": "k1"}), b64(claims())
        sig = base64.urlsafe_b64encode(hmac.new(pem, f"{h}.{p}".encode(), hashlib.sha256).digest()).rstrip(b"=").decode()
        self.assertEqual(self.check(f"{h}.{p}.{sig}")[0], 401)

    def test_signed_by_other_key_same_kid(self):
        self.assertEqual(self.check(tok(priv=K_OTHER))[::2], (401, "signature"))

    def test_tampered_payload(self):
        h, _, s = tok().split(".")
        p = b64(claims(email="attacker@example.com"))
        self.assertEqual(self.check(f"{h}.{p}.{s}")[::2], (401, "signature"))

    def test_unknown_kid_refetch_rate_limited(self):
        self.assertEqual(self.check(tok())[0], 204)
        hits = self.jwks.hits
        self.assertEqual(self.check(tok(priv=K2, kid="k2"))[::2], (401, "unknown-kid"))
        self.assertEqual(self.check(tok(priv=K2, kid="k2"))[::2], (401, "unknown-kid"))
        self.assertEqual(self.jwks.hits, hits, "a refetch within REFETCH_MIN of the first fetch")
        # Rotation: the new key appears, and after REFETCH_MIN an unknown kid fetches once.
        self.jwks.doc = {"keys": [jwk(K1, "k1"), jwk(K2, "k2")]}
        self.clock.t += verify.REFETCH_MIN + 1
        self.assertEqual(self.check(tok(priv=K2, kid="k2"))[0], 204)
        self.assertEqual(self.jwks.hits, hits + 1)
        self.assertEqual(self.check(tok(priv=K2, kid="k2"))[0], 204)
        self.assertEqual(self.jwks.hits, hits + 1, "known kid must not fetch")

    def test_removed_key_is_dropped(self):
        self.assertEqual(self.check(tok())[0], 204)
        self.jwks.doc = {"keys": [jwk(K2, "k2")]}
        self.clock.t += verify.REFETCH_MIN + 1
        self.assertTrue(self.v.fetch())
        self.assertEqual(self.check(tok())[::2], (401, "unknown-kid"))

    def test_jwks_unreachable_no_cache(self):
        self.jwks.status = 500
        self.assertEqual(self.check(tok())[::2], (503, "no-jwks"))
        self.jwks.srv.shutdown()
        self.jwks.srv.server_close()
        self.clock.t += verify.REFETCH_MIN + 1
        self.assertEqual(self.check(tok())[::2], (503, "no-jwks"))
        self.jwks = JWKS()  # for tearDown

    def test_jwks_failure_keeps_cache_until_max_age(self):
        self.assertEqual(self.check(tok())[0], 204)
        self.jwks.status = 500
        self.clock.t += verify.REFETCH_MIN + 1
        self.assertFalse(self.v.fetch())
        self.assertEqual(self.check(tok())[0], 204)
        self.clock.t += verify.MAX_AGE
        self.assertEqual(self.check(tok())[::2], (503, "no-jwks"))

    def test_jwks_garbage_or_empty_keeps_old_set(self):
        self.assertEqual(self.check(tok())[0], 204)
        for doc in ({"keys": []}, {"keys": [{"kty": "oct", "k": "AAAA", "kid": "k1"}]}, {"nope": 1},
                    {"keys": [dict(jwk(K1, "k1"), alg="RS512")]}):
            self.jwks.doc = doc
            self.clock.t += verify.REFETCH_MIN + 1
            self.assertFalse(self.v.fetch(), doc)
            self.assertEqual(self.check(tok())[0], 204)

    def test_small_rsa_key_refused(self):
        small = rsa.generate_private_key(public_exponent=65537, key_size=1024)
        self.jwks.doc = {"keys": [jwk(small, "s")]}
        self.assertEqual(self.check(tok(priv=small, kid="s"))[::2], (503, "no-jwks"))

    def test_jwks_redirect_not_followed(self):
        target = self.jwks.url

        class R(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", target)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *a):
                pass

        srv = ThreadingHTTPServer(("127.0.0.1", 0), R)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            v = verify.Verifier(TEAM, AUD, USERS, certs_url=f"http://127.0.0.1:{srv.server_address[1]}/", mono=self.clock)
            self.assertFalse(v.fetch())
            self.assertEqual(v.check(tok())[0], 503)
        finally:
            srv.shutdown()
            srv.server_close()

    def test_wrong_email(self):
        self.assertEqual(self.check(tok(claims(email="someone@example.com"))), (403, None, "email-not-allowed"))
        self.assertEqual(self.check(tok(claims(email="diego@example.com.evil")))[0], 403)
        self.assertEqual(self.check(tok(claims(email="xdiego@example.com")))[0], 403)
        self.assertEqual(self.check(tok(claims(email=None)))[::2], (403, "no-email"))
        self.assertEqual(self.check(tok(claims(email=["diego@example.com"])))[::2], (403, "no-email"))

    def test_email_case_insensitive(self):
        self.assertEqual(self.check(tok(claims(email="DIEGO@EXAMPLE.COM")))[0], 204)

    def test_email_unicode_lookalikes_refused(self):
        # casefold()/lower() of these equal an allowed ASCII address; only ASCII lower() is accepted.
        v = verify.Verifier(TEAM, AUD, {"kirk@example.com": "akunito", "ss@example.com": "akunito",
                                        "diego@example.com": "akunito"}, certs_url=self.jwks.url, mono=self.clock)
        self.assertEqual(v.check(tok(claims(email="kirk@example.com")))[0], 204)
        self.assertEqual(v.check(tok(claims(email="ss@example.com")))[0], 204)
        for e in ("\u212airk@example.com",       # KELVIN SIGN, lower() -> k
                  "\u017f\u017f@example.com",   # LATIN SMALL LETTER LONG S, casefold() -> s
                  "\u00df@example.com",          # sharp s, casefold() -> ss
                  "\u1e9e@example.com",          # capital sharp s
                  "diego@example.com\u00a0",     # trailing NBSP, strip() would remove it
                  "diego@example.com\u2003",
                  "diego@example.com ",          # trailing ASCII space: not stripped either
                  " diego@example.com",
                  "diego@ex\u0430mple.com"):     # Cyrillic a
            self.assertEqual(v.check(tok(claims(email=e))), (403, None, "email-not-allowed"), repr(e))

    def test_missing_and_malformed(self):
        self.assertEqual(self.check("")[::2], (401, "no-token"))
        for bad in ("x", "a.b", "a.b.c", "....", "eyJ.eyJ.sig", "Bearer " + tok(), tok() + "x" * 9000):
            self.assertEqual(self.check(bad)[0], 401, bad[:30])

    def test_missing_kid(self):
        self.assertEqual(self.check(tok(kid=None))[::2], (401, "no-kid"))

    def test_config_refused(self):
        for team, aud, users in ((TEAM, "", USERS), (TEAM, "  ", USERS), (TEAM, AUD, {}), (TEAM, AUD, {"x": "y"}),
                                 (TEAM, AUD, {"a@b": ""}), ("Bad.Team", AUD, USERS), ("", AUD, USERS),
                                 ("evil.com/x", AUD, USERS), (TEAM, None, USERS), (TEAM, AUD, {"\u212a@x.com": "a"}),
                                 (TEAM, AUD, ["diego@example.com"])):
            with self.assertRaises(ValueError):
                verify.Verifier(team, aud, users)


class LoadTest(unittest.TestCase):
    """main()'s config load: every failure is a ValueError, so main logs `config refused` and exits 2."""
    def setUp(self):
        import tempfile
        self.tmp = tempfile.TemporaryDirectory()
        self.env = {"CREDENTIALS_DIRECTORY": self.tmp.name, "CFV_TEAM": TEAM, "CFV_PORT": "3020"}

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, data):
        with open(os.path.join(self.tmp.name, "config"), "wb") as f:
            f.write(data if isinstance(data, bytes) else json.dumps(data).encode())

    def test_ok(self):
        self.write({"aud": AUD, "users": USERS})
        v, port = verify.load(self.env)
        self.assertEqual((v.aud, port), (AUD, 3020))

    def test_failures(self):
        cases = [(None, self.env), (b"{not json", self.env), (b"\xff\xfe", self.env), (b"[]", self.env),
                 ({"aud": "", "users": USERS}, self.env), ({"aud": AUD}, self.env), ({"aud": AUD, "users": "x"}, self.env),
                 ({"aud": AUD, "users": USERS}, {k: v for k, v in self.env.items() if k != "CFV_TEAM"}),
                 ({"aud": AUD, "users": USERS}, {k: v for k, v in self.env.items() if k != "CREDENTIALS_DIRECTORY"}),
                 ({"aud": AUD, "users": USERS}, dict(self.env, CFV_PORT="x")),
                 ({"aud": AUD, "users": USERS}, dict(self.env, CFV_PORT="70000"))]
        for data, env in cases:
            p = os.path.join(self.tmp.name, "config")
            if os.path.exists(p):
                os.remove(p)
            if data is not None:
                self.write(data)
            with self.assertRaises(ValueError, msg=repr((data, env))):
                verify.load(env)

    def test_main_exits_2_with_log_line(self):
        self.write(b"{broken")
        lines, orig, env = [], verify.log, dict(os.environ)
        verify.log = lines.append
        os.environ.update(self.env)
        try:
            with self.assertRaises(SystemExit) as cm:
                verify.main()
        finally:
            verify.log = orig
            os.environ.clear()
            os.environ.update(env)
        self.assertEqual(cm.exception.code, 2)
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].startswith("config refused: "), lines[0])


class HttpTest(unittest.TestCase):
    """The handler nginx talks to: status codes and the X-Auth-User header."""
    def setUp(self):
        self.jwks = JWKS()
        self.v = verify.Verifier(TEAM, AUD, USERS, certs_url=self.jwks.url)
        self.denied = []
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0),
                                       verify.make_handler(self.v, lambda *a: self.denied.append(a)))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.jwks.srv.shutdown()
        self.jwks.srv.server_close()

    def req(self, headers, path="/verify", method="GET"):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_address[1], timeout=5)
        c.request(method, path, headers=headers)
        r = c.getresponse()
        r.read()
        c.close()
        return r.status, r.getheader("X-Auth-User")

    def test_allow(self):
        self.assertEqual(self.req({"Cf-Access-Jwt-Assertion": tok()}), (204, "akunito"))
        self.assertEqual(self.req({"cf-access-jwt-assertion": tok()}, method="POST"), (204, "akunito"))
        self.assertEqual(self.denied, [])

    def test_missing_header(self):
        self.assertEqual(self.req({"X-Original-URI": "/api/jobs", "X-Original-Method": "GET"}), (401, None))
        self.assertEqual(self.denied, [(401, "no-token", "GET", "/api/jobs")])

    def test_token_elsewhere_is_ignored(self):
        t = tok()
        self.assertEqual(self.req({"Authorization": "Bearer " + t, "Cookie": "CF_Authorization=" + t}), (401, None))

    def test_wrong_email_and_bad_token(self):
        self.assertEqual(self.req({"Cf-Access-Jwt-Assertion": tok(claims(email="x@example.com"))}), (403, None))
        self.assertEqual(self.req({"Cf-Access-Jwt-Assertion": "garbage"}), (401, None))
        self.assertEqual([d[1] for d in self.denied], ["email-not-allowed", "malformed"])

    def test_deny_path_sanitised(self):
        self.req({"X-Original-URI": "/api/<script>&\"'x y%2e/\u00e9", "X-Original-Method": "P<OST"})
        self.assertEqual(self.denied, [(401, "no-token", "P?OST", "/api/?script????x?y%2e/?")])

    def test_other_path(self):
        self.assertEqual(self.req({"Cf-Access-Jwt-Assertion": tok()}, path="/"), (404, None))

    def test_log_line_has_no_token_or_email(self):
        lines = []
        orig = verify.log
        verify.log = lines.append
        try:
            d = verify.DenyLog()
            d(403, "email-not-allowed", "GET", "/x")
        finally:
            verify.log = orig
        self.assertEqual(lines, ["DENY 403 email-not-allowed GET /x"])

    def test_deny_log_rate_limit(self):
        lines = []
        orig = verify.log
        verify.log = lines.append
        try:
            d = verify.DenyLog()
            d.window = int(time.monotonic() // 60)
            for _ in range(verify.DenyLog.PER_MIN + 5):
                d(401, "no-token", "GET", "/")
            self.assertEqual(len(lines), verify.DenyLog.PER_MIN)
            d.window -= 1  # next minute
            d(401, "no-token", "GET", "/")
            self.assertTrue(lines[-1].endswith("(+5 not logged)"), lines[-1])
        finally:
            verify.log = orig


if __name__ == "__main__":
    r = unittest.main(verbosity=2, exit=False).result
    sys.exit(0 if r.wasSuccessful() else 1)
