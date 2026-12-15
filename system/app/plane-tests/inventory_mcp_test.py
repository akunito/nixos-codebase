#!/usr/bin/env python3
"""Each inventory MCP tool against dev with QA keys (APLANE-65, plan phase 7), refusals and the per-key rate limit.

Runs on this machine (plain HTTPS to dev); the VPS only mints and revokes the keys (run.sh qa-key), which are
dev-only, 30-minute, label-scoped, revoked in `finally`, and never printed. Uses the qa-inv seed (seed_qa.py),
which every deploy rebuilds; state it changes is put back where that is one call.

    python3 -I system/app/plane-tests/inventory_mcp_test.py
Prints PASS/FAIL lines; exit 1 on any failure.
"""

import http.client
import subprocess
import sys
import uuid
from pathlib import Path

here = Path(__file__).resolve().parent
sys.path.insert(0, str(here.parents[2] / "user/app/claude-code/mcp-servers"))
import inventory_core as core  # noqa: E402

DEV = "https://plane-dev.local.akunito.com"
RUN = [str(here / "run.sh"), "qa-key"]
fails = 0


def check(name, cond, detail=""):
    global fails
    print(("PASS " if cond else "FAIL ") + name + (f" ({detail})" if detail and not cond else ""))
    fails += 0 if cond else 1


def refused(name, fn, *args, contains, reason=None, **kwargs):
    try:
        out = fn(*args, **kwargs)
        check(name, False, f"not refused: {out}")
    except core.InventoryError as e:
        ok = contains.lower() in str(e).lower() and (reason is None or e.reason == reason)
        check(name, ok, f"{e} [reason={e.reason}]")


def mint(user):
    out = subprocess.run([*RUN, "mint", user], capture_output=True, text=True, timeout=120).stdout
    keys = [l[4:] for l in out.splitlines() if l.startswith("KEY ")]
    if not keys:
        raise SystemExit(f"could not mint a key for {user}: {out.strip()[:300]}")
    return keys[0]


def main():
    # The per-key limit (API_KEY_RATE_LIMIT) is reached within this run with one key: each tool makes 2-4
    # requests (measured 2026-11-20). Reads and data on one key of Ana's, state on another.
    ana = core.Client(DEV, mint("qa-inv-ana"), "qa-inv")
    ana2 = core.Client(DEV, mint("qa-inv-ana"), "qa-inv")
    # The APLANE-82 checks make ~30 requests: their own key, or ana2 hits the limit (measured 2026-11-27).
    ana3 = core.Client(DEV, mint("qa-inv-ana"), "qa-inv")
    gus = core.Client(DEV, mint("qa-inv-gus"), "qa-inv")
    cy = core.Client(DEV, mint("qa-inv-cy"), "qa-inv")

    # Reads
    s = core.shopping_list(ana)
    check("shopping_list has Milk", any(r["name"] == "Milk" for r in s["to_buy"]))
    check("shopping_list has the seeded orders", len(s["on_the_way"]) >= 2, str(s["on_the_way"]))
    check("shopping_list for one project", all(r["project"] == "Mine" for r in core.shopping_list(ana, "MINE")["to_buy"]))
    g = core.list_items(ana, "Groceries")
    check("list_items Groceries", {"Bread", "Eggs", "Salt"} <= {i["name"] for i in g["items"]})
    check("list_categories", "Dairy" in core.list_categories(ana)["categories"])
    refused("list_items unknown list", core.list_items, ana, "Nope", contains="no list named")

    # Data
    thing = f"QA mcp thing {uuid.uuid4().hex[:6]}"
    out = core.upsert_item(ana, thing, "Garden", fields={"category": "garden"})
    check("upsert_item creates, with the existing category's spelling", out.get("created", {}).get("category") == "Garden", str(out))
    out = core.upsert_item(ana, thing, "Garden", fields={"store": "Market"})
    check("upsert_item edits data", out.get("updated", {}).get("store") == "Market", str(out))
    refused("upsert_item unknown category", core.upsert_item, ana, thing, "Garden", fields={"category": f"Cat {thing}"}, contains="does not exist yet")
    out = core.upsert_item(ana, thing, "Garden", fields={"category": f"Cat {thing}"}, create_category=True)
    check("upsert_item creates a category when told", "updated" in out, str(out))
    refused("upsert_item refuses state fields", core.upsert_item, ana, thing, "Garden", fields={"quantity": 3}, contains="not item data")
    refused("upsert_item refuses a mode change", core.upsert_item, ana, thing, "Garden", mode="units", contains="not item data")
    twin = f"QA mcp twin {uuid.uuid4().hex[:6]}"
    core.upsert_item(ana, twin, "Garden")
    core.upsert_item(ana, twin, "Groceries")
    refused("an ambiguous name asks for the list", core.set_needed, ana, twin, False, contains="several lists")
    check("the list resolves it", core.set_needed(ana, twin, False, "Garden").get("done") == "set_needed")

    # State
    out = core.set_level(ana2, "Detergent", "low")
    check("set_level answers the new rev and state", out.get("done") == "set_level" and isinstance(out.get("rev"), int)
          and out.get("state") == "level low" and "checked" in out, str(out))
    check("a next change with the rev just answered is not stale", core.set_level(ana2, "Detergent", "low", rev=out["rev"]).get("done") == "set_level")
    refused("set_level bad value", core.set_level, ana2, "Detergent", "empty", contains="must be one of")
    refused("set_level on another mode", core.set_level, ana2, "Milk", "low", contains="mode")
    # The rev Claude showed the person, then someone changes the item: the tool refuses and says how it is now.
    shown = next(i for i in core.list_items(ana2, "Groceries")["items"] if i["name"] == "Detergent")
    core.set_level(ana2, "Detergent", "out")
    refused("a change since it was shown is refused (stale), with the state now", core.set_level, ana2, "Detergent", "ok",
            rev=shown["rev"], contains="level out")
    refused("unpin of an item that is not pinned", core.set_pinned, ana2, "Salt", False, contains="not pinned")
    salt = next(i for i in core.list_items(ana2, "Groceries")["items"] if i["name"] == "Salt")
    refused("an id off the to-buy list asks for the name and list", core.set_needed, ana2, salt["id"], True, contains="give the item's name")
    check("an id within its list", core.set_needed(ana2, salt["id"], False, "Groceries").get("done") == "set_needed")
    check("adjust_quantity", core.adjust_quantity(ana2, "Wipes", 2).get("done") == "adjust")
    check("set_quantity (recount, puts the seed back)", core.set_quantity(ana2, "Wipes", 1).get("done") == "recount")
    check("set_needed", core.set_needed(ana2, "Salt", True).get("done") == "set_needed")
    core.set_needed(ana2, "Salt", False)
    check("set_pinned", core.set_pinned(ana2, "Magnesium", True).get("done") == "pin")
    check("unpinned again", core.set_pinned(ana2, "Magnesium", False).get("done") == "pin")
    # APLANE-77: a pin keeps `needed`, and a pinned item is put on / taken off the list like an on-demand one.
    core.set_needed(ana2, "Magnesium", True)
    out = core.set_pinned(ana2, "Magnesium", True)
    check("pin keeps needed", out.get("state") == "needed, pinned", str(out))
    out = core.set_needed(ana2, "Magnesium", False)
    check("set_needed on a pinned item", out.get("done") == "set_needed" and out.get("state") == "not needed, pinned", str(out))
    out = core.set_pinned(ana2, "Magnesium", False)
    check("unpin keeps needed (off)", out.get("state") == "not needed", str(out))
    # Protein has no seeded order; Vitamin D has one (seed_qa.py), so a second makes the choice ambiguous.
    o = core.mark_ordered(ana2, "Protein", 2, "QA-MCP")
    check("mark_ordered", bool(o.get("order_id")), str(o))
    check("mark_received (the only open order)", core.mark_received(ana2, "Protein").get("done") == "arrived")
    core.mark_ordered(ana2, "Protein", 1)
    check("cancel_order", core.cancel_order(ana2, "Protein").get("done") == "cancel")
    refused("cancel_order with nothing open", core.cancel_order, ana2, "Protein", contains="no open order")
    core.set_quantity(ana2, "Protein", 0)  # the arrival added 2; the seed has 0
    extra = core.mark_ordered(ana2, "Vitamin D", 1)["order_id"]
    refused("several open orders ask for order_id", core.mark_received, ana2, "Vitamin D", contains="several open orders")
    check("cancel_order by order_id", core.cancel_order(ana2, "Vitamin D", extra).get("done") == "cancel")
    refused("an unknown item says so", core.set_needed, ana2, "Unicorn milk", True, contains="no item named", reason="not_found")

    # APLANE-82 (Biek skill): writes by id, a retry-safe order_id, and the reference read back through list_items.
    oid = str(uuid.uuid4())
    try:
        biek_checks(ana3, oid)
    finally:
        # Put the seed back whatever failed above: no open order, no variant on Protein.
        for fn, args in ((core.cancel_order, (ana3, "Protein", oid, "Supplements")),
                         (core.upsert_item, (ana3, "Protein", "Supplements", None, {"variant": ""}))):
            try:
                fn(*args)
            except core.InventoryError:
                pass
    # Answers that are not the API: never followed, never parsed as success.
    refused("a redirect is not followed (the key stays here)", ana.call, "GET", "inventory/shopping-list", contains="redirect")
    html = core.Client(DEV + "/god-mode", ana.key, "qa-inv")
    refused("a non-JSON page is refused", core.shopping_list, html, contains="not JSON")

    # Who may: a guest gets nothing, a member outside every project sees nothing
    refused("guest key: no access", core.shopping_list, gus, contains="no access")
    check("member in no project sees an empty list", core.shopping_list(cy)["to_buy"] == [])
    refused("member in no project cannot change an item", core.set_needed, cy, "Salt", True, contains="no item named")

    # The per-key rate limit (ApiKeyRateThrottle on the inventory views): cy's key only, so it ends the run.
    hit = None
    for n in range(1, 400):
        try:
            core.list_categories(cy)
        except core.InventoryError as e:
            hit = (n, str(e))
            break
    check("the per-key rate limit answers a clear refusal", bool(hit) and "rate limit" in hit[1], str(hit))
    if hit:
        print(f"     rate limit reached at request {hit[0]}")


def biek_checks(ana2, oid):
    o = core.mark_ordered(ana2, "Protein", 2, "QA-BIEK 123", order_id=oid)
    check("mark_ordered takes the caller's order_id", o.get("order_id") == oid, str(o))
    refused("the same order_id again is already_done, not a second order", core.mark_ordered, ana2, "Protein", 2, "QA-BIEK 123",
            order_id=oid, contains="already done", reason="already_done")
    refused("an order_id that is not a UUID is refused", core.mark_ordered, ana2, "Protein", 1, order_id="biek-1",
            contains="not a UUID", reason="invalid")
    supp = core.list_items(ana2, "Supplements")
    mine = [x for x in supp["open_orders"] if x["order_id"] == oid]
    protein = next(i for i in supp["items"] if i["name"] == "Protein")
    check("list_items: the open order carries reference and item id", len(mine) == 1 and mine[0].get("reference") == "QA-BIEK 123"
          and mine[0].get("item_id") == protein["id"], str(mine))
    check("list_items: rows carry list_id", bool(protein.get("list_id")), str(protein))
    check("list_items by list id", core.list_items(ana2, protein["list_id"])["list"] == supp["list"])
    check("cancel_order by item id + list id", core.cancel_order(ana2, protein["id"], oid, protein["list_id"]).get("done") == "cancel")
    out = core.upsert_item(ana2, "ignored", protein["list_id"], fields={"variant": "QA 1 kg"}, item_id=protein["id"])
    check("upsert_item by item_id edits that item", out.get("updated", {}).get("variant") == "QA 1 kg", str(out))
    core.upsert_item(ana2, "ignored", protein["list_id"], fields={"variant": ""}, item_id=protein["id"])
    before = len(core.list_items(ana2, protein["list_id"])["items"])
    refused("upsert_item with an unknown item_id never creates", core.upsert_item, ana2, "Ghost", protein["list_id"],
            fields={"store": "X"}, item_id=str(uuid.uuid4()), contains="nothing was created", reason="not_found")
    check("…and the list did not grow", len(core.list_items(ana2, protein["list_id"])["items"]) == before)
    upper = str(uuid.uuid4()).upper()
    o = core.mark_ordered(ana2, "Protein", 1, "QA-BIEK 124", order_id=upper)
    check("an upper-case order_id is stored canonical", o.get("order_id") == upper.lower(), str(o))
    core.cancel_order(ana2, protein["id"], upper.lower(), protein["list_id"])


class Fake(core.Client):
    """Offline: answers from a function, to reach paths dev cannot produce on demand."""

    def __init__(self, answer):
        super().__init__("https://x.invalid", "k", "s")
        self.answer, self.posts = answer, []

    def call(self, method, path, body=None):
        if method == "POST":
            self.posts.append(body)
        return self.answer(method, path, body, len(self.posts))


def offline():
    item = {"id": str(uuid.uuid4()), "name": "Milk", "mode": "on_demand", "rev": 3, "needed": True,
            "list": {"id": "l", "name": "L"}, "project": {"id": "p", "name": "P", "identifier": "P"}}
    page = [dict(item, id=str(uuid.uuid4()), name=f"Milk {n}") for n in range(19)] + [item]
    full = Fake(lambda m, p, b, n: (200, {"items": page}))
    refused("offline: a full page of name matches asks for the list (cap 20)", core.find_item, full, "Milk", contains="say which list")

    def lost_once(m, p, b, n):
        if m == "GET":
            return 200, {"items": [item]}
        if n == 1:
            raise core.Unanswered("Plane answered 502")
        return 200, {"results": [{"client_op_id": b["ops"][0]["client_op_id"], "result": "applied", "duplicate": True}]}
    f = Fake(lost_once)
    out = core.set_needed(f, "Milk", False)
    check("offline: a lost answer is retried once with the same payload", out.get("done") == "set_needed"
          and len(f.posts) == 2 and f.posts[0] == f.posts[1], str(f.posts))

    def lost(m, p, b, n):
        if m == "GET":
            return 200, {"items": [item]}
        raise core.Unanswered("Plane did not answer: timed out")
    refused("offline: twice lost says the outcome is unknown", core.set_needed, Fake(lost), "Milk", False, contains="may or may not",
            reason="maybe_applied")

    def lost_then_limited(m, p, b, n):
        if m == "GET":
            return 200, {"items": [item]}
        if n == 1:
            raise core.Unanswered("Plane did not answer: timed out")
        raise core.InventoryError("rate limit of the API key reached; retry after 30 s")
    refused("offline: lost, then refused, still warns it may have applied", core.adjust_quantity, Fake(lost_then_limited), "Milk", -1,
            contains="earlier attempt may have been applied", reason="maybe_applied")

    def stale(m, p, b, n):
        if m == "GET":
            return 200, {"items": [item]}
        return 200, {"results": [{"result": "stale", "item": dict(item, rev=4, needed=False)}]}
    refused("offline: a stale change says so with reason stale", core.set_needed, Fake(stale), "Milk", False, contains="changed since",
            reason="stale")

    lst = {"lists": [{"id": "l", "name": "L", "project": "p"}], "projects": [{"id": "p", "name": "P", "identifier": "P"}]}

    def limited_on_items(m, p, b, n):
        if p == "inventory/lists/":
            return 200, lst
        raise core.RateLimited("rate limit of the API key reached; retry after 30 s", 30)
    refused("offline: upsert by item_id under a rate limit is rate_limited, never 'not found'", core.upsert_item,
            Fake(limited_on_items), "x", "l", item_id=str(uuid.uuid4()), contains="rate limit", reason="rate_limited")

    def done_already(m, p, b, n):
        if m == "GET":
            return 200, {"items": [item]}
        return 200, {"results": [{"result": "rejected", "reason": "already_done"}]}
    refused("offline: already_done comes back as a reason", core.mark_ordered, Fake(done_already), "Milk", 1,
            order_id=str(uuid.uuid4()), contains="already done", reason="already_done")

    class Broken(core.Client):
        def _call(self, method, path, body=None):
            raise http.client.IncompleteRead(b"")
    refused("offline: a broken read is 'did not answer', not a crash", core.shopping_list, Broken("https://x.invalid", "k", "s"),
            contains="did not answer")


if __name__ == "__main__":
    offline()
    try:
        main()
    finally:
        r = subprocess.run([*RUN, "revoke"], capture_output=True, text=True, timeout=120).stdout.strip()
        check("keys revoked", r.startswith("OK revoked") and int(r.split()[-1]) >= 1, r)
    print("inventory MCP test:", "OK" if fails == 0 else f"{fails} FAILED")
    sys.exit(1 if fails else 0)
