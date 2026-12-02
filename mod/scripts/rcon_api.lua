-- RCON command registration, JSON dispatch, and remote test interface.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local bots = require("scripts.bots")
local chat = require("scripts.chat")
local tasks = require("scripts.tasks")
local factory = require("scripts.factory")
local combat = require("scripts.combat")
local supply = require("scripts.supply")
local planner = require("scripts.planner")
local coord = require("scripts.coord")
local landmarks = require("scripts.landmarks")
local research = require("scripts.research")

local rcon_api = {}

local function make_task_handler(task_type)
  return function(params)
    local bot, err = bots.resolve_from_params(params)
    if not bot then
      return err
    end
    return tasks.enqueue(bot, task_type, params)
  end
end

local ACTION_HANDLERS = {
  ping = function(_params)
    return {
      ok = true,
      tick = game.tick,
      schema_version = storage.schema_version,
    }
  end,
  spawn = function(params)
    return bots.spawn(params)
  end,
  despawn = function(params)
    return bots.despawn(params)
  end,
  set_status = function(params)
    return bots.set_status(params)
  end,
  list_bots = function(_params)
    return bots.list_bots()
  end,
  get_state = function(params)
    return bots.get_state(params)
  end,
  set_mode = function(params)
    return bots.set_mode(params)
  end,
  respawn = function(params)
    return bots.respawn(params)
  end,
  set_color = function(params)
    return bots.set_color(params)
  end,
  stop = function(params)
    return bots.stop(params)
  end,
  say = function(params)
    if type(params) ~= "table" then
      return { ok = false, error = "invalid_params" }
    end
    return chat.say(params.bot_id or params.name, params.message)
  end,
  poll_chat = function(params)
    local p = type(params) == "table" and params or {}
    return chat.poll(p.since_id, p.bot_id or p.name, p.addressed_only)
  end,
  simulate_chat = function(params)
    return chat.simulate_player_chat(params)
  end,
  move_to = make_task_handler("move_to"),
  follow_player = make_task_handler("follow_player"),
  enter_vehicle = make_task_handler("enter_vehicle"),
  exit_vehicle = make_task_handler("exit_vehicle"),
  mine_resource = make_task_handler("mine_resource"),
  craft_item = make_task_handler("craft_item"),
  place_entity = make_task_handler("place_entity"),
  build_module = make_task_handler("build_module"),
  transfer_items = make_task_handler("transfer_items"),
  pickup_items = make_task_handler("pickup_items"),
  defend_area = make_task_handler("defend_area"),
  guard_player = make_task_handler("guard_player"),
  fetch_items = make_task_handler("fetch_items"),
  smelt_items = make_task_handler("smelt_items"),
  refuel_machines = make_task_handler("refuel_machines"),
  dump_excess = make_task_handler("dump_excess"),
  resume_ghosts = make_task_handler("resume_ghosts"),
  connect_belts = make_task_handler("connect_belts"),
  extend_power = make_task_handler("extend_power"),
  connect_pipes = make_task_handler("connect_pipes"),
  repair_and_rebuild = make_task_handler("repair_and_rebuild"),
  fortify_area = make_task_handler("fortify_area"),
  upgrade_area = make_task_handler("upgrade_area"),
  patrol_landmarks = make_task_handler("patrol_landmarks"),
  recover_corpse = make_task_handler("recover_corpse"),
  supply_labs = make_task_handler("supply_labs"),
  fulfill_request = make_task_handler("fulfill_request"),
  set_research = function(params)
    local p = type(params) == "table" and params or {}
    local force_name = p.force or "player"
    local bot = nil
    if p.bot_id or p.name then
      bot = select(1, bots.resolve_from_params(p))
      if bot and bot.force_name then
        force_name = bot.force_name
      end
    end
    local force = game.forces[force_name]
    return research.set_research(force, p)
  end,
  set_landmark = function(params)
    local p = type(params) == "table" and params or {}
    local bot = nil
    if p.bot_id then
      bot = select(1, bots.resolve_from_params({ bot_id = p.bot_id }))
    end
    return landmarks.set(bot, p)
  end,
  list_landmarks = function(params)
    return landmarks.list(params)
  end,
  delete_landmark = function(params)
    return landmarks.delete(params)
  end,
  sync_map_tags = function(params)
    return landmarks.sync_map_tags(params)
  end,
  build_outpost = function(params)
    local bot, err = bots.resolve_from_params(params)
    if not bot then
      return err
    end
    local p_copy = {}
    if type(params) == "table" then
      for k, v in pairs(params) do p_copy[k] = v end
    end
    p_copy.module_type = "mining_outpost"
    if p_copy.tier == nil then
      p_copy.tier = "auto"
    end
    return tasks.enqueue(bot, "build_module", p_copy)
  end,
  request_items = function(params)
    local bot, err = bots.resolve_from_params(params)
    if not bot then
      return err
    end
    return coord.create_request(bot, params)
  end,
  list_requests = function(params)
    return coord.list_requests(params)
  end,
  cancel_request = function(params)
    local p = type(params) == "table" and params or {}
    local bot = nil
    if p.bot_id or p.name then
      local b, err = bots.resolve_from_params(p)
      if not b then
        return err
      end
      bot = b
    end
    return coord.cancel_request(bot, p)
  end,
  get_team_status = function(_params)
    return coord.get_team_status()
  end,
  analyze_bom = function(params)
    local bot, err = bots.resolve_from_params(params)
    if not bot then
      return err
    end
    return planner.analyze_bom(bot, params)
  end,
  scan_nearby_items = function(params)
    local bot, err = bots.resolve_from_params(params)
    if not bot then
      return err
    end
    return supply.scan_nearby_items(bot, params)
  end,
  equip_gear = function(params)
    local bot, err = bots.resolve_from_params(params)
    if not bot then
      return err
    end
    if bot.mode == "stopped" then
      return { ok = false, error = "bot_is_stopped", bot_id = bot.id }
    end
    local p = type(params) == "table" and params or {}
    return combat.equip_best_gear(bot, p.weapon or p.preferred_weapon)
  end,
  get_factory_summary = function(params)
    return factory.get_summary(params)
  end,
}

--- Dispatch an already-parsed action and parameter table.
function rcon_api.dispatch(action, params)
  state.ensure()
  if type(action) ~= "string" or action == "" then
    return { ok = false, error = "missing_action" }
  end
  local handler = ACTION_HANDLERS[action]
  if not handler then
    return { ok = false, error = "unknown_action", action = tostring(action) }
  end
  return handler(params or {})
end

--- Parse raw JSON string and dispatch to either default_action or parsed.action.
function rcon_api.dispatch_json(default_action, raw_param)
  state.ensure()
  local parsed
  if raw_param == nil or raw_param == "" then
    if default_action ~= nil then
      parsed = {}
    else
      return { ok = false, error = "invalid_json" }
    end
  else
    if type(raw_param) ~= "string" then
      return { ok = false, error = "invalid_json" }
    end
    local ok_parse, decoded = pcall(helpers.json_to_table, raw_param)
    if not ok_parse or type(decoded) ~= "table" then
      return { ok = false, error = "invalid_json" }
    end
    parsed = decoded
  end

  local action = default_action or parsed.action
  return rcon_api.dispatch(action, parsed)
end

local function make_command_handler(default_action)
  return function(cmd)
    local caller_player = nil
    if cmd.player_index ~= nil then
      caller_player = game.get_player(cmd.player_index)
      if not (caller_player and caller_player.valid and caller_player.admin) then
        if caller_player and caller_player.valid then
          caller_player.print("Permission denied: admin or RCON required.")
        end
        return
      end
    end

    local result = rcon_api.dispatch_json(default_action, cmd.parameter)
    local json_out = helpers.table_to_json(result)
    rcon.print(json_out)
    if caller_player and caller_player.valid then
      caller_player.print(json_out)
    end
  end
end

--- Register Factorio RCON / admin console commands. Must run on every peer at file load.
function rcon_api.register_commands()
  local specs = {
    { name = "ai_cmd", help = "Dispatch JSON command: /ai_cmd {\"action\":...}", action = nil },
    { name = "ai_spawn", help = "Spawn AI bot: /ai_spawn {\"name\":...}", action = "spawn" },
    { name = "ai_despawn", help = "Despawn AI bot cleanly: /ai_despawn {\"bot_id\":...}", action = "despawn" },
    { name = "ai_set_status", help = "Set bot overhead status/plan summary: /ai_set_status {\"bot_id\":...,\"status\":...}", action = "set_status" },
    { name = "ai_list_bots", help = "List AI bots: /ai_list_bots", action = "list_bots" },
    { name = "ai_get_state", help = "Get AI bot state: /ai_get_state {\"bot_id\":...}", action = "get_state" },
    { name = "ai_set_mode", help = "Set bot mode: /ai_set_mode {\"bot_id\":...,\"mode\":...}", action = "set_mode" },
    { name = "ai_respawn", help = "Respawn dead/inactive bot: /ai_respawn {\"bot_id\":...}", action = "respawn" },
    { name = "ai_set_color", help = "Set bot character color: /ai_set_color {\"bot_id\":...,\"color\":\"orange\"}", action = "set_color" },
    { name = "ai_stop", help = "Stop AI bot(s): /ai_stop {\"bot_id\":...}", action = "stop" },
    { name = "ai_say", help = "Send chat from AI bot: /ai_say {\"bot_id\":...,\"message\":...}", action = "say" },
    { name = "ai_poll_chat", help = "Poll player chat queue: /ai_poll_chat {\"since_id\":0}", action = "poll_chat" },
    { name = "ai_simulate_chat", help = "Simulate player chat (test/admin): /ai_simulate_chat {\"player_name\":...,\"message\":...}", action = "simulate_chat" },
    { name = "ai_move_to", help = "Move bot: /ai_move_to {\"bot_id\":...,\"x\":0,\"y\":0}", action = "move_to" },
    { name = "ai_follow_player", help = "Follow player: /ai_follow_player {\"bot_id\":...,\"player_name\":...,\"distance\":4}", action = "follow_player" },
    { name = "ai_enter_vehicle", help = "Enter vehicle: /ai_enter_vehicle {\"bot_id\":...,\"seat\":\"auto\"}", action = "enter_vehicle" },
    { name = "ai_exit_vehicle", help = "Exit vehicle: /ai_exit_vehicle {\"bot_id\":...}", action = "exit_vehicle" },
    { name = "ai_mine_resource", help = "Mine resource: /ai_mine_resource {\"bot_id\":...,\"resource_name\":...,\"count\":5}", action = "mine_resource" },
    { name = "ai_craft_item", help = "Craft recipe: /ai_craft_item {\"bot_id\":...,\"recipe_name\":...,\"count\":1}", action = "craft_item" },
    { name = "ai_place_entity", help = "Place entity: /ai_place_entity {\"bot_id\":...,\"name\":...,\"x\":0,\"y\":0}", action = "place_entity" },
    { name = "ai_build_module", help = "Build factory stamp: /ai_build_module {\"bot_id\":...,\"module_type\":...}", action = "build_module" },
    { name = "ai_transfer_items", help = "Transfer items: /ai_transfer_items {\"bot_id\":...,\"target_id\":...,\"item\":...,\"count\":1}", action = "transfer_items" },
    { name = "ai_equip_gear", help = "Equip best armor/weapons/ammo: /ai_equip_gear {\"bot_id\":...,\"weapon\":\"best\"}", action = "equip_gear" },
    { name = "ai_pickup_items", help = "Pick up items from ground: /ai_pickup_items {\"bot_id\":...,\"radius\":16}", action = "pickup_items" },
    { name = "ai_defend_area", help = "Defend area against enemies: /ai_defend_area {\"bot_id\":...,\"radius\":24}", action = "defend_area" },
    { name = "ai_guard_player", help = "Guard player and engage nearby enemies: /ai_guard_player {\"bot_id\":...,\"player_name\":...}", action = "guard_player" },
    { name = "ai_scan_nearby_items", help = "Inspect items in nearby chests, outputs, belts, and ground: /ai_scan_nearby_items {\"bot_id\":...,\"category\":\"all\"}", action = "scan_nearby_items" },
    { name = "ai_fetch_items", help = "Fetch items from chests, outputs, belts, or ground: /ai_fetch_items {\"bot_id\":...,\"item\":...,\"count\":10}", action = "fetch_items" },
    { name = "ai_smelt_items", help = "Load ore/fuel into furnaces and collect smelted items: /ai_smelt_items {\"bot_id\":...,\"item\":\"iron-plate\",\"count\":10}", action = "smelt_items" },
    { name = "ai_refuel_machines", help = "Top up fuel in nearby burner machines: /ai_refuel_machines {\"bot_id\":...,\"amount\":10}", action = "refuel_machines" },
    { name = "ai_dump_excess", help = "Dump excess junk into strictly unfiltered chests / burn wood: /ai_dump_excess {\"bot_id\":...}", action = "dump_excess" },
    { name = "ai_resume_ghosts", help = "Supply and finish building nearby entity ghosts/blueprints: /ai_resume_ghosts {\"bot_id\":...,\"radius\":32}", action = "resume_ghosts" },
    { name = "ai_connect_belts", help = "Route and build transport belts between two points/landmarks: /ai_connect_belts {\"bot_id\":...,\"from\":...,\"to\":...}", action = "connect_belts" },
    { name = "ai_extend_power", help = "Route electric poles between two points/landmarks: /ai_extend_power {\"bot_id\":...,\"from\":...,\"to\":...}", action = "extend_power" },
    { name = "ai_connect_pipes", help = "Route and build pipes between two points/landmarks: /ai_connect_pipes {\"bot_id\":...,\"from\":...,\"to\":...}", action = "connect_pipes" },
    { name = "ai_repair_and_rebuild", help = "Repair damaged structures and rebuild destroyed ones: /ai_repair_and_rebuild {\"bot_id\":...,\"radius\":48}", action = "repair_and_rebuild" },
    { name = "ai_fortify_area", help = "Place gun turrets and load bullet ammo at an anchor/landmark: /ai_fortify_area {\"bot_id\":...,\"turret_count\":2}", action = "fortify_area" },
    { name = "ai_upgrade_area", help = "Upgrade machines/belts/furnaces in an area: /ai_upgrade_area {\"bot_id\":...,\"radius\":32}", action = "upgrade_area" },
    { name = "ai_patrol_landmarks", help = "Patrol waypoints, engage enemies, repair & refill turrets: /ai_patrol_landmarks {\"bot_id\":...}", action = "patrol_landmarks" },
    { name = "ai_recover_corpse", help = "Recover items & gear from bot character corpse: /ai_recover_corpse {\"bot_id\":...}", action = "recover_corpse" },
    { name = "ai_set_research", help = "Start or queue a technology research: /ai_set_research {\"technology\":\"automation\"}", action = "set_research" },
    { name = "ai_supply_labs", help = "Fetch science packs and load nearby labs: /ai_supply_labs {\"bot_id\":...,\"packs_per_lab\":10}", action = "supply_labs" },
    { name = "ai_set_landmark", help = "Save a named base landmark: /ai_set_landmark {\"landmark_name\":\"armory\",\"x\":0,\"y\":0}", action = "set_landmark" },
    { name = "ai_list_landmarks", help = "List saved base landmarks: /ai_list_landmarks", action = "list_landmarks" },
    { name = "ai_delete_landmark", help = "Delete a saved landmark: /ai_delete_landmark {\"landmark_name\":\"armory\"}", action = "delete_landmark" },
    { name = "ai_sync_map_tags", help = "Import player map chart tags into landmarks: /ai_sync_map_tags", action = "sync_map_tags" },
    { name = "ai_build_outpost", help = "Build an adaptive mining outpost (drills, optional smelting/chests/defense, auto-tier): /ai_build_outpost {\"bot_id\":...}", action = "build_outpost" },
    { name = "ai_analyze_bom", help = "Inspect missing items and raw BOM requirements for ghosts/items: /ai_analyze_bom {\"bot_id\":...,\"radius\":32}", action = "analyze_bom" },
    { name = "ai_request_items", help = "Post a material request for teammate bots: /ai_request_items {\"bot_id\":...,\"item\":...,\"count\":10}", action = "request_items" },
    { name = "ai_list_requests", help = "List active team material requests and zone reservations: /ai_list_requests", action = "list_requests" },
    { name = "ai_cancel_request", help = "Cancel open material request(s): /ai_cancel_request {\"bot_id\":...,\"request_id\":1}", action = "cancel_request" },
    { name = "ai_fulfill_request", help = "Claim, fetch, and deliver an open team material request: /ai_fulfill_request {\"bot_id\":...}", action = "fulfill_request" },
    { name = "ai_get_team_status", help = "Get team roster, active tasks, requests, and zone reservations: /ai_get_team_status", action = "get_team_status" },
    { name = "ai_get_factory_summary", help = "Get factory summary: /ai_get_factory_summary", action = "get_factory_summary" },
  }

  for _, spec in ipairs(specs) do
    commands.add_command(spec.name, spec.help, make_command_handler(spec.action))
  end
end

--- Register remote interface for scenario tests and cross-mod queries.
function rcon_api.register_remote_interface()
  remote.add_interface("ai_companion", {
    dispatch = function(action, params)
      return rcon_api.dispatch(action, params)
    end,
    dispatch_json = function(default_action, raw_param)
      return rcon_api.dispatch_json(default_action, raw_param)
    end,
    ping = function()
      state.ensure()
      return { ok = true, tick = game.tick, schema_version = storage.schema_version }
    end,
  })
end

return rcon_api
