#!/usr/bin/env bash
# handback-guard.sh — Stop hook. Blocks the end of a turn whose final message hands a test or check back to Diego
# ("pruébalo tú", "falta que lo pruebes", "please check", "can you test") unless the message carries a line
# "No automatizable: <why>" / "Not automatable: <why>". Rule (Diego, 2026-12-14): tests are automated, never asked
# of Diego; only the genuinely impossible (passkey, a physical action) goes to him, stating why.
# Patterns + precision were measured on 7,507 end-of-turn messages of 431 real transcripts (2026-12-14). Lexical only: a request phrased otherwise passes; the prose rule covers it.
# Input: Stop JSON (last_assistant_message, stop_hook_active; Claude Code 2.1.337, read in the binary: a block re-invokes
# the model with the reason, stop_hook_active stays true for the rest of that turn → one block per turn, never a loop;
# subagents fire SubagentStop, not Stop). Passes (exit 0) without python3, on bad input and in headless -p runs.
# Each block appends one line to ${XDG_STATE_HOME:-~/.local/state}/claude-handback-guard.log (false-positive review);
# it overcounts: when a turn is ended by a tool result or a loop tick Claude Code discards the block after logging.
# Corpus scan: handback-guard.sh --scan < jsonl-of-{"text":…}.
command -v python3 >/dev/null 2>&1 || exit 0
PROG=$(cat <<'PY'
import json, os, re, sys, time, unicodedata
I = re.I
# One entry per phrasing; the measured hit/false-positive counts live in the test file.
PATS = [
    # imperative + "tú" (accented: "tu" is the possessive, "comprueba tu clave") or "a mano", not after an article
    # ("la prueba a mano en Brave" = my own run)
    r"(?<!\bla )(?<!\buna )(?<!\bde )(?<!\bsin )(?<!\besa )(?<!\bsu )(?<!\bel )(?<!\bmi )(?<!\bhago )"
    r"\b(?:pru[eé]ba|compru[eé]ba|verif[ií]ca|revisa|m[ií]ra)(?:lo|la|los|las)?\s+(?:tú\b|a\s+mano\b)",
    # "prueba ahora", "mira ahora": not comprueba/revisa/verifica, whose 3rd person ("el auditor revisa ahora") is identical
    r"(?<!\bla )(?<!\btu )(?<!\besa )(?<!\buna )\b(?:pru[eé]ba(?:lo|la)?|m[ií]ra)\s+ahora\b",
    r"\btus?\s+pruebas?\s+a\s+mano\b",
    r"\b(?:pendientes?|falta|faltan|queda|quedan|esperando|esperan?)\s+(?:(?:de|solo|sólo)\s+)?tus?\s+pruebas?\b",
    r"\bte\s+quedan?\s+(?:las\s+)?(?:\w+\s+)?pruebas?\b",
    r"\b(?:podrás|puedes)\s+probar(?:lo|la|los)?\s+a\s+mano",
    r"\bte\s+toca\s+(?:a\s+ti\s+)?(?:probar|comprobar|verificar|la\s+prueba|la\s+validaci)",
    r"\b(?:probarlo|comprobarlo|verificarlo|probarla|comprobarla)\s+(?:tú|a\s+mano)\b",
    # subjunctive: "falta que lo pruebes", "para que compruebes", "hasta que lo verifiques"
    r"\bque\s+(?:tú\s+)?(?:me\s+)?(?:lo\s+|la\s+|los\s+|las\s+)?(?:pruebes|compruebes|verifiques)\b",
    r"\b(?:ya|solo|sólo)\s+(?:lo\s+|la\s+|los\s+)?puedes\s+(?:probar|comprobar|verificar|confirmar)",
    r"\b(?:dime|avísame|confírmame)\s+si\s+(?:l[oa]s?\s+)?(?:funcionan?|va\s+bien|aparecen?|salen?|se\s+ven?\b|ves\b|notas\b|cargan?\b)",
    # "confirm" minus approval requests ("can you confirm you want me to delete", "please confirm before I push")
    r"\b(?:can|could|would)\s+you\s+(?:please\s+)?(?:test|check|verify|try|confirm\b(?!\s+(?:you|before|that\s+I|whether\s+I|if\s+I)\b))\b",
    r"\bplease\s+(?:test|check|verify|try|confirm\b(?!\s+(?:you|before|that\s+I|whether\s+I|if\s+I)\b))\b(?!\s+again)",
    r"\b(?:test|check|verify|try)\s+(?:it|this|that|them)\s+(?:yourself|by\s+hand|manually|on\s+your)",
    r"\bfor\s+you\s+to\s+(?:test|check|verify|try|confirm)\b",
    r"\b(?:your|a)\s+(?:hand|manual)[- ](?:test|check)",
]
RX = re.compile("|".join("(?:%s)" % p for p in PATS), I)
# The escape hatch is a LINE "No automatizable: <reason>" outside code/quotes, with a non-empty reason.
OK = re.compile(r"^\W*(?:no\s+automatizable|not\s+automatable)\W*:[\s*_]*\w", I | re.M)
FENCE = re.compile(r"```.*?```", re.S)
STRIP = re.compile(r"`[^`\n]*`|^[ \t]*>[^\n]*$|\"[^\"\n]{0,160}\"|“[^”\n]{0,160}”", re.M)  # no re.S: ".*" would eat the rest

def hit(text):
    if not isinstance(text, str) or not text:
        return None
    t = STRIP.sub(" ", FENCE.sub(" ", unicodedata.normalize("NFC", text))).replace("**", "").replace("__", "")
    if OK.search(t):
        return None
    m = RX.search(t)
    return " ".join(m.group(0).split()) if m else None

if sys.argv[1:] == ["--scan"]:
    for line in sys.stdin:
        try: e = json.loads(line)
        except Exception: continue
        h = hit(e.get("text", ""))
        if h: print(json.dumps({**{k: v for k, v in e.items() if k != "text"}, "hit": h}, ensure_ascii=False))
    sys.exit(0)
# Headless runs (claude -p: deepseek-worker, OpenCode delegation, scripts) answer another program, not Diego; a block
# there forces an extra turn and can replace .result. Measured 2026-12-14 on 2.1.337: -p hooks see sdk-cli, tmux sessions cli.
if os.environ.get("CLAUDE_CODE_ENTRYPOINT", "cli").startswith("sdk-"):
    sys.exit(0)
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if not isinstance(d, dict) or d.get("stop_hook_active"):
    sys.exit(0)
h = hit(d.get("last_assistant_message"))
if not h:
    sys.exit(0)
try:
    p = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "claude-handback-guard.log")
    with open(p, "a") as f:
        f.write("%s\t%s\t%s\t%s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S"), d.get("session_id", ""), d.get("cwd", ""), h))
except OSError:
    pass
print(json.dumps({"decision": "block", "reason":
    "handback-guard: your final message hands a test/check to Diego (matched: '%s'). Rule (2026-12-14): tests are "
    "automated, never asked of Diego. Do it yourself now: web -> the Brave of the machine the session runs on "
    "(loopback probe, never another machine's Brave) + the Realme over adb (`realme-check`; exit 1 = it already "
    "notified Diego, say so); desktop/Sway -> `sway-apps input` + screenshots; other projects -> their driven tests "
    "(none yet: the test-pipeline skill sets them up); host: `test-host pick --need web|android|desktop` (DESK/X13 "
    "tools; doc docs/akunito/infrastructure/services/test-automation.md). Only if it is genuinely impossible (a "
    "passkey or login consent, a physical action), keep the request and add a line 'No automatizable: <why>' (or "
    "'Not automatable: <why>'); for a login, leave that tab open and run `diego-notify`. A request for his approval "
    "or advice for his own use (a game, a purchase) is not a test: rephrase it or add the line." % h}))
PY
)
exec python3 -I -c "$PROG" "$@"
