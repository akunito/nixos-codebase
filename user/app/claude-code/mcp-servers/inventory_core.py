"""Plane inventory for Claude (APLANE-65, inventory plan phase 7): the logic behind the MCP tools.

Standard library only, so system/app/plane-tests/inventory_mcp_test.py imports it without the `mcp` package;
plane_inventory.py wraps each public function as a tool.

Calls the app's own inventory endpoints with the user's API key (X-Api-Key; app views accept it, and the
inventory views carry the per-key rate limit). MCP keeps no device queue: every request sends a fresh random
queue_id, so nothing it sends is exempt from the "changed by someone else" check (brief, Operations), and no
`owner` (the key is the person). Answers are compact dicts for Claude, never the raw payloads.
"""

from __future__ import annotations

import http.client
import json
import os
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import uuid

LEVELS = ("ok", "low", "out")
TIMEOUT_S = 20


class InventoryError(Exception):
    """A refusal Claude should read and relay; the message says what to do. `reason` is the machine-readable cause
    for a skill (APLANE-82): already_done, stale, maybe_applied, not_found, gone, invalid_for_mode, forbidden,
    invalid, rate_limited; None when only the message applies."""

    def __init__(self, message: str, reason: str | None = None):
        super().__init__(message)
        self.reason = reason


class RateLimited(InventoryError):
    """429: nothing was processed. `wait` is the server's Retry-After in seconds (None when absent)."""

    def __init__(self, message: str, wait: int | None):
        super().__init__(message, "rate_limited")
        self.wait = wait


class Unanswered(InventoryError):
    """No usable answer (timeout, connection lost, 5xx): the server may or may not have applied the request."""

    def __init__(self, message: str):
        super().__init__(message, "maybe_applied")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    # urllib follows a 302 and copies X-Api-Key to the new host (an authenticating proxy's sign-in page):
    # never follow one (phase 7 audit).
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


_OPENER = urllib.request.build_opener(_NoRedirect)


class Client:
    def __init__(self, base: str, key: str, slug: str):
        base = base.rstrip("/")
        # PLANE_BASE_URL is the host for the upstream MCP; tolerate one that already ends in /api.
        self.base = base[:-4] if base.endswith("/api") else base
        self.key = key
        self.slug = slug

    @classmethod
    def from_env(cls) -> "Client":
        missing = [k for k in ("PLANE_BASE_URL", "PLANE_API_KEY", "PLANE_WORKSPACE_SLUG") if not os.environ.get(k)]
        if missing:
            raise InventoryError(f"missing configuration: {', '.join(missing)}")
        return cls(os.environ["PLANE_BASE_URL"], os.environ["PLANE_API_KEY"], os.environ["PLANE_WORKSPACE_SLUG"])

    def call(self, method: str, path: str, body: dict | None = None) -> tuple[int, object]:
        # One net for every way a request can end without an answer, including an error raised while reading
        # an error's body inside the handler below, which a sibling `except` would not catch (phase 7 re-review):
        # OSError covers URLError, timeouts, resets and ssl.SSLError; HTTPException covers IncompleteRead & co.
        try:
            return self._call(method, path, body)
        except InventoryError:
            raise
        except (OSError, http.client.HTTPException) as e:
            raise Unanswered(f"Plane did not answer: {getattr(e, 'reason', None) or e!r}") from None

    def _call(self, method: str, path: str, body: dict | None = None) -> tuple[int, object]:
        url = f"{self.base}/api/workspaces/{self.slug}/{path}"
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method)
        req.add_header("X-Api-Key", self.key)
        req.add_header("Accept", "application/json")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            with _OPENER.open(req, timeout=TIMEOUT_S) as res:
                status, raw, ctype = res.status, res.read(), res.headers.get("Content-Type", "")
        except urllib.error.HTTPError as e:
            status, raw, ctype = e.code, e.read(), e.headers.get("Content-Type", "")
            if 300 <= status < 400:
                raise InventoryError(
                    f"Plane answered a redirect ({status}): PLANE_BASE_URL points at a proxy or sign-in page; use the "
                    "host that serves the API directly"
                ) from None
            if status == 429:
                wait = e.headers.get("Retry-After")
                secs = int(wait) if wait and wait.isdigit() else None
                raise RateLimited(f"rate limit of the API key reached; retry after {wait or '?'} s", secs) from None
            if status in (401, 403) and not path.startswith("projects/"):
                raise InventoryError(
                    "no access to inventory in this workspace: the key's user is a guest or not a member, or the key "
                    "is expired or revoked"
                ) from None
            if status >= 500:
                raise Unanswered(f"Plane answered {status}") from None
        if raw and "json" not in ctype:
            raise InventoryError(f"Plane answered {status} with {ctype or 'no content type'}, not JSON (a proxy page?)")
        try:
            return status, (json.loads(raw) if raw else None)
        except ValueError:
            raise InventoryError(f"Plane answered {status} with invalid JSON") from None

    def get(self, path: str) -> object:
        status, body = self.call("GET", path)
        if status == 403:
            raise InventoryError("no access to that project's inventory", "forbidden")
        if status != 200:
            raise InventoryError(f"GET {path} answered {status}: {body}")
        return body


# ---------------------------------------------------------------- names and lookups


def norm(name: str) -> str:
    """The server's normalise_item_name exactly (NFKC, runs of spaces folded, casefold)."""
    return " ".join(unicodedata.normalize("NFKC", name or "").split()).casefold()


def _is_uuid(s: str) -> bool:
    try:
        uuid.UUID(str(s))
        return True
    except ValueError:
        return False


def _where(item: dict) -> str:
    return f"{item['name']} ({item['list']['name']}, {item['project']['name']})"


def _matches(item: dict, list_name: str | None, project: str | None) -> bool:
    if list_name and norm(item["list"]["name"]) != norm(list_name) and item["list"]["id"] != list_name:
        return False
    if project and norm(project) not in (norm(item["project"]["name"]), norm(item["project"]["identifier"])) and item["project"]["id"] != project:
        return False
    return True


SUGGESTIONS_CAP = 20  # the server's cap on suggestions (views/inventory.py)


def find_item(c: Client, item: str, list_name: str | None = None, project: str | None = None) -> dict:
    """One item by name (exact, as the server compares names) or by id. With a list, that list's complete item
    list is searched; without one, the name search, which is capped, so a full page is refused rather than
    risk acting on one of two same-named items the cap hid (phase 7 audit)."""
    if list_name:
        lst = find_list(c, list_name, project)
        items = c.get(f"projects/{lst['project']}/inventory/lists/{lst['id']}/items/")["items"]
        hits = [i for i in items if i["id"] == item or norm(i["name"]) == norm(item)]
        if not hits:
            raise InventoryError(f"no item named {item!r} in {lst['name']}.", "not_found")
        return hits[0]
    if _is_uuid(item):
        shop = c.get("inventory/shopping-list/")
        hits = [i for i in shop["items"] + shop["on_the_way_items"] if i["id"] == item]
        if not hits:
            raise InventoryError("that id is not on the to-buy list or on order; give the item's name and its list.", "not_found")
        return hits[0]
    found = c.get("inventory/suggestions/?" + urllib.parse.urlencode({"q": item}))["items"]
    hits = [i for i in found if norm(i["name"]) == norm(item) and _matches(i, None, project)]
    if len(found) >= SUGGESTIONS_CAP:
        raise InventoryError(f"many items match {item!r}; say which list it is in.", "ambiguous")
    if not hits:
        near = [_where(i) for i in found if _matches(i, None, project)][:8]
        hint = f" Close matches: {'; '.join(near)}." if near else ""
        raise InventoryError(f"no item named {item!r}.{hint}", "not_found")
    if len(hits) > 1:
        raise InventoryError(
            f"{item!r} is in several lists: {'; '.join(_where(i) for i in hits)}. Say which list (or project).", "ambiguous"
        )
    return hits[0]


def find_list(c: Client, list_name: str, project: str | None = None) -> dict:
    """A list by name (and project) or by id."""
    data = c.get("inventory/lists/")
    projects = {p["id"]: p for p in data["projects"]}
    hits = []
    for lst in data["lists"]:
        p = projects.get(lst["project"], {})
        if (norm(lst["name"]) == norm(list_name) or lst["id"] == list_name) and (
            not project or norm(project) in (norm(p.get("name", "")), norm(p.get("identifier", ""))) or p.get("id") == project
        ):
            hits.append({**lst, "project_name": p.get("name"), "project_identifier": p.get("identifier")})
    if not hits:
        names = "; ".join(f"{l['name']} ({projects.get(l['project'], {}).get('name')})" for l in data["lists"])
        raise InventoryError(f"no list named {list_name!r}. Lists: {names or 'none'}.", "not_found")
    if len(hits) > 1:
        raise InventoryError(
            f"several lists are named {list_name!r}: {'; '.join(h['project_name'] for h in hits)}. Say which project.", "ambiguous"
        )
    return hits[0]


# ---------------------------------------------------------------- compact answers


def _state(i: dict) -> str:
    mode = i["mode"]
    if mode == "level":
        s = f"level {i['level']}"
    elif mode == "units":
        s = f"{i['quantity']} at home (min {i.get('min_quantity')}" + (f", restock to {i['restock_to']})" if i.get("restock_to") is not None else ")")
    else:  # on_demand, pinned (pinned = shown first in the inventory, APLANE-77)
        s = ("needed" if i["needed"] else "not needed") + (", pinned" if mode == "pinned" else "")
    if i.get("on_order"):
        s += f", {i['on_order']} on order"
    return s


def row(i: dict) -> dict:
    # rev: pass it back to a state tool, so a change someone made after this was shown is refused, not overwritten.
    out = {"id": i["id"], "name": i["name"], "list": i["list"]["name"], "list_id": i["list"]["id"], "project": i["project"]["name"], "mode": i["mode"], "rev": i["rev"], "state": _state(i)}
    for k in ("category", "store", "variant", "purchase_url", "last_price", "currency"):
        if i.get(k):
            out[k] = i[k]
    if "to_buy" in i:
        out["to_buy"] = i["to_buy"]
    return out


# ---------------------------------------------------------------- reads


def shopping_list(c: Client, project: str | None = None) -> dict:
    data = c.get("inventory/shopping-list/")
    items = [row(i) for i in data["items"] if _matches(i, None, project)]
    # Orders carry the item id only: an order belongs to the project of its item.
    known = {i["id"]: i for i in data["items"] + data["on_the_way_items"]}
    shown = [o for o in data["on_the_way"] if not project or (o["item"] in known and _matches(known[o["item"]], None, project))]
    orders = [
        {"order_id": o["id"], "item": o["item_name"], "quantity": o["quantity"], "status": o["status"]}
        | ({"expected_on": o["expected_on"]} if o.get("expected_on") else {})
        | ({"reference": o["reference"]} if o.get("reference") else {})
        for o in shown
    ]
    return {"to_buy": items, "count": data["count"] if not project else len(items), "on_the_way": orders}


def list_items(c: Client, list_name: str, project: str | None = None) -> dict:
    lst = find_list(c, list_name, project)
    data = c.get(f"projects/{lst['project']}/inventory/lists/{lst['id']}/items/")
    return {
        "list": lst["name"],
        "project": lst["project_name"],
        "items": [row(i) for i in data["items"]],
        # reference + item id: the only read a skill uses to find its own orders (APLANE-82: names repeat across lists).
        "open_orders": [
            {"order_id": o["id"], "item": o["item_name"], "item_id": o["item"], "quantity": o["quantity"]}
            | ({"reference": o["reference"]} if o.get("reference") else {})
            | ({"expected_on": o["expected_on"]} if o.get("expected_on") else {})
            for o in data["open_orders"]
        ],
    }


def list_categories(c: Client) -> dict:
    data = c.get("inventory/suggestions/?q=")
    return {"categories": data["categories"], "stores": data["stores"]}


# ---------------------------------------------------------------- data (never state)

# keywords since 2026-11-23 (other names: English, synonyms; the server searches them like the name).
DATA_FIELDS = ("category", "store", "buy_online", "purchase_url", "variant", "last_price", "currency", "expires_on", "barcode", "keywords", "min_quantity", "restock_to")


def upsert_item(
    c: Client,
    name: str,
    list_name: str,
    project: str | None = None,
    fields: dict | None = None,
    mode: str | None = None,
    new_name: str | None = None,
    create_category: bool = False,
    item_id: str | None = None,
) -> dict:
    """Creates the item in the list, or edits the data of the one with that name. Never its state. With item_id
    it edits that item and NEVER creates one (APLANE-82: a skill writes by id; a missing id is an error)."""
    fields = {k: v for k, v in (fields or {}).items() if v is not None}
    unknown = sorted(set(fields) - set(DATA_FIELDS))
    if unknown:
        raise InventoryError(f"not item data: {', '.join(unknown)}. State changes have their own tools.", "invalid")
    if fields.get("category"):
        known = {norm(x): x for x in list_categories(c)["categories"]}
        cat = norm(fields["category"])
        if cat in known:
            fields["category"] = known[cat]  # the existing spelling: categories are free text, kept consistent
        elif not create_category:
            raise InventoryError(
                f"category {fields['category']!r} does not exist yet. Existing: {', '.join(known.values()) or 'none'}. "
                "Use one of them, or ask again with create_category=true."
            )
    lst = find_list(c, list_name, project)
    if item_id is not None:
        if not _is_uuid(item_id):
            raise InventoryError(f"item_id {item_id!r} is not an id.", "invalid")
        try:
            current = find_item(c, str(uuid.UUID(item_id)), lst["id"])
        except InventoryError as e:
            # Only a real miss: a rate limit or a lost answer is not "the item is gone" (audit 2026-11-27).
            if e.reason != "not_found":
                raise
            raise InventoryError(f"no item with id {item_id} in {lst['name']}; nothing was created.", "not_found") from e
    else:
        try:
            current = find_item(c, name, lst["id"])
        except InventoryError as e:
            if e.reason != "not_found":
                raise
            current = None
    if current is None:
        body = {"name": new_name or name, **fields}
        if mode:
            body["mode"] = mode
        status, out = c.call("POST", f"projects/{lst['project']}/inventory/lists/{lst['id']}/items/", body)
        if status == 409:
            raise InventoryError(f"{name!r} already exists in {lst['name']}.", "conflict")
        if status != 201:
            raise InventoryError(f"not created ({status}): {out}")
        return {"created": row(out), "note": "a new item starts on the to-buy list"}
    if mode and mode != current["mode"]:
        raise InventoryError(f"{current['name']!r} exists with mode {current['mode']}; changing the mode is not item data.", "invalid")
    body = dict(fields)
    if new_name:
        body["name"] = new_name
    if not body:
        return {"unchanged": row(current)}
    status, out = c.call("PATCH", f"projects/{current['project']['id']}/inventory/items/{current['id']}/", body)
    if status == 409:
        raise InventoryError(f"another item in {current['list']['name']} is already named {new_name!r}.", "conflict")
    if status != 200:
        raise InventoryError(f"not saved ({status}): {out}")
    return {"updated": row(out)}


# ---------------------------------------------------------------- state, through the operations endpoint

REASONS = {
    "invalid_for_mode": "that change does not apply to this item's mode",
    "gone": "the item or order no longer exists",
    "already_done": "already done",
    "forbidden": "no permission for that item",
    "invalid": "the server refused the values",
}


def _op(c: Client, item: dict, op: str, args: dict, cas: bool, rev: int | None = None) -> dict:
    payload = {
        "v": 1,
        "client_op_id": str(uuid.uuid4()),
        "queue_id": str(uuid.uuid4()),
        "target": item["id"],
        "op": op,
        "args": args,
        "age_ms": 0,
    }
    if cas:
        payload["base_rev"] = item["rev"] if rev is None else rev
    # The same payload once more when the answer is lost: the server's ledger answers a duplicate client_op_id
    # without applying it twice. A new attempt with a new id could (a second order, a second -1).
    for attempt in (1, 2):
        try:
            status, out = c.call("POST", "inventory/ops/", {"ops": [payload]})
            break
        except Unanswered as e:
            if attempt == 2:
                raise Unanswered(f"{e}; the change may or may not have been applied: read the item before trying again") from None
        except InventoryError as e:
            if attempt == 1:
                raise  # answered: nothing was applied
            # The first attempt's answer was lost and may have applied; this one got a refusal (a rate limit,
            # a redirect…) that says nothing about the first (phase 7 re-review).
            raise InventoryError(f"{e}; an earlier attempt may have been applied: read the item before trying again", "maybe_applied") from None
    if status != 200 or not isinstance(out, dict) or not out.get("results"):
        raise InventoryError(f"operation refused ({status}): {out}", "server_refused")
    res = out["results"][0]
    if res["result"] == "applied":
        answer = {"done": op, "item": item["name"], "list": item["list"]["name"]}
        if res.get("order_id"):
            answer["order_id"] = res["order_id"]
        # The new rev: every request has a fresh queue_id, so Claude's own change counts as "someone else's"
        # for a next change made with the rev shown before it (phase 7 re-review).
        if res.get("item"):
            answer["rev"], answer["state"] = res["item"]["rev"], _state(res["item"])
        if cas and rev is None:
            answer["checked"] = "against the state read just now, not against what the person was shown (no rev given)"
        return answer
    if res["result"] == "stale":
        now = res.get("item")
        raise InventoryError(
            f"{item['name']} changed since it was shown; nothing was changed."
            + (f" It is now: {_state(now)} (rev {now['rev']})." if now else "")
            + " Tell the person and ask again.",
            "stale",
        )
    reason = res.get("reason", "")
    raise InventoryError(f"refused: {REASONS.get(reason, reason)}" + (f" ({res['field']})" if res.get("field") else ""), reason or None)


def set_level(c: Client, item: str, level: str, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    if level not in LEVELS:
        raise InventoryError(f"level must be one of {', '.join(LEVELS)}", "invalid")
    return _op(c, find_item(c, item, list_name, project), "set_level", {"level": level}, cas=True, rev=rev)


def adjust_quantity(c: Client, item: str, delta: int, list_name: str | None = None, project: str | None = None) -> dict:
    if not isinstance(delta, int) or delta == 0:
        raise InventoryError("delta must be a non-zero whole number", "invalid")
    return _op(c, find_item(c, item, list_name, project), "adjust", {"delta": delta}, cas=False)


def set_quantity(c: Client, item: str, quantity: int, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    if not isinstance(quantity, int):
        raise InventoryError("quantity must be a whole number", "invalid")
    return _op(c, find_item(c, item, list_name, project), "recount", {"quantity": quantity}, cas=True, rev=rev)


def set_needed(c: Client, item: str, needed: bool, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    return _op(c, find_item(c, item, list_name, project), "set_needed", {"needed": bool(needed)}, cas=True, rev=rev)


def set_pinned(c: Client, item: str, pinned: bool, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    it = find_item(c, item, list_name, project)
    # The server's pin op accepts both modes and keeps `needed` (APLANE-77); refused here so the answer says what
    # the person meant did not happen (phase 7 audit: an "unpin" of an item that is not pinned).
    if pinned and it["mode"] == "pinned":
        raise InventoryError(f"{it['name']} is already pinned.", "already_done")
    if not pinned and it["mode"] != "pinned":
        raise InventoryError(f"{it['name']} is not pinned (mode {it['mode']}); nothing to unpin.", "invalid_for_mode")
    return _op(c, it, "pin", {"pinned": bool(pinned)}, cas=True, rev=rev)


def mark_ordered(
    c: Client,
    item: str,
    quantity: int = 1,
    reference: str = "",
    expected_on: str | None = None,
    list_name: str | None = None,
    project: str | None = None,
    order_id: str | None = None,
) -> dict:
    # order_id from the caller makes a retry safe: the server answers already_done for a known one (APLANE-82).
    if order_id is not None and not _is_uuid(order_id):
        raise InventoryError(f"order_id {order_id!r} is not a UUID.", "invalid")
    # Canonical form: the server and list_items compare ids as strings.
    args: dict = {"order_id": str(uuid.UUID(order_id)) if order_id else str(uuid.uuid4()), "quantity": quantity, "reference": reference}
    if expected_on:
        args["expected_on"] = expected_on
    return _op(c, find_item(c, item, list_name, project), "mark_ordered", args, cas=False)


def _open_order(c: Client, it: dict, order_id: str | None) -> str:
    if order_id:
        return order_id
    open_orders = [o for o in c.get("inventory/shopping-list/")["on_the_way"] if o["item"] == it["id"] and o["status"] == "open"]
    if not open_orders:
        raise InventoryError(f"{it['name']} has no open order.", "no_open_order")
    if len(open_orders) > 1:
        listed = "; ".join(f"{o['id']} ×{o['quantity']}" + (f" {o['reference']}" if o.get("reference") else "") for o in open_orders)
        raise InventoryError(f"{it['name']} has several open orders: {listed}. Give order_id.", "ambiguous")
    return open_orders[0]["id"]


def mark_received(
    c: Client, item: str, order_id: str | None = None, quantity: int | None = None, list_name: str | None = None, project: str | None = None
) -> dict:
    it = find_item(c, item, list_name, project)
    args: dict = {"order_id": _open_order(c, it, order_id)}
    if quantity is not None:
        args["quantity"] = quantity
    return _op(c, it, "arrived", args, cas=False)


def cancel_order(c: Client, item: str, order_id: str | None = None, list_name: str | None = None, project: str | None = None) -> dict:
    it = find_item(c, item, list_name, project)
    return _op(c, it, "cancel", {"order_id": _open_order(c, it, order_id)}, cas=False)
