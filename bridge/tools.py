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
    "build_outpost": "ai_build_outpost",
    "transfer_items": "ai_transfer_items",
    "equip_gear": "ai_equip_gear",
    "pickup_items": "ai_pickup_items",
    "defend_area": "ai_defend_area",
    "guard_player": "ai_guard_player",
    "scan_nearby_items": "ai_scan_nearby_items",
    "fetch_items": "ai_fetch_items",
    "smelt_items": "ai_smelt_items",
    "refuel_machines": "ai_refuel_machines",
    "dump_excess": "ai_dump_excess",
    "resume_ghosts": "ai_resume_ghosts",
    "analyze_bom": "ai_analyze_bom",
    "connect_belts": "ai_connect_belts",
    "extend_power": "ai_extend_power",
    "connect_pipes": "ai_connect_pipes",
    "repair_and_rebuild": "ai_repair_and_rebuild",
    "fortify_area": "ai_fortify_area",
    "upgrade_area": "ai_upgrade_area",
    "patrol_landmarks": "ai_patrol_landmarks",
    "recover_corpse": "ai_recover_corpse",
    "set_research": "ai_set_research",
    "supply_labs": "ai_supply_labs",
    "set_landmark": "ai_set_landmark",
    "list_landmarks": "ai_list_landmarks",
    "delete_landmark": "ai_delete_landmark",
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
        "Walk to target world coordinates (x, y), a saved landmark, or player map ping ('ping') using Factorio pathfinding.",
        {
            "x": {"type": "number", "description": "Target X coordinate"},
            "y": {"type": "number", "description": "Target Y coordinate"},
            "landmark": {"type": "string", "description": "Optional saved landmark name or 'ping' instead of (x, y)"},
            "radius": {"type": "number", "description": "Optional arrival radius in tiles"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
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
        "Plan, place ghosts, clear trees/rocks, and build a verified factory module step by step (supports auto-tiering and output_chest=true).",
        {
            "module_type": {
                "type": "string",
                "enum": [
                    "burner_drill_furnace",
                    "electric_miner_row",
                    "smelting_column",
                    "assembler_line",
                    "steam_power_block",
                    "mining_outpost",
                ],
                "description": "Factory stamp template to build",
            },
            "anchor": {
                "type": "string",
                "description": "Placement anchor: near_bot, near_player, ping, landmark:<name>, near_resource:<name>, or near_water",
            },
            "recipe": {
                "type": "string",
                "description": "Recipe name for assembler_line (e.g. iron-gear-wheel, electronic-circuit)",
            },
            "count": {
                "type": "integer",
                "description": "Number of machines/units in the module",
            },
            "tier": {
                "type": "string",
                "enum": ["auto", "basic", "burner", "steel", "electric"],
                "description": "Tech tier selection (auto detects unlocked furnaces/belts/drills/chests)",
            },
            "output_chest": {
                "type": "boolean",
                "description": "Add an end-of-line inserter + chest on electric_miner_row, smelting_column, or assembler_line",
            },
            "size": {
                "type": "string",
                "enum": ["small", "medium", "large"],
                "description": "Outpost scale preset when building mining_outpost",
            },
            "resource": {
                "type": "string",
                "description": "Optional target ore resource name for mining_outpost (e.g. iron-ore, copper-ore)",
            },
            "include_smelting": {"type": "boolean", "description": "Include smelting column in mining_outpost (default true)"},
            "include_chests": {"type": "boolean", "description": "Include output/fuel chests in mining_outpost (default true)"},
            "include_defense": {"type": "boolean", "description": "Place perimeter gun turrets/walls around mining_outpost (default false)"},
            "turret_count": {"type": "integer", "description": "Number of perimeter gun turrets (1..4, default 2)"},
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
        "build_outpost",
        "Establish an adaptive, terrain-aware mining outpost on an ore patch with auto-selected tech tiers (burner/stone/steel/electric), optional smelting, output chests, perimeter turrets/walls, and auto-saved landmark.",
        {
            "x": {"type": "number", "description": "Optional target X coordinate"},
            "y": {"type": "number", "description": "Optional target Y coordinate"},
            "anchor": {"type": "string", "description": "Placement anchor: 'ping', 'near_player', 'near_bot', landmark name, or 'near_resource:<name>'"},
            "resource": {"type": "string", "description": "Optional ore prototype name (auto-detected near anchor if omitted)"},
            "size": {"type": "string", "enum": ["small", "medium", "large"], "description": "Outpost scale: small (2 drills), medium (4 drills), large (6 drills)"},
            "count": {"type": "integer", "description": "Optional explicit drill count (1..6)"},
            "tier": {"type": "string", "enum": ["auto", "basic", "burner", "steel", "electric"], "description": "Equipment tier (default auto)"},
            "furnace_tier": {"type": "string", "description": "Optional explicit furnace override (stone-furnace, steel-furnace, electric-furnace)"},
            "belt_tier": {"type": "string", "description": "Optional explicit belt override"},
            "include_smelting": {"type": "boolean", "description": "Include integrated smelting column (default true)"},
            "include_chests": {"type": "boolean", "description": "Include output/fuel chests and inserters (default true)"},
            "include_defense": {"type": "boolean", "description": "Include perimeter gun turrets + stone walls + ammo loading (default false)"},
            "turret_count": {"type": "integer", "description": "Corner turrets when include_defense=true (1..4, default 2)"},
            "include_walls": {"type": "boolean", "description": "Wrap corner turrets with stone walls if unlocked (default true)"},
            "landmark_name": {"type": "string", "description": "Optional custom landmark name (auto-named e.g. iron_outpost_1 if omitted)"},
            "auto_supply": {"type": "boolean", "description": "Automatically fetch/smelt/mine/craft missing parts (default true)"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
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
            "anchor": {"type": "string", "description": "Optional 'near_bot', 'near_player', 'ping', or landmark name"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
    ),
    _fn(
        "dump_excess",
        "Safely tidy backpack: burn excess wood in furnaces/boilers and deposit junk/surplus ONLY into strictly unfiltered chests (never filtered/requester/buffer chests or weapons/ammo/armor).",
        {
            "mode": {
                "type": "string",
                "enum": ["junk", "all"],
                "description": "junk = excess wood/stone/ores + extra coal (default); all = all non-gear inventory items",
            },
            "burn_wood": {"type": "boolean", "description": "Feed excess wood into nearby furnaces/boilers as fuel first (default true)"},
            "radius": {"type": "number", "description": "Chest search radius in tiles (default 48)"},
            "x": {"type": "number", "description": "Optional center X"},
            "y": {"type": "number", "description": "Optional center Y"},
            "anchor": {"type": "string", "description": "Optional 'near_bot', 'near_player', 'ping', or landmark name"},
            "queue": {"type": "boolean", "description": "If true, queue after active task"},
        },
    ),
    _fn(
        "defend_area",
        "Hold or patrol an area around coordinates, near_bot, near_player, landmark, or map ping ('ping') and shoot approaching enemies.",
        {
            "x": {"type": "number", "description": "Optional anchor X coordinate"},
            "y": {"type": "number", "description": "Optional anchor Y coordinate"},
            "anchor": {"type": "string", "description": "Optional 'near_bot', 'near_player', 'ping', or landmark name"},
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
        "Finish building placed blueprints/entity ghosts near a player, map ping, or coordinates: automatically walks there, clears obstacles, gathers/crafts missing parts, and builds all ghosts (do NOT call move_to first).",
        {
            "x": {"type": "number", "description": "Optional center X coordinate"},
            "y": {"type": "number", "description": "Optional center Y coordinate"},
            "anchor": {"type": "string", "description": "Optional 'near_bot', 'near_player', 'ping', or landmark name"},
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
        "connect_belts",
        "Route and build a transport-belt line avoiding obstacles between two endpoints (landmarks, 'ping', 'near_bot', 'near_player', 'nearest:<entity>', or {x,y}).",
        {
            "from": {"description": "Start endpoint (landmark name, 'ping', 'near_bot', 'near_player', 'nearest:...', or {x,y})"},
            "to": {"description": "Goal endpoint (landmark name, 'ping', 'near_bot', 'near_player', 'nearest:...', or {x,y})"},
            "belt_name": {"type": "string", "description": "Belt entity prototype (default transport-belt)"},
            "auto_supply": {"type": "boolean", "description": "Fetch/craft missing belts automatically (default true)"},
            "queue": {"type": "boolean"},
        },
        required=["from", "to"],
    ),
    _fn(
        "extend_power",
        "Place a chain of electric poles connecting power between two endpoints/landmarks within wire reach.",
        {
            "from": {"description": "Start endpoint (landmark name, 'ping', 'near_bot', 'near_player', 'nearest:...', or {x,y})"},
            "to": {"description": "Goal endpoint (landmark name, 'ping', 'near_bot', 'near_player', 'nearest:...', or {x,y})"},
            "pole_name": {"type": "string", "description": "Electric pole prototype (default small-electric-pole)"},
            "auto_supply": {"type": "boolean", "description": "Fetch/craft missing poles automatically (default true)"},
            "queue": {"type": "boolean"},
        },
        required=["from", "to"],
    ),
    _fn(
        "connect_pipes",
        "Route and build a pipe line between two endpoints (e.g., from 'nearest:water', 'ping', or offshore pump to steam boilers).",
        {
            "from": {"description": "Start endpoint (landmark name, 'ping', 'near_bot', 'near_player', 'nearest:...', or {x,y})"},
            "to": {"description": "Goal endpoint (landmark name, 'ping', 'near_bot', 'near_player', 'nearest:...', or {x,y})"},
            "pipe_name": {"type": "string", "description": "Pipe prototype (default pipe)"},
            "auto_supply": {"type": "boolean", "description": "Fetch/craft missing pipes automatically (default true)"},
            "queue": {"type": "boolean"},
        },
        required=["from", "to"],
    ),
    _fn(
        "repair_and_rebuild",
        "Repair damaged friendly buildings using repair-packs and rebuild structures lost on_entity_died.",
        {
            "x": {"type": "number", "description": "Optional center X coordinate"},
            "y": {"type": "number", "description": "Optional center Y coordinate"},
            "landmark": {"type": "string", "description": "Optional named landmark center or 'ping'"},
            "radius": {"type": "number", "description": "Search radius in tiles (default 48)"},
            "auto_supply": {"type": "boolean", "description": "Fetch/craft missing repair packs or items (default true)"},
            "queue": {"type": "boolean"},
        },
    ),
    _fn(
        "fortify_area",
        "Build gun turrets at an anchor, ping, or landmark and load them with bullet ammunition.",
        {
            "x": {"type": "number", "description": "Optional anchor X coordinate"},
            "y": {"type": "number", "description": "Optional anchor Y coordinate"},
            "landmark": {"type": "string", "description": "Optional landmark name or 'ping' to fortify"},
            "anchor": {"type": "string", "description": "Optional anchor ('near_player', 'ping', landmark name, etc.)"},
            "turret_count": {"type": "integer", "description": "Target gun turrets in area (1..6, default 2)"},
            "ammo_per_turret": {"type": "integer", "description": "Ammo rounds to load per turret (default 15)"},
            "auto_supply": {"type": "boolean", "description": "Fetch/craft missing turrets and ammo (default true)"},
            "queue": {"type": "boolean"},
        },
    ),
    _fn(
        "upgrade_area",
        "Fast-replace/upgrade existing furnaces, belts, inserters, assemblers, chests, or poles in an area to newer unlocked tiers.",
        {
            "x": {"type": "number", "description": "Optional center X coordinate"},
            "y": {"type": "number", "description": "Optional center Y coordinate"},
            "landmark": {"type": "string", "description": "Optional landmark name or 'ping'"},
            "anchor": {"type": "string", "description": "Optional anchor ('near_bot', 'near_player', 'ping', landmark name)"},
            "radius": {"type": "number", "description": "Scan radius in tiles (default 32)"},
            "category": {
                "type": "string",
                "enum": ["all", "belts", "furnaces", "assemblers", "inserters", "chests", "poles"],
                "description": "Filter structure types to upgrade (default all)",
            },
            "from_entity": {"type": "string", "description": "Optional source prototype filter (e.g. stone-furnace)"},
            "to_entity": {"type": "string", "description": "Optional target upgrade prototype (e.g. steel-furnace, fast-transport-belt)"},
            "max_upgrades": {"type": "integer", "description": "Max structures to upgrade in one pass (default 60)"},
            "auto_supply": {"type": "boolean", "description": "Automatically fetch/craft replacement structures (default true)"},
            "queue": {"type": "boolean"},
        },
    ),
    _fn(
        "patrol_landmarks",
        "Patrol between base landmarks or coordinates, engage biters along the route, repair damaged walls/structures, and refill turrets.",
        {
            "landmarks": {
                "type": "array",
                "items": {"type": "string"},
                "description": "List of landmark names or 'ping' waypoints (defaults to defense landmarks / all landmarks)",
            },
            "radius": {"type": "number", "description": "Engagement & service radius at each waypoint (default 20)"},
            "dwell_ticks": {"type": "integer", "description": "Ticks to linger at each waypoint (default 120)"},
            "ammo_per_turret": {"type": "integer", "description": "Target magazine count per turret (default 15)"},
            "loops": {"type": "integer", "description": "Number of full patrol circuits (0 = continuous until stopped/new order, default 0)"},
            "service_area": {"type": "boolean", "description": "Repair damaged buildings & refill turrets along patrol (default true)"},
            "queue": {"type": "boolean"},
        },
    ),
    _fn(
        "recover_corpse",
        "Walk safely back to this bot's dropped character corpse, wait if guarded while unarmed, recover items/armor, and re-equip best gear.",
        {
            "wait_ticks": {"type": "integer", "description": "Max ticks to wait at safe distance if unarmed enemies guard corpse (default 1800)"},
            "queue": {"type": "boolean"},
        },
    ),
    _fn(
        "set_research",
        "Start or queue a technology in Factorio research.",
        {
            "technology": {"type": "string", "description": "Exact technology prototype name (e.g. automation, logistics, steel-processing)"},
            "replace": {"type": "boolean", "description": "Clear queue first and research immediately (default false)"},
        },
        required=["technology"],
    ),
    _fn(
        "supply_labs",
        "Fetch required science packs and load nearby research labs.",
        {
            "packs_per_lab": {"type": "integer", "description": "Target science packs per lab (default 10)"},
            "radius": {"type": "number", "description": "Lab search radius (default 64)"},
            "queue": {"type": "boolean"},
        },
    ),
    _fn(
        "set_landmark",
        "Save or update a named persistent base landmark (e.g. 'armory', 'iron_mine', 'main_smelters') for easy reference later.",
        {
            "landmark_name": {"type": "string", "description": "Landmark name"},
            "x": {"type": "number", "description": "Optional X coordinate (defaults to bot position)"},
            "y": {"type": "number", "description": "Optional Y coordinate"},
            "kind": {"type": "string", "description": "Optional category (mine, smelter, defense, armory, general)"},
            "note": {"type": "string", "description": "Optional short note"},
        },
        required=["landmark_name"],
    ),
    _fn(
        "list_landmarks",
        "List all saved named base landmarks with coordinates and distances.",
        {},
    ),
    _fn(
        "delete_landmark",
        "Delete a saved named base landmark.",
        {
            "landmark_name": {"type": "string", "description": "Name of landmark to delete"},
        },
        required=["landmark_name"],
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
                source=("player" if issued_by else "autonomous"),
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


CORE_TOOLS: frozenset[str] = frozenset(
    {
        "get_state",
        "move_to",
        "stop",
        "set_mode",
        "set_plan",
        "update_plan_step",
        "clear_plan",
        "follow_player",
        "scan_nearby_items",
        "fetch_items",
        "transfer_items",
        "dump_excess",
    }
)

CAPABILITY_GROUPS: dict[str, frozenset[str]] = {
    "overview": frozenset({"get_factory_summary"}),
    "vehicle": frozenset({"enter_vehicle", "exit_vehicle"}),
    "combat": frozenset({"equip_gear", "pickup_items", "defend_area", "guard_player", "patrol_landmarks", "recover_corpse"}),
    "mining_supply": frozenset(
        {"mine_resource", "craft_item", "smelt_items", "refuel_machines", "pickup_items", "dump_excess"}
    ),
    "building_routing": frozenset(
        {
            "place_entity",
            "build_module",
            "build_outpost",
            "resume_ghosts",
            "analyze_bom",
            "connect_belts",
            "extend_power",
            "connect_pipes",
            "upgrade_area",
            "get_factory_summary",
        }
    ),
    "maintenance": frozenset({"repair_and_rebuild", "fortify_area"}),
    "research": frozenset({"set_research", "supply_labs"}),
    "landmarks": frozenset({"set_landmark", "list_landmarks", "delete_landmark"}),
    "team": frozenset(
        {"request_items", "fulfill_request", "list_requests", "cancel_request", "get_team_status"}
    ),
}

ROLE_TOOL_PACKS: dict[str, frozenset[str]] = {
    "builder": frozenset(
        {
            "get_factory_summary",
            "build_module",
            "build_outpost",
            "resume_ghosts",
            "analyze_bom",
            "connect_belts",
            "extend_power",
            "connect_pipes",
            "upgrade_area",
            "craft_item",
            "smelt_items",
            "repair_and_rebuild",
        }
    ),
    "engineer": frozenset(
        {
            "get_factory_summary",
            "build_module",
            "build_outpost",
            "resume_ghosts",
            "analyze_bom",
            "connect_belts",
            "extend_power",
            "connect_pipes",
            "upgrade_area",
            "craft_item",
            "smelt_items",
            "repair_and_rebuild",
        }
    ),
    "miner": frozenset(
        {
            "get_factory_summary",
            "mine_resource",
            "smelt_items",
            "refuel_machines",
            "connect_belts",
            "extend_power",
            "build_module",
            "build_outpost",
        }
    ),
    "logistics": frozenset(
        {
            "get_factory_summary",
            "refuel_machines",
            "pickup_items",
            "supply_labs",
            "fulfill_request",
            "list_requests",
            "get_team_status",
        }
    ),
    "defender": frozenset(
        {
            "equip_gear",
            "pickup_items",
            "defend_area",
            "guard_player",
            "patrol_landmarks",
            "recover_corpse",
            "fortify_area",
            "repair_and_rebuild",
        }
    ),
    "general": frozenset(
        {
            "get_factory_summary",
            "build_module",
            "build_outpost",
            "upgrade_area",
            "mine_resource",
            "craft_item",
            "smelt_items",
            "refuel_machines",
            "equip_gear",
            "pickup_items",
            "defend_area",
            "guard_player",
            "repair_and_rebuild",
        }
    ),
}

TEAM_HELPER_TOOLS: frozenset[str] = frozenset({"request_items", "list_requests", "get_team_status"})

GROUP_KEYWORDS: dict[str, tuple[str, ...]] = {
    "overview": (
        "factory",
        "summary",
        "bottleneck",
        "production",
        "fabrik",
        "fabriksstatus",
        "produktion",
        "flaskhals",
    ),
    "vehicle": (
        "car",
        "tank",
        "spidertron",
        "vehicle",
        "drive",
        "ride",
        "board",
        "seat",
        "bil",
        "stridsvagn",
        "fordon",
        "kör",
        "åk",
        "hoppa",
        "kliv",
    ),
    "combat": (
        "weapon",
        "gun",
        "pistol",
        "shotgun",
        "smg",
        "rifle",
        "turret",
        "biter",
        "enemy",
        "enemies",
        "attack",
        "defend",
        "guard",
        "patrol",
        "patrull",
        "patrullera",
        "rond",
        "runda",
        "corpse",
        "recover",
        "lik",
        "utrustning",
        "ammo",
        "magazine",
        "armor",
        "fight",
        "shoot",
        "combat",
        "pickup",
        "vapen",
        "hagelgevär",
        "kulspruta",
        "ammunition",
        "skott",
        "rustning",
        "fiende",
        "skjut",
        "försvara",
        "vakta",
        "skydda",
        "strid",
        "plocka",
        "kista",
        "chest",
    ),
    "building_routing": (
        "build",
        "module",
        "smelt",
        "furnace",
        "assembler",
        "steam",
        "power",
        "electric",
        "boiler",
        "drill",
        "blueprint",
        "ghost",
        "belt",
        "pipe",
        "pole",
        "connect",
        "extend",
        "route",
        "place",
        "bom",
        "missing",
        "upgrade",
        "uppgradera",
        "byt ut",
        "steel-furnace",
        "fast-transport-belt",
        "outpost",
        "utpost",
        "gruvutpost",
        "smälteri",
        "smelter",
        "elugn",
        "stålugn",
        "kistor",
        "bygg",
        "modul",
        "ugn",
        "ritning",
        "spöke",
        "band",
        "bälte",
        "rör",
        "stolpe",
        "el",
        "ström",
        "dra",
        "koppla",
        "saknas",
    ),
    "mining_supply": (
        "mine",
        "ore",
        "coal",
        "stone",
        "wood",
        "tree",
        "craft",
        "smelt",
        "fuel",
        "refuel",
        "furnace",
        "pickup",
        "bryt",
        "gräv",
        "malm",
        "kol",
        "sten",
        "ved",
        "träd",
        "tillverka",
        "crafta",
        "bränsle",
        "tanka",
        "plocka",
    ),
    "maintenance": (
        "repair",
        "rebuild",
        "damage",
        "destroyed",
        "turret",
        "fortify",
        "wall",
        "laga",
        "reparera",
        "skadad",
        "förstörd",
        "befäst",
        "kanon",
    ),
    "research": (
        "research",
        "tech",
        "technology",
        "science",
        "pack",
        "lab",
        "forska",
        "forskning",
        "teknik",
        "vetenskap",
        "flaska",
        "flaskor",
        "labb",
    ),
    "landmarks": (
        "landmark",
        "bookmark",
        "waypoint",
        "plats",
        "platser",
        "landmärke",
        "spara plats",
    ),
    "team": (
        "request",
        "fulfill",
        "deliver",
        "teammate",
        "team",
        "be om",
        "beställ",
        "förfrågan",
        "leverera",
        "lag",
        "teamstatus",
    ),
}


def select_tools(
    role: str,
    user_text: str = "",
    *,
    state: dict[str, Any] | None = None,
    has_team: bool = False,
    enabled: bool = True,
) -> list[dict[str, Any]]:
    """Select an additive subset of TOOL_DEFINITIONS for the bot's role and active intent."""
    if not enabled:
        return list(TOOL_DEFINITIONS)

    norm_role = (role or "general").strip().lower()
    allowed: set[str] = set(CORE_TOOLS)
    allowed.update(ROLE_TOOL_PACKS.get(norm_role, ROLE_TOOL_PACKS["general"]))
    if has_team:
        allowed.update(TEAM_HELPER_TOOLS)
        if norm_role == "logistics":
            allowed.update(CAPABILITY_GROUPS["team"])

    low = (user_text or "").lower()
    if low:
        for group_name, kws in GROUP_KEYWORDS.items():
            if any(kw in low for kw in kws):
                allowed.update(CAPABILITY_GROUPS[group_name])
        if "teamrequests:" in low or "missing_materials" in low:
            allowed.update(CAPABILITY_GROUPS["team"])
        if "landmarks:" in low:
            allowed.update(CAPABILITY_GROUPS["landmarks"])
        if "maintenance alert" in low or "maint=dmg:" in low:
            allowed.update(CAPABILITY_GROUPS["maintenance"])
        if "research is idle" in low:
            allowed.update(CAPABILITY_GROUPS["research"])
        if "power satisfaction dropped" in low:
            allowed.update(CAPABILITY_GROUPS["building_routing"])
            allowed.update(CAPABILITY_GROUPS["mining_supply"])

    if isinstance(state, dict):
        if state.get("vehicle") is not None:
            allowed.update(CAPABILITY_GROUPS["vehicle"])
        if state.get("has_corpse"):
            allowed.update(CAPABILITY_GROUPS["combat"])
        combat = state.get("combat")
        if isinstance(combat, dict) and combat.get("in_combat"):
            allowed.update(CAPABILITY_GROUPS["combat"])

    return [t for t in TOOL_DEFINITIONS if t["function"]["name"] in allowed]
