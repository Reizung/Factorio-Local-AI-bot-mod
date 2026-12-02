"""Ollama tool schemas and safe RCON dispatcher for AI companion actions."""

from __future__ import annotations

from typing import TYPE_CHECKING, Any

from bridge.ollama import ToolCall
from bridge.rcon import RconClient, RconError

if TYPE_CHECKING:
    from bridge.memory import BotMemory


BRIDGE_LOCAL_TOOLS: frozenset[str] = frozenset({"set_plan", "update_plan_step", "clear_plan"})


TOOL_TO_RCON_COMMAND: dict[str, str] = {
    "get_state": "ai_get_state",
    "get_factory_summary": "ai_get_factory_summary",
    "move_to": "ai_move_to",
    "follow_player": "ai_follow_player",
    "enter_vehicle": "ai_enter_vehicle",
    "exit_vehicle": "ai_exit_vehicle",
    "mine_resource": "ai_mine_resource",
    "craft_item": "ai_craft_item",
    "place_entity": "ai_place_entity",
    "build_module": "ai_build_module",
    "transfer_items": "ai_transfer_items",
    "equip_gear": "ai_equip_gear",
    "pickup_items": "ai_pickup_items",
    "defend_area": "ai_defend_area",
    "guard_player": "ai_guard_player",
    "scan_nearby_items": "ai_scan_nearby_items",
    "fetch_items": "ai_fetch_items",
    "smelt_items": "ai_smelt_items",
    "refuel_machines": "ai_refuel_machines",
    "resume_ghosts": "ai_resume_ghosts",
    "analyze_bom": "ai_analyze_bom",
    "request_items": "ai_request_items",
    "fulfill_request": "ai_fulfill_request",
    "list_requests": "ai_list_requests",
    "cancel_request": "ai_cancel_request",
    "get_team_status": "ai_get_team_status",
    "stop": "ai_stop",
    "set_mode": "ai_set_mode",
}


def _fn(name: str, description: str, properties: dict[str, Any], required: list[str] | None = None) -> dict[str, Any]:
    return {
        "type": "function",
        "function": {
            "name": name,
            "description": description,
            "parameters": {
                "type": "object",
                "properties": properties,
                "required": required or [],
            },
        },
    }


TOOL_DEFINITIONS: list[dict[str, Any]] = [
    _fn(
        "get_state",
        "Get current bot position, mode, vehicle, active task, and inventory.",
        {},
    ),
    _fn(
        "get_factory_summary",
        "Inspect factory power production/consumption, item production/min, nearest resources/water, and entity counts.",
        {},
    ),
    _fn(
        "move_to",
        "Walk to target world coordinates (x, y) using Factorio pathfinding.",
        {
            "x": {"type": "number", "description": "Target X coordinate"},
            "y": {"type": "number", "description": "Target Y coordinate"},
            "radius": {"type": "number", "description": "Optional arrival radius in tiles"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
        required=["x", "y"],
    ),
    _fn(
        "follow_player",
        "Follow a connected player and automatically ride along in their vehicle if a passenger seat is free.",
        {
            "player_name": {"type": "string", "description": "Name of player to follow"},
            "distance": {"type": "number", "description": "Desired follow distance in tiles (default 4)"},
        },
        required=["player_name"],
    ),
    _fn(
        "enter_vehicle",
        "Walk to a vehicle and enter passenger or driver seat.",
        {
            "target": {"type": "string", "description": "Player name, vehicle unit number, or 'nearest'"},
            "seat": {"type": "string", "enum": ["auto", "passenger", "driver"]},
        },
    ),
    _fn(
        "exit_vehicle",
        "Exit the current vehicle onto safe walkable ground.",
        {},
    ),
    _fn(
        "mine_resource",
        "Walk to and mine a resource (e.g. iron-ore, copper-ore, coal, stone, wood, rock).",
        {
            "resource_name": {"type": "string", "description": "Resource prototype name, wood, or rock"},
            "count": {"type": "integer", "description": "How many items to mine"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
        required=["resource_name", "count"],
    ),
    _fn(
        "craft_item",
        "Hand-craft a recipe using items in the bot's inventory.",
        {
            "recipe_name": {"type": "string", "description": "Factorio recipe name (e.g. iron-gear-wheel)"},
            "count": {"type": "integer", "description": "Number of craft operations"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
        required=["recipe_name", "count"],
    ),
    _fn(
        "place_entity",
        "Walk within reach and place a structure from inventory at (x, y).",
        {
            "name": {"type": "string", "description": "Entity prototype name (e.g. stone-furnace)"},
            "x": {"type": "number", "description": "Target X coordinate"},
            "y": {"type": "number", "description": "Target Y coordinate"},
            "direction": {"type": "string", "description": "Optional cardinal direction (north/east/south/west)"},
            "recipe": {"type": "string", "description": "Optional assembling-machine recipe name"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
        required=["name", "x", "y"],
    ),
    _fn(
        "build_module",
        "Plan, place ghosts, clear trees/rocks, and build a verified factory module step by step.",
        {
            "module_type": {
                "type": "string",
                "enum": [
                    "burner_drill_furnace",
                    "electric_miner_row",
                    "smelting_column",
                    "assembler_line",
                    "steam_power_block",
                ],
                "description": "Factory stamp template to build",
            },
            "anchor": {
                "type": "string",
                "description": "Placement anchor: near_bot, near_player, near_resource:<name>, or near_water",
            },
            "recipe": {
                "type": "string",
                "description": "Recipe name for assembler_line (e.g. iron-gear-wheel, electronic-circuit)",
            },
            "count": {
                "type": "integer",
                "description": "Number of machines/units in the module",
            },
            "auto_supply": {
                "type": "boolean",
                "description": "Automatically fetch/smelt/mine/craft missing items until finished (default true)",
            },
            "supply_radius": {
                "type": "number",
                "description": "Radius in tiles to search chests/belts/furnaces during auto_supply (default 64)",
            },
            "queue": {
                "type": "boolean",
                "description": "If true, queue after active task",
            },
        },
        required=["module_type"],
    ),
    _fn(
        "transfer_items",
        "Walk to a chest, machine, vehicle, player, or another bot and deposit or withdraw items.",
        {
            "target_id": {
                "type": "string",
                "description": "Entity unit_number, bot name, player name, or 'nearest_chest'",
            },
            "item": {"type": "string", "description": "Item prototype name (e.g. iron-plate)"},
            "count": {"type": "integer", "description": "Number of items to transfer"},
            "direction": {
                "type": "string",
                "enum": ["deposit", "withdraw"],
                "description": "deposit (bot -> target) or withdraw (target -> bot), default deposit",
            },
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
        required=["target_id", "item", "count"],
    ),
    _fn(
        "equip_gear",
        "Equip the best armor, guns, and safe compatible ammo from inventory, or switch selected weapon.",
        {
            "weapon": {
                "type": "string",
                "description": "Optional gun prototype name (e.g. 'submachine-gun', 'shotgun', 'pistol') or 'best'",
            },
        },
    ),
    _fn(
        "pickup_items",
        "Walk to dropped items on the ground (around bot, SenderPos, or near_player) and pick them up (auto-equips gear).",
        {
            "radius": {"type": "number", "description": "Search radius in tiles (default 16)"},
            "item": {"type": "string", "description": "Optional exact item prototype filter"},
            "x": {"type": "number", "description": "Optional center X coordinate"},
            "y": {"type": "number", "description": "Optional center Y coordinate"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "equip": {"type": "boolean", "description": "If true and item is a gun, select it as active weapon"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
    ),
    _fn(
        "scan_nearby_items",
        "Inspect exact item prototype names, types (gun/ammo/armor), and counts in nearby chests, machine outputs, belts, and on the ground.",
        {
            "x": {"type": "number", "description": "Optional search center X (e.g. SenderPos.x)"},
            "y": {"type": "number", "description": "Optional search center Y (e.g. SenderPos.y)"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "radius": {"type": "number", "description": "Search radius in tiles (default 24, max 64)"},
            "category": {
                "type": "string",
                "enum": ["all", "combat", "fuel", "ore"],
                "description": "Filter items by category (use 'combat' when looking for weapons, ammo, or armor)",
            },
            "item": {"type": "string", "description": "Optional exact item prototype name filter"},
        },
    ),
    _fn(
        "fetch_items",
        "Automatically search and collect items from chests, furnace/assembler outputs, transport belts, and ground (can also equip fetched weapons).",
        {
            "item": {"type": "string", "description": "Exact item prototype name (e.g. iron-plate, shotgun, kr-railgun)"},
            "count": {"type": "integer", "description": "Target item count to collect (default 1)"},
            "x": {"type": "number", "description": "Optional search center X"},
            "y": {"type": "number", "description": "Optional search center Y"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "radius": {"type": "number", "description": "Search radius in tiles (default 48, max 128)"},
            "sources": {
                "type": "array",
                "items": {"type": "string", "enum": ["chest", "output", "belt", "ground"]},
                "description": "Optional source priority subset (default chest, output, belt, ground)",
            },
            "equip": {"type": "boolean", "description": "If true and item is a gun, switch active weapon to it once picked up"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
        required=["item"],
    ),
    _fn(
        "smelt_items",
        "Load ore and fuel from inventory into nearby furnaces, wait for smelting, and collect the smelted plates/bricks.",
        {
            "item": {"type": "string", "description": "Output smelted item (e.g. iron-plate, copper-plate, stone-brick, steel-plate)"},
            "count": {"type": "integer", "description": "Target number of smelted items to collect"},
            "x": {"type": "number", "description": "Optional center X"},
            "y": {"type": "number", "description": "Optional center Y"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "radius": {"type": "number", "description": "Search radius in tiles (default 32)"},
            "fuel": {"type": "string", "description": "Optional preferred fuel item name (default coal/wood/solid-fuel)"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
        required=["item", "count"],
    ),
    _fn(
        "refuel_machines",
        "Walk to nearby burner furnaces, drills, boilers, burner inserters, or cars and top up their fuel.",
        {
            "radius": {"type": "number", "description": "Search radius in tiles (default 32)"},
            "amount": {"type": "integer", "description": "Target fuel items per machine (default 10)"},
            "fuel": {"type": "string", "description": "Optional specific fuel item name (e.g. coal, wood)"},
            "machine_type": {
                "type": "string",
                "enum": ["all", "furnace", "mining-drill", "boiler", "inserter", "car"],
                "description": "Filter which machine type to refuel (default all)",
            },
            "x": {"type": "number", "description": "Optional center X"},
            "y": {"type": "number", "description": "Optional center Y"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
    ),
    _fn(
        "defend_area",
        "Hold or patrol an area around coordinates, near_bot, or near_player and shoot approaching enemies.",
        {
            "x": {"type": "number", "description": "Optional anchor X coordinate"},
            "y": {"type": "number", "description": "Optional anchor Y coordinate"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "radius": {"type": "number", "description": "Engagement radius in tiles (default 24)"},
            "clear_only": {"type": "boolean", "description": "If true, complete once the area is clear"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
    ),
    _fn(
        "guard_player",
        "Follow and actively guard a player (including riding in their car and shooting nearby enemies).",
        {
            "player_name": {"type": "string", "description": "Name of player to guard"},
            "distance": {"type": "number", "description": "Follow distance in tiles (default 5)"},
            "radius": {"type": "number", "description": "Protection radius in tiles (default 22)"},
        },
        required=["player_name"],
    ),
    _fn(
        "resume_ghosts",
        "Finish building placed blueprints/entity ghosts near a player or coordinates: automatically walks there, clears obstacles, gathers/crafts missing parts, and builds all ghosts (do NOT call move_to first).",
        {
            "x": {"type": "number", "description": "Optional center X coordinate"},
            "y": {"type": "number", "description": "Optional center Y coordinate"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "radius": {"type": "number", "description": "Ghost scan radius in tiles (default 32, max 96)"},
            "auto_supply": {"type": "boolean", "description": "Automatically fetch/smelt/mine/craft missing materials (default true)"},
            "supply_radius": {"type": "number", "description": "Supply search radius in tiles (default 64)"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
    ),
    _fn(
        "analyze_bom",
        "Inspect exact missing parts, recursive raw material requirements, and suggested next supply action for nearby ghosts or an item list.",
        {
            "x": {"type": "number", "description": "Optional center X coordinate"},
            "y": {"type": "number", "description": "Optional center Y coordinate"},
            "anchor": {"type": "string", "description": "Optional 'near_bot' or 'near_player'"},
            "radius": {"type": "number", "description": "Ghost scan radius in tiles (default 32)"},
            "items": {
                "type": "object",
                "description": "Optional {item_name: count} map instead of scanning ghosts",
            },
        },
    ),
    _fn(
        "request_items",
        "Post a shared team logistics request asking other bots (logistics/miners) to deliver missing items to you or a chest.",
        {
            "item": {"type": "string", "description": "Exact item prototype name needed"},
            "count": {"type": "integer", "description": "Quantity requested"},
            "priority": {"type": "string", "enum": ["high", "normal", "low"]},
            "target_chest_unit": {"type": "integer", "description": "Optional chest unit_number instead of delivering directly to bot"},
            "note": {"type": "string", "description": "Optional context note"},
        },
        required=["item", "count"],
    ),
    _fn(
        "fulfill_request",
        "Claim an open teammate material request, fetch the items from chests/belts/outputs, and deliver them to the requester.",
        {
            "request_id": {"type": "integer", "description": "Optional specific request ID; omit to pick highest-priority open request"},
            "supply_radius": {"type": "number", "description": "Search radius for sourcing requested items (default 64)"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
    ),
    _fn(
        "list_requests",
        "Inspect active teammate material requests and spatial build zone reservations.",
        {
            "status": {"type": "string", "enum": ["active", "open", "claimed", "all"]},
        },
    ),
    _fn(
        "cancel_request",
        "Cancel a specific request_id or all open requests created by this bot.",
        {
            "request_id": {"type": "integer", "description": "Optional request ID to cancel"},
        },
    ),
    _fn(
        "get_team_status",
        "Inspect all active bots (roles, modes, positions, active tasks), open requests, and zone reservations.",
        {},
    ),
    _fn(
        "stop",
        "Immediately stop movement, mining, crafting, and clear queued tasks (sets mode to stopped).",
        {},
    ),
    _fn(
        "set_mode",
        "Change bot mode between autonomous, manual, and stopped.",
        {
            "mode": {"type": "string", "enum": ["autonomous", "manual", "stopped"]},
        },
        required=["mode"],
    ),
    _fn(
        "set_plan",
        "Set or replace this bot's persistent multi-step working plan so goals survive across cycles.",
        {
            "goal": {"type": "string", "description": "Short description of the overall objective"},
            "steps": {
                "type": "array",
                "items": {"type": "string"},
                "description": "Ordered list of 1-12 concrete step descriptions",
            },
            "notes": {"type": "string", "description": "Optional context or blocker notes"},
        },
        required=["goal", "steps"],
    ),
    _fn(
        "update_plan_step",
        "Update the status of a step in this bot's active working plan (automatically activates next pending step when done).",
        {
            "step_id": {"type": "integer", "description": "1-based step number from Plan"},
            "status": {
                "type": "string",
                "enum": ["pending", "in_progress", "done", "blocked", "skipped"],
                "description": "New status for this step",
            },
            "note": {"type": "string", "description": "Optional short note (e.g. missing materials)"},
        },
        required=["step_id", "status"],
    ),
    _fn(
        "clear_plan",
        "Clear this bot's active working plan once finished or abandoned.",
        {
            "reason": {"type": "string", "description": "Optional short reason for clearing the plan"},
        },
    ),
]


def execute_tool_call(
    rcon: RconClient,
    bot_id: str,
    call: ToolCall,
    issued_by: str | None = None,
    bot_memory: BotMemory | None = None,
) -> dict[str, Any]:
    """Validate and execute one ToolCall via local plan memory or RCON."""
    args = dict(call.arguments or {})
    if call.name in BRIDGE_LOCAL_TOOLS:
        if bot_memory is None:
            return {"ok": False, "error": "missing_bot_memory", "tool": call.name}
        if call.name == "set_plan":
            raw_steps = args.get("steps")
            return bot_memory.set_plan(
                goal=str(args.get("goal") or ""),
                steps=raw_steps if isinstance(raw_steps, list) else [],
                notes=str(args.get("notes") or ""),
            )
        if call.name == "update_plan_step":
            return bot_memory.update_plan_step(
                step_id=args.get("step_id"),
                status=str(args.get("status") or ""),
                note=str(args.get("note") or ""),
            )
        return bot_memory.clear_plan(reason=str(args.get("reason") or ""))

    rcon_cmd = TOOL_TO_RCON_COMMAND.get(call.name)
    if not rcon_cmd:
        return {"ok": False, "error": "unknown_tool", "tool": call.name}

    payload: dict[str, Any] = dict(args)
    payload["bot_id"] = bot_id
    if issued_by:
        payload["issued_by"] = issued_by

    try:
        return rcon.execute_json(rcon_cmd, payload)
    except (RconError, OSError) as exc:
        return {"ok": False, "error": "rcon_error", "detail": str(exc)}
