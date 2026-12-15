"""MCP server: Plane inventory and shopping lists (APLANE-65). Started by `claude-mcp plane-inventory`
(mcp-launcher.nix: bubblewrap + pasta, `uv run --with mcp`), with the same key and workspace as the Plane MCP.
The tools are the brief's list; the logic and its rules are in inventory_core.py."""

from __future__ import annotations

import inventory_core as core
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("plane-inventory")
_client: core.Client | None = None


def _c() -> core.Client:
    global _client
    if _client is None:
        _client = core.Client.from_env()
    return _client


def _run(fn, *args, **kwargs) -> dict:
    # A refusal is an answer for Claude to relay, not a tool crash.
    try:
        return fn(_c(), *args, **kwargs)
    except core.InventoryError as e:
        # reason: a stable code for skills (already_done = handled; maybe_applied = re-read, never retry blind).
        return (
            {"refused": str(e)}
            | ({"reason": e.reason} if e.reason else {})
            | ({"retry_after": e.wait} if getattr(e, "wait", None) is not None else {})
        )


@mcp.tool()
def shopping_list(project: str | None = None) -> dict:
    """What is on the to-buy list now (every project the key's user may see, or one), and what is on order."""
    return _run(core.shopping_list, project)


@mcp.tool()
def list_items(list_name: str, project: str | None = None) -> dict:
    """Every item of one inventory list with its state, data and open orders. list_name may be the list's id. Rows
    carry id and list_id; open orders carry order_id, item_id and reference: write back by those ids."""
    return _run(core.list_items, list_name, project)


@mcp.tool()
def list_categories() -> dict:
    """The categories and stores already in use (free text; reuse these spellings)."""
    return _run(core.list_categories)


@mcp.tool()
def upsert_item(
    name: str,
    list_name: str,
    project: str | None = None,
    mode: str | None = None,
    new_name: str | None = None,
    category: str | None = None,
    store: str | None = None,
    buy_online: bool | None = None,
    purchase_url: str | None = None,
    variant: str | None = None,
    last_price: str | None = None,
    currency: str | None = None,
    expires_on: str | None = None,
    barcode: str | None = None,
    min_quantity: int | None = None,
    restock_to: int | None = None,
    create_category: bool = False,
    item_id: str | None = None,
) -> dict:
    """With item_id: edit that item's DATA and never create one (a missing id is refused). Otherwise create an
    item in a list, or edit the DATA of the item with that name (never its state: use the other
    tools). mode (new items only): pinned, on_demand, level or units; default is the list's. A new item starts
    on the to-buy list. min_quantity / restock_to are data but decide whether a units item is on the list. An
    unknown category is refused unless create_category is true. A field left out is unchanged; an empty string
    clears a text field."""
    fields = {
        "category": category, "store": store, "buy_online": buy_online, "purchase_url": purchase_url,
        "variant": variant, "last_price": last_price, "currency": currency, "expires_on": expires_on,
        "barcode": barcode, "min_quantity": min_quantity, "restock_to": restock_to,
    }
    return _run(core.upsert_item, name, list_name, project, fields, mode, new_name, create_category, item_id)


@mcp.tool()
def set_level(item: str, level: str, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    """Level items: ok, low or out. Pass the item's rev from what you showed the person: if someone changed it since, nothing is changed and the answer says how it is now. Without rev it is checked only against the state read at that moment. The answer gives the new rev for a next change."""
    return _run(core.set_level, item, level, list_name, project, rev)


@mcp.tool()
def adjust_quantity(item: str, delta: int, list_name: str | None = None, project: str | None = None) -> dict:
    """Units items only: add or take away (e.g. -1 when one is used up). Not refused for changes made meanwhile:
    two -1s are two used up. If the answer says the outcome is unknown, read the item before trying again."""
    return _run(core.adjust_quantity, item, delta, list_name, project)


@mcp.tool()
def set_quantity(item: str, quantity: int, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    """Units items: a recount (how many there are now). Pass the item's rev from what you showed the person: if someone changed it since, nothing is changed and the answer says how it is now. Without rev it is checked only against the state read at that moment. The answer gives the new rev for a next change."""
    return _run(core.set_quantity, item, quantity, list_name, project, rev)


@mcp.tool()
def set_needed(item: str, needed: bool, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    """On-demand and pinned items: put on (true) or take off (false) the to-buy list. Pass the item's rev from what you showed the person: if someone changed it since, nothing is changed and the answer says how it is now. Without rev it is checked only against the state read at that moment. The answer gives the new rev for a next change."""
    return _run(core.set_needed, item, needed, list_name, project, rev)


@mcp.tool()
def set_pinned(item: str, pinned: bool, list_name: str | None = None, project: str | None = None, rev: int | None = None) -> dict:
    """Pin an on-demand item (it is shown first in the inventory; whether it is needed does not change) or unpin a pinned one (it becomes on-demand, needed unchanged). Pass the item's rev from what you showed the person: if someone changed it since, nothing is changed and the answer says how it is now. Without rev it is checked only against the state read at that moment. The answer gives the new rev for a next change."""
    return _run(core.set_pinned, item, pinned, list_name, project, rev)


@mcp.tool()
def mark_ordered(
    item: str,
    quantity: int = 1,
    reference: str = "",
    expected_on: str | None = None,
    list_name: str | None = None,
    project: str | None = None,
    order_id: str | None = None,
) -> dict:
    """Record an order (e.g. placed online): the item shows as on the way. expected_on is YYYY-MM-DD. Pass your
    own order_id (a UUID) to make a retry safe: the same order_id again answers reason already_done. Without it,
    if the answer says the outcome is unknown, check list_items before ordering again (a retry is a second order)."""
    return _run(core.mark_ordered, item, quantity, reference, expected_on, list_name, project, order_id)


@mcp.tool()
def mark_received(
    item: str, order_id: str | None = None, quantity: int | None = None, list_name: str | None = None, project: str | None = None
) -> dict:
    """An order arrived: counts as bought. order_id is needed only when the item has several open orders."""
    return _run(core.mark_received, item, order_id, quantity, list_name, project)


@mcp.tool()
def cancel_order(item: str, order_id: str | None = None, list_name: str | None = None, project: str | None = None) -> dict:
    """Cancel an open order. order_id is needed only when the item has several open orders."""
    return _run(core.cancel_order, item, order_id, list_name, project)


if __name__ == "__main__":
    mcp.run()
