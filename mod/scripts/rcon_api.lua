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
  list_bots = function(_params)
    return bots.list_bots()
  end,
  get_state = function(params)
    return bots.get_state(params)
  end,
  set_mode = function(params)
    return bots.set_mode(params)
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
  resume_ghosts = make_task_handler("resume_ghosts"),
  fulfill_request = make_task_handler("fulfill_request"),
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
    { name = "ai_list_bots", help = "List AI bots: /ai_list_bots", action = "list_bots" },
    { name = "ai_get_state", help = "Get AI bot state: /ai_get_state {\"bot_id\":...}", action = "get_state" },
    { name = "ai_set_mode", help = "Set bot mode: /ai_set_mode {\"bot_id\":...,\"mode\":...}", action = "set_mode" },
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
    { name = "ai_resume_ghosts", help = "Supply and finish building nearby entity ghosts/blueprints: /ai_resume_ghosts {\"bot_id\":...,\"radius\":32}", action = "resume_ghosts" },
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
