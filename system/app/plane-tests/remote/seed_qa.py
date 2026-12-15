# QA seed (APLANE-10). Piped into `manage.py shell` inside plane-dev-aio.
#
# Idempotent: hard-deletes the qa / qa-2 workspaces and every *@plane-tests.invalid
# user, then rebuilds them. Users, workspace members and profiles are created with
# the ORM (that is what Plane itself does on signup / invite accept); everything
# else goes through Plane's own API views with a logged-in Django test client, so
# default states, project members, activities and sort orders are created exactly
# as the web app would — and no API-key rate limit applies.
#
# Env: PT_QA_PASSWORD (password for every QA user); PT_QA_INVENTORY=1 when the image under test has
# the shopping app (seed-qa.sh derives it from the image tag, never from what the API answers).
# Output: "TOKEN <user> <token>" lines (captured by seed-qa.sh, never shown) and a
# "MANIFEST <json>" line describing what exists, for tests to read.
import json
import os
from datetime import date, timedelta

from django.core.cache import cache
from django.test import Client

from plane.db.models import (
    APIToken,
    Profile,
    User,
    Workspace,
    WorkspaceMember,
)

DOMAIN = "plane-tests.invalid"
PASSWORD = os.environ["PT_QA_PASSWORD"]
ANCHOR = date(2026, 10, 1)  # every date in the seed is relative to this, never to today
ADMIN, MEMBER, GUEST = 20, 15, 5

# ---------------------------------------------------------------- reset
# qa-inv is ALWAYS in the reset, expected or not: a ref without the shopping app must still remove what
# a ref with it left behind (plan, "Gate changes"). Its models are on main since phase 1, so every image
# can delete it (brief, gate point 4).
Workspace.all_objects.filter(slug__in=["qa", "qa-2", "qa-inv"]).delete()
# Only the four users this script creates, NOT everything on the domain. The old
# `email__endswith=f"@{DOMAIN}"` also deleted `qa-smoke@plane-tests.invalid`, which belongs to
# smoke_user.py — and this seed runs at refresh step 9 AND twice per plane-deploy (before and after
# the E2E stage), so every deploy silently destroyed the L7 fixture. Its QSMK project lives in
# akuworkspace, which this reset does not touch, so what survived was a live project with no member
# row for a user that no longer existed: exactly the half-state that then made `smoke-user add`
# fail for ever with ProjectMember.DoesNotExist. Measured 2026-11-10 (APLANE-47) — the cause was
# neither the prod copy nor sanitize.sql, which was where two separate guesses had pointed.
# Keep this list in step with the make_user calls below. Drift is self-detecting rather than
# silent: User.email is unique (db/models/user.py:61), so a seed user missing from OWNED
# survives the reset and the next run's make_user hits the constraint and fails loudly.
OWNED = ("qa-alice", "qa-bob", "qa-carol", "qa-guest", "qa-inv-ana", "qa-inv-bo", "qa-inv-cy", "qa-inv-gus")
User.objects.filter(email__in=[f"{h}@{DOMAIN}" for h in OWNED]).delete()
# Bot users the upstream workspace_seed task leaves behind for workspaces that no longer exist
for bot in User.objects.filter(is_bot=True, username__startswith="bot_user_"):
    if not Workspace.all_objects.filter(id=bot.username[len("bot_user_"):]).exists():
        bot.delete()


def api(client, method, path, payload=None, expect=(200, 201, 204)):
    resp = getattr(client, method)(path, data=json.dumps(payload) if payload is not None else None,
                                   content_type="application/json", HTTP_HOST="localhost")
    if resp.status_code not in expect:
        raise SystemExit(f"FATAL {method.upper()} {path} -> {resp.status_code}: {resp.content[:400]!r}")
    return resp.json() if resp.content else None


# ---------------------------------------------------------------- users
def make_user(handle, first, last):
    user = User.objects.create(
        email=f"{handle}@{DOMAIN}",
        username=handle,
        display_name=handle,
        first_name=first,
        last_name=last,
        is_password_autoset=False,
        is_email_verified=True,
    )
    user.set_password(PASSWORD)
    user.save()
    profile = Profile.objects.create(user=user, is_onboarded=True, is_tour_completed=True)
    for field in ("onboarding_step", "mobile_onboarding_step", "product_tour"):
        value = getattr(profile, field, None)
        if isinstance(value, dict):
            setattr(profile, field, {k: True for k in value})
    profile.save()
    return user


users = {
    "alice": make_user("qa-alice", "Alice", "QA"),  # workspace admin qa + qa-2, admin of every QA project
    "bob": make_user("qa-bob", "Bob", "QA"),  # member; in Alpha + Beta, NOT in Gamma (no-access cases)
    "carol": make_user("qa-carol", "Carol", "QA"),  # member; Alpha only; never touches preferences
    "guest": make_user("qa-guest", "Gus", "QA"),  # workspace guest; guest on Alpha
}

alice = Client()
alice.force_login(users["alice"])
bob = Client()
bob.force_login(users["bob"])

# ---------------------------------------------------------------- workspaces
# Same rows WorkSpaceViewSet.create writes (workspace + admin member), but NOT its
# `workspace_seed` celery task, which adds an async sample project, issues, pages
# and a bot member — noise in every cross-project view the tests look at.
for slug, wname in (("qa", "QA"), ("qa-2", "QA Two")):
    w = Workspace.objects.create(name=wname, slug=slug, owner=users["alice"], organization_size="2-10")
    WorkspaceMember.objects.create(workspace=w, member=users["alice"], role=ADMIN)
ws = Workspace.objects.get(slug="qa")
for key, role in (("bob", MEMBER), ("carol", MEMBER), ("guest", GUEST)):
    WorkspaceMember.objects.create(workspace=ws, member=users[key], role=role)
for u in users.values():
    Profile.objects.filter(user=u).update(last_workspace_id=ws.id)

# ---------------------------------------------------------------- projects
PROJECTS = [
    # (slug, name, identifier, extra members)
    ("qa", "QA Alpha", "QAA", [("bob", MEMBER), ("carol", MEMBER), ("guest", GUEST)]),
    ("qa", "QA Beta", "QAB", [("bob", MEMBER)]),
    ("qa", "QA Gamma", "QAG", []),
    ("qa-2", "QA Two", "QTW", []),
]
STATE_PATTERN = ["backlog", "unstarted", "started", "completed", "cancelled", "started",
                 "unstarted", "backlog", "started", "unstarted", "completed", "started"]
PRIORITY_PATTERN = ["urgent", "high", "medium", "low", "none", "high",
                    "high", "medium", "none", "urgent", "low", "medium"]  # deliberate ties
manifest = {"anchor": ANCHOR.isoformat(), "password_env": "PT_QA_PASSWORD", "users": {}, "workspaces": {}}
for key, u in users.items():
    manifest["users"][key] = {"email": u.email, "id": str(u.id)}

for slug, name, ident, members in PROJECTS:
    proj = api(alice, "post", f"/api/workspaces/{slug}/projects/", {"name": name, "identifier": ident, "network": 2})
    pid = proj["id"]
    base = f"/api/workspaces/{slug}/projects/{pid}"
    if members:
        api(alice, "post", f"{base}/members/",
            {"members": [{"member_id": str(users[k].id), "role": r} for k, r in members]})
    member_keys = ["alice"] + [k for k, r in members if r != GUEST]

    states = api(alice, "get", f"{base}/states/")
    by_group = {}
    for s in sorted(states, key=lambda s: s.get("sequence", 0)):
        by_group.setdefault(s["group"], s["id"])

    labels = [api(alice, "post", f"{base}/issue-labels/", {"name": n, "color": c})["id"]
              for n, c in (("bug", "#EF4444"), ("docs", "#3B82F6"), ("zeta", "#10B981"))]

    count = 12 if slug == "qa" else 3
    issues = []
    for i in range(count):
        assignee_cycle = [["alice"], member_keys[1:2], [], member_keys[:2], member_keys[-1:], ["alice"]]
        target = None if i % 4 == 3 else ANCHOR + timedelta(days=i * 3 - 6)
        start = None if i % 3 else (target or ANCHOR) - timedelta(days=2)  # never after target
        payload = {
            "name": f"{ident} case {i + 1:02d} — {PRIORITY_PATTERN[i]} / {STATE_PATTERN[i]}",
            "state_id": by_group[STATE_PATTERN[i]],
            "priority": PRIORITY_PATTERN[i],
            "assignee_ids": [str(users[k].id) for k in dict.fromkeys(assignee_cycle[i % 6])],
            "label_ids": [labels[j] for j in range(3) if (i >> j) & 1],  # 0..7 → every label combination
            "target_date": target.isoformat() if target else None,
            "start_date": start.isoformat() if start else None,
            "description_html": f"<p>Seeded QA item {i + 1} of {ident}.</p>",
        }
        issues.append(api(alice, "post", f"{base}/issues/", payload))
    ids = [x["id"] for x in issues]

    info = {"id": pid, "identifier": ident, "issues": ids, "labels": labels, "states": by_group}
    if slug == "qa":
        # Plane refuses cycle-issues on a cycle whose end_date is past ("already been completed"), and
        # ANCHOR+7 = 2026-10-08 broke every gate run after that day (AINF-475). Create it open, add the
        # issues, then move end_date back so the seeded data stays identical to the VR baselines.
        sprint_end = (ANCHOR + timedelta(days=7)).isoformat()
        cycle = api(alice, "post", f"{base}/cycles/",
                    {"name": f"{ident} sprint", "start_date": (ANCHOR - timedelta(days=7)).isoformat(),
                     "end_date": "2099-12-31", "project_id": pid})
        api(alice, "post", f"{base}/cycles/{cycle['id']}/cycle-issues/", {"issues": ids[:6]})
        try:
            api(alice, "patch", f"{base}/cycles/{cycle['id']}/", {"end_date": sprint_end})
        except Exception as e:  # noqa: BLE001 — a far-future sprint beats a red gate
            print(f"warn: sprint end_date left at 2099-12-31 ({e})")
        module = api(alice, "post", f"{base}/modules/", {"name": f"{ident} module", "project_id": pid})
        api(alice, "post", f"{base}/modules/{module['id']}/issues/", {"issues": ids[4:9]})
        api(alice, "post", f"{base}/issues/{ids[0]}/comments/", {"comment_html": "<p>First QA comment.</p>"})
        # archived: case 11 is 'completed' → archivable
        api(alice, "post", f"{base}/issues/{ids[10]}/archive/", {})
        info.update(cycle=cycle["id"], module=module["id"], archived_issue=ids[10])

    if ident == "QAA":
        # one project view per layout (layout matrix L5-30)
        info["views"] = {}
        for layout in ("list", "kanban", "calendar", "spreadsheet", "gantt_chart"):
            v = api(alice, "post", f"{base}/views/",
                    {"name": f"QAA {layout}", "display_filters": {"layout": layout}, "filters": {}})
            info["views"][layout] = v["id"]
        info["pages"] = {}
        for pname in ("QA page to pin", "QA page to delete", "QA page to archive"):
            info["pages"][pname] = api(alice, "post", f"{base}/pages/",
                                       {"name": pname, "description_html": f"<p>{pname}</p>"})["id"]
        api(bob, "post", f"{base}/issues/{ids[1]}/comments/", {"comment_html": "<p>Bob was here.</p>"})

    manifest["workspaces"].setdefault(slug, {"projects": {}})["projects"][ident] = info

# ---------------------------------------------------------------- workspace (global) views
gv = {}
for name, layout, owner in (("QA Table", "spreadsheet", alice), ("QA Board", "kanban", alice),
                            ("QA Calendar", "calendar", alice), ("QA Locked", "spreadsheet", alice),
                            ("QA Bob view", "kanban", bob)):
    view = api(owner, "post", "/api/workspaces/qa/views/",
               {"name": name, "display_filters": {"layout": layout}, "filters": {}})
    gv[name] = view["id"]
from plane.db.models import IssueView  # noqa: E402

IssueView.objects.filter(id=gv["QA Locked"]).update(is_locked=True)
manifest["workspaces"]["qa"]["views"] = gv

# ---------------------------------------------------------------- API tokens (L4)
for key in ("alice", "bob"):
    token = APIToken.objects.create(user=users[key], workspace=ws, label=f"plane-tests {key}", user_type=0)
    print(f"TOKEN {key} {token.token}")

# ---------------------------------------------------------------- inventory (APLANE-62)
# A workspace of its own with users of its own: inventory stays off in qa, and no qa user gains a
# workspace (the workspace switcher is in qa's visual baselines). What the plan asks for: two members,
# a guest, a non-member, a shared project, a secret one, a public single-member one, items in all four
# modes, one open order and one overdue order, times relative to the run. Lists, items and state go
# through the real endpoints and the engine, as the app would; only the flag and the overdue order's
# age are written directly.
if os.environ.get("PT_QA_INVENTORY") == "1":
    from datetime import timedelta as _td
    import uuid

    from django.utils import timezone

    from plane.db.models import InventoryItem, InventoryOrder, Project

    inv = {
        "ana": make_user("qa-inv-ana", "Ana", "QA"),  # workspace admin; in every inventory project
        "bo": make_user("qa-inv-bo", "Bo", "QA"),  # member; in Home only
        "cy": make_user("qa-inv-cy", "Cy", "QA"),  # workspace member in no project: sees nothing
        "gus": make_user("qa-inv-gus", "Gus", "QA"),  # workspace guest, guest in Home: 403 everywhere
    }
    iw = Workspace.objects.create(name="QA Inventory", slug="qa-inv", owner=inv["ana"], organization_size="2-10")
    for key, role in (("ana", ADMIN), ("bo", MEMBER), ("cy", MEMBER), ("gus", GUEST)):
        WorkspaceMember.objects.create(workspace=iw, member=inv[key], role=role)
        Profile.objects.filter(user=inv[key]).update(last_workspace_id=iw.id)
    ana = Client()
    ana.force_login(inv["ana"])
    base = "/api/workspaces/qa-inv"
    entry = {"projects": {}, "inventory": {"lists": {}, "items": {}, "orders": {}}}
    for name, ident, network, members in (
        ("Home", "HOME", 0, [("bo", MEMBER), ("gus", GUEST)]),  # shared, secret
        ("Mine", "MINE", 0, []),  # secret, single member: "only you"
        ("Open", "OPEN", 2, []),  # public, single member: anyone in the workspace may join
    ):
        pid = api(ana, "post", f"{base}/projects/", {"name": name, "identifier": ident, "network": network})["id"]
        if members:
            api(ana, "post", f"{base}/projects/{pid}/members/",
                {"members": [{"member_id": str(inv[k].id), "role": r} for k, r in members]})
        Project.objects.filter(pk=pid).update(inventory_view=True)
        entry["projects"][ident] = {"id": pid, "identifier": ident, "issues": []}

    def make_list(ident, name, mode):
        pid = entry["projects"][ident]["id"]
        lid = api(ana, "post", f"{base}/projects/{pid}/inventory/lists/", {"name": name, "default_mode": mode})["id"]
        entry["inventory"]["lists"][name] = lid
        return pid, lid

    created = {}

    def make_item(where, name, **data):
        pid, lid = where
        created[name] = api(ana, "post", f"{base}/projects/{pid}/inventory/lists/{lid}/items/", {"name": name, **data})
        iid = created[name]["id"]
        entry["inventory"]["items"][name] = iid
        return iid

    def ops(*batch):
        body = {"ops": [{"v": 1, "client_op_id": str(uuid.uuid4()), "queue_id": None, **o} for o in batch]}
        for r in api(ana, "post", f"{base}/inventory/ops/", body)["results"]:
            if r["result"] != "applied":
                raise SystemExit(f"FATAL inventory seed op {r}")

    groceries = make_list("HOME", "Groceries", "on_demand")
    baby = make_list("HOME", "Baby", "units")
    supplements = make_list("MINE", "Supplements", "units")
    garden = make_list("OPEN", "Garden", "on_demand")
    milk = make_item(groceries, "Milk", category="Dairy", store="Market")  # on_demand: needed at once
    bread = make_item(groceries, "Bread", mode="pinned", category="Bakery", store="Market")
    eggs = make_item(groceries, "Eggs", mode="pinned", category="Dairy", store="Market")
    salt = make_item(groceries, "Salt", category="Pantry", store="Market")
    detergent = make_item(groceries, "Detergent", mode="level", category="Cleaning", store="Market")
    wipes = make_item(baby, "Wipes", min_quantity=3, restock_to=4, category="Baby")
    make_item(baby, "Nappies", mode="level", category="Baby")  # low at creation
    cream = make_item(baby, "Nappy cream", mode="level", category="Baby")
    make_item(supplements, "Protein", min_quantity=2, restock_to=3, buy_online=True, store="Shop", category="Supplements",
              purchase_url="https://example.invalid/protein")
    vitamin = make_item(supplements, "Vitamin D", min_quantity=1, buy_online=True, store="Shop", category="Supplements")
    magnesium = make_item(supplements, "Magnesium", mode="on_demand", buy_online=True, store="Shop", category="Supplements")
    make_item(garden, "Mulch", category="Garden")
    open_order, overdue_order = str(uuid.uuid4()), str(uuid.uuid4())
    # One seed serves every ref: an image before APLANE-77 creates a pinned item not needed and refuses set_needed
    # on it (a pinned item is always on the list there). The answer to the creation tells which rule the image has.
    pinned_needs = created["Bread"]["needed"] is True
    entry["inventory"]["pinned_needs"] = pinned_needs
    ops(
        {"target": salt, "op": "set_needed", "args": {"needed": False}, "base_rev": 0},
        {"target": detergent, "op": "set_level", "args": {"level": "out"}, "base_rev": 0},
        {"target": cream, "op": "set_level", "args": {"level": "ok"}, "base_rev": 0},
        {"target": wipes, "op": "recount", "args": {"quantity": 1}, "base_rev": 0},
        # Bought four days ago (the sheet's "bought N days ago", through the engine's age), then needed again: a pinned
        # item is on the list only when needed (APLANE-77). Eggs: pinned, not needed, first in the inventory, off the list.
        {"target": bread, "op": "buy", "args": {}, "age_ms": 4 * 86_400_000},
        *(
            [
                {"target": bread, "op": "set_needed", "args": {"needed": True}, "base_rev": 1},
                {"target": eggs, "op": "set_needed", "args": {"needed": False}, "base_rev": 0},
            ]
            if pinned_needs
            else []
        ),
        {"target": magnesium, "op": "mark_ordered", "args": {"order_id": open_order, "quantity": 1, "reference": "QA-1"}},
        {"target": vitamin, "op": "mark_ordered", "args": {"order_id": overdue_order, "quantity": 2}},
    )
    # Overdue is the server's rule (open for more than ten days), so the order is made older.
    InventoryOrder.objects.filter(pk=overdue_order).update(created_at=timezone.now() - _td(days=11))
    entry["inventory"]["orders"] = {"open": open_order, "overdue": overdue_order}
    entry["inventory"]["generated_at"] = timezone.now().isoformat()
    assert InventoryItem.objects.filter(pk=milk, needed=True).exists()
    manifest["workspaces"]["qa-inv"] = entry
    for key, u in inv.items():
        manifest["users"][f"inv_{key}"] = {"email": u.email, "id": str(u.id)}

cache.clear()
print("MANIFEST " + json.dumps(manifest, sort_keys=True))
