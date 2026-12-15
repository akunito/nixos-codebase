#!/usr/bin/env python3
"""Seed import of an inventory catalog (APLANE-65, plan phase 7): upsert by external id, idempotent.

    PLANE_BASE_URL=… PLANE_API_KEY=… PLANE_WORKSPACE_SLUG=… python3 -I inventory_import.py CATALOG.toml [--apply]

Without --apply it only prints the plan. The catalog is household data: it lives in the private workbench/,
never in the public fork. Format (TOML):

    source = "starter-2026"                  # external_source of every item; their ids are unique per project
    [[lists]]                                # created when missing; an existing list is never changed
    project = "HOME"                         # project name or identifier (any case)
    name = "Groceries"
    default_mode = "on_demand"
    [[items]]
    id = "groceries-milk"                    # external_id
    project = "HOME"
    list = "Groceries"
    name = "Milk"
    mode = "on_demand"                       # used when the item is created; never changed afterwards
    category = "Dairy"                       # …and any other item data field (inventory_core.DATA_FIELDS)
    expires_on = 2026-12-01                  # a TOML date; last_price at most 2 decimals
    start = { needed = false }               # state when CREATED only: needed (on_demand, pinned) / level / quantity (units)

Rules, so that a re-run changes nothing and does not undo what people did:
- An item is found by (source, id) in any list of its project; else by name in its list, which ADOPTS a
  hand-made item (gives it the id, changes its data, never its state); else it is created.
- Existing items get data changes only, never state, never their mode, never a move between lists (a list or
  mode differing from the catalog's is reported and left). min_quantity decides whether a units item is on the
  to-buy list, so on an existing item min_quantity and restock_to (validated as a pair with it) are only filled
  when empty; a different value is reported.
- NOT kept across runs: an item someone deleted, or moved to another project, is created again (the key is
  per project, and deleted rows are invisible to the API). Take it out of the catalog instead.
- A created item starts "in stock" unless `start` says otherwise (on_demand: not needed; level: ok; units:
  quantity = restock_to or min_quantity; pinned: as on_demand), so an import does not fill
  the to-buy list; the server puts every new item on the list, so the importer sends the start state right
  after creating it. A creation that fails half-way is named: a re-run finds it by its key and leaves its state.
- Categories reuse the spelling already in use. Values are compared in the server's form (names with spaces
  folded, text stripped, prices with 2 decimals, dates in ISO), so an unchanged catalog counts as unchanged.
- Two phases: every row is planned and checked against the server's own validation first (keys, types,
  lengths, the min/restock pair, `start`, an id or a name twice in a list, a name already carrying another key,
  a rename onto another item, an ambiguous project or list); one refusal and nothing is written. What can still
  fail during the writes is what the server alone knows then: a concurrent edit, a 429 past 10 waits, no answer.
- 429: nothing was processed, so the request is sent again after Retry-After.
"""

from __future__ import annotations

import datetime
import json
import sys
import time
import tomllib
from decimal import Decimal, InvalidOperation
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import inventory_core as core  # noqa: E402

MODES = ("pinned", "on_demand", "level", "units")
LEVELS = ("ok", "low", "out")
TEXT_LIMITS = {"category": 255, "store": 255, "variant": 255, "barcode": 64, "currency": 3}  # the server strips these
MAX_QUANTITY = 1_000_000  # engine.MAX_QUANTITY
NULL_ONLY = ("min_quantity", "restock_to")
ITEM_KEYS = frozenset({"id", "project", "list", "name", "mode", "start", *core.DATA_FIELDS})
LIST_KEYS = frozenset({"project", "name", "default_mode"})
START_KEYS = {"on_demand": {"needed"}, "level": {"level"}, "units": {"quantity"}, "pinned": {"needed"}}
CENT = Decimal("0.01")


class Refused(core.InventoryError):
    pass


def call(c: core.Client, method: str, path: str, body: dict | None = None):
    for _ in range(10):
        try:
            return c.call(method, path, body)
        except core.RateLimited as e:
            time.sleep((e.wait or 30) + 1)
    raise core.InventoryError(f"{method} {path}: still rate limited after 10 waits")


def get(c: core.Client, path: str):
    status, body = call(c, "GET", path)
    if status != 200:
        raise core.InventoryError(f"GET {path} answered {status}: {body}")
    return body


def _count(v) -> bool:
    return isinstance(v, int) and not isinstance(v, bool) and 0 <= v <= MAX_QUANTITY


def server_form(spec: dict) -> tuple[str, dict]:
    """The name and data as the server stores and returns them, refused where the server would answer 400
    (inventory.py _clean_item_data, item_payload)."""
    sid = spec.get("id", "?")
    name = spec.get("name")
    if not isinstance(name, str) or not name.strip() or len(name) > 255:
        raise Refused(f"{sid}: name missing or over 255 characters")
    data = {}
    for k in core.DATA_FIELDS:
        if k not in spec:
            continue
        v = spec[k]
        if k == "expires_on":
            if isinstance(v, (datetime.datetime, datetime.time)):  # datetime before date: it is a subclass
                raise Refused(f"{sid}: expires_on must be a date (YYYY-MM-DD), not a time")
            if isinstance(v, str):
                try:
                    v = datetime.date.fromisoformat(v)  # the server parses the same way and answers ISO
                except ValueError:
                    raise Refused(f"{sid}: expires_on {v!r}") from None
            if not isinstance(v, datetime.date):
                raise Refused(f"{sid}: expires_on {v!r}")
            v = v.isoformat()
        elif k == "keywords":
            # The server collapses whitespace (inventory.py _clean_item_data); compared in that form.
            if not isinstance(v, str) or len(v) > 1000 or "\x00" in v:
                raise Refused(f"{sid}: keywords must be text of at most 1000 characters")
            v = " ".join(v.split())
        elif k in TEXT_LIMITS:
            if not isinstance(v, str) or len(v) > TEXT_LIMITS[k]:
                raise Refused(f"{sid}: {k} must be text of at most {TEXT_LIMITS[k]} characters")
            v = v.strip()
        elif k == "purchase_url":
            if not isinstance(v, str) or len(v) > 2048 or (v and not v.startswith(("https://", "http://"))):
                raise Refused(f"{sid}: purchase_url must be an http(s) URL")
        elif k == "buy_online":
            if not isinstance(v, bool):
                raise Refused(f"{sid}: buy_online must be true or false")
        elif k in NULL_ONLY:
            if not _count(v):
                raise Refused(f"{sid}: {k} must be a whole number from 0 to {MAX_QUANTITY}")
        elif k == "last_price":
            if isinstance(v, bool) or not isinstance(v, (int, float, str)):
                raise Refused(f"{sid}: last_price {v!r}")
            try:
                d = Decimal(str(v))
            except InvalidOperation:
                raise Refused(f"{sid}: last_price {v!r}") from None
            if not d.is_finite() or d < 0 or d >= Decimal("1e10") or d != d.quantize(CENT):
                raise Refused(f"{sid}: last_price {v!r}: 0 or more, at most 2 decimals")  # the server would round it
            v = str(d.quantize(CENT))
        data[k] = v
    return " ".join(name.split()), data


def _pair_ok(minimum, restock) -> bool:
    return restock is None or (minimum is not None and restock >= minimum)


def start_ops(sid: str, mode: str, start: object, data: dict) -> list[tuple[str, dict]]:
    """The ops that set a created item's start state, refused here when the engine would refuse them."""
    if not isinstance(start, dict):
        raise Refused(f"{sid}: start must be a table")
    if extra := sorted(set(start) - START_KEYS[mode]):
        raise Refused(f"{sid}: start keys {', '.join(extra)} do not apply to a {mode} item")
    if mode in ("on_demand", "pinned"):  # pinned = on_demand shown first in the inventory (APLANE-77)
        needed = start.get("needed", False)
        if not isinstance(needed, bool):
            raise Refused(f"{sid}: start.needed must be true or false")
        return [] if needed else [("set_needed", {"needed": False})]
    if mode == "level":
        level = start.get("level", "ok")
        if level not in LEVELS:
            raise Refused(f"{sid}: start.level must be one of {', '.join(LEVELS)}")
        return [] if level == "low" else [("set_level", {"level": level})]  # the server creates it low
    if mode == "units":
        qty = start.get("quantity", data.get("restock_to") or data.get("min_quantity") or 1)
        if not _count(qty):
            raise Refused(f"{sid}: start.quantity must be a whole number from 0 to {MAX_QUANTITY}")
        return [] if qty == 0 else [("recount", {"quantity": qty})]  # the server creates it at 0
    return []


def plan_and_apply(c: core.Client, catalog: dict, apply: bool, snapshot: Path | None = None) -> dict:
    source = catalog.get("source")
    if not isinstance(source, str) or not source.strip():
        raise Refused("source missing or empty: it is the re-run key")  # the server stores "" as NULL
    if extra := sorted(set(catalog) - {"source", "lists", "items"}):
        raise Refused(f"unknown top-level keys {', '.join(extra)}")
    for spec in catalog.get("lists", []):
        for k in ("project", "name"):
            if not isinstance(spec.get(k), str) or not spec[k].strip():
                raise Refused(f"a [[lists]] entry has no {k}")
    for spec in catalog.get("items", []):
        for k in ("id", "project", "list", "name"):
            if not isinstance(spec.get(k), str) or not spec[k].strip():
                raise Refused(f"item {spec.get('id') or spec.get('name')!r} has no {k}")

    lists = get(c, "inventory/lists/")
    projects = {p["id"]: p for p in lists["projects"]}

    def project_id(ref: str) -> str:
        r = core.norm(ref)
        hits = {p["id"] for p in lists["projects"] if r in (p["id"], core.norm(p["name"]), core.norm(p.get("identifier") or ""))}
        if len(hits) != 1:
            raise Refused(f"project {ref!r}: {'not visible to this key' if not hits else 'ambiguous'}")
        return hits.pop()

    # The server allows two lists with one name; such a name is refused only when the catalog uses it.
    by_name: dict[tuple[str, str], dict] = {}
    twice: set[tuple[str, str]] = set()
    for l in lists["lists"]:
        k = (l["project"], core.norm(l["name"]))
        if k in by_name:
            twice.add(k)
        by_name[k] = l

    def find_list(pid: str, name: str) -> dict | None:
        k = (pid, core.norm(name))
        if k in twice:
            raise Refused(f"list {name!r} exists twice in {projects[pid]['name']}: rename one first")
        return by_name.get(k)

    # ---- phase 1: plan every row, refuse before any write
    new_lists: list[tuple[str, dict]] = []
    for spec in catalog.get("lists", []):
        if extra := sorted(set(spec) - LIST_KEYS):
            raise Refused(f"list {spec['name']!r}: unknown keys {', '.join(extra)}")
        mode = spec.get("default_mode", "on_demand")
        if mode not in MODES:
            raise Refused(f"list {spec['name']!r}: default_mode {mode!r}")
        if len(spec["name"]) > 255:
            raise Refused(f"list {spec['name'][:40]!r}…: name over 255 characters")
        pid = project_id(spec["project"])
        k = (pid, core.norm(spec["name"]))
        if find_list(pid, spec["name"]) is None and all(k != (p, core.norm(s["name"])) for p, s in new_lists):
            new_lists.append((pid, spec))

    # Every item of every list of every project the catalog touches, once (the endpoint is not paginated): an
    # item someone moved to another list of the project is still found by its key.
    touched = {project_id(s["project"]) for s in catalog.get("items", [])}
    items_by_key: dict[tuple[str, str], dict] = {}
    items_by_list_name: dict[tuple[str, str], dict] = {}
    for lst in lists["lists"]:
        if lst["project"] not in touched:
            continue
        for it in get(c, f"projects/{lst['project']}/inventory/lists/{lst['id']}/items/")["items"]:
            if it.get("external_source") == source and it.get("external_id"):
                items_by_key[(lst["project"], it["external_id"])] = it
            items_by_list_name[(lst["id"], core.norm(it["name"]))] = it
    # A field the server does not know yet is dropped by _clean_item_data with a 200: every write would "succeed"
    # and lose it (keywords audit, 2026-11-23). Every item payload carries every data field, so one item proves it.
    notes: list[str] = []
    sample = next(iter(items_by_list_name.values()), None)
    used = {k for s in catalog.get("items", []) for k in s if k in core.DATA_FIELDS}
    missing = sorted(used - set(sample)) if sample is not None else []
    if missing:
        raise Refused(f"the server does not return {', '.join(missing)}: deploy the version that has them first")
    if sample is None and used:
        notes.append("no item there yet to check which fields the server knows: every write is checked against its answer instead")
    spelling: dict[str, str] = {}
    if any(s.get("category") for s in catalog.get("items", [])):
        spelling = {core.norm(x): x for x in get(c, "inventory/suggestions/?q=")["categories"]}

    plan: list[dict] = []
    ids: set[tuple[str, str]] = set()
    names: set[tuple[str, str, str]] = set()  # (project, list, name) the run ends up with
    claimed: set[str] = set()  # existing rows already matched by an earlier catalog item
    for spec in catalog.get("items", []):
        sid = spec["id"]
        if extra := sorted(set(spec) - ITEM_KEYS):
            raise Refused(f"{sid}: unknown keys {', '.join(extra)}")
        pid = project_id(spec["project"])
        if (pid, sid) in ids:
            raise Refused(f"id {sid!r} appears twice in project {spec['project']!r}")
        ids.add((pid, sid))
        lst = find_list(pid, spec["list"])
        planned_list = next((s for p, s in new_lists if (p, core.norm(s["name"])) == (pid, core.norm(spec["list"]))), None)
        if lst is None and planned_list is None:
            raise Refused(f"{sid}: list {spec['list']!r} is neither in Plane nor in [[lists]]")
        default_mode = (lst or planned_list).get("default_mode", "on_demand")
        mode = spec.get("mode", default_mode)
        if mode not in MODES:
            raise Refused(f"{sid}: mode {mode!r}")
        name, data = server_form(spec)
        if (pid, core.norm(spec["list"]), core.norm(name)) in names:  # two creations would 409; two adoptions would steal one row
            raise Refused(f"{sid}: {name!r} appears twice in list {spec['list']!r}")
        names.add((pid, core.norm(spec["list"]), core.norm(name)))
        if data.get("category"):
            data["category"] = spelling.setdefault(core.norm(data["category"]), data["category"])
        where = f"{name!r} in {spec['list']}"

        current = items_by_key.get((pid, sid))
        adopted = False
        if current is None and lst is not None:
            current = items_by_list_name.get((lst["id"], core.norm(name)))
            adopted = current is not None
            if adopted and current.get("external_id"):
                raise Refused(
                    f"{sid}: {where} already carries another import key ({current.get('external_source')}:"
                    f"{current['external_id']}); a renamed catalog id? give it back its old id, or clear the key in Plane"
                )
        if current is None:
            if not _pair_ok(data.get("min_quantity"), data.get("restock_to")):
                raise Refused(f"{sid}: restock_to must be at least min_quantity")
            plan.append({"kind": "create", "spec": spec, "pid": pid, "name": name, "mode": mode, "data": data,
                         "ops": start_ops(sid, mode, spec.get("start", {}), data), "where": where})
            continue
        if current["id"] in claimed:
            raise Refused(f"{sid}: {where} is matched by another catalog item too")
        claimed.add(current["id"])
        if "start" in spec:
            start_ops(sid, mode, spec["start"], data)  # still checked: the catalog must stay valid for a fresh install
        if current["list"]["id"] != (lst or {}).get("id"):
            notes.append(f"{sid}: in {current['list']['name']}, catalog says {spec['list']} — left where it is")
        if current["mode"] != mode and "mode" in spec:
            notes.append(f"{sid}: mode is {current['mode']} in Plane, catalog says {mode} — left")
        changes = {}
        for k, v in data.items():
            if current.get(k) == v:
                continue
            if k in NULL_ONLY and current.get(k) is not None:
                notes.append(f"{sid}: {k} is {current[k]} in Plane, catalog says {v} — left (it can move the item on/off the to-buy list)")
                continue
            changes[k] = v
        if not _pair_ok(changes.get("min_quantity", current.get("min_quantity")), changes.get("restock_to", current.get("restock_to"))):
            notes.append(f"{sid}: restock_to {changes.pop('restock_to', None)} left out: below min_quantity in Plane")
        if current["name"] != name:
            other = items_by_list_name.get((current["list"]["id"], core.norm(name)))
            if other is not None and other["id"] != current["id"]:
                raise Refused(f"{sid}: renaming to {name!r} collides with another item in {current['list']['name']}")
            changes["name"] = name
        if adopted:
            changes.update(external_source=source, external_id=sid)
        elif not changes:
            plan.append({"kind": "unchanged"})
            continue
        plan.append({"kind": "adopt" if adopted else "update", "pid": pid, "id": current["id"], "name": name,
                     "changes": changes, "sid": sid, "was": {k: current.get(k) for k in changes}})

    # ---- phase 2: report, then write
    counts = {"lists_created": len(new_lists), "created": 0, "adopted": 0, "updated": 0, "unchanged": 0}
    for pid, spec in new_lists:
        print(f"  + list {spec['name']} in {projects[pid]['name']}")
    for p in plan:
        counts[{"create": "created", "adopt": "adopted", "update": "updated", "unchanged": "unchanged"}[p["kind"]]] += 1
        if p["kind"] == "create":
            print(f"  + {p['name']} ({p['mode']}) in {p['spec']['list']}")
        elif p["kind"] != "unchanged":
            # Old → new, not only field names: an overwrite of a hand edit must be visible in the dry run (audit).
            was = p.get("was", {})
            shown = "; ".join(f"{k}: {_short(was.get(k))} → {_short(v)}" for k, v in sorted(p["changes"].items()))
            print(f"  ~ {p['name']}: {shown}" + (" (adopted)" if p["kind"] == "adopt" else ""))
    for n in notes:
        print("  ! " + n)
    if not apply:
        return counts
    if snapshot is not None:
        # The only way back for names and data: data edits leave no history (audit). Where: _snapshot_path.
        snapshot.write_text(json.dumps({"lists": lists["lists"], "items": list(items_by_list_name.values())}, ensure_ascii=False, indent=1))
        print(f"snapshot of {len(items_by_list_name)} items: {snapshot}")

    for pid, spec in new_lists:
        status, out = call(c, "POST", f"projects/{pid}/inventory/lists/", {"name": spec["name"], "default_mode": spec.get("default_mode", "on_demand")})
        if status != 201:
            raise core.InventoryError(f"list {spec['name']!r} not created ({status}): {out}")
        by_name[(pid, core.norm(spec["name"]))] = {**out, "project": pid}
    for p in plan:
        if p["kind"] == "unchanged":
            continue
        if p["kind"] != "create":
            status, out = call(c, "PATCH", f"projects/{p['pid']}/inventory/items/{p['id']}/", p["changes"])
            if status != 200:
                raise core.InventoryError(f"{p['sid']} not saved ({status}): {out}")
            _stored(p["sid"], out, p["changes"])
            continue
        spec, where = p["spec"], p["where"]
        lst = by_name[(p["pid"], core.norm(spec["list"]))]
        body = {"name": p["name"], "mode": p["mode"], "external_source": source, "external_id": spec["id"], **p["data"]}
        # A re-run finds a created item by its key and never touches its state again, so a creation or start op
        # that dies half-way must say which item to look at.
        try:
            status, out = call(c, "POST", f"projects/{p['pid']}/inventory/lists/{lst['id']}/items/", body)
        except core.Unanswered as e:
            raise core.InventoryError(f"{e}; {where} may have been created ON the to-buy list: check it, a re-run will not") from None
        if status != 201:
            raise core.InventoryError(f"{spec['id']} not created ({status}): {out}")
        _stored(spec["id"], out, p["data"])
        item = out
        for op, args in p["ops"]:
            # Compare-and-set against the revision the creation answered. core._op does not wait out a 429
            # (nothing was applied, so a fresh attempt is safe).
            for _ in range(10):
                try:
                    res = core._op(c, item, op, args, cas=True)
                    break
                except core.RateLimited as e:
                    time.sleep((e.wait or 30) + 1)
                except core.InventoryError as e:
                    raise core.InventoryError(f"{e}; {where} was created but its start state ({op}) may not be set: check it, a re-run will not") from None
            else:
                raise core.InventoryError(f"{where}: start state ({op}) still rate limited after 10 waits; check it, a re-run will not")
            item = {**item, "rev": res.get("rev", item["rev"])}
    return counts


def _stored(sid: str, answer: object, sent: dict) -> None:
    """The server answers 200 for a field it does not know and drops it: the answer must hold what was sent, in the
    server's form (server_form), or the run stops at the first such item (keywords re-review)."""
    if not isinstance(answer, dict):
        raise core.InventoryError(f"{sid}: no item in the answer")
    lost = sorted(k for k, v in sent.items() if k not in ("external_source", "external_id") and answer.get(k) != v)
    if lost:
        raise core.InventoryError(f"{sid}: the server did not store {', '.join(lost)} (sent {[sent[k] for k in lost]}, got {[answer.get(k) for k in lost]}); later items were not written")


def _snapshot_path(catalog: Path, stamp: str) -> Path:
    """Next to the catalog, which holds the same household data — but only where git cannot publish it: outside a
    repo, or on a git-crypt path (workbench/). Anything else is refused (keywords re-review)."""
    import subprocess

    path = catalog.resolve().parent / f"snapshot-before-import-{stamp}.json"
    r = subprocess.run(["git", "-C", str(path.parent), "check-attr", "filter", "--", path.name], capture_output=True, text=True)
    outside = r.returncode != 0 and "not a git repository" in r.stderr  # any other git failure: not proven outside
    if not outside and not (r.returncode == 0 and r.stdout.strip().endswith(": git-crypt")):
        raise Refused(f"snapshot would land in a git repo without git-crypt ({path.parent}); put the catalog in workbench/ or outside the repo")
    return path


def _short(v, n: int = 60) -> str:
    t = "∅" if v in (None, "") else str(v)
    return t if len(t) <= n else t[: n - 1] + "…"


def main(argv: list[str]) -> int:
    args = [a for a in argv if not a.startswith("--")]
    if len(args) != 1 or any(a not in ("--apply",) for a in argv if a.startswith("--")):
        print(__doc__.split("\n\n")[1])
        return 2
    try:
        catalog = tomllib.loads(Path(args[0]).read_text())
    except (OSError, tomllib.TOMLDecodeError) as e:
        print(f"refused: {args[0]}: {e}", file=sys.stderr)
        return 1
    apply = "--apply" in argv
    try:
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        snapshot = _snapshot_path(Path(args[0]), stamp) if apply else None
        counts = plan_and_apply(core.Client.from_env(), catalog, apply, snapshot)
    except Refused as e:
        print(f"refused, nothing written: {e}", file=sys.stderr)
        return 1
    except core.InventoryError as e:
        print(f"stopped: {e}", file=sys.stderr)
        return 1
    print(("applied: " if apply else "plan (dry run, nothing changed): ") + ", ".join(f"{k} {v}" for k, v in counts.items()))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
