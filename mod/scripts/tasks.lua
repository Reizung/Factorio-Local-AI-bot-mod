-- Deterministic task queue and per-tick skill execution for AI bots.
-- Strictly NO mutable file-local state in this module; all state lives in `storage`.

local movement = require("scripts.movement")
local vehicles = require("scripts.vehicles")
local state = require("scripts.state")
local modules = require("scripts.modules")
local chat = require("scripts.chat")
local combat = require("scripts.combat")
local supply = require("scripts.supply")
local planner = require("scripts.planner")
local coord = require("scripts.coord")
local landmarks = require("scripts.landmarks")
local routing = require("scripts.routing")
local maintenance = require("scripts.maintenance")
local research = require("scripts.research")

local tasks = {}

local ROUTE_PLANNERS = {
  connect_belts = routing.plan_belts,
  extend_power = routing.plan_power,
  connect_pipes = routing.plan_pipes,
}

local RESOURCE_SEARCH_RADII = { 16, 48, 128 }
local MAX_MINE_EXCLUDES = 6
local TRANSFER_TARGET_TYPES = {
  "assembling-machine",
  "boiler",
  "car",
  "cargo-wagon",
  "character",
  "container",
  "furnace",
  "lab",
  "logistic-container",
  "mining-drill",
}

local function parse_direction(raw_dir)
  if raw_dir == nil then
    return defines.direction.north
  end
  if type(raw_dir) == "string" then
    local key = string.lower(raw_dir:match("^%s*(.-)%s*$"))
    return defines.direction[key]
  end
  if type(raw_dir) == "number" then
    for _, val in pairs(defines.direction) do
      if val == raw_dir then
        return raw_dir
      end
    end
  end
  return nil
end

local function parse_position(params)
  if type(params) ~= "table" then
    return nil
  end
  if type(params.x) == "number" and type(params.y) == "number" then
    return { x = params.x, y = params.y }
  end
  if type(params.position) == "table" then
    local x = params.position.x or params.position[1]
    local y = params.position.y or params.position[2]
    if type(x) == "number" and type(y) == "number" then
      return { x = x, y = y }
    end
  end
  return nil
end

local function pos_key(pos)
  return string.format("%.2f,%.2f", pos.x, pos.y)
end

local function is_rock_entity(entity)
  if not (entity and entity.valid) then
    return false
  end
  local mp = entity.prototype.mineable_properties
  if not (mp and mp.minable and mp.products) then
    return false
  end
  for _, prod in ipairs(mp.products) do
    if prod.name == "stone" or prod.name == "coal" then
      return true
    end
  end
  return false
end

local function find_nearest_resource(surface, pos, resource_name, excluded)
  local norm = string.lower(resource_name)
  local filter_base
  if norm == "wood" or norm == "tree" then
    filter_base = { type = "tree" }
  elseif norm == "rock" then
    filter_base = { type = "simple-entity" }
  else
    filter_base = { name = resource_name }
  end

  for _, radius in ipairs(RESOURCE_SEARCH_RADII) do
    local filter = {
      position = pos,
      radius = radius,
      name = filter_base.name,
      type = filter_base.type,
    }
    local entities = surface.find_entities_filtered(filter)
    local best = nil
    local best_d2 = math.huge

    for _, ent in ipairs(entities) do
      if ent.valid then
        local ok_kind = true
        if norm == "rock" then
          ok_kind = is_rock_entity(ent)
        elseif ent.type == "resource" and ent.amount <= 0 then
          ok_kind = false
        end
        if ok_kind then
          local key = pos_key(ent.position)
          if not (excluded and excluded[key]) then
            local dx = ent.position.x - pos.x
            local dy = ent.position.y - pos.y
            local d2 = dx * dx + dy * dy
            if d2 < best_d2 then
              best = ent
              best_d2 = d2
            elseif d2 == best_d2 and best then
              if ent.position.x < best.position.x
                or (ent.position.x == best.position.x and ent.position.y < best.position.y)
                or (ent.position.x == best.position.x and ent.position.y == best.position.y
                  and (ent.unit_number or 0) < (best.unit_number or 0))
              then
                best = ent
              end
            end
          end
        end
      end
    end

    if best then
      return best
    end
  end

  return nil
end

local function cancel_active_work(bot)
  movement.clear(bot)
  combat.stop_shooting(bot)
  coord.release_bot_claims(bot.id)
  if bot.entity and bot.entity.valid then
    bot.entity.mining_state = { mining = false }
    while bot.entity.crafting_queue_size > 0 do
      local item = bot.entity.crafting_queue[1]
      if not item then
        break
      end
      bot.entity.cancel_crafting({ index = 1, count = item.count })
    end
  end
end

local function finish_task(bot, status, reason, details)
  local task = bot.active_task
  cancel_active_work(bot)
  bot.last_task_result = {
    task_id = task and task.id or nil,
    type = task and task.type or nil,
    status = status,
    reason = reason,
    tick = game.tick,
    details = details,
  }
  bot.active_task = nil
end

local function get_primary_product(entity)
  if not (entity and entity.valid) then
    return nil
  end
  local mp = entity.prototype.mineable_properties
  if mp and mp.products and mp.products[1] then
    return mp.products[1].name
  end
  return nil
end

-- Per-tick handlers ---------------------------------------------------------

local function tick_move_to(bot, task)
  local st, reason = movement.step(bot, task.params.goal, task.params.radius)
  if st == "arrived" then
    finish_task(bot, "completed", nil, { position = state.round_pos(bot.entity.position) })
  elseif st == "failed" or st == "in_vehicle" then
    finish_task(bot, "failed", reason)
  end
end

local function step_follow_player_movement(bot, task, player, desired_distance)
  local pv = player.vehicle
  if pv and pv.valid then
    if bot.entity.vehicle == pv then
      movement.clear(bot)
      return "riding"
    end
    if bot.entity.vehicle and bot.entity.vehicle.valid and bot.entity.vehicle ~= pv then
      vehicles.exit_now(bot)
      task.state.auto_boarded = false
    end
    if vehicles.has_passenger_seat(pv) and pv.get_passenger() == nil then
      if vehicles.is_in_enter_range(bot.entity, pv) then
        movement.clear(bot)
        local ok_board = vehicles.board_now(bot, pv, "passenger")
        if ok_board then
          task.state.auto_boarded = true
        end
      else
        movement.step(bot, pv.position, 2.2)
      end
      return "boarding"
    end
    -- Vehicle has no free passenger seat; follow on foot if far enough.
    if movement.dist(bot.entity.position, pv.position) > desired_distance then
      movement.step(bot, pv.position, math.max(desired_distance - 0.5, 1.5))
    else
      movement.clear(bot)
    end
    return "foot"
  end

  -- Player is on foot: exit vehicle automatically if riding.
  if bot.entity.vehicle and bot.entity.vehicle.valid then
    vehicles.exit_now(bot)
    task.state.auto_boarded = false
    return "exited"
  end

  local target_pos = (player.character and player.character.valid) and player.character.position or player.position
  if movement.dist(bot.entity.position, target_pos) > desired_distance then
    movement.step(bot, target_pos, math.max(desired_distance - 0.5, 1.5))
  else
    movement.clear(bot)
  end
  return "foot"
end

local function tick_follow_player(bot, task)
  local player = game.get_player(task.state.target_player_index)
  if not (player and player.valid and player.connected) then
    if task.state.auto_boarded and bot.entity.vehicle and bot.entity.vehicle.valid then
      vehicles.exit_now(bot)
    end
    finish_task(bot, "cancelled", "player_disconnected")
    return
  end

  if player.surface.name ~= bot.entity.surface.name then
    movement.clear(bot)
    return
  end

  step_follow_player_movement(bot, task, player, task.params.distance)
end

local function tick_enter_vehicle(bot, task)
  local v = task.state.vehicle
  if not (v and v.valid) then
    finish_task(bot, "failed", "vehicle_invalid")
    return
  end
  if v.surface.name ~= bot.entity.surface.name then
    finish_task(bot, "failed", "different_surface")
    return
  end
  if bot.entity.vehicle == v then
    finish_task(bot, "completed", nil, {
      seat = task.state.seat,
      vehicle_unit_number = v.unit_number,
    })
    return
  end

  local seat, err = vehicles.resolve_seat(bot.entity, v, task.params.requested_seat, task.state.targeted_player)
  if not seat then
    finish_task(bot, "failed", err)
    return
  end
  task.state.seat = seat

  if vehicles.is_in_enter_range(bot.entity, v) then
    movement.clear(bot)
    local ok_board, board_err = vehicles.board_now(bot, v, seat)
    if ok_board then
      finish_task(bot, "completed", nil, {
        seat = seat,
        vehicle_unit_number = v.unit_number,
      })
    else
      finish_task(bot, "failed", board_err)
    end
    return
  end

  local st, reason = movement.step(bot, v.position, 2.2)
  if st == "failed" then
    finish_task(bot, "failed", reason)
  end
end

local function tick_exit_vehicle(bot, _task)
  local ok_exit, info_or_err = vehicles.exit_now(bot)
  if ok_exit then
    finish_task(bot, "completed", nil, info_or_err)
  else
    finish_task(bot, "failed", info_or_err)
  end
end

local MAX_SUPPLY_STEPS = 40

local function tick_mine_resource(bot, task, finish_fn)
  local done_fn = finish_fn or finish_task
  if bot.entity.vehicle ~= nil then
    done_fn(bot, "failed", "bot_in_vehicle")
    return
  end

  -- Update mined count BEFORE checking target validity so depleting the last unit still counts.
  if task.state.expected_item then
    local cur = bot.entity.get_item_count(task.state.expected_item)
    if task.state.last_item_count ~= nil and cur > task.state.last_item_count then
      task.state.mined_count = task.state.mined_count + (cur - task.state.last_item_count)
    end
    task.state.last_item_count = cur
  end

  if task.state.mined_count >= task.params.count then
    bot.entity.mining_state = { mining = false }
    done_fn(bot, "completed", nil, {
      mined = task.state.mined_count,
      item = task.state.expected_item,
    })
    return
  end

  local target = task.state.target_entity
  if not (target and target.valid and (target.type ~= "resource" or target.amount > 0)) then
    bot.entity.mining_state = { mining = false }
    target = find_nearest_resource(
      bot.entity.surface,
      bot.entity.position,
      task.params.resource_name,
      task.state.excluded
    )
    if not target then
      done_fn(bot, "failed", "resource_not_found", { mined = task.state.mined_count })
      return
    end
    task.state.target_entity = target
    local item_name = get_primary_product(target)
    if item_name and item_name ~= task.state.expected_item then
      task.state.expected_item = item_name
      task.state.last_item_count = bot.entity.get_item_count(item_name)
    end
  end

  local dist = movement.dist(bot.entity.position, target.position)
  if dist > 2.3 then
    bot.entity.mining_state = { mining = false }
    local st, reason = movement.step(bot, target.position, 1.9)
    if st == "failed" then
      task.state.excluded = task.state.excluded or {}
      task.state.excluded[pos_key(target.position)] = true
      task.state.exclude_count = (task.state.exclude_count or 0) + 1
      task.state.target_entity = nil
      if task.state.exclude_count >= MAX_MINE_EXCLUDES then
        done_fn(bot, "failed", reason or "resource_unreachable", { mined = task.state.mined_count })
      end
    end
    return
  end

  movement.clear(bot)
  bot.entity.update_selected_entity(target.position)
  bot.entity.mining_state = { mining = true, position = target.position }
end

local function tick_craft_item(bot, task, finish_fn)
  local done_fn = finish_fn or finish_task
  local recipe_name = task.params.recipe_name
  local count = task.params.count

  if not task.state.started then
    local craftable = bot.entity.get_craftable_count(recipe_name)
    if craftable < count then
      done_fn(bot, "failed", "missing_ingredients", {
        recipe = recipe_name,
        craftable = craftable,
        requested = count,
      })
      return
    end
    local started = bot.entity.begin_crafting({
      count = count,
      recipe = recipe_name,
      silent = true,
    })
    if started <= 0 then
      done_fn(bot, "failed", "craft_failed", { recipe = recipe_name })
      return
    end
    task.state.started = true
    task.state.started_count = started
    return
  end

  if bot.entity.crafting_queue_size == 0 then
    done_fn(bot, "completed", nil, {
      recipe = recipe_name,
      count = task.state.started_count,
    })
  end
end

local function tick_place_entity(bot, task)
  if bot.entity.vehicle ~= nil then
    finish_task(bot, "failed", "bot_in_vehicle")
    return
  end

  local target_pos = task.params.position
  local d = movement.dist(bot.entity.position, target_pos)
  if d > 6.0 then
    local st, reason = movement.step(bot, target_pos, 5.5)
    if st == "failed" then
      finish_task(bot, "failed", reason)
    end
    return
  end

  movement.clear(bot)
  local item_name = task.params.item_name
  if bot.entity.get_item_count(item_name) < 1 then
    finish_task(bot, "failed", "missing_item", { item = item_name })
    return
  end

  local surface = bot.entity.surface
  local ent_name = task.params.entity_name
  local dir = task.params.direction

  if not surface.can_place_entity({
    name = ent_name,
    position = target_pos,
    direction = dir,
    force = bot.entity.force,
  }) then
    finish_task(bot, "failed", "cannot_place_here")
    return
  end

  local create_args = {
    name = ent_name,
    position = target_pos,
    direction = dir,
    force = bot.entity.force,
    raise_built = true,
  }
  if task.params.recipe and prototypes.entity[ent_name].type == "assembling-machine" then
    create_args.recipe = task.params.recipe
  end

  local created = surface.create_entity(create_args)
  if not (created and created.valid) then
    finish_task(bot, "failed", "place_failed")
    return
  end

  bot.entity.remove_item({ name = item_name, count = 1 })
  finish_task(bot, "completed", nil, {
    entity_name = ent_name,
    unit_number = created.unit_number,
    position = state.round_pos(created.position),
  })
end

local function sort_obstacles(list)
  table.sort(list, function(a, b)
    if a.position.x ~= b.position.x then
      return a.position.x < b.position.x
    end
    if a.position.y ~= b.position.y then
      return a.position.y < b.position.y
    end
    return (a.unit_number or 0) < (b.unit_number or 0)
  end)
  return list
end

local function collect_module_obstacles(surface, bounds)
  local area = {
    { bounds.min_x - 2, bounds.min_y - 2 },
    { bounds.max_x + 2, bounds.max_y + 2 },
  }
  local candidates = surface.find_entities_filtered({
    area = area,
    type = { "tree", "simple-entity" },
  })
  local list = {}
  for _, ent in ipairs(candidates) do
    if ent.valid then
      local mp = ent.prototype.mineable_properties
      if mp and mp.minable then
        list[#list + 1] = ent
      end
    end
  end
  return sort_obstacles(list)
end

local function collect_narrow_obstacles(surface, entities)
  local seen = {}
  local list = {}
  for _, spec in ipairs(entities or {}) do
    local candidates = surface.find_entities_filtered({
      position = spec.position,
      radius = 1.2,
      type = { "tree", "simple-entity" },
    })
    for _, ent in ipairs(candidates) do
      if ent.valid then
        local mp = ent.prototype.mineable_properties
        if mp and mp.minable then
          local key = ent.unit_number or pos_key(ent.position)
          if not seen[key] then
            seen[key] = true
            list[#list + 1] = ent
          end
        end
      end
    end
  end
  return sort_obstacles(list)
end

local function validate_mine_resource(_bot, p)
  local rname = p.resource_name or p.resource
  if type(rname) ~= "string" or rname == "" then
    return nil, nil, { ok = false, error = "missing_resource_name" }
  end
  rname = rname:match("^%s*(.-)%s*$")
  local norm = string.lower(rname)
  if norm ~= "wood" and norm ~= "tree" and norm ~= "rock" then
    local proto = prototypes.entity[rname]
    if not proto then
      return nil, nil, { ok = false, error = "unknown_resource", resource = rname }
    end
    local mp = proto.mineable_properties
    if not (mp and mp.minable) then
      return nil, nil, { ok = false, error = "not_mineable", resource = rname }
    end
    if mp.required_fluid ~= nil then
      return nil, nil, { ok = false, error = "requires_fluid_cannot_hand_mine", resource = rname }
    end
  end
  local count = math.floor(tonumber(p.count) or 10)
  if count < 1 then
    return nil, nil, { ok = false, error = "invalid_count" }
  end
  return { resource_name = rname, count = count }, { mined_count = 0, excluded = {}, exclude_count = 0 }, nil
end

local function validate_craft_item(bot, p)
  local recipe_name = p.recipe_name or p.recipe or p.item
  if type(recipe_name) ~= "string" or recipe_name == "" then
    return nil, nil, { ok = false, error = "missing_recipe_name" }
  end
  local recipe = bot.entity.force.recipes[recipe_name]
  if not (recipe and recipe.valid and recipe.enabled) then
    return nil, nil, { ok = false, error = "unknown_or_disabled_recipe", recipe = recipe_name }
  end
  local count = math.floor(tonumber(p.count) or 1)
  if count < 1 then
    return nil, nil, { ok = false, error = "invalid_count" }
  end
  if not p.queue then
    local craftable = bot.entity.get_craftable_count(recipe_name)
    if craftable < count then
      return nil, nil, {
        ok = false,
        error = "missing_ingredients",
        recipe = recipe_name,
        craftable = craftable,
        requested = count,
      }
    end
  end
  return { recipe_name = recipe_name, count = count }, { started = false, started_count = 0 }, nil
end

local function init_build_module_world(bot, task)
  if task.state.initialized then
    return
  end
  task.state.initialized = true
  local surface = bot.entity.surface
  local force = bot.entity.force
  local plan = task.params.plan

  if plan.narrow_clear then
    task.state.obstacles = collect_narrow_obstacles(surface, plan.entities)
  else
    task.state.obstacles = collect_module_obstacles(surface, plan.bounds)
  end
  task.state.obstacle_idx = 1

  local queue = {}
  for _, spec in ipairs(plan.entities) do
    local ghost = surface.create_entity({
      name = "entity-ghost",
      inner_name = spec.name,
      position = spec.position,
      direction = spec.direction,
      force = force,
      create_build_effect_smoke = false,
    })
    if ghost and ghost.valid and spec.recipe then
      pcall(function()
        ghost.set_recipe(spec.recipe)
      end)
    end
    queue[#queue + 1] = {
      entity_name = spec.name,
      item_name = spec.item_name,
      position = { x = spec.position.x, y = spec.position.y },
      direction = spec.direction,
      recipe = spec.recipe,
      ghost = ghost,
      step_away_attempts = 0,
      built = false,
    }
  end
  bot.build_queue = queue
end

local function init_resume_ghosts_world(bot, task)
  if task.state.initialized then
    return
  end
  task.state.initialized = true
  local surface = bot.entity.surface
  local force = bot.entity.force
  local center = task.params.center or { x = bot.entity.position.x, y = bot.entity.position.y }
  task.state.origin = center

  local ghosts = surface.find_entities_filtered({
    name = "entity-ghost",
    position = center,
    radius = task.params.radius,
    force = force,
  })
  table.sort(ghosts, function(a, b)
    local ax, ay = a.position.x, a.position.y
    local bx, by = b.position.x, b.position.y
    local ad2 = (ax - center.x) ^ 2 + (ay - center.y) ^ 2
    local bd2 = (bx - center.x) ^ 2 + (by - center.y) ^ 2
    if ad2 ~= bd2 then return ad2 < bd2 end
    if ax ~= bx then return ax < bx end
    if ay ~= by then return ay < by end
    return (a.unit_number or 0) < (b.unit_number or 0)
  end)

  local bounds = { min_x = math.huge, min_y = math.huge, max_x = -math.huge, max_y = -math.huge }
  local queue = {}
  for _, g in ipairs(ghosts) do
    if g.valid and g.ghost_prototype and g.ghost_prototype.items_to_place_this
      and g.ghost_prototype.items_to_place_this[1]
    then
      local place_item = g.ghost_prototype.items_to_place_this[1].name
      local rec = nil
      if g.ghost_type == "assembling-machine" then
        local r = g.get_recipe()
        if r and r.valid then
          rec = r.name
        end
      end
      local gx, gy = g.position.x, g.position.y
      if gx < bounds.min_x then bounds.min_x = gx end
      if gy < bounds.min_y then bounds.min_y = gy end
      if gx > bounds.max_x then bounds.max_x = gx end
      if gy > bounds.max_y then bounds.max_y = gy end
      queue[#queue + 1] = {
        entity_name = g.ghost_name,
        item_name = place_item,
        position = { x = gx, y = gy },
        direction = g.direction,
        recipe = rec,
        ghost = g,
        step_away_attempts = 0,
        built = false,
      }
    end
  end

  if #queue > 0 then
    task.state.obstacles = collect_module_obstacles(surface, bounds)
  else
    task.state.obstacles = {}
  end
  task.state.obstacle_idx = 1
  bot.build_queue = queue
end

local function find_matching_ghost(surface, force, entry)
  local ghosts = surface.find_entities_filtered({
    name = "entity-ghost",
    position = entry.position,
    radius = 0.6,
    force = force,
  })
  for _, g in ipairs(ghosts) do
    if g.valid and g.ghost_name == entry.entity_name then
      return g
    end
  end
  return nil
end

local function format_missing_summary(missing_items)
  local parts = {}
  for _, item_name in ipairs(state.sorted_keys(missing_items)) do
    parts[#parts + 1] = string.format("%s x%d", item_name, missing_items[item_name])
  end
  return table.concat(parts, ", ")
end

local function create_supply_subtask(bot, step_spec)
  if not (step_spec and step_spec.action and step_spec.params) then
    return nil
  end
  local act = step_spec.action
  local tp, ts, err
  if act == "fetch_items" then
    tp, ts, err = supply.validate_fetch_items(bot, step_spec.params)
  elseif act == "smelt_items" then
    tp, ts, err = supply.validate_smelt_items(bot, step_spec.params)
  elseif act == "mine_resource" then
    tp, ts, err = validate_mine_resource(bot, step_spec.params)
  elseif act == "craft_item" then
    tp, ts, err = validate_craft_item(bot, step_spec.params)
  else
    return nil
  end
  if err then
    return nil
  end
  return {
    type = act,
    key = step_spec.key,
    params = tp,
    state = ts,
  }
end

local function step_supply_subtask(bot, task)
  local sub = task.state.sub_task
  if not sub then
    return
  end

  local function on_sub_finish(sub_bot, sub_status, _sub_reason, _sub_details)
    movement.clear(sub_bot)
    if sub_bot.entity and sub_bot.entity.valid then
      sub_bot.entity.mining_state = { mining = false }
    end
    task.state.sub_task = nil
    task.state.supply_steps = (task.state.supply_steps or 0) + 1
    if sub_status ~= "completed" and sub.key then
      task.state.supply_failed = task.state.supply_failed or {}
      task.state.supply_failed[sub.key] = true
    end
    task.state.build_idx = 1
    task.state.made_build_progress = false
    task.state.missing_items = {}
  end

  if sub.type == "fetch_items" then
    supply.tick_fetch_items(bot, sub, on_sub_finish)
  elseif sub.type == "smelt_items" then
    supply.tick_smelt_items(bot, sub, on_sub_finish)
  elseif sub.type == "mine_resource" then
    tick_mine_resource(bot, sub, on_sub_finish)
  elseif sub.type == "craft_item" then
    tick_craft_item(bot, sub, on_sub_finish)
  else
    on_sub_finish(bot, "failed", "unknown_subtask", nil)
  end
end

local function compute_remaining_missing(surface, force, build_queue)
  local remaining = {}
  for _, entry in ipairs(build_queue) do
    if not entry.built then
      local existing = surface.count_entities_filtered({
        name = entry.entity_name,
        position = entry.position,
        radius = 0.6,
        force = force,
      })
      if existing > 0 then
        entry.built = true
      else
        remaining[entry.item_name] = (remaining[entry.item_name] or 0) + 1
      end
    end
  end
  return remaining
end

local function tick_build_or_resume(bot, task, is_resume)
  if bot.entity.vehicle ~= nil then
    bot.build_queue = {}
    finish_task(bot, "failed", "bot_in_vehicle")
    return
  end

  if not task.state.initialized then
    if is_resume then
      init_resume_ghosts_world(bot, task)
    else
      init_build_module_world(bot, task)
    end
  end

  if ((game.tick + (bot.unit_number or 0)) % 120) == 0 and task.state.origin and not task.state.skip_zone_reserve then
    coord.reserve_zone(bot, "build", task.state.origin, 8, task.state.module_type)
  end

  local surface = bot.entity.surface

  if task.state.phase == "clear" then
    local obstacles = task.state.obstacles or {}
    while task.state.obstacle_idx <= #obstacles do
      local obs = obstacles[task.state.obstacle_idx]
      if obs and obs.valid then
        local d = movement.dist(bot.entity.position, obs.position)
        if d > 2.3 then
          bot.entity.mining_state = { mining = false }
          local st, _reason = movement.step(bot, obs.position, 1.9)
          if st == "failed" then
            task.state.obstacle_idx = task.state.obstacle_idx + 1
          end
          return
        end
        movement.clear(bot)
        bot.entity.update_selected_entity(obs.position)
        bot.entity.mining_state = { mining = true, position = obs.position }
        return
      end
      task.state.obstacle_idx = task.state.obstacle_idx + 1
    end

    bot.entity.mining_state = { mining = false }
    task.state.phase = "build"
  end

  -- Phase "supply" sub-task (runs between build passes when items are missing)
  if task.state.sub_task ~= nil then
    step_supply_subtask(bot, task)
    return
  end

  -- Phase "build"
  if task.state.crafting_item ~= nil then
    if bot.entity.crafting_queue_size > 0 then
      return
    end
    task.state.crafting_item = nil
  end

  local entry = bot.build_queue[task.state.build_idx]
  while entry and entry.built do
    task.state.build_idx = task.state.build_idx + 1
    entry = bot.build_queue[task.state.build_idx]
  end

  if entry == nil then
    local remaining_missing = compute_remaining_missing(surface, bot.entity.force, bot.build_queue)
    local missing_keys = state.sorted_keys(remaining_missing)
    if #missing_keys == 0 then
      bot.build_queue = {}
      local lm_cfg = task.state.auto_landmark
      local saved_lm_name = nil
      if type(lm_cfg) == "table" and type(lm_cfg.name) == "string" and lm_cfg.name ~= "" and task.state.origin then
        local lm_res = landmarks.set(bot, {
          landmark_name = lm_cfg.name,
          x = task.state.origin.x,
          y = task.state.origin.y,
          kind = lm_cfg.kind or "mine",
          issued_by = task.issued_by,
        })
        if lm_res and lm_res.ok then
          saved_lm_name = lm_cfg.name
        end
      end

      local want_post_turrets = (task.state.post_load_turrets == true)
      local t_count = task.state.turret_count or 2
      local d_rad = task.state.defense_radius or 24
      local d_center = task.state.defense_center or task.state.origin
      local t_sup = task.state.auto_supply
      local t_by = task.issued_by

      finish_task(bot, "completed", nil, {
        module_type = task.state.module_type,
        built = task.state.built_count,
        supply_steps = task.state.supply_steps or 0,
        origin = state.round_pos(task.state.origin),
        landmark = saved_lm_name,
        resource = task.state.resource,
        tiers = task.state.tiers,
      })

      if want_post_turrets and bot.mode ~= "stopped" and d_center then
        tasks.enqueue(bot, "fortify_area", {
          x = d_center.x,
          y = d_center.y,
          radius = d_rad,
          turret_count = t_count,
          ammo_per_turret = 15,
          auto_supply = t_sup,
          issued_by = t_by,
          keep_queue = true,
        })
      end
      return
    end

    if task.state.auto_supply and (task.state.supply_steps or 0) < MAX_SUPPLY_STEPS then
      if task.state.made_build_progress then
        task.state.made_build_progress = false
        task.state.build_idx = 1
        task.state.missing_items = {}
        return
      end

      local next_step = planner.decide_next_step(bot, remaining_missing, {
        center = task.state.origin,
        supply_radius = task.state.supply_radius or 64,
        failed = task.state.supply_failed,
      })
      if next_step then
        local sub = create_supply_subtask(bot, next_step)
        if sub then
          task.state.sub_task = sub
          return
        else
          task.state.supply_failed = task.state.supply_failed or {}
          task.state.supply_failed[next_step.key] = true
          return
        end
      end
    end

    bot.build_queue = {}
    if task.state.auto_request ~= false then
      coord.auto_request_missing(bot, remaining_missing, task.state.module_type)
    end
    local msg = string.format(
      "Built %d entities for %s, missing materials: %s.",
      task.state.built_count,
      task.state.module_type,
      format_missing_summary(remaining_missing)
    )
    chat.say(bot.id, msg)
    local status = (task.state.built_count > 0) and "completed_partial" or "failed"
    finish_task(bot, status, "missing_materials", {
      module_type = task.state.module_type,
      built = task.state.built_count,
      supply_steps = task.state.supply_steps or 0,
      missing_items = remaining_missing,
      origin = state.round_pos(task.state.origin),
    })
    return
  end

  local ghost = entry.ghost
  if not (ghost and ghost.valid) then
    ghost = find_matching_ghost(surface, bot.entity.force, entry)
    entry.ghost = ghost
  end

  if not (ghost and ghost.valid) then
    local existing = surface.count_entities_filtered({
      name = entry.entity_name,
      position = entry.position,
      radius = 0.6,
      force = bot.entity.force,
    })
    if existing > 0 then
      entry.built = true
      task.state.build_idx = task.state.build_idx + 1
      return
    end
    if is_resume then
      -- Player removed/cancelled the ghost manually; skip cleanly.
      entry.built = true
      task.state.build_idx = task.state.build_idx + 1
      return
    end
    ghost = surface.create_entity({
      name = "entity-ghost",
      inner_name = entry.entity_name,
      position = entry.position,
      direction = entry.direction,
      force = bot.entity.force,
      create_build_effect_smoke = false,
    })
    entry.ghost = ghost
    if not (ghost and ghost.valid) then
      entry.built = true
      task.state.build_idx = task.state.build_idx + 1
      return
    end
  end

  if bot.entity.get_item_count(entry.item_name) < 1 then
    local craft_rec_name = nil
    local direct_rec = bot.entity.force.recipes[entry.item_name]
    if direct_rec and direct_rec.valid and direct_rec.enabled and bot.entity.get_craftable_count(entry.item_name) >= 1 then
      craft_rec_name = entry.item_name
    else
      local hrec = planner.find_hand_recipe(bot.entity, entry.item_name)
      if hrec and bot.entity.get_craftable_count(hrec.recipe_name) >= 1 then
        craft_rec_name = hrec.recipe_name
      end
    end
    if craft_rec_name then
      local started = bot.entity.begin_crafting({
        count = 1,
        recipe = craft_rec_name,
        silent = true,
      })
      if started > 0 then
        task.state.crafting_item = entry.item_name
        task.state.made_build_progress = true
        return
      end
    end
    task.state.missing_items[entry.item_name] = (task.state.missing_items[entry.item_name] or 0) + 1
    task.state.build_idx = task.state.build_idx + 1
    return
  end

  if task.state.step_away_target then
    local st, _reason = movement.step(bot, task.state.step_away_target, 0.8)
    if st == "arrived" or st == "failed" then
      task.state.step_away_target = nil
    end
    return
  end

  local d = movement.dist(bot.entity.position, entry.position)
  if d > 6.5 then
    local st, _reason = movement.step(bot, entry.position, 5.0)
    if st == "failed" then
      task.state.build_idx = task.state.build_idx + 1
    end
    return
  end

  if entry.entity_name ~= "transport-belt" and movement.dist_to_bbox(bot.entity.position, ghost.bounding_box) < 0.6 then
    if entry.step_away_attempts < 3 then
      entry.step_away_attempts = entry.step_away_attempts + 1
      local safe_pos = surface.find_non_colliding_position("character", {
        x = entry.position.x - 3.5,
        y = entry.position.y,
      }, 10, 0.5)
      if safe_pos then
        task.state.step_away_target = safe_pos
        return
      end
    end
  end

  movement.clear(bot)
  local _, revived = ghost.revive({ raise_revive = true })
  if revived and revived.valid then
    bot.entity.remove_item({ name = entry.item_name, count = 1 })
    if entry.recipe and revived.type == "assembling-machine" then
      revived.set_recipe(entry.recipe)
    end
    if revived.type == "furnace" and task.state.supply_failed then
      -- Newly built furnace unlocks local smelting immediately.
      for k, _ in pairs(task.state.supply_failed) do
        if type(k) == "string" and k:sub(1, 6) == "smelt:" then
          task.state.supply_failed[k] = nil
        end
      end
    end
    entry.built = true
    task.state.made_build_progress = true
    task.state.built_count = task.state.built_count + 1
    task.state.build_idx = task.state.build_idx + 1
  elseif entry.step_away_attempts < 3 then
    entry.step_away_attempts = entry.step_away_attempts + 1
    local safe_pos = surface.find_non_colliding_position("character", {
      x = entry.position.x + 3.5,
      y = entry.position.y + 1.5,
    }, 10, 0.5)
    if safe_pos then
      task.state.step_away_target = safe_pos
    else
      task.state.build_idx = task.state.build_idx + 1
    end
  else
    task.state.build_idx = task.state.build_idx + 1
  end
end

local function tick_build_module(bot, task)
  tick_build_or_resume(bot, task, false)
end

local function tick_resume_ghosts(bot, task)
  tick_build_or_resume(bot, task, true)
end

local function resolve_transfer_target(bot, raw_target)
  if raw_target == nil or raw_target == "" then
    return nil, "missing_target"
  end

  local surface = bot.entity.surface
  local unit_num = tonumber(raw_target)
  if unit_num == nil and type(raw_target) == "string" and raw_target:match("^%d+$") then
    unit_num = tonumber(raw_target)
  end

  if unit_num ~= nil then
    local found = surface.find_entities_filtered({ type = TRANSFER_TARGET_TYPES })
    for _, ent in ipairs(found) do
      if ent.valid and ent.unit_number == unit_num
        and (ent.force == bot.entity.force or ent.force.name == "neutral")
      then
        if ent == bot.entity then
          return nil, "cannot_transfer_to_self"
        end
        return ent, nil
      end
    end
    return nil, "target_not_found"
  end

  if type(raw_target) ~= "string" then
    return nil, "invalid_target"
  end

  local norm = state.normalize_id(raw_target)
  if not norm then
    return nil, "missing_target"
  end

  if norm == "nearest_chest" or norm == "chest" then
    local chests = surface.find_entities_filtered({
      position = bot.entity.position,
      radius = 64,
      type = { "container", "logistic-container" },
    })
    local best = nil
    local best_d2 = math.huge
    for _, c in ipairs(chests) do
      if c.valid and (c.force == bot.entity.force or c.force.name == "neutral") then
        local dx = c.position.x - bot.entity.position.x
        local dy = c.position.y - bot.entity.position.y
        local d2 = dx * dx + dy * dy
        if d2 < best_d2 or (d2 == best_d2 and best and c.unit_number < best.unit_number) then
          best = c
          best_d2 = d2
        end
      end
    end
    if not best then
      return nil, "target_not_found"
    end
    return best, nil
  end

  local target_bot = storage.bots[norm]
  if target_bot then
    if norm == bot.id then
      return nil, "cannot_transfer_to_self"
    end
    if not (target_bot.entity and target_bot.entity.valid) then
      return nil, "target_invalid"
    end
    if target_bot.entity.surface.name ~= surface.name then
      return nil, "different_surface"
    end
    return target_bot.entity, nil
  end

  local player = vehicles.find_player(raw_target)
  if player and player.valid and player.connected and player.character and player.character.valid then
    if player.surface.name ~= surface.name then
      return nil, "different_surface"
    end
    if player.character == bot.entity then
      return nil, "cannot_transfer_to_self"
    end
    return player.character, nil
  end

  return nil, "target_not_found"
end

local function get_withdraw_inventory(target, item)
  if not (target and target.valid) then
    return nil
  end
  local candidates = {
    target.get_output_inventory(),
    target.get_main_inventory(),
    target.get_inventory(defines.inventory.chest),
    target.get_inventory(defines.inventory.car_trunk),
    target.get_inventory(defines.inventory.cargo_wagon),
    target.get_inventory(defines.inventory.crafter_input),
    target.get_fuel_inventory(),
  }
  for _, inv in ipairs(candidates) do
    if inv and inv.valid and inv.get_item_count(item) > 0 then
      return inv
    end
  end
  return nil
end

local function tick_transfer_items(bot, task)
  local target = task.state.target_entity
  if not (target and target.valid) then
    finish_task(bot, "failed", "target_invalid")
    return
  end
  if target.surface.name ~= bot.entity.surface.name then
    finish_task(bot, "failed", "different_surface")
    return
  end
  if bot.entity.vehicle ~= nil and bot.entity.vehicle ~= target then
    finish_task(bot, "failed", "bot_in_vehicle")
    return
  end

  if movement.dist_to_bbox(bot.entity.position, target.bounding_box) > 5.5 then
    local st, reason = movement.step(bot, target.position, 4.0)
    if st == "failed" then
      finish_task(bot, "failed", reason)
    end
    return
  end

  movement.clear(bot)
  local item = task.params.item
  local count = task.params.count
  local dir = task.params.direction

  if dir == "deposit" then
    local avail = bot.entity.get_item_count(item)
    if avail < 1 then
      finish_task(bot, "failed", "missing_item", { item = item })
      return
    end
    local to_move = math.min(avail, count)
    local inserted = target.insert({ name = item, count = to_move })
    if inserted <= 0 then
      finish_task(bot, "failed", "target_inventory_full", { item = item })
      return
    end
    bot.entity.remove_item({ name = item, count = inserted })
    finish_task(bot, "completed", nil, {
      direction = "deposit",
      item = item,
      transferred = inserted,
      target_unit_number = target.unit_number,
    })
    return
  end

  local src_inv = get_withdraw_inventory(target, item)
  local avail = src_inv and src_inv.get_item_count(item) or 0
  if avail < 1 then
    finish_task(bot, "failed", "target_missing_item", { item = item })
    return
  end
  local to_move = math.min(avail, count)
  local main_inv = bot.entity.get_main_inventory()
  local inserted = (main_inv and main_inv.valid) and main_inv.insert({ name = item, count = to_move }) or 0
  if inserted <= 0 then
    finish_task(bot, "failed", "bot_inventory_full", { item = item })
    return
  end
  src_inv.remove({ name = item, count = inserted })
  if combat.is_equipment_item(item) then
    local c = combat.ensure_bot(bot)
    c.equip_dirty = true
    if c.auto_equip ~= false then
      combat.equip_best_gear(bot)
    end
  end
  finish_task(bot, "completed", nil, {
    direction = "withdraw",
    item = item,
    transferred = inserted,
    target_unit_number = target.unit_number,
  })
end

local function ground_item_key(ent)
  return ent.unit_number or pos_key(ent.position)
end

local function find_next_ground_item(surface, center, radius, item_filter, bot_pos, main_inv, excluded)
  local filter = {
    position = center,
    radius = radius,
    type = "item-entity",
  }
  local candidates = surface.find_entities_filtered(filter)
  local best = nil
  local best_d2 = math.huge

  for _, ent in ipairs(candidates) do
    if ent.valid and ent.stack and ent.stack.valid_for_read then
      local key = ground_item_key(ent)
      if not (excluded and excluded[key]) then
        local match = (item_filter == nil) or (ent.stack.name == item_filter)
        if match and main_inv.can_insert(ent.stack) then
          local dx = ent.position.x - bot_pos.x
          local dy = ent.position.y - bot_pos.y
          local d2 = dx * dx + dy * dy
          if d2 < best_d2 then
            best = ent
            best_d2 = d2
          elseif d2 == best_d2 and best then
            if ent.position.x < best.position.x
              or (ent.position.x == best.position.x and ent.position.y < best.position.y)
              or (ent.position.x == best.position.x and ent.position.y == best.position.y
                and (ent.unit_number or 0) < (best.unit_number or 0))
            then
              best = ent
            end
          end
        end
      end
    end
  end

  return best
end

local function apply_pickup_equip(bot, task)
  local item = task.params.item
  if task.params.equip and item then
    local proto = prototypes.item[item]
    if proto and proto.type == "gun" then
      combat.equip_best_gear(bot, item)
      return
    end
  end
  if task.state.picked_gear and combat.ensure_bot(bot).auto_equip ~= false then
    combat.equip_best_gear(bot)
  end
end

local function tick_pickup_items(bot, task)
  if bot.entity.vehicle ~= nil then
    finish_task(bot, "failed", "bot_in_vehicle")
    return
  end

  local entity = bot.entity
  if task.state.center == nil then
    task.state.center = { x = entity.position.x, y = entity.position.y }
  end

  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish_task(bot, "failed", "missing_inventory")
    return
  end

  local target = task.state.target_entity
  if not (target and target.valid and target.stack and target.stack.valid_for_read) then
    target = find_next_ground_item(
      entity.surface,
      task.state.center,
      task.params.radius,
      task.params.item,
      entity.position,
      main_inv,
      task.state.excluded
    )
    task.state.target_entity = target
  end

  if not target then
    apply_pickup_equip(bot, task)
    finish_task(bot, "completed", nil, {
      picked_count = task.state.picked_count or 0,
      item = task.params.item,
    })
    return
  end

  if movement.dist(entity.position, target.position) > 2.3 then
    local st, _reason = movement.step(bot, target.position, 1.8)
    if st == "failed" then
      task.state.excluded = task.state.excluded or {}
      task.state.excluded[ground_item_key(target)] = true
      task.state.target_entity = nil
    end
    return
  end

  movement.clear(bot)
  local st = target.stack
  local item_name = st.name
  local before_cnt = st.count
  local moved = 0

  for k = 1, #main_inv do
    if not main_inv[k].valid_for_read then
      if main_inv[k].transfer_stack(st) then
        moved = before_cnt
        break
      end
    end
  end
  if moved == 0 then
    local ins = main_inv.insert(st)
    if ins > 0 then
      moved = ins
      if ins >= before_cnt then
        target.destroy()
      else
        st.count = before_cnt - ins
      end
    end
  elseif target.valid then
    if not target.stack.valid_for_read or target.stack.count <= 0 then
      target.destroy()
    end
  end

  if moved > 0 then
    task.state.picked_count = (task.state.picked_count or 0) + moved
    if combat.is_equipment_item(item_name) then
      task.state.picked_gear = true
      combat.ensure_bot(bot).equip_dirty = true
    end
    if moved < before_cnt then
      task.state.excluded = task.state.excluded or {}
      task.state.excluded[ground_item_key(target)] = true
    end
    task.state.target_entity = nil
    return
  end

  if task.state.picked_gear then
    apply_pickup_equip(bot, task)
  end
  finish_task(bot, "failed", "bot_inventory_full", {
    picked_count = task.state.picked_count or 0,
  })
end

local function tick_defend_area(bot, task)
  local entity = bot.entity
  local anchor = task.params.anchor_pos
  local radius = task.params.radius

  local prev = task.state.target_entity
  if prev ~= nil and not prev.valid then
    task.state.kills = (task.state.kills or 0) + 1
    task.state.target_entity = nil
    prev = nil
  elseif prev and prev.valid and movement.dist(prev.position, anchor) > radius + 8 then
    prev = nil
    task.state.target_entity = nil
  end

  local enemy = prev
  if not (enemy and enemy.valid) or ((game.tick + (bot.unit_number or 0)) % 8) == 0 then
    enemy = combat.find_nearest_threat(entity, anchor, radius)
    task.state.target_entity = enemy
  end

  if enemy and enemy.valid then
    task.state.clear_ticks = 0
    combat.engage_target(bot, enemy, anchor, radius)
    return
  end

  combat.stop_shooting(bot)
  combat.maybe_heal(bot)

  if entity.vehicle == nil and movement.dist(entity.position, anchor) > 3.0 then
    movement.step(bot, anchor, 2.0)
  else
    movement.clear(bot)
  end

  if task.params.clear_only then
    task.state.clear_ticks = (task.state.clear_ticks or 0) + 1
    if task.state.clear_ticks >= 15 then
      finish_task(bot, "completed", nil, {
        kills = task.state.kills or 0,
        anchor_pos = state.round_pos(anchor),
      })
    end
  end
end

local function tick_guard_player(bot, task)
  local player = game.get_player(task.state.target_player_index)
  if not (player and player.valid and player.connected) then
    if task.state.auto_boarded and bot.entity.vehicle and bot.entity.vehicle.valid then
      vehicles.exit_now(bot)
    end
    finish_task(bot, "cancelled", "player_disconnected")
    return
  end

  if player.surface.name ~= bot.entity.surface.name then
    combat.stop_shooting(bot)
    movement.clear(bot)
    return
  end

  local prev = task.state.target_entity
  if prev ~= nil and not prev.valid then
    task.state.kills = (task.state.kills or 0) + 1
    task.state.target_entity = nil
    prev = nil
  elseif prev and prev.valid and movement.dist(prev.position, player.position) > task.params.radius + 8 then
    prev = nil
    task.state.target_entity = nil
  end

  local pv = player.vehicle
  if pv and pv.valid and bot.entity.vehicle == pv then
    movement.clear(bot)
    local enemy = prev
    if not (enemy and enemy.valid) or ((game.tick + (bot.unit_number or 0)) % 8) == 0 then
      enemy = combat.find_nearest_threat(bot.entity, bot.entity.position, task.params.radius)
      task.state.target_entity = enemy
    end
    if enemy and enemy.valid then
      combat.engage_target(bot, enemy, player.position, task.params.radius)
    else
      combat.stop_shooting(bot)
      combat.maybe_heal(bot)
    end
    return
  end

  local enemy = prev
  if not (enemy and enemy.valid) or ((game.tick + (bot.unit_number or 0)) % 8) == 0 then
    enemy = combat.find_nearest_threat(bot.entity, player.position, task.params.radius)
    task.state.target_entity = enemy
  end

  if enemy and enemy.valid and (not (pv and pv.valid) or movement.dist(bot.entity.position, pv.position) < task.params.radius) then
    if bot.entity.vehicle and bot.entity.vehicle.valid and bot.entity.vehicle ~= pv then
      vehicles.exit_now(bot)
      task.state.auto_boarded = false
    end
    combat.engage_target(bot, enemy, player.position, task.params.radius)
    return
  end

  combat.stop_shooting(bot)
  combat.maybe_heal(bot)
  step_follow_player_movement(bot, task, player, task.params.distance)
end

local function advance_patrol_waypoint(bot, task, finish_fn)
  local tp = task.params
  local ts = task.state
  local nxt = (ts.wp_idx or 1) + 1
  if nxt > #tp.waypoints then
    nxt = 1
    ts.completed_loops = (ts.completed_loops or 0) + 1
    if tp.loops > 0 and ts.completed_loops >= tp.loops then
      finish_fn(bot, "completed", nil, {
        loops = ts.completed_loops,
        kills = ts.kills or 0,
        repaired = ts.repaired_count or 0,
        ammo_loaded = ts.ammo_loaded or 0,
      })
      return true
    end
  end
  ts.wp_idx = nxt
  ts.arrived = false
  ts.arrived_tick = nil
  ts.service_skips = {}
  return false
end

local function tick_patrol_landmarks(bot, task)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish_task(bot, "failed", "bot_in_vehicle")
    return
  end

  local wp = task.params.waypoints[task.state.wp_idx or 1]
  if not wp or not wp.position then
    finish_task(bot, "failed", "missing_waypoint")
    return
  end

  local prev = task.state.target_entity
  if prev ~= nil and not prev.valid then
    task.state.kills = (task.state.kills or 0) + 1
    task.state.target_entity = nil
    prev = nil
  elseif prev and prev.valid and movement.dist(prev.position, entity.position) > task.params.radius + 16 then
    prev = nil
    task.state.target_entity = nil
  end

  local enemy = prev
  if not (enemy and enemy.valid) or ((game.tick + (bot.unit_number or 0)) % 8) == 0 then
    enemy = combat.find_nearest_threat(entity, entity.position, task.params.radius)
    task.state.target_entity = enemy
  end

  if enemy and enemy.valid then
    task.state.arrived = false
    task.state.arrived_tick = nil
    combat.engage_target(bot, enemy, wp.position, task.params.radius + 12)
    return
  end

  combat.stop_shooting(bot)
  combat.maybe_heal(bot)

  if not task.state.arrived then
    if movement.dist(entity.position, wp.position) > 3.0 then
      local st, _reason = movement.step(bot, wp.position, 2.0)
      if st == "failed" then
        advance_patrol_waypoint(bot, task, finish_task)
      end
      return
    end
    movement.clear(bot)
    task.state.arrived = true
    task.state.arrived_tick = game.tick
    task.state.service_skips = {}
  end

  if task.params.service_area then
    if maintenance.tick_quick_area_service(
      bot,
      wp.position,
      task.params.radius,
      task.state,
      task.params.ammo_per_turret
    ) then
      return
    end
  end

  if (game.tick - (task.state.arrived_tick or game.tick)) < task.params.dwell_ticks then
    return
  end

  advance_patrol_waypoint(bot, task, finish_task)
end

local function locate_bot_corpse(bot)
  if bot.corpse and bot.corpse.entity and bot.corpse.entity.valid then
    return bot.corpse.entity
  end
  if not (bot.entity and bot.entity.valid) then
    return nil
  end
  local corpses = bot.entity.surface.find_entities_filtered({
    name = "character-corpse",
    position = bot.entity.position,
    radius = 96,
  })
  local best = nil
  local best_d2 = math.huge
  for _, c in ipairs(corpses) do
    if c.valid then
      local dx = c.position.x - bot.entity.position.x
      local dy = c.position.y - bot.entity.position.y
      local d2 = dx * dx + dy * dy
      if d2 < best_d2 then
        best = c
        best_d2 = d2
      end
    end
  end
  return best
end

local function transfer_corpse_stack_to_main(main_inv, src_stack)
  if not (main_inv and main_inv.valid and src_stack and src_stack.valid_for_read) then
    return 0
  end
  local want_name = src_stack.name
  local want_count = src_stack.count or 0
  if want_count <= 0 then
    return 0
  end

  for i = 1, #main_inv do
    local dst = main_inv[i]
    if not dst.valid_for_read then
      local ok_set = pcall(function()
        dst.set_stack(src_stack)
      end)
      if ok_set and dst.valid_for_read then
        src_stack.clear()
        return want_count
      end
      break
    end
  end

  local inserted = main_inv.insert({ name = want_name, count = want_count })
  if inserted > 0 then
    if inserted >= want_count then
      src_stack.clear()
    else
      src_stack.count = want_count - inserted
    end
  end
  return inserted
end

local function tick_recover_corpse(bot, task)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish_task(bot, "failed", "bot_in_vehicle")
    return
  end

  local corpse = locate_bot_corpse(bot)
  if not (corpse and corpse.valid) then
    if bot.corpse and bot.corpse.map_tag and bot.corpse.map_tag.valid then
      bot.corpse.map_tag.destroy()
    end
    bot.corpse = nil
    finish_task(bot, "completed", nil, { items_recovered = 0, already_looted = true })
    return
  end

  if bot.corpse then
    bot.corpse.entity = corpse
    bot.corpse.position = state.round_pos(corpse.position)
  end

  if (game.tick - (task.state.last_threat_check or -100)) >= 15 then
    task.state.last_threat_check = game.tick
    local cinfo = combat.get_combat_info(bot)
    local near_enemy = combat.find_nearest_threat(entity, corpse.position, 16)
    task.state.waiting_enemies = (near_enemy ~= nil and near_enemy.valid and (cinfo.ammo_count or 0) <= 0)
  end

  if task.state.waiting_enemies then
    local d = movement.dist(entity.position, corpse.position)
    if d < 22 then
      local dx = entity.position.x - corpse.position.x
      local dy = entity.position.y - corpse.position.y
      local len = math.sqrt(dx * dx + dy * dy)
      if len < 0.01 then
        dx, dy, len = 1, 0, 1
      end
      local retreat_pos = {
        x = corpse.position.x + (dx / len) * 24,
        y = corpse.position.y + (dy / len) * 24,
      }
      movement.step(bot, retreat_pos, 2.0)
    else
      movement.clear(bot)
    end
    if (game.tick - (task.state.started_tick or game.tick)) >= (task.params.wait_ticks or 1800) then
      finish_task(bot, "completed_partial", "corpse_guarded_by_enemies")
    end
    return
  end

  if movement.dist(entity.position, corpse.position) > 3.5 then
    local st, reason = movement.step(bot, corpse.position, 2.5)
    if st == "failed" then
      finish_task(bot, "failed", reason or "path_failed")
    end
    return
  end

  movement.clear(bot)
  local corpse_inv = corpse.get_inventory(defines.inventory.character_corpse)
  local main_inv = entity.get_main_inventory()
  local recovered = 0
  if corpse_inv and corpse_inv.valid and main_inv and main_inv.valid then
    for i = 1, #corpse_inv do
      local st = corpse_inv[i]
      if st and st.valid_for_read then
        recovered = recovered + transfer_corpse_stack_to_main(main_inv, st)
      end
    end
  end

  combat.equip_best_gear(bot)

  if not (corpse_inv and corpse_inv.valid) or corpse_inv.is_empty() then
    if corpse.valid then
      corpse.destroy()
    end
    if bot.corpse and bot.corpse.map_tag and bot.corpse.map_tag.valid then
      bot.corpse.map_tag.destroy()
    end
    bot.corpse = nil
    finish_task(bot, "completed", nil, { items_recovered = recovered })
  else
    finish_task(bot, "completed_partial", "inventory_full", { items_recovered = recovered })
  end
end

local TICK_HANDLERS = {
  move_to = tick_move_to,
  follow_player = tick_follow_player,
  enter_vehicle = tick_enter_vehicle,
  exit_vehicle = tick_exit_vehicle,
  mine_resource = tick_mine_resource,
  craft_item = tick_craft_item,
  place_entity = tick_place_entity,
  build_module = tick_build_module,
  transfer_items = tick_transfer_items,
  pickup_items = tick_pickup_items,
  defend_area = tick_defend_area,
  guard_player = tick_guard_player,
  fetch_items = function(bot, task)
    supply.tick_fetch_items(bot, task, finish_task)
  end,
  smelt_items = function(bot, task)
    supply.tick_smelt_items(bot, task, finish_task)
  end,
  refuel_machines = function(bot, task)
    supply.tick_refuel_machines(bot, task, finish_task)
  end,
  dump_excess = function(bot, task)
    supply.tick_dump_excess(bot, task, finish_task)
  end,
  resume_ghosts = tick_resume_ghosts,
  connect_belts = tick_build_module,
  extend_power = tick_build_module,
  connect_pipes = tick_build_module,
  repair_and_rebuild = function(bot, task)
    maintenance.tick_repair_and_rebuild(bot, task, finish_task)
  end,
  fortify_area = function(bot, task)
    maintenance.tick_fortify_area(bot, task, finish_task)
  end,
  upgrade_area = function(bot, task)
    maintenance.tick_upgrade_area(bot, task, finish_task)
  end,
  patrol_landmarks = tick_patrol_landmarks,
  recover_corpse = tick_recover_corpse,
  supply_labs = function(bot, task)
    research.tick_supply_labs(bot, task, finish_task)
  end,
  fulfill_request = function(bot, task)
    coord.tick_fulfill_request(bot, task, finish_task)
  end,
}

local function make_build_task_state(plan, p, skip_zone_reserve)
  local auto_supply = (p.auto_supply ~= false)
  local auto_request = (p.auto_request ~= false)
  local supply_radius = math.min(math.max(tonumber(p.supply_radius) or 64, 16), 128)
  return {
    initialized = false,
    phase = "clear",
    obstacles = {},
    obstacle_idx = 1,
    build_idx = 1,
    built_count = 0,
    missing_items = {},
    crafting_item = nil,
    step_away_target = nil,
    module_type = plan.module_type,
    origin = plan.origin,
    auto_supply = auto_supply,
    auto_request = auto_request,
    supply_radius = supply_radius,
    skip_zone_reserve = (skip_zone_reserve == true),
    sub_task = nil,
    supply_failed = {},
    supply_steps = 0,
    made_build_progress = false,
    auto_landmark = plan.auto_landmark,
    post_load_turrets = (plan.post_load_turrets == true),
    turret_count = plan.turret_count,
    defense_radius = plan.defense_radius,
    defense_center = plan.defense_center or plan.origin,
    tiers = plan.tiers,
    resource = plan.resource,
  }
end

--- Enqueue or start a validated task on a bot.
function tasks.enqueue(bot, task_type, params)
  if not bot then
    return { ok = false, error = "bot_not_found" }
  end
  if bot.mode == "stopped" then
    return { ok = false, error = "bot_is_stopped", bot_id = bot.id }
  end
  if not (bot.entity and bot.entity.valid) then
    return { ok = false, error = "bot_invalid", bot_id = bot.id }
  end

  local p = type(params) == "table" and params or {}
  local task_params = {}
  local task_state = {}

  if task_type == "move_to" then
    local goal = parse_position(p)
    if not goal then
      local lm_ref = p.landmark or p.anchor or p.target
      if type(lm_ref) == "string" and lm_ref ~= "" then
        goal = landmarks.resolve_point(bot, lm_ref)
      end
    end
    if not goal then
      return { ok = false, error = "invalid_position" }
    end
    local radius = tonumber(p.radius) or 0.8
    if radius < 0.2 then
      radius = 0.2
    end
    task_params = { goal = goal, radius = radius }

  elseif task_type == "follow_player" then
    local pref = (type(p.player_name) == "string" and p.player_name ~= "") and p.player_name or p.player_index
    local player = vehicles.find_player(pref)
    if not (player and player.valid and player.connected) then
      return { ok = false, error = "player_not_found" }
    end
    local dist = math.max(tonumber(p.distance) or 4.0, 1.5)
    task_params = { distance = dist }
    task_state = {
      target_player_index = player.index,
      target_player_name = player.name,
      auto_boarded = false,
    }

  elseif task_type == "enter_vehicle" then
    local vehicle, target_player_or_err = vehicles.find_target(bot, p)
    if not vehicle then
      return { ok = false, error = target_player_or_err }
    end
    local seat, seat_err = vehicles.resolve_seat(bot.entity, vehicle, p.seat, target_player_or_err)
    if not seat then
      return { ok = false, error = seat_err }
    end
    task_params = {
      requested_seat = p.seat or "auto",
      vehicle_unit_number = vehicle.unit_number,
    }
    task_state = {
      vehicle = vehicle,
      seat = seat,
      targeted_player = target_player_or_err ~= nil,
    }

  elseif task_type == "exit_vehicle" then
    if not p.queue then
      if not p.keep_queue then
        bot.task_queue = {}
      end
      cancel_active_work(bot)
      bot.active_task = nil
      local id = storage.next_task_id
      storage.next_task_id = id + 1
      if type(p.issued_by) == "string" and p.issued_by ~= "" then
        bot.last_order_by = p.issued_by
      end
      local ok_exit, info_or_err = vehicles.exit_now(bot)
      bot.last_task_result = {
        task_id = id,
        type = "exit_vehicle",
        status = ok_exit and "completed" or "failed",
        reason = (not ok_exit) and info_or_err or nil,
        tick = game.tick,
        details = ok_exit and info_or_err or nil,
      }
      if not ok_exit then
        return { ok = false, error = info_or_err, bot_id = bot.id }
      end
      return {
        ok = true,
        bot_id = bot.id,
        task_id = id,
        task_type = "exit_vehicle",
        details = info_or_err,
        tick = game.tick,
      }
    end

  elseif task_type == "mine_resource" then
    local tp, ts, err = validate_mine_resource(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "craft_item" then
    local tp, ts, err = validate_craft_item(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "place_entity" then
    local ent_name = p.name or p.entity_name
    if type(ent_name) ~= "string" or ent_name == "" then
      return { ok = false, error = "missing_entity_name" }
    end
    local proto = prototypes.entity[ent_name]
    if not (proto and proto.items_to_place_this and proto.items_to_place_this[1]) then
      return { ok = false, error = "invalid_placeable_entity", entity = ent_name }
    end
    local item_name = proto.items_to_place_this[1].name
    local pos = parse_position(p)
    if not pos then
      return { ok = false, error = "invalid_position" }
    end
    local dir = parse_direction(p.direction)
    if dir == nil then
      return { ok = false, error = "invalid_direction", direction = tostring(p.direction) }
    end
    if p.recipe ~= nil then
      if type(p.recipe) ~= "string" then
        return { ok = false, error = "invalid_recipe" }
      end
      local rec = bot.entity.force.recipes[p.recipe]
      if not (rec and rec.valid and rec.enabled) then
        return { ok = false, error = "unknown_or_disabled_recipe", recipe = p.recipe }
      end
    end
    if not p.queue and bot.entity.get_item_count(item_name) < 1 then
      return { ok = false, error = "missing_item", item = item_name }
    end
    task_params = {
      entity_name = ent_name,
      item_name = item_name,
      position = pos,
      direction = dir,
      recipe = p.recipe,
    }

  elseif task_type == "build_module" then
    local plan = modules.plan(bot, p)
    if not plan.ok then
      return plan
    end
    if not p.ignore_reservations then
      local conflict = coord.find_zone_conflict(bot.id, plan.origin, 8, "build")
      if conflict then
        return {
          ok = false,
          error = "zone_reserved_by_other_bot",
          reserved_by = conflict.bot_id,
          label = conflict.label,
        }
      end
    end
    task_params = { plan = plan }
    task_state = make_build_task_state(plan, p, false)

  elseif ROUTE_PLANNERS[task_type] then
    if not p.queue and bot.entity.vehicle ~= nil then
      return { ok = false, error = "bot_in_vehicle" }
    end
    local plan = ROUTE_PLANNERS[task_type](bot, p)
    if not plan.ok then
      return plan
    end
    if #(plan.entities or {}) == 0 and not p.queue then
      cancel_active_work(bot)
      if not p.keep_queue then
        bot.task_queue = {}
      end
      local done_id = storage.next_task_id
      storage.next_task_id = done_id + 1
      bot.last_task_result = {
        task_id = done_id,
        type = task_type,
        status = "completed",
        tick = game.tick,
        details = { module_type = plan.module_type, built = 0, already_connected = true },
      }
      return {
        ok = true,
        bot_id = bot.id,
        task_id = done_id,
        task_type = task_type,
        module_type = plan.module_type,
        entity_count = 0,
        already_connected = true,
        tick = game.tick,
      }
    end
    task_params = { plan = plan }
    task_state = make_build_task_state(plan, p, true)

  elseif task_type == "repair_and_rebuild" then
    local p_copy = {}
    for k, v in pairs(p) do p_copy[k] = v end
    if type(p_copy.x) ~= "number" and type(p_copy.landmark or p_copy.anchor) == "string" then
      local pt = landmarks.resolve_point(bot, p_copy.landmark or p_copy.anchor)
      if pt then
        p_copy.x, p_copy.y = pt.x, pt.y
      end
    end
    local tp, ts, err = maintenance.validate_repair_and_rebuild(bot, p_copy)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "fortify_area" then
    local p_copy = {}
    for k, v in pairs(p) do p_copy[k] = v end
    if type(p_copy.x) ~= "number" and type(p_copy.landmark or p_copy.anchor) == "string" then
      local pt = landmarks.resolve_point(bot, p_copy.landmark or p_copy.anchor)
      if pt then
        p_copy.x, p_copy.y = pt.x, pt.y
      end
    end
    local tp, ts, err = maintenance.validate_fortify_area(bot, p_copy)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "supply_labs" then
    local tp, ts, err = research.validate_supply_labs(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "resume_ghosts" then
    if not p.queue and bot.entity.vehicle ~= nil then
      return { ok = false, error = "bot_in_vehicle" }
    end
    local center = supply.resolve_center(bot, p)
    local origin = center or { x = bot.entity.position.x, y = bot.entity.position.y }
    if not p.ignore_reservations then
      local conflict = coord.find_zone_conflict(bot.id, origin, 8, "build")
      if conflict then
        return {
          ok = false,
          error = "zone_reserved_by_other_bot",
          reserved_by = conflict.bot_id,
          label = conflict.label,
        }
      end
    end
    local radius = math.min(math.max(tonumber(p.radius) or 32, 4), 96)
    local auto_supply = (p.auto_supply ~= false)
    local auto_request = (p.auto_request ~= false)
    local supply_radius = math.min(math.max(tonumber(p.supply_radius) or 64, 16), 128)
    task_params = {
      center = center,
      radius = radius,
    }
    task_state = {
      initialized = false,
      phase = "clear",
      obstacles = {},
      obstacle_idx = 1,
      build_idx = 1,
      built_count = 0,
      missing_items = {},
      crafting_item = nil,
      step_away_target = nil,
      module_type = "ghosts",
      origin = origin,
      auto_supply = auto_supply,
      auto_request = auto_request,
      supply_radius = supply_radius,
      sub_task = nil,
      supply_failed = {},
      supply_steps = 0,
      made_build_progress = false,
    }

  elseif task_type == "transfer_items" then
    local item = p.item or p.item_name
    if type(item) ~= "string" or item == "" then
      return { ok = false, error = "missing_item_name" }
    end
    item = item:match("^%s*(.-)%s*$")
    if not prototypes.item[item] then
      return { ok = false, error = "unknown_item", item = item }
    end
    local count = math.floor(tonumber(p.count) or 0)
    if count < 1 then
      return { ok = false, error = "invalid_count" }
    end
    local dir = string.lower(tostring(p.direction or "deposit"))
    if dir ~= "deposit" and dir ~= "withdraw" then
      return { ok = false, error = "invalid_direction", direction = dir }
    end
    local target_ref = p.target_id
    if target_ref == nil then
      target_ref = p.target_unit_number
    end
    if target_ref == nil then
      target_ref = p.target
    end
    local target_entity, target_err = resolve_transfer_target(bot, target_ref)
    if not target_entity then
      return { ok = false, error = target_err }
    end
    if not p.queue then
      if dir == "deposit" and bot.entity.get_item_count(item) < 1 then
        return { ok = false, error = "missing_item", item = item }
      end
      if dir == "withdraw" and get_withdraw_inventory(target_entity, item) == nil then
        return { ok = false, error = "target_missing_item", item = item }
      end
    end
    task_params = {
      item = item,
      count = count,
      direction = dir,
      target_unit_number = target_entity.unit_number,
    }
    task_state = {
      target_entity = target_entity,
    }

  elseif task_type == "pickup_items" then
    if not p.queue and bot.entity.vehicle ~= nil then
      return { ok = false, error = "bot_in_vehicle" }
    end
    local radius = math.min(math.max(tonumber(p.radius) or 16, 1), 64)
    local item_filter = nil
    if type(p.item) == "string" and p.item ~= "" then
      item_filter = p.item:match("^%s*(.-)%s*$")
      if not prototypes.item[item_filter] then
        return { ok = false, error = "unknown_item", item = item_filter }
      end
    end
    local center = supply.resolve_center(bot, p)
    task_params = {
      radius = radius,
      item = item_filter,
      equip = (p.equip == true),
      center = center,
    }
    task_state = {
      center = center,
      target_entity = nil,
      picked_count = 0,
      picked_gear = false,
      excluded = {},
    }

  elseif task_type == "fetch_items" then
    local tp, ts, err = supply.validate_fetch_items(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "smelt_items" then
    local tp, ts, err = supply.validate_smelt_items(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "refuel_machines" then
    local tp, ts, err = supply.validate_refuel_machines(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "dump_excess" then
    local tp, ts, err = supply.validate_dump_excess(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "upgrade_area" then
    local p_copy = {}
    for k, v in pairs(p) do p_copy[k] = v end
    if type(p_copy.x) ~= "number" and type(p_copy.landmark or p_copy.anchor) == "string" then
      local pt = landmarks.resolve_point(bot, p_copy.landmark or p_copy.anchor)
      if pt then
        p_copy.x, p_copy.y = pt.x, pt.y
      end
    end
    local tp, ts, err = maintenance.validate_upgrade_area(bot, p_copy)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "patrol_landmarks" then
    if not p.queue and bot.entity.vehicle ~= nil then
      return { ok = false, error = "bot_in_vehicle" }
    end
    local waypoints = {}
    if type(p.landmarks) == "table" and #p.landmarks > 0 then
      for _, spec in ipairs(p.landmarks) do
        local pt = landmarks.resolve_point(bot, spec)
        if pt then
          local label = (type(spec) == "string" and spec ~= "")
            and spec
            or string.format("%.0f,%.0f", pt.x, pt.y)
          waypoints[#waypoints + 1] = { name = label, position = pt }
        end
      end
    else
      local defense_wps = {}
      local all_wps = {}
      for _, lid in ipairs(state.sorted_keys(storage.landmarks or {})) do
        local entry = storage.landmarks[lid]
        if entry and entry.position and (not bot.surface_name or entry.surface == bot.surface_name) then
          local wp = { name = entry.name or lid, position = { x = entry.position.x, y = entry.position.y } }
          all_wps[#all_wps + 1] = wp
          if entry.kind == "defense" then
            defense_wps[#defense_wps + 1] = wp
          end
        end
      end
      waypoints = (#defense_wps > 0) and defense_wps or all_wps
    end
    if #waypoints == 0 then
      return { ok = false, error = "no_patrol_waypoints" }
    end
    local radius = math.min(math.max(tonumber(p.radius) or 20, 6), 48)
    local dwell_ticks = math.min(math.max(math.floor(tonumber(p.dwell_ticks) or 120), 10), 1800)
    local ammo_per_turret = math.min(math.max(math.floor(tonumber(p.ammo_per_turret) or 15), 1), 100)
    local loops = math.max(math.floor(tonumber(p.loops) or 0), 0)
    task_params = {
      waypoints = waypoints,
      radius = radius,
      dwell_ticks = dwell_ticks,
      ammo_per_turret = ammo_per_turret,
      loops = loops,
      service_area = (p.service_area ~= false),
    }
    task_state = {
      wp_idx = 1,
      arrived = false,
      arrived_tick = nil,
      completed_loops = 0,
      kills = 0,
      repaired_count = 0,
      ammo_loaded = 0,
      target_entity = nil,
      service_skips = {},
      next_repair_tick = 0,
    }

  elseif task_type == "recover_corpse" then
    if not p.queue and bot.entity.vehicle ~= nil then
      return { ok = false, error = "bot_in_vehicle" }
    end
    if not p.queue and locate_bot_corpse(bot) == nil then
      return { ok = false, error = "no_corpse_found" }
    end
    local wait_ticks = math.min(math.max(math.floor(tonumber(p.wait_ticks) or 1800), 60), 7200)
    task_params = {
      wait_ticks = wait_ticks,
    }
    task_state = {
      started_tick = game.tick,
      last_threat_check = -100,
      waiting_enemies = false,
    }

  elseif task_type == "fulfill_request" then
    local tp, ts, err = coord.validate_fulfill_request(bot, p)
    if err then
      return err
    end
    task_params = tp
    task_state = ts

  elseif task_type == "defend_area" then
    local anchor_pos = parse_position(p)
    if not anchor_pos and type(p.landmark or p.anchor) == "string" and (p.landmark or p.anchor) ~= "" then
      anchor_pos = landmarks.resolve_point(bot, p.landmark or p.anchor)
    elseif not anchor_pos and type(p.anchor) == "table" then
      anchor_pos = parse_position(p.anchor)
    end
    if not anchor_pos then
      anchor_pos = { x = bot.entity.position.x, y = bot.entity.position.y }
    end
    local radius = math.min(math.max(tonumber(p.radius) or 24, 6), 64)
    local clear_only = (p.clear_only == true)
    task_params = {
      anchor_pos = anchor_pos,
      radius = radius,
      clear_only = clear_only,
    }
    task_state = {
      target_entity = nil,
      kills = 0,
      clear_ticks = 0,
    }

  elseif task_type == "guard_player" then
    local pref = (type(p.player_name) == "string" and p.player_name ~= "") and p.player_name or p.player_index
    local player = vehicles.find_player(pref)
    if not (player and player.valid and player.connected) then
      return { ok = false, error = "player_not_found" }
    end
    local dist = math.max(tonumber(p.distance) or 5.0, 2.0)
    local radius = math.min(math.max(tonumber(p.radius) or 22, 6), 64)
    task_params = {
      distance = dist,
      radius = radius,
    }
    task_state = {
      target_player_index = player.index,
      target_player_name = player.name,
      auto_boarded = false,
      target_entity = nil,
      kills = 0,
    }

  else
    return { ok = false, error = "unknown_task_type", task_type = tostring(task_type) }
  end

  local task_id = storage.next_task_id
  storage.next_task_id = task_id + 1

  if type(p.issued_by) == "string" and p.issued_by ~= "" then
    bot.last_order_by = p.issued_by
  end

  local task = {
    id = task_id,
    type = task_type,
    status = "queued",
    created_tick = game.tick,
    issued_by = p.issued_by,
    params = task_params,
    state = task_state,
  }

  local queued = false
  if p.queue == true and bot.active_task ~= nil then
    bot.task_queue[#bot.task_queue + 1] = task
    queued = true
  else
    cancel_active_work(bot)
    bot.build_queue = {}
    if not p.keep_queue then
      bot.task_queue = {}
    end
    task.status = "running"
    bot.active_task = task
    if task_type == "build_module" then
      init_build_module_world(bot, task)
      coord.reserve_zone(bot, "build", task_state.origin, 8, task_state.module_type)
    elseif ROUTE_PLANNERS[task_type] then
      init_build_module_world(bot, task)
    elseif task_type == "resume_ghosts" then
      coord.reserve_zone(bot, "build", task_state.origin, 8, task_state.module_type)
    end
  end

  local res = {
    ok = true,
    bot_id = bot.id,
    task_id = task_id,
    task_type = task_type,
    queued = queued,
    tick = game.tick,
  }
  if task_type == "build_module" or ROUTE_PLANNERS[task_type] then
    res.module_type = task_params.plan.module_type
    res.origin = state.round_pos(task_params.plan.origin)
    res.entity_count = #task_params.plan.entities
    res.required_items = task_params.plan.required_items
    res.resource = task_params.plan.resource
    res.tiers = task_params.plan.tiers
    res.landmark = task_params.plan.auto_landmark and task_params.plan.auto_landmark.name or nil
  end
  return res
end

--- Run deterministic per-tick updates for all bots.
function tasks.on_tick()
  for _, bot_id in ipairs(storage.bot_order) do
    local bot = storage.bots[bot_id]
    if bot and bot.mode ~= "stopped" and bot.entity and bot.entity.valid then
      if bot.active_task == nil and #bot.task_queue > 0 then
        local next_task = table.remove(bot.task_queue, 1)
        next_task.status = "running"
        bot.active_task = next_task
        if (next_task.type == "build_module" or next_task.type == "resume_ghosts")
          and next_task.state and next_task.state.origin
        then
          coord.reserve_zone(bot, "build", next_task.state.origin, 8, next_task.state.module_type)
        end
      end
      local task = bot.active_task
      if task then
        local handler = TICK_HANDLERS[task.type]
        if handler then
          handler(bot, task)
        else
          finish_task(bot, "failed", "unknown_task_type")
        end
      end
      local post_task = bot.active_task
      local post_type = post_task and post_task.type or nil
      if bot.mode ~= "stopped" and bot.entity and bot.entity.valid
        and post_type ~= "defend_area" and post_type ~= "guard_player" and post_type ~= "patrol_landmarks"
      then
        combat.tick_self_defense(bot)
      end
    end
  end
end

return tasks
