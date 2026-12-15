#!/usr/bin/env python3
"""The seed importer against dev (APLANE-65, plan phase 7: "the import run twice gives the same rows").

Runs on this machine against the qa-inv seed with dev-only QA keys (run.sh qa-key), revoked in `finally`.
Every run uses its own source and names, adopts a hand-made item it makes itself, and deletes what it made,
so it can be run again without a reseed and leaves the seed as seed_check expects it.

    python3 -I system/app/plane-tests/inventory_import_test.py
"""

import datetime
import json
import re
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

here = Path(__file__).resolve().parent
sys.path.insert(0, str(here.parents[2] / "user/app/claude-code/mcp-servers"))
import inventory_core as core  # noqa: E402
import inventory_import as imp  # noqa: E402

DEV = "https://plane-dev.local.akunito.com"
RUN = [str(here / "run.sh"), "qa-key"]
# Only names this test makes: "QA <word> <6 hex>" (no seed name has 6 hex characters in a row).
OURS = re.compile(r"^QA (Import|Flour|Oil|Batteries|Mulch|Spelling|Bad) [0-9a-f]{6}\b")
fails = 0


class Client(core.Client):
    """Waits out a 429 (60 requests/min per key; a run sends about that many per key)."""

    def call(self, method, path, body=None):
        for _ in range(10):
            try:
                return super().call(method, path, body)
            except core.RateLimited as e:
                time.sleep((e.wait or 30) + 1)
        raise core.InventoryError("still rate limited")


def check(name, cond, detail=""):
    global fails
    print(("PASS " if cond else "FAIL ") + name + (f" ({detail})" if detail and not cond else ""))
    fails += 0 if cond else 1


def mint(user):
    out = subprocess.run([*RUN, "mint", user], capture_output=True, text=True, timeout=120).stdout
    keys = [l[4:] for l in out.splitlines() if l.startswith("KEY ")]
    if not keys:
        raise SystemExit(f"could not mint a key for {user}: {out.strip()[:300]}")
    return keys[0]


def catalog(tag, flour_name, flour_category=" Baking ", min_bat=2):
    return {
        "source": f"qa-import-{tag}",
        "lists": [{"project": "open", "name": f"QA Import {tag}", "default_mode": "units"}],  # project in another case
        "items": [
            # Values the server folds, strips, rounds or serialises: an unchanged catalog must still count as unchanged.
            {"id": "flour", "project": "HOME", "list": "Groceries", "name": flour_name, "mode": "on_demand",
             "category": flour_category, "last_price": 2.5, "expires_on": datetime.date(2026, 12, 1),
             "keywords": "  flour,   mąka  "},
            {"id": "oil", "project": "HOME", "list": "Groceries", "name": f"QA Oil {tag}", "mode": "level",
             "category": f"qa cat {tag}", "start": {"level": "low"}},
            {"id": "batteries", "project": "OPEN", "list": f"QA Import {tag}", "name": f"QA Batteries {tag}",
             "min_quantity": min_bat, "restock_to": 4},
            {"id": "mulch", "project": "OPEN", "list": "Garden", "name": f"QA Mulch {tag}", "store": f"Garden centre {tag}"},
        ],
    }


def find(c, name, lst):
    return next(i for i in core.list_items(c, lst)["items"] if i["name"] == name)


def raw(c, name, list_name):
    """The server's full item payload (core.list_items' rows leave out expires_on, min_quantity…)."""
    for l in c.get("inventory/lists/")["lists"]:
        if l["name"] == list_name:
            for it in c.get(f"projects/{l['project']}/inventory/lists/{l['id']}/items/")["items"]:
                if it["name"] == name:
                    return it
    raise AssertionError(f"{name} not in {list_name}")


def refused(label, cat, needle):
    try:
        imp.plan_and_apply(importer, cat, apply=False)
        check(label, False, "not refused")
    except core.InventoryError as e:
        check(label, needle in str(e), str(e))


def main(tag):
    global importer
    flour = f"QA  Flour {tag}"  # two spaces: stored as one
    flour_stored = f"QA Flour {tag}"
    # Hand-made beforehand: one item to adopt, and a category spelling the catalog must reuse.
    core.upsert_item(reader, f"QA Mulch {tag}", "Garden", "OPEN")
    core.upsert_item(reader, f"QA Spelling {tag}", "Groceries", "HOME", {"category": f"QA Cat {tag}"}, create_category=True)
    mulch_before = find(reader, f"QA Mulch {tag}", "Garden")

    plan = imp.plan_and_apply(importer, catalog(tag, flour), apply=False)
    check("dry run plans one list, three creations, one adoption",
          plan == {"lists_created": 1, "created": 3, "adopted": 1, "updated": 0, "unchanged": 0}, str(plan))
    check("dry run changes nothing", not any(i["name"] == flour_stored for i in core.list_items(reader, "Groceries")["items"])
          and find(reader, f"QA Mulch {tag}", "Garden") == mulch_before
          and all(l["name"] != f"QA Import {tag}" for l in importer.get("inventory/lists/")["lists"]))

    with tempfile.TemporaryDirectory() as tmp:
        snap = Path(tmp) / "snap.json"
        first = imp.plan_and_apply(importer, catalog(tag, flour), apply=True, snapshot=snap)
        taken = json.loads(snap.read_text())
        check("apply writes a snapshot of what it read first",
              any(i["name"] == f"QA Mulch {tag}" for i in taken["items"]) and not any(i["name"] == flour_stored for i in taken["items"]))
    check("apply does what the plan said", first == plan, str(first))
    to_buy = {r["name"] for r in core.shopping_list(reader)["to_buy"]}
    check("a created on-demand item starts not needed (off the list)", flour_stored not in to_buy)
    check("start = low keeps a level item on the list", f"QA Oil {tag}" in to_buy)
    bat = find(reader, f"QA Batteries {tag}", f"QA Import {tag}")
    check("a created units item starts at restock_to, off the list", "4 at home" in bat["state"] and bat["name"] not in to_buy, bat["state"])
    f = raw(reader, flour_stored, "Groceries")
    check("name folded, text stripped, price and date as sent", (f.get("category"), f.get("last_price"), f.get("expires_on")) == ("Baking", "2.50", "2026-12-01"), str(f))
    check("keywords stored with whitespace collapsed", f.get("keywords") == "flour, mąka", str(f.get("keywords")))
    check("…and found by the search", any(i["name"] == flour_stored for i in importer.get("inventory/suggestions/?q=maka")["items"]))
    check("an existing category keeps its spelling", find(reader, f"QA Oil {tag}", "Groceries").get("category") == f"QA Cat {tag}")
    mulch = find(reader, f"QA Mulch {tag}", "Garden")
    check("the hand-made item is adopted: data changed", mulch.get("store") == f"Garden centre {tag}", str(mulch))
    check("…and its state untouched", (mulch["state"], mulch["rev"]) == (mulch_before["state"], mulch_before["rev"]),
          f"{mulch_before['state']} -> {mulch['state']}")
    rows = lambda: sum(len(core.list_items(reader, l)["items"]) for l in ("Groceries", "Garden", f"QA Import {tag}"))  # noqa: E731
    before = rows()

    second = imp.plan_and_apply(importer, catalog(tag, flour), apply=True)
    check("a second run changes nothing", second == {"lists_created": 0, "created": 0, "adopted": 0, "updated": 0, "unchanged": 4}, str(second))
    check("…and gives the same rows", rows() == before)

    raised = imp.plan_and_apply(importer, catalog(tag, flour, min_bat=3), apply=True)
    bat2 = raw(reader, f"QA Batteries {tag}", f"QA Import {tag}")
    check("a set min_quantity is left alone (it would move the item on/off the list)",
          raised["unchanged"] == 4 and bat2.get("min_quantity") == 2, f"{raised} {bat2.get('min_quantity')}")

    renamed = imp.plan_and_apply(importer, catalog(tag, f"{flour} T55", "Pantry"), apply=True)
    check("a rename in the catalog updates, never duplicates", renamed["updated"] == 1 and renamed["created"] == 0 and rows() == before, str(renamed))
    f = find(reader, f"{flour_stored} T55", "Groceries")
    check("…with the new data", f.get("category") == "Pantry", str(f))

    base = catalog(tag, flour)

    class OldServer(Client):
        """A server that does not know keywords yet: answers without the field (and would drop it on PATCH)."""

        def call(self, method, path, body=None):
            status, out = super().call(method, path, body)
            if method == "GET" and isinstance(out, dict) and "items" in out:
                out["items"] = [{k: v for k, v in i.items() if k != "keywords"} for i in out["items"]]
            return status, out

    saved, importer = importer, OldServer(DEV, importer.key, "qa-inv")
    refused("a field the server does not return is refused before any write", base, "does not return keywords")
    importer = saved
    refused("a duplicate id is refused", {**base, "items": base["items"] * 2}, "appears twice in project")
    refused("two ids with one name in a list are refused", {**base, "items": [*base["items"], {**base["items"][3], "id": "mulch-2"}]}, "appears twice in list")
    refused("an unknown key is refused", {**base, "items": [{**base["items"][0], "categroy": "x"}]}, "unknown keys")
    refused("an empty source is refused", {**base, "source": " "}, "source missing")
    refused("a time in a date field is refused", {**base, "items": [{**base["items"][0], "expires_on": datetime.datetime(2026, 12, 1, 8)}]}, "must be a date")
    refused("a price with 3 decimals is refused", {**base, "items": [{**base["items"][0], "last_price": 2.999}]}, "at most 2 decimals")
    refused("a start that does not fit the mode is refused", {**base, "items": [{**base["items"][1], "start": {"level": "high"}}]}, "start.level")
    refused("a restock_to below min_quantity is refused", {**base, "items": [{**base["items"][2], "id": "b2", "name": f"QA Bad {tag}", "restock_to": 1}]}, "at least min_quantity")
    refused("a renamed catalog id that meets its old row is refused", {**base, "items": [{**base["items"][3], "id": "mulch-renamed"}]}, "another import key")
    # The two phases: a refusal anywhere in the catalog writes nothing, not even the valid rows before it.
    bad = {**base, "items": [{"id": "new", "project": "HOME", "list": "Groceries", "name": f"QA Bad {tag}"},
                             {**base["items"][0], "purchase_url": "ftp://x"}]}
    try:
        imp.plan_and_apply(importer, bad, apply=True)
        check("apply refuses a bad catalog before any write", False, "not refused")
    except imp.Refused as e:
        check("apply refuses a bad catalog before any write",
              "purchase_url" in str(e) and not any(i["name"] == f"QA Bad {tag}" for i in core.list_items(reader, "Groceries")["items"]), str(e))


def cleanup():
    """Deletes every item and list this test made, in this run or an earlier failed one; True when none is left."""
    ok = True
    for lst in reader.get("inventory/lists/")["lists"]:
        for it in reader.get(f"projects/{lst['project']}/inventory/lists/{lst['id']}/items/")["items"]:
            if OURS.match(it["name"]):
                ok &= reader.call("DELETE", f"projects/{lst['project']}/inventory/items/{it['id']}/")[0] == 204
        if OURS.match(lst["name"]):
            ok &= reader.call("DELETE", f"projects/{lst['project']}/inventory/lists/{lst['id']}/")[0] == 204
    for lst in reader.get("inventory/lists/")["lists"]:
        ok &= not OURS.match(lst["name"]) and not any(
            OURS.match(i["name"]) for i in reader.get(f"projects/{lst['project']}/inventory/lists/{lst['id']}/items/")["items"]
        )
    return ok


if __name__ == "__main__":
    tag = uuid.uuid4().hex[:6]
    try:
        importer = Client(DEV, mint("qa-inv-ana"), "qa-inv")
        reader = Client(DEV, mint("qa-inv-ana"), "qa-inv")
        try:
            main(tag)
        finally:
            check("everything this test made is deleted", cleanup())
    finally:
        r = subprocess.run([*RUN, "revoke"], capture_output=True, text=True, timeout=120).stdout.strip()
        check("keys revoked", r.startswith("OK revoked") and int(r.split()[-1]) >= 1, r)
    print("inventory import test:", "OK" if fails == 0 else f"{fails} FAILED")
    sys.exit(1 if fails else 0)
