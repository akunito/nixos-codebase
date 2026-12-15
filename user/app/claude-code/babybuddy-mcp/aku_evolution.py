# Our tools for the Baby Buddy fork's phase-5 API (AINF-578): copied into the pinned babybuddy-mcp source by
# mcp-launcher.nix's postPatch and mounted by aku_main.py with namespace "evolution", so the tool names are
# evolution_get, evolution_targets_list, evolution_targets_set, evolution_vomit_add, evolution_vomits_list. Imports only
# what upstream's uv.lock installs.
from typing import Annotated

from fastmcp import FastMCP

from .client import QueryParams, get_client

mcp = FastMCP("evolution")

_METRICS = "ml_day, ml_kg_day, wet_day, feeds_day, gain_g_day, feed_gap_h"


async def _json(response):
    # api_get/api_post/api_list raise on 4xx and lose the body; a 400 here carries the validation messages the parent
    # must read. A non-JSON answer (an SSO page, an unfollowed redirect) is an error even with a 2xx/3xx status.
    try:
        body = response.json()
    except ValueError:
        return {"error": response.status_code, "body": response.text[:500]}
    if response.status_code >= 300:
        return {"error": response.status_code, "body": body}
    return body


@mcp.tool
async def get(
    slug: Annotated[str, "Child slug (from list_children)"],
    date_from: Annotated[str | None, "First day, YYYY-MM-DD (default: 13 days before date_to)"] = None,
    date_to: Annotated[str | None, "Last day, YYYY-MM-DD (default: today in the server's evolution time zone)"] = None,
    group: Annotated[str, "day, week or month"] = "day",
) -> dict[str, object]:
    """Daily (or weekly/monthly) evolution of a child, the same numbers as the Evolution page: ml by type (`ml`, GROSS:
    what the bottles held), `gross`, `vomit_ml`/`vomit_n` (vomits that day), `total` = NET (gross − vomited, floored at 0;
    `floored` days are partial), ml per kg (net), feeds, mean ml per bottle (gross), longest gap, wet/solid diapers,
    weight (weighed/interpolated/carried), partial-day flags, the targets currently in force and the weigh-ins; the
    summary has `vomit` (mean vomited per complete day) so "types − vomit = total" adds up. Days are calendar days in the server's evolution time zone; a feed
    counts on the day it ENDS. Partial days (first day, today, feeds without ml) are lower bounds and never in means."""
    params: QueryParams = {"g": group}
    if date_from:
        params["from"] = date_from
    if date_to:
        params["to"] = date_to
    return await _json(await get_client().get(f"/api/children/{slug}/evolution/", params=params))


@mcp.tool
async def targets_list(
    child_id: Annotated[int | None, "Child ID (from list_children)"] = None,
    metric: Annotated[str | None, f"One of: {_METRICS}"] = None,
    limit: Annotated[int, "Rows per call, 1-100 (newest first)"] = 100,
    offset: Annotated[int, "Rows to skip (for the next page)"] = 0,
) -> dict[str, object]:
    """Target rows, newest first ({"count", "results", "next"}). A change is a new row; a row with both bounds empty
    ends that target."""
    params: QueryParams = {"limit": max(1, min(limit, 100)), "offset": max(0, offset)}
    if child_id is not None:
        params["child"] = child_id
    if metric:
        params["metric"] = metric
    return await _json(await get_client().get("/api/targets/", params=params))


@mcp.tool
async def targets_set(
    child_id: Annotated[int, "Child ID (from list_children)"],
    metric: Annotated[str, f"One of: {_METRICS}"],
    low: Annotated[float | None, "Lower bound (feed_gap_h takes none)"] = None,
    high: Annotated[float | None, "Upper bound"] = None,
    valid_from: Annotated[str | None, "ISO 8601 WITH offset, e.g. 2026-11-24T08:00:00+01:00; omit for now"] = None,
    source: Annotated[str, "Who set it, e.g. 'paediatrician'"] = "",
    note: Annotated[str, "Free text"] = "",
    end: Annotated[bool, "True to END the target in force (then low and high must be empty)"] = False,
) -> dict[str, object]:
    """Add a target row. ONLY after the parent has confirmed the exact values in the conversation. Rows are never
    edited; ending a target is an explicit end=True row. Returns the row, or {"error": 400, "body": messages}."""
    if end != (low is None and high is None):
        return {"error": "refused locally", "body": "give low and/or high, or end=True with neither"}
    data: dict[str, object] = {"child": child_id, "metric": metric, "low": low, "high": high, "source": source, "note": note}
    if valid_from:
        data["valid_from"] = valid_from
    return await _json(await get_client().post("/api/targets/", json=data))


@mcp.tool
async def vomit_add(
    child_id: Annotated[int, "Child ID (from list_children)"],
    time: Annotated[str, "When she vomited, ISO 8601 WITH offset, e.g. 2026-11-23T04:30:00+01:00"],
    amount: Annotated[float, "Estimated ml (required): e.g. half of a 35 ml bottle = 17.5"],
    notes: Annotated[str, "Free text"] = "",
) -> dict[str, object]:
    """Log a vomit (Baby Buddy has no such entry upstream; our fork does, phase 8). It is SUBTRACTED from that day's
    intake (totals, ml/kg and means become net). ONLY after the parent has confirmed time and amount in the conversation.
    This account cannot delete: a mistaken vomit is removed by a parent on the web (Targets & settings → Vomits) or in the
    app. Returns the row, or {"error": 400, "body": messages} (also when the same minute + amount is already logged)."""
    return await _json(await get_client().post("/api/vomits/", json={"child": child_id, "time": time, "amount": amount, "notes": notes}))


@mcp.tool
async def vomits_list(
    child_id: Annotated[int | None, "Child ID (from list_children)"] = None,
    limit: Annotated[int, "Rows per call, 1-100 (newest first)"] = 20,
    offset: Annotated[int, "Rows to skip (for the next page)"] = 0,
) -> dict[str, object]:
    """Logged vomits, newest first ({"count", "results", "next"})."""
    params: QueryParams = {"limit": max(1, min(limit, 100)), "offset": max(0, offset)}
    if child_id is not None:
        params["child"] = child_id
    return await _json(await get_client().get("/api/vomits/", params=params))
