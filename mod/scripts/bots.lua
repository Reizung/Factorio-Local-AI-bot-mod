-- Bot lifecycle, multiplayer-safe entity tracking, mode control, and state queries.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local chat = require("scripts.chat")
local movement = require("scripts.movement")
local vehicles = require("scripts.vehicles")
local combat = require("scripts.combat")
local coord = require("scripts.coord")

local bots = {}

local function get_first_connected_player_pos()
  local players = {}
  for _, player in pairs(game.connected_players) do
    if player and player.valid and player.connected and player.character and player.character.valid then
      players[#players + 1] = player
    end
  end
  table.sort(players, function(a, b)
    return a.index < b.index
  end)
  if #players > 0 then
    local p = players[1].character.position
    return { x = p.x + 2, y = p.y }
  end
  return nil
end

--- Find a non-colliding character spawn position on the target surface.
function bots.find_spawn_position(surface, requested_pos)
  local center
  if type(requested_pos) == "table" and (type(requested_pos.x) == "number" or type(requested_pos[1]) == "number") then
    center = {
      x = requested_pos.x or requested_pos[1],
      y = requested_pos.y or requested_pos[2] or 0,
    }
  else
    center = get_first_connected_player_pos() or { x = 0, y = 0 }
  end

  local chunk_pos = {
    x = math.floor(center.x / 32),
    y = math.floor(center.y / 32),
  }
  if not surface.is_chunk_generated(chunk_pos) then
    surface.request_to_generate_chunks(center, 1)
    surface.force_generate_chunk_requests()
  end

  return surface.find_non_colliding_position("character", center, 32, 0.5)
end

--- Inspect vehicle and seat if entity is currently in a vehicle.
function bots.get_vehicle_info(entity)
  if not (entity and entity.valid) then
    return nil
  end
  local vehicle = entity.vehicle
  if not (vehicle and vehicle.valid) then
    return nil
  end

  local seat = "unknown"
  local driver = vehicle.get_driver()
  if driver and driver == entity then
    seat = "driver"
  elseif vehicle.type == "car" or vehicle.type == "spider-vehicle" then
    local passenger = vehicle.get_passenger()
    if passenger and passenger == entity then
      seat = "passenger"
    end
  end

  return {
    unit_number = vehicle.unit_number,
    name = vehicle.name,
    type = vehicle.type,
    seat = seat,
  }
end

--- Cancel active walking, mining, crafting, pathfinding, and queued tasks for a bot.
function bots.cancel_runtime_actions(bot)
  if not bot then
    return
  end

  movement.clear(bot)
  combat.stop_shooting(bot)
  coord.release_bot_claims(bot.id)

  if bot.entity and bot.entity.valid then
    bot.entity.mining_state = { mining = false }
    while bot.entity.crafting_queue_size > 0 do
      local first_item = bot.entity.crafting_queue[1]
      if not first_item then
        break
      end
      bot.entity.cancel_crafting({ index = 1, count = first_item.count })
    end
  end

  bot.active_task = nil
  bot.task_queue = {}
  bot.build_queue = {}
end

local function project_task(task)
  if not task then
    return nil
  end
  return {
    id = task.id,
    type = task.type,
    status = task.status,
    created_tick = task.created_tick,
    issued_by = task.issued_by,
  }
end

--- Build a compact deterministic JSON-safe summary of a bot.
function bots.get_summary(bot)
  local entity = bot.entity
  local is_valid = entity ~= nil and entity.valid
  local pos = nil
  local health = nil
  local vehicle = nil
  local crafting_queue_size = 0
  local walking = false

  if is_valid then
    pos = state.round_pos(entity.position)
    health = state.round2(entity.health)
    vehicle = bots.get_vehicle_info(entity)
    crafting_queue_size = entity.crafting_queue_size
    walking = entity.walking_state.walking
  end

  return {
    bot_id = bot.id,
    name = bot.name,
    role = bot.role,
    mode = bot.mode,
    valid = is_valid,
    surface = bot.surface_name,
    force = bot.force_name,
    unit_number = bot.unit_number,
    position = pos,
    health = health,
    walking = walking,
    vehicle = vehicle,
    active_task = project_task(bot.active_task),
    last_task_result = bot.last_task_result,
    task_queue_length = #(bot.task_queue or {}),
    build_queue_length = #(bot.build_queue or {}),
    crafting_queue_size = crafting_queue_size,
    last_order_by = bot.last_order_by,
    combat = combat.get_combat_info(bot),
  }
end

--- Spawn a named character bot in storage.
function bots.spawn(params)
  if type(params) ~= "table" then
    return { ok = false, error = "invalid_params" }
  end

  local raw_name = params.name
  if type(raw_name) ~= "string" then
    return { ok = false, error = "missing_name" }
  end
  local trimmed_name = raw_name:match("^%s*(.-)%s*$")
  local bot_id = state.normalize_id(trimmed_name)
  if not bot_id then
    return { ok = false, error = "invalid_name" }
  end

  local existing = storage.bots[bot_id]
  if existing and existing.entity and existing.entity.valid then
    return { ok = false, error = "bot_already_exists", bot_id = bot_id }
  end
  if existing and existing.label and existing.label.valid then
    existing.label.destroy()
  end

  local mode = params.mode or "autonomous"
  if not state.VALID_MODES[mode] then
    return { ok = false, error = "invalid_mode", mode = tostring(mode) }
  end

  local surface_name = params.surface or "nauvis"
  local surface = game.surfaces[surface_name]
  if not (surface and surface.valid) then
    return { ok = false, error = "invalid_surface", surface = tostring(surface_name) }
  end

  local force_name = params.force or "player"
  local force = game.forces[force_name]
  if not (force and force.valid) then
    return { ok = false, error = "invalid_force", force = tostring(force_name) }
  end

  local spawn_pos = bots.find_spawn_position(surface, params.position)
  if not spawn_pos then
    return { ok = false, error = "no_spawn_position" }
  end

  local entity = surface.create_entity({
    name = "character",
    position = spawn_pos,
    force = force,
  })
  if not (entity and entity.valid) then
    return { ok = false, error = "spawn_failed" }
  end

  local label_obj = rendering.draw_text({
    text = trimmed_name,
    surface = surface,
    target = { type = "entity", entity = entity, offset = { 0, -2.2 } },
    color = { r = 0.4, g = 0.9, b = 1.0 },
    alignment = "center",
    scale = 1.2,
  })

  local reg_num = script.register_on_object_destroyed(entity)
  storage.object_registrations[reg_num] = bot_id

  local bot = {
    id = bot_id,
    name = trimmed_name,
    role = type(params.role) == "string" and params.role ~= "" and params.role or "general",
    force_name = force.name,
    surface_name = surface.name,
    entity = entity,
    unit_number = entity.unit_number,
    label = label_obj,
    mode = mode,
    active_task = nil,
    last_task_result = nil,
    task_queue = {},
    nav = nil,
    build_queue = {},
    last_order_by = nil,
    combat = combat.new_state(),
  }

  storage.bots[bot_id] = bot
  state.rebuild_bot_order()

  return {
    ok = true,
    bot_id = bot_id,
    bot = bots.get_summary(bot),
  }
end

--- List all known bots in deterministic sorted order.
function bots.list_bots()
  local list = {}
  for _, bot_id in ipairs(storage.bot_order) do
    local bot = storage.bots[bot_id]
    if bot then
      list[#list + 1] = bots.get_summary(bot)
    end
  end
  return {
    ok = true,
    tick = game.tick,
    bots = list,
  }
end

--- Return full state for one bot, including inventory and recent chat.
function bots.get_state(params)
  if type(params) ~= "table" then
    return { ok = false, error = "invalid_params" }
  end
  local bot_id = state.normalize_id(params.bot_id or params.name)
  if not bot_id then
    return { ok = false, error = "missing_bot_id" }
  end
  local bot = storage.bots[bot_id]
  if not bot then
    return { ok = false, error = "bot_not_found", bot_id = bot_id }
  end

  local summary = bots.get_summary(bot)
  summary.ok = true
  summary.tick = game.tick
  summary.inventory = state.serialize_inventory(bot.entity)
  summary.recent_chat = chat.poll(params.chat_since_id or 0, bot_id, false).messages
  return summary
end

--- Set a bot's operational mode ("autonomous", "manual", or "stopped").
function bots.set_mode(params)
  if type(params) ~= "table" then
    return { ok = false, error = "invalid_params" }
  end
  local bot_id = state.normalize_id(params.bot_id or params.name)
  if not bot_id then
    return { ok = false, error = "missing_bot_id" }
  end
  local bot = storage.bots[bot_id]
  if not bot then
    return { ok = false, error = "bot_not_found", bot_id = bot_id }
  end
  local mode = params.mode
  if not state.VALID_MODES[mode] then
    return { ok = false, error = "invalid_mode", mode = tostring(mode) }
  end

  if mode == "stopped" then
    bots.cancel_runtime_actions(bot)
  end
  bot.mode = mode

  return {
    ok = true,
    bot_id = bot_id,
    mode = bot.mode,
    tick = game.tick,
  }
end

--- Immediately stop one bot (or all bots if bot_id omitted / "all").
function bots.stop(params)
  local p = type(params) == "table" and params or {}
  local raw_id = p.bot_id or p.name
  if raw_id == nil or raw_id == "" or state.normalize_id(raw_id) == "all" then
    local stopped_ids = {}
    for _, bot_id in ipairs(storage.bot_order) do
      local bot = storage.bots[bot_id]
      if bot then
        bots.cancel_runtime_actions(bot)
        bot.mode = "stopped"
        stopped_ids[#stopped_ids + 1] = bot_id
      end
    end
    return {
      ok = true,
      stopped = stopped_ids,
      tick = game.tick,
    }
  end

  local bot_id = state.normalize_id(raw_id)
  local bot = storage.bots[bot_id]
  if not bot then
    return { ok = false, error = "bot_not_found", bot_id = bot_id }
  end

  bots.cancel_runtime_actions(bot)
  bot.mode = "stopped"

  return {
    ok = true,
    bot_id = bot_id,
    mode = bot.mode,
    tick = game.tick,
  }
end

--- Handle defines.events.on_object_destroyed for bot character entities.
function bots.on_object_destroyed(event)
  local reg_num = event.registration_number
  local bot_id = storage.object_registrations[reg_num]
  if not bot_id then
    return
  end
  storage.object_registrations[reg_num] = nil

  local bot = storage.bots[bot_id]
  if not bot then
    return
  end

  if bot.label and bot.label.valid then
    bot.label.destroy()
  end
  bot.label = nil
  bot.entity = nil
  bot.unit_number = nil
  bots.cancel_runtime_actions(bot)
  bot.mode = "stopped"
end

--- Handle defines.events.on_player_left_game cleanly.
function bots.on_player_left_game(event)
  local left_index = event.player_index
  if not left_index then
    return
  end
  for _, bot_id in ipairs(storage.bot_order) do
    local bot = storage.bots[bot_id]
    if bot and bot.active_task
      and (bot.active_task.type == "follow_player" or bot.active_task.type == "guard_player")
      and bot.active_task.state and bot.active_task.state.target_player_index == left_index
    then
      local canceled_type = bot.active_task.type
      if bot.active_task.state.auto_boarded and bot.entity and bot.entity.valid and bot.entity.vehicle then
        vehicles.exit_now(bot)
      end
      bots.cancel_runtime_actions(bot)
      bot.last_task_result = {
        type = canceled_type,
        status = "cancelled",
        reason = "player_disconnected",
        tick = game.tick,
      }
    end
  end
end

--- Lookup a bot record by bot_id/name parameter table.
function bots.resolve_from_params(params)
  if type(params) ~= "table" then
    return nil, { ok = false, error = "invalid_params" }
  end
  local bot_id = state.normalize_id(params.bot_id or params.name)
  if not bot_id then
    return nil, { ok = false, error = "missing_bot_id" }
  end
  local bot = storage.bots[bot_id]
  if not bot then
    return nil, { ok = false, error = "bot_not_found", bot_id = bot_id }
  end
  return bot, nil
end

return bots
