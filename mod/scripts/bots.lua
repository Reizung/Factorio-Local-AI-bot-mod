-- Bot lifecycle, multiplayer-safe entity tracking, mode control, and state queries.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local chat = require("scripts.chat")
local movement = require("scripts.movement")
local vehicles = require("scripts.vehicles")
local combat = require("scripts.combat")
local coord = require("scripts.coord")
local visuals = require("scripts.visuals")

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

local function dist2(a, b)
  local dx = (a.x or 0) - (b.x or 0)
  local dy = (a.y or 0) - (b.y or 0)
  return dx * dx + dy * dy
end

local function is_valid_corpse(corpse)
  return type(corpse) == "table" and corpse.entity ~= nil and corpse.entity.valid == true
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
  local free_slots = nil
  local total_slots = nil

  if is_valid then
    pos = state.round_pos(entity.position)
    health = state.round2(entity.health)
    vehicle = bots.get_vehicle_info(entity)
    crafting_queue_size = entity.crafting_queue_size
    walking = entity.walking_state.walking
    local main_inv = entity.get_main_inventory()
    if main_inv and main_inv.valid then
      total_slots = #main_inv
      free_slots = main_inv.count_empty_stacks(false, false)
    end
  end

  local has_corpse = is_valid_corpse(bot.corpse)

  return {
    bot_id = bot.id,
    name = bot.name,
    role = bot.role,
    mode = bot.mode,
    color = visuals.get_bot_color(bot),
    valid = is_valid,
    pending_respawn = (bot.pending_respawn == true),
    has_corpse = has_corpse,
    corpse_position = has_corpse and state.round_pos(bot.corpse.entity.position) or (bot.corpse and bot.corpse.position) or nil,
    inventory_free_slots = free_slots,
    inventory_total_slots = total_slots,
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
    status_text = (visuals.format_status(bot)),
    plan_summary = bot.plan_summary,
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
  if existing then
    visuals.destroy_bot(existing)
    if existing.corpse and existing.corpse.map_tag and existing.corpse.map_tag.valid then
      existing.corpse.map_tag.destroy()
    end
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

  local role = type(params.role) == "string" and params.role ~= "" and params.role or "general"
  local color = visuals.resolve_color(role, params.color)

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
  entity.color = color

  local reg_num = script.register_on_object_destroyed(entity)
  storage.object_registrations[reg_num] = bot_id

  local bot = {
    id = bot_id,
    name = trimmed_name,
    role = role,
    color = color,
    force_name = force.name,
    surface_name = surface.name,
    entity = entity,
    unit_number = entity.unit_number,
    reg_num = reg_num,
    auto_respawn = (params.auto_respawn ~= false),
    respawn_delay_ticks = math.max(tonumber(params.respawn_delay_ticks) or 180, 15),
    pending_respawn = false,
    respawn_tick = nil,
    respawn_mode = nil,
    corpse = nil,
    label = nil,
    status_label = nil,
    map_tag = nil,
    last_label_text = nil,
    last_label_color_key = nil,
    last_status_text = nil,
    last_status_color_key = nil,
    bridge_status = nil,
    bridge_status_kind = nil,
    bridge_status_expires_tick = nil,
    plan_summary = nil,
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
  visuals.attach_bot(bot)
  visuals.update_bot(bot)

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
  visuals.update_bot(bot)

  return {
    ok = true,
    bot_id = bot_id,
    mode = bot.mode,
    tick = game.tick,
  }
end

--- Update transient overhead bridge status (e.g. "Thinking...") and optional plan summary.
function bots.set_status(params)
  local bot, err = bots.resolve_from_params(params)
  if not bot then
    return err
  end
  local p = type(params) == "table" and params or {}

  if p.status ~= nil then
    local raw = tostring(p.status):match("^%s*(.-)%s*$")
    if raw == "" then
      bot.bridge_status = nil
      bot.bridge_status_kind = nil
      bot.bridge_status_expires_tick = nil
    else
      local ttl = math.max(tonumber(p.ttl_ticks) or 1800, 60)
      bot.bridge_status = raw:sub(1, 64)
      bot.bridge_status_kind = (type(p.kind) == "string" and p.kind ~= "") and p.kind or "thinking"
      bot.bridge_status_expires_tick = game.tick + ttl
    end
  end

  if p.plan ~= nil then
    local plan_str = tostring(p.plan):match("^%s*(.-)%s*$")
    if plan_str == "" then
      bot.plan_summary = nil
    else
      bot.plan_summary = plan_str:sub(1, 96)
    end
  end

  visuals.update_bot(bot)

  return {
    ok = true,
    bot_id = bot.id,
    status_text = (visuals.format_status(bot)),
    plan_summary = bot.plan_summary,
    tick = game.tick,
  }
end

--- Change a bot's character color at runtime (or reset to role default when color is nil/"default").
function bots.set_color(params)
  local bot, err = bots.resolve_from_params(params)
  if not bot then
    return err
  end
  local p = type(params) == "table" and params or {}
  local raw = p.color
  if type(raw) == "string" and string.lower(raw) == "default" then
    raw = nil
  end
  local col = visuals.resolve_color(bot.role, raw)
  bot.color = col
  if bot.entity and bot.entity.valid then
    bot.entity.color = col
  end
  visuals.update_bot(bot)

  return {
    ok = true,
    bot_id = bot.id,
    color = col,
    tick = game.tick,
  }
end

local function resolve_respawn_base_pos(surface_name, explicit_pos)
  if type(explicit_pos) == "table" and (type(explicit_pos.x) == "number" or type(explicit_pos[1]) == "number") then
    return explicit_pos
  end
  if type(storage.landmarks) == "table" then
    for _, key in ipairs({ "base", "spawn", "hub" }) do
      local lm = storage.landmarks[key]
      if lm and lm.position and (not surface_name or lm.surface == surface_name) then
        return { x = lm.position.x, y = lm.position.y }
      end
    end
  end
  return nil
end

--- Respawn an inactive/dead companion bot at base/player spawn preserving its name, role, color, and corpse reference.
function bots.respawn(params)
  local bot, err = bots.resolve_from_params(params)
  if not bot then
    return err
  end
  local p = type(params) == "table" and params or {}
  if bot.entity and bot.entity.valid then
    return { ok = false, error = "bot_already_alive", bot_id = bot.id }
  end

  local surface = game.surfaces[bot.surface_name or "nauvis"]
  if not (surface and surface.valid) then
    return { ok = false, error = "invalid_surface" }
  end
  local force = game.forces[bot.force_name or "player"]
  if not (force and force.valid) then
    return { ok = false, error = "invalid_force" }
  end

  local base_pos = resolve_respawn_base_pos(surface.name, p.position)
  local spawn_pos = bots.find_spawn_position(surface, base_pos)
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

  local col = visuals.get_bot_color(bot)
  bot.color = col
  entity.color = col

  local reg_num = script.register_on_object_destroyed(entity)
  storage.object_registrations[reg_num] = bot.id

  local target_mode = p.mode or bot.respawn_mode or "autonomous"
  if not state.VALID_MODES[target_mode] then
    target_mode = "autonomous"
  end

  bot.entity = entity
  bot.unit_number = entity.unit_number
  bot.reg_num = reg_num
  bot.dead_unit_number = nil
  bot.mode = target_mode
  bot.pending_respawn = false
  bot.respawn_tick = nil
  bot.respawn_mode = nil
  if not bot.combat then
    bot.combat = combat.new_state()
  end

  visuals.attach_bot(bot)
  visuals.update_bot(bot)

  local has_corpse = is_valid_corpse(bot.corpse)
  return {
    ok = true,
    bot_id = bot.id,
    has_corpse = has_corpse,
    corpse_position = has_corpse and state.round_pos(bot.corpse.entity.position) or nil,
    bot = bots.get_summary(bot),
    tick = game.tick,
  }
end

--- Check and respawn any dead bots whose auto_respawn timer elapsed; returns list of {bot, has_corpse}.
function bots.check_pending_respawns()
  local respawned = {}
  for _, bot_id in ipairs(storage.bot_order) do
    local bot = storage.bots[bot_id]
    if bot and bot.pending_respawn == true and game.tick >= (bot.respawn_tick or 0) then
      local res = bots.respawn({ bot_id = bot_id })
      if res.ok then
        game.print(string.format(
          "[%s]: Respawned%s",
          bot.name,
          res.has_corpse and " and heading out to recover my gear!" or " and ready for orders!"
        ))
        respawned[#respawned + 1] = {
          bot = bot,
          has_corpse = (res.has_corpse == true),
        }
      end
    end
  end
  return respawned
end

--- Handle defines.events.on_entity_died for companion characters (corpse preservation & optional auto-respawn).
function bots.on_entity_died(event)
  local ent = event and event.entity
  if not (ent and ent.valid and ent.type == "character") then
    return
  end

  local bot = nil
  for _, bot_id in ipairs(storage.bot_order) do
    local candidate = storage.bots[bot_id]
    if candidate and (candidate.entity == ent or (ent.unit_number and candidate.unit_number == ent.unit_number)) then
      bot = candidate
      break
    end
  end
  if not bot then
    return
  end

  local inv_ids = {
    defines.inventory.character_main,
    defines.inventory.character_guns,
    defines.inventory.character_ammo,
    defines.inventory.character_armor,
    defines.inventory.character_trash,
  }
  local total_stacks = 0
  for _, inv_id in ipairs(inv_ids) do
    if inv_id ~= nil then
      local inv = ent.get_inventory(inv_id)
      if inv and inv.valid then
        for i = 1, #inv do
          local st = inv[i]
          if st and st.valid_for_read then
            total_stacks = total_stacks + 1
          end
        end
      end
    end
  end

  if bot.corpse and bot.corpse.map_tag and bot.corpse.map_tag.valid then
    bot.corpse.map_tag.destroy()
  end
  bot.corpse = nil

  if total_stacks > 0 then
    local corpse = ent.surface.create_entity({
      name = "character-corpse",
      position = ent.position,
      force = ent.force,
      inventory_size = math.max(10, total_stacks + 10),
      color = visuals.get_bot_color(bot),
    })
    if corpse and corpse.valid then
      corpse.character_corpse_tick_of_death = event.tick or game.tick
      local corpse_inv = corpse.get_inventory(defines.inventory.character_corpse)
      if corpse_inv and corpse_inv.valid then
        local dst = 1
        for _, inv_id in ipairs(inv_ids) do
          if inv_id ~= nil then
            local inv = ent.get_inventory(inv_id)
            if inv and inv.valid then
              for i = 1, #inv do
                local st = inv[i]
                if st and st.valid_for_read and dst <= #corpse_inv then
                  local ok_cp = pcall(function()
                    corpse_inv[dst].set_stack(st)
                  end)
                  if ok_cp then
                    st.clear()
                    dst = dst + 1
                  end
                end
              end
            end
          end
        end
      end

      local tag = nil
      local chunk_pos = { x = math.floor(ent.position.x / 32), y = math.floor(ent.position.y / 32) }
      if ent.force and ent.force.valid and ent.force.is_chunk_charted(ent.surface, chunk_pos) then
        local ok_tag, created_tag = pcall(ent.force.add_chart_tag, ent.force, ent.surface, {
          position = ent.position,
          text = string.format("[Corpse] %s", bot.name),
        })
        if ok_tag and created_tag and created_tag.valid then
          tag = created_tag
        end
      end

      bot.corpse = {
        entity = corpse,
        position = state.round_pos(ent.position),
        surface_name = ent.surface.name,
        tick = event.tick or game.tick,
        map_tag = tag,
      }
    end
  end

  local prev_mode = (bot.mode ~= "stopped") and bot.mode or "autonomous"
  if bot.reg_num ~= nil then
    storage.object_registrations[bot.reg_num] = nil
    bot.reg_num = nil
  end
  bot.dead_unit_number = ent.unit_number
  bots.cancel_runtime_actions(bot)
  visuals.destroy_bot(bot)
  bot.entity = nil
  bot.unit_number = nil

  if bot.auto_respawn ~= false then
    bot.pending_respawn = true
    bot.respawn_tick = (event.tick or game.tick) + (bot.respawn_delay_ticks or 180)
    bot.respawn_mode = prev_mode
    bot.mode = "stopped"
    game.print(string.format("[%s]: I went down at (%.0f, %.0f)! Respawning shortly...", bot.name, ent.position.x, ent.position.y))
  else
    bot.pending_respawn = false
    bot.respawn_tick = nil
    bot.respawn_mode = nil
    bot.mode = "stopped"
    game.print(string.format("[%s]: I went down at (%.0f, %.0f)!", bot.name, ent.position.x, ent.position.y))
  end
end

--- Capture the engine-created character-corpse for a companion that just died.
function bots.on_post_entity_died(event)
  if not event or event.unit_number == nil then
    return
  end
  local bot = nil
  for _, bot_id in ipairs(storage.bot_order) do
    local candidate = storage.bots[bot_id]
    if candidate and candidate.dead_unit_number == event.unit_number then
      bot = candidate
      break
    end
  end
  if not bot then
    return
  end
  bot.dead_unit_number = nil

  local corpse = nil
  if type(event.corpses) == "table" then
    for _, c in ipairs(event.corpses) do
      if c and c.valid and c.type == "character-corpse" then
        corpse = c
        break
      end
    end
  end

  if corpse and corpse.valid and not is_valid_corpse(bot.corpse) then
    corpse.color = visuals.get_bot_color(bot)
    local tag = nil
    local surface = corpse.surface
    local force = game.forces[bot.force_name or "player"]
    local cpos = corpse.position
    local chunk_pos = { x = math.floor(cpos.x / 32), y = math.floor(cpos.y / 32) }
    if force and force.valid and force.is_chunk_charted(surface, chunk_pos) then
      local ok_tag, created_tag = pcall(force.add_chart_tag, force, surface, {
        position = cpos,
        text = string.format("[Corpse] %s", bot.name),
      })
      if ok_tag and created_tag and created_tag.valid then
        tag = created_tag
      end
    end
    bot.corpse = {
      entity = corpse,
      position = state.round_pos(cpos),
      surface_name = surface.name,
      tick = event.tick or game.tick,
      map_tag = tag,
    }
  end
end

--- Despawn and remove a companion bot cleanly from storage and the world.
function bots.despawn(params)
  local bot, err = bots.resolve_from_params(params)
  if not bot then
    return err
  end
  local p = type(params) == "table" and params or {}
  local bot_id = bot.id

  bots.cancel_runtime_actions(bot)
  coord.release_zone(bot_id)
  visuals.destroy_bot(bot)
  if bot.corpse and bot.corpse.map_tag and bot.corpse.map_tag.valid then
    bot.corpse.map_tag.destroy()
  end
  bot.corpse = nil

  if bot.entity and bot.entity.valid then
    local entity = bot.entity
    if p.return_to_player_index ~= nil then
      local player = game.get_player(tonumber(p.return_to_player_index) or -1)
      local main_inv = entity.get_main_inventory()
      if player and player.valid and main_inv and main_inv.valid then
        for _, stack in ipairs(main_inv.get_contents()) do
          local name = stack.name
          local count = stack.count or 0
          if name and count > 0 then
            local inserted = player.insert({ name = name, count = count })
            local rem = count - inserted
            if rem > 0 then
              entity.surface.spill_item_stack({
                position = entity.position,
                stack = { name = name, count = rem },
                enable_looted = false,
                force = entity.force,
                allow_belts = false,
              })
            end
          end
        end
      end
    end
    entity.destroy()
  end

  for reg_num, owner_id in pairs(storage.object_registrations) do
    if owner_id == bot_id then
      storage.object_registrations[reg_num] = nil
    end
  end

  storage.bots[bot_id] = nil
  state.rebuild_bot_order()

  return {
    ok = true,
    bot_id = bot_id,
    despawned = true,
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
        visuals.update_bot(bot)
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
  visuals.update_bot(bot)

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
  if not bot or bot.pending_respawn == true or bot.entity == nil then
    return
  end
  if bot.reg_num ~= nil and bot.reg_num ~= reg_num then
    return
  end

  visuals.destroy_bot(bot)
  bot.entity = nil
  bot.unit_number = nil
  bot.reg_num = nil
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
