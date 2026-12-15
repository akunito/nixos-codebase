#!/usr/bin/env python3
"""amdgpu-pin-check (AINF-616): is a bump of the pinned AMD GPU kernel + linux-firmware recommended?

Runs scripts/amdgpu-stack-bump.sh --json (pinned vs the lock's nixpkgs-stable vs the latest channel release), applies
the criteria below and keeps ONE open Plane ticket in AINF titled "[amdgpu-pin] bump recommended …" for Claude to work.
Telegram (infra-bot relay, weekly topic) only when a new ticket is opened. Run weekly by system/app/amdgpu-pin-check.nix.

Recommended when any of:
  - the system's nixos release (lock's nixpkgs-stable) differs from the pin's (the flag-on eval already fails)
  - the pinned kernel series is gone from the channel (EOL: nixpkgs keeps it as a throwing alias; the bump script
    tests it with tryEval and reports seriesGone)
  - the channel's kernel is >= --max-patch-behind patch releases ahead in the same series
  - the channel's linux-firmware is >= --firmware-days newer than the pinned one (versions are dates)
  - the pinned nixpkgs rev is >= --max-age-days old AND the channel has a newer kernel or firmware
  - the lock's Mesa left mesaSeries (not a pin bump: the smoke list, then accept the series)
Dedupe on a state key of VERSIONS (release, series, pinned kernel/firmware, channel kernel/firmware, Mesa series), not
revs: the channel rev moves several times a week with the same versions. An open ticket whose key changed gets its title
and the marker line updated plus a comment with the new details (the description the worker edits is otherwise left
alone; no Telegram). A closed/cancelled ticket with the same key = that state was decided (bumped, or closed without a
bump), so nothing reopens until a version moves. Tests: --input FILE / --set a.b=v and --dry-run.
"""
import argparse, html, json, os, re, subprocess, sys, urllib.request
from datetime import date, datetime, timezone

PLANE_ENV = "/etc/secrets/claude-mcp.env"
PLANE_PROJECT = "ea5c0b30-a3ab-4ab3-bd11-a4b47d3d7171"  # AINF
PLANE_STATE_BACKLOG = "3241d5ef-1384-4725-a3c4-b17c0e096906"
PREFIX = "[amdgpu-pin] bump recommended"
RELAY = os.environ.get("AMDGPU_PIN_RELAY", "http://100.64.0.6:8765/secnews")
STATE_RE = re.compile(r"amdgpu-pin-state: ([A-Za-z0-9=._ /+-]+)")


def plane_env():
    env = {}
    with open(PLANE_ENV) as f:
        for line in f:
            k, _, v = line.strip().partition("=")
            if k.startswith("PLANE_"):
                env[k] = v.strip().strip('"').strip("'")
    return env


def plane(e, method, path, body=None):
    url = f'{e["PLANE_BASE_URL"].rstrip("/")}/api/v1/workspaces/{e["PLANE_WORKSPACE_SLUG"]}/projects/{PLANE_PROJECT}/{path}'
    req = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(), method=method,
                                 headers={"Content-Type": "application/json", "X-API-Key": e["PLANE_API_KEY"]})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read() or b"{}")


def tickets(e):
    """Every AINF work item whose name starts with PREFIX. No server-side name filter: all pages (~7 of 100, weekly).
    An empty or short listing raises: AINF has 600+ items, so 0 means a broken response, and trusting it would open a
    duplicate ticket."""
    out, cursor, seen, total = [], "", 0, None
    for _ in range(200):
        d = plane(e, "GET", "work-items/?per_page=100&expand=state&fields=id,name,sequence_id,state,description_html"
                  + (f"&cursor={cursor}" if cursor else ""))
        res = d.get("results") or []
        if total is None:
            total = d.get("total_count") or d.get("total_results") or 0
            if not res or total < 1:
                raise RuntimeError(f"Plane listed no AINF work items (total_count={total}): refusing to decide on an empty list")
        seen += len(res)
        out += [r for r in res if (r.get("name") or "").startswith(PREFIX)]
        if not d.get("next_page_results"):
            if seen < total:
                raise RuntimeError(f"Plane listing ended at {seen} of {total} items")
            return out
        cursor = d["next_cursor"]
    raise RuntimeError("Plane pagination did not end")


def rev(url):
    m = re.search(r"[?&]rev=([0-9a-f]{40})", url or "")
    return m.group(1)[:12] if m else "?"


def days_between(a, b):  # linux-firmware versions are YYYYMMDD
    try:
        return (date(int(b[:4]), int(b[4:6]), int(b[6:8])) - date(int(a[:4]), int(a[4:6]), int(a[6:8]))).days
    except (ValueError, IndexError):
        return None


def patch_gap(a, b):
    pa, pb = (a.split(".") + ["0"])[:3], (b.split(".") + ["0"])[:3]  # "7.4" is 7.4.0
    if len(a.split(".")) < 2 or len(b.split(".")) < 2 or pa[:2] != pb[:2]:
        return None
    return int(pb[2]) - int(pa[2])


def evaluate(r, a, now):
    """-> (reasons [(severity, text)], state key)."""
    pf, pin, lock, ch = r["pinsFile"], r["pinned"], r["lock"], r["channel"]
    reasons = []
    if lock["release"] != pf["release"]:
        reasons.append(("high", f"the system moved to nixos {lock['release']}, the pin is on {pf['release']}: DESK/DESK_A eval fails until the pin moves"))
    if ch.get("seriesGone"):
        reasons.append(("high", f"{pf['kernelAttr']} is gone from the nixos-{lock['release']} channel (series EOL in nixpkgs): pick the next series with --series"))
    if ch.get("kernel"):
        g = patch_gap(pf["kernel"], ch["kernel"])
        if g is not None and g >= a.max_patch_behind:
            reasons.append(("medium", f"kernel {pf['kernel']} is {g} patch releases behind the channel's {ch['kernel']} (threshold {a.max_patch_behind})"))
    if ch.get("firmware"):
        d = days_between(pf["firmware"], ch["firmware"])
        if d is not None and d >= a.firmware_days:
            reasons.append(("medium", f"linux-firmware {pf['firmware']} is {d} days older than the channel's {ch['firmware']} (threshold {a.firmware_days})"))
    m = re.search(r"[?&]lastModified=([0-9]+)", pin.get("url") or "")
    if m and ch.get("kernel"):
        age = (now - datetime.fromtimestamp(int(m.group(1)), timezone.utc)).days
        newer = ch["kernel"] != pf["kernel"] or ch["firmware"] != pf["firmware"]
        if age >= a.max_age_days and newer:
            reasons.append(("medium", f"the pinned nixpkgs rev is {age} days old (threshold {a.max_age_days}) and the channel has kernel {ch['kernel']} / firmware {ch['firmware']}"))
    mesa = ".".join((lock.get("mesa") or "").split(".")[:2])
    if mesa and mesa != pf["mesaSeries"]:
        reasons.append(("medium", f"the system's Mesa is {lock['mesa']}, mesaSeries accepts {pf['mesaSeries']}.x: DESK/DESK_A eval fails until it is accepted (smoke list first)"))
    key = (f"release={lock['release']} series={pf['kernelAttr']} pin={pf['kernel']}/{pf['firmware']} "
           f"channel={ch.get('kernel') or 'gone'}/{ch.get('firmware') or '-'} mesa={mesa or '-'}")
    return reasons, key


def body_html(r, reasons, key, a):
    pf, lock, ch = r["pinsFile"], r["lock"], r["channel"]
    esc = html.escape
    rows = "".join(f"<tr><td>{esc(n)}</td><td>{esc(str(x.get('kernel') or '-'))}</td><td>{esc(str(x.get('firmware') or '-'))}</td><td><code>{esc(rev(x.get('url')))}</code></td></tr>"
                   for n, x in (("pinned", {**r["pinned"], "kernel": pf["kernel"], "firmware": pf["firmware"]}), ("lock (nixpkgs-stable)", lock), ("channel (newest)", ch)))
    series = " --series X_Y" if ch.get("seriesGone") else ""
    return (
        f"<p>Opened by amdgpu-pin-check on VPS_PROD (AINF-616) on {date.today().isoformat()}. Pin: <code>{esc(pf['kernelAttr'])}</code>, nixos {esc(pf['release'])}, mesaSeries {esc(pf['mesaSeries'])}.</p>"
        f"<table><tr><th></th><th>kernel</th><th>linux-firmware</th><th>nixpkgs rev</th></tr>{rows}</table>"
        "<p><b>Why recommended:</b></p><ul>" + "".join(f"<li>[{esc(s)}] {esc(t)}</li>" for s, t in reasons) + "</ul>"
        "<p><b>Steps</b> (stability first: read what changed for amdgpu/RDNA4 in the kernel stable changelog and the linux-firmware amdgpu commits; closing without a bump is a valid outcome, say why):</p><ol>"
        "<li><code>scripts/amdgpu-stack-bump.sh</code> on a workstation (report), then "
        f"<code>scripts/amdgpu-stack-bump.sh --to channel{series} --write</code>. Mesa-only reason: smoke list on DESK, then set <code>mesaSeries</code> in system/hardware/amdgpu-stack-pins.nix by hand.</li>"
        "<li><code>git diff flake.lock</code>: only <code>nixpkgs-amdgpu</code> may change. Eval DESK and DESK_A. Commit by path (<code>AINF-&lt;this&gt;: amdgpu stack bump …</code>), push; the farm builds it.</li>"
        "<li>Deploy DESK first (<code>./deploy.sh --profile DESK</code>), reboot, run the smoke list in docs/user-modules/gaming.md (\"Pinned AMD GPU stack\"), soak a few days with suspend cycles; then DESK_A.</li>"
        "<li>Close this ticket, with or without a bump (say why). A closed ticket silences this exact version state (marker below): the weekly check opens a new one only when a kernel/firmware/Mesa version or the release changes, not when the channel rev merely moves.</li></ol>"
        f"<p><code>amdgpu-pin-state: {esc(key)}</code></p>"
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bump", help="path of amdgpu-stack-bump.sh (run with --json)")
    ap.add_argument("--input", help="use this JSON instead of running the bump script")
    ap.add_argument("--set", action="append", default=[], metavar="A.B=VALUE", help="override a field (tests: forced 'behind' state)")
    ap.add_argument("--max-patch-behind", type=int, default=3)
    ap.add_argument("--max-age-days", type=int, default=28)
    ap.add_argument("--firmware-days", type=int, default=60)
    ap.add_argument("--telegram", action="store_true")
    ap.add_argument("--dry-run", action="store_true", help="print the decision, ticket and message; write nothing")
    ap.add_argument("--no-plane", action="store_true", help="with --dry-run: do not read Plane either")
    a = ap.parse_args()

    if a.input:
        r = json.load(open(a.input))
    else:
        p = subprocess.run(["bash", a.bump, "--json"], stdout=subprocess.PIPE, text=True)
        if p.returncode != 0:
            sys.exit(f"bump script failed (rc {p.returncode}); its report is in this unit's journal")
        r = json.loads(p.stdout)
    for s in a.set:
        k, _, v = s.partition("=")
        sec, _, field = k.partition(".")
        r[sec][field] = {"true": True, "false": False}.get(v, v)
    if not r["pinned"].get("kernel"):
        sys.exit("the pinned input did not evaluate: see the report above")
    if not r["channel"].get("kernel") and not r["channel"].get("seriesGone"):
        sys.exit("the channel did not evaluate (network?): see the report above")

    reasons, key = evaluate(r, a, datetime.now(timezone.utc))
    print(f"state: {key}")
    for s, t in reasons:
        print(f"reason [{s}]: {t}")
    if not reasons:
        print("no bump recommended")
        return

    prio = "high" if any(s == "high" for s, _ in reasons) else "medium"
    name = f"{PREFIX}: kernel {r['pinsFile']['kernel']} -> {r['channel'].get('kernel') or 'series gone'}, firmware {r['pinsFile']['firmware']} -> {r['channel'].get('firmware') or '?'}"
    desc = body_html(r, reasons, key, a)
    if a.dry_run and a.no_plane:
        print(f"DRY-RUN (no Plane read): would open or refresh: {name} [{prio}]\n{desc}")
        return
    e = plane_env()
    existing = tickets(e)
    open_ = [t for t in existing if (t.get("state") or {}).get("group") not in ("completed", "cancelled")]
    decided = [t for t in existing if t not in open_ and (m := STATE_RE.search(t.get("description_html") or "")) and m.group(1).strip() == key]
    if open_:
        t = open_[0]
        old = t.get("description_html") or ""
        m = STATE_RE.search(old)
        same = bool(m) and m.group(1).strip() == key
        print(f"open ticket AINF-{t['sequence_id']} {'already has this state' if same else 'updated (title, marker, comment)'}"
              + (f" (+{len(open_) - 1} more open: close them)" if len(open_) > 1 else ""))
        if not same and not a.dry_run:
            # only the marker line changes in the description: the worker's notes stay; the details go in a comment
            marker = f"amdgpu-pin-state: {html.escape(key)}"
            new = old[:m.start()] + marker + old[m.end():] if m else old + f"<p><code>{marker}</code></p>"
            patch = {"name": name[:250], "description_html": new}
            if prio == "high":
                patch["priority"] = "high"
            plane(e, "PATCH", f"work-items/{t['id']}/", patch)
            plane(e, "POST", f"work-items/{t['id']}/comments/", {"comment_html": "<p><b>amdgpu-pin-check update</b></p>" + desc})
        return
    if decided:
        print(f"AINF-{decided[0]['sequence_id']} was closed for this exact state: nothing to do")
        return
    if a.dry_run:
        print(f"DRY-RUN: would open: {name} [{prio}]\n{desc}")
        return
    d = plane(e, "POST", "work-items/", {"name": name[:250], "description_html": desc, "priority": prio, "state": PLANE_STATE_BACKLOG})
    ticket = f"AINF-{d.get('sequence_id')}"
    print(f"opened {ticket}")
    if a.telegram:
        text = (f"🎮 <b>amdgpu pin</b>: bump recommended → {html.escape(ticket)}\n"
                + "\n".join(f"• {html.escape(t)}" for _, t in reasons))
        try:
            req = urllib.request.Request(RELAY, data=json.dumps({"text": text, "topic": "weekly"}).encode(),
                                         headers={"Content-Type": "application/json"}, method="POST")
            urllib.request.urlopen(req, timeout=30).read()
        except Exception as ex:  # the ticket exists; Telegram is a courtesy
            print(f"telegram failed: {ex}", file=sys.stderr)


if __name__ == "__main__":
    main()
