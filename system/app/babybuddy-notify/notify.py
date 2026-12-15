"""babybuddy-notify (AINF-578 phase 6): posts the Baby Buddy digest and feed-gap alerts to the IRIN topic.

The decision and the text come from our fork's management commands, run inside the container with `docker exec`
(the container is untrusted for the host: its output is parsed strictly and sent as PLAIN text, no parse_mode, so no
markup in it can do anything; the bot token never enters the container). Usage:
  babybuddy-notify digest|feedgap [--dry-run] [--sink FILE]
--dry-run prints what would be sent; --sink appends {"chat","thread","text"} JSON lines to FILE instead of sending.
Env: TELEGRAM_BOT_TOKEN (secret file), BB_CHAT, BB_THREAD, BB_CONTAINER (default babybuddy), STATE_DIRECTORY.
"""
import argparse
import json
import os
import subprocess
import sys

from tgcommon import Telegram

TEXT_CAP = 3500  # Telegram's limit is 4096; plain text, no entities to split
MAX_MESSAGES = 5  # per run: the container is untrusted (one child today)
FAIL_LIMIT = 3


def run_cmd(container, name, *args):
    """JSON object printed by `manage.py <name>`; raises on any doubt (exit status, extra output, ok != true)."""
    cmd = ["docker", "exec", "-w", "/app/www/public", "-e", "DJANGO_SETTINGS_MODULE=babybuddy.settings.base",
           container, "python3", "manage.py", name, *args]
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        raise RuntimeError(f"{name} exited {p.returncode}: {p.stderr.strip()[-300:]}")
    j = json.loads(p.stdout.strip())  # one object, nothing else: a stray line is a failure, not a guess
    if not isinstance(j, dict) or j.get("ok") is not True:
        raise RuntimeError(f"{name}: ok is not true")
    return j


def clean(text):
    if not isinstance(text, str) or not text.strip():
        raise RuntimeError("empty or non-text message")
    return text[:TEXT_CAP]


class Out:
    def __init__(self, args):
        self.dry, self.sink = args.dry_run, args.sink
        self.chat, self.thread = os.environ.get("BB_CHAT", ""), os.environ.get("BB_THREAD", "")
        self.tg = None
        if not (self.dry or self.sink):
            # an empty thread would be DROPPED by tgcommon.call and the message would land in the group's General topic
            if not self.chat or not self.thread or not os.environ.get("TELEGRAM_BOT_TOKEN"):
                raise RuntimeError("BB_CHAT, BB_THREAD or TELEGRAM_BOT_TOKEN missing")
            self.tg = Telegram(os.environ["TELEGRAM_BOT_TOKEN"])

    def send(self, text):
        if self.dry:
            print(text + "\n")
        elif self.sink:
            with open(self.sink, "a") as f:
                f.write(json.dumps({"chat": self.chat, "thread": self.thread, "text": text}) + "\n")
        else:  # plain text: no parse_mode; raises unless Telegram answers ok
            self.tg.call("sendMessage", chat_id=self.chat, message_thread_id=self.thread, text=text, disable_web_page_preview="true")


def load(path, default):
    """A missing or unreadable state file starts over: at worst one message is repeated, none is lost."""
    try:
        with open(path) as f:
            v = json.load(f)
        return v if isinstance(v, type(default)) else default
    except (OSError, ValueError):  # missing, unreadable, a directory, garbage
        return default


def save(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(obj, f)
    os.replace(tmp, path)


def digest(args, out, state_dir):
    j = run_cmd(args.container, "evolution_digest")
    date = j.get("date")
    msgs = j.get("messages")
    if not isinstance(date, str) or not isinstance(msgs, list):
        raise RuntimeError("evolution_digest: bad shape")
    path = os.path.join(state_dir, "digest-sent.json")
    sent = load(path, {})
    if len(msgs) > MAX_MESSAGES or not all(isinstance(m, dict) for m in msgs):
        raise RuntimeError(f"evolution_digest: more than {MAX_MESSAGES} messages or a malformed one; nothing sent")
    todo = [m for m in msgs if sent.get(str(m.get("child", ""))) != date]  # a retry sends only the rest
    texts = [(str(m.get("child", "")), clean(m.get("text"))) for m in todo]  # every text checked before the first send
    for child, text in texts:
        out.send(text)
        if not out.dry:
            sent[child] = date
            save(path, sent)  # after Telegram confirmed: a crash in between can only repeat, never lose, a message


def feedgap(args, state_dir):
    path = os.path.join(state_dir, "feedgap.json")
    st = load(path, {})
    if not isinstance(st.get("alerted"), dict):
        st["alerted"] = {}
    if not isinstance(st.get("failures"), int):
        st["failures"] = 0
    dry = args.dry_run
    try:  # EVERYTHING that can fail is counted: a missing token or a bad state file must not page every 10 minutes
        out = Out(args)
        j = run_cmd(args.container, "evolution_feed_gap")
        kids = j.get("children")
        if not isinstance(kids, list) or len(kids) > MAX_MESSAGES:
            raise RuntimeError("evolution_feed_gap: bad shape or too many children")
        due = []
        for c in kids:
            if not isinstance(c, dict):
                raise RuntimeError("evolution_feed_gap: bad child entry")
            pair = [c.get("last_id"), c.get("last_start")]
            if c.get("due") is True and st["alerted"].get(str(c.get("child", ""))) != pair:
                due.append((str(c.get("child", "")), pair, clean(c.get("text"))))
        for child, pair, text in due:
            out.send(text)
            if not dry:
                st["alerted"][child] = pair
                save(path, st)
    except Exception as e:  # a failed run sends nothing more; the 3rd in a row fails the unit once, then counts quietly
        st["failures"] += 1
        if not dry:
            try:
                save(path, st)
            except OSError:
                pass
        print(f"feedgap: run failed ({st['failures']} in a row): {e}", file=sys.stderr)
        return 1 if st["failures"] == FAIL_LIMIT else 0
    if st["failures"] and not dry:
        st["failures"] = 0
        save(path, st)
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="babybuddy-notify")
    ap.add_argument("what", choices=("digest", "feedgap"))
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--sink")
    ap.add_argument("--container", default=os.environ.get("BB_CONTAINER", "babybuddy"))
    args = ap.parse_args(argv)
    state_dir = os.environ.get("STATE_DIRECTORY", "").split(":")[0] or "."
    if args.what == "digest":
        digest(args, Out(args), state_dir)  # any exception → non-zero exit → systemd retries
        return 0
    return feedgap(args, state_dir)


if __name__ == "__main__":
    sys.exit(main())
