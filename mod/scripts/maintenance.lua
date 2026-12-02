-- Base maintenance: repair damaged structures, rebuild destroyed ones, and fortify areas with gun turrets.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local movement = require("scripts.movement")
local supply = require("scripts.supply")

local maintenance = {}

local MAX_DESTROYED_LOG = 50
local DESTROYED_TTL_TICKS = 36000
local BULLET_AMMO_ORDER = {
  "uranium-rounds-magazine",
  "piercing-rounds-magazine",
  "firearm-magazine",
}

local function dist(a, b)
  local dx = (a.x or 0) - (b.x or 0)
  local dy = (a.y or 0) - (b.y or 0)
  return math.sqrt(dx * dx + dy * dy)
end

local function is_already_rebuilt(surface, force, entry)
  return surface.count_entities_filtered({
    name = entry.name,
    position = entry.position,
    radius = 0.6,
    force = force,
  }) > 0
end

--- Track destroyed friendly base structures cleanly inside storage.
function maintenance.on_entity_died(event)
  local ent = event.entity
  if not (ent and ent.valid) then
    return
  end
  if ent.type == "character" or not (ent.force and ent.force.name == "player") then
    return
  end
  local proto = ent.prototype
  if not (proto and proto.items_to_place_this and proto.items_to_place_this[1]) then
    return
  end

  local rec_name = nil
  if ent.type == "assembling-machine" then
    local ok_rec, rec = pcall(function()
      return ent.get_recipe()
    end)
    if ok_rec and rec and rec.valid then
      rec_name = rec.name
    end
  end

  local id = storage.next_destroyed_id or 1
  storage.next_destroyed_id = id + 1

  storage.destroyed_entities[#storage.destroyed_entities + 1] = {
    id = id,
    name = ent.name,
    item_name = proto.items_to_place_this[1].name,
    position = state.round_pos(ent.position),
    direction = ent.direction,
    surface_name = ent.surface.name,
    force_name = ent.force.name,
    recipe = rec_name,
    tick = event.tick or game.tick,
  }

  while #storage.destroyed_entities > MAX_DESTROYED_LOG do
    table.remove(storage.destroyed_entities, 1)
  end
end

--- Remove stale or already-rebuilt entries from storage.destroyed_entities.
function maintenance.prune_destroyed(surface, force)
  state.ensure()
  local kept = {}
  for _, entry in ipairs(storage.destroyed_entities) do
    local age = game.tick - (entry.tick or 0)
    if age <= DESTROYED_TTL_TICKS then
      local rebuilt = false
      if surface and surface.valid and force and force.valid and entry.surface_name == surface.name then
        rebuilt = is_already_rebuilt(surface, force, entry)
      end
      if not rebuilt then
        kept[#kept + 1] = entry
      end
    end
  end
  storage.destroyed_entities = kept
end

local function find_damaged_entities(surface, force, center, radius)
  local all = surface.find_entities_filtered({
    position = center,
    radius = radius,
    force = force,
  })
  local damaged = {}
  for _, ent in ipairs(all) do
    if ent.valid and ent.type ~= "character" and (ent.max_health or 0) > 0 and ent.health < ent.max_health then
      damaged[#damaged + 1] = ent
    end
  end
  table.sort(damaged, function(a, b)
    local da = dist(center, a.position)
    local db = dist(center, b.position)
    if math.abs(da - db) > 0.01 then
      return da < db
    end
    return (a.unit_number or 0) < (b.unit_number or 0)
  end)
  return damaged
end

--- Summarize damaged and recently destroyed friendly structures for factory alerts.
function maintenance.get_summary(surface, force, center, radius)
  state.ensure()
  if not (surface and surface.valid and force and force.valid) then
    return { damaged_count = 0, destroyed_count = 0 }
  end
  maintenance.prune_destroyed(surface, force)
  local c = center or { x = 0, y = 0 }
  local r = radius or 64
  local damaged = find_damaged_entities(surface, force, c, r)

  local lost = 0
  for _, entry in ipairs(storage.destroyed_entities) do
    if entry.surface_name == surface.name and entry.force_name == force.name then
      lost = lost + 1
    end
  end
  return {
    damaged_count = #damaged,
    destroyed_count = lost,
  }
end

local function ensure_item_via_subtask(bot, task, item_name, count, on_done)
  local main_inv = bot.entity.get_main_inventory()
  if main_inv and main_inv.valid and main_inv.get_item_count(item_name) >= count then
    return true
  end

  if task.state.sub_task == nil then
    local need = count - ((main_inv and main_inv.valid) and main_inv.get_item_count(item_name) or 0)
    local failed_key = "fetch:" .. item_name
    if not (task.state.failed_supply and task.state.failed_supply[failed_key]) then
      local tp, ts, err = supply.validate_fetch_items(bot, {
        item = item_name,
        count = math.max(1, need),
        radius = task.params.supply_radius or 64,
      })
      if not err then
        task.state.sub_task = { kind = "fetch", key = failed_key, task = { type = "fetch_items", params = tp, state = ts } }
      else
        task.state.failed_supply = task.state.failed_supply or {}
        task.state.failed_supply[failed_key] = true
      end
    end
  end

  if task.state.sub_task ~= nil and task.state.sub_task.kind == "fetch" then
    supply.tick_fetch_items(bot, task.state.sub_task.task, function(sub_bot, status, _reason, _details)
      movement.clear(sub_bot)
      local key = task.state.sub_task.key
      task.state.sub_task = nil
      if status ~= "completed" then
        task.state.failed_supply = task.state.failed_supply or {}
        task.state.failed_supply[key] = true
      end
      if on_done then on_done() end
    end)
    return false
  end

  local rec = bot.entity.force.recipes[item_name]
  if rec and rec.valid and rec.enabled and bot.entity.get_craftable_count(item_name) >= 1 then
    local started = bot.entity.begin_crafting({ count = 1, recipe = item_name, silent = true })
    if started > 0 then
      task.state.sub_task = { kind = "craft", item = item_name }
      return false
    end
  end

  return false
end

local function drain_repair_pack(main_inv, amount)
  local stack = main_inv.find_item_stack("repair-pack")
  if not (stack and stack.valid_for_read) then
    return
  end
  local ok_drain = pcall(function()
    if stack.durability and stack.durability > amount then
      stack.durability = stack.durability - amount
    else
      main_inv.remove({ name = "repair-pack", count = 1 })
    end
  end)
  if not ok_drain then
    main_inv.remove({ name = "repair-pack", count = 1 })
  end
end

local function resolve_landmark_or_pos(bot, p)
  if type(p.x) == "number" and type(p.y) == "number" then
    return { x = p.x, y = p.y }
  end
  local ref = p.landmark or p.anchor
  if type(ref) == "string" and ref ~= "" then
    local raw = ref:match("^%s*(.-)%s*$")
    local low = string.lower(raw)
    if low == "ping" or low == "last_ping" or low:sub(1, 5) == "ping:" or low:sub(1, 10) == "last_ping:" then
      local pname = nil
      if low:sub(1, 5) == "ping:" then
        pname = raw:sub(6):match("^%s*(.-)%s*$")
      elseif low:sub(1, 10) == "last_ping:" then
        pname = raw:sub(11):match("^%s*(.-)%s*$")
      end
      local surf_name = (bot and bot.surface_name) or nil
      local lp = state.get_latest_ping(pname, surf_name)
      if lp and lp.position then
        return { x = lp.position.x, y = lp.position.y }
      end
    end
    if low:sub(1, 9) == "landmark:" then
      raw = raw:sub(10)
    end
    local lid = state.normalize_id(raw)
    if lid and storage.landmarks and storage.landmarks[lid] then
      return { x = storage.landmarks[lid].position.x, y = storage.landmarks[lid].position.y }
    end
  end
  return { x = bot.entity.position.x, y = bot.entity.position.y }
end

function maintenance.validate_repair_and_rebuild(bot, params)
  local p = type(params) == "table" and params or {}
  if not p.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end

  local center = resolve_landmark_or_pos(bot, p)

  local radius = math.min(math.max(tonumber(p.radius) or 48, 8), 128)
  local supply_radius = math.min(math.max(tonumber(p.supply_radius) or 64, 16), 128)

  return {
    center = center,
    radius = radius,
    supply_radius = supply_radius,
    auto_supply = (p.auto_supply ~= false),
  }, {
    repaired_count = 0,
    rebuilt_count = 0,
    sub_task = nil,
    failed_supply = {},
    skip_ids = {},
    next_repair_tick = 0,
  }, nil
end

function maintenance.tick_repair_and_rebuild(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish_fn(bot, "failed", "bot_in_vehicle")
    return
  end

  if task.state.sub_task and task.state.sub_task.kind == "craft" then
    if entity.crafting_queue_size > 0 then
      return
    end
    task.state.sub_task = nil
  end

  local surface = entity.surface
  local force = entity.force
  local center = task.params.center
  local radius = task.params.radius
  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish_fn(bot, "failed", "missing_inventory")
    return
  end

  maintenance.prune_destroyed(surface, force)

  -- Phase 1: Repair damaged friendly structures
  local damaged = find_damaged_entities(surface, force, center, radius)
  local repair_target = nil
  for _, d_ent in ipairs(damaged) do
    if not task.state.skip_ids["dmg:" .. tostring(d_ent.unit_number)] then
      repair_target = d_ent
      break
    end
  end

  if repair_target then
    if main_inv.get_item_count("repair-pack") < 1 then
      if not task.params.auto_supply or task.state.failed_supply["fetch:repair-pack"] then
        if task.state.repaired_count > 0 or task.state.rebuilt_count > 0 then
          finish_fn(bot, "completed_partial", "missing_repair_pack", {
            repaired = task.state.repaired_count,
            rebuilt = task.state.rebuilt_count,
          })
        else
          finish_fn(bot, "failed", "missing_repair_pack")
        end
        return
      end
      ensure_item_via_subtask(bot, task, "repair-pack", 1)
      return
    end

    if movement.dist_to_bbox(entity.position, repair_target.bounding_box) > 4.5 then
      local st, _reason = movement.step(bot, repair_target.position, 3.0)
      if st == "failed" then
        task.state.skip_ids["dmg:" .. tostring(repair_target.unit_number)] = true
      end
      return
    end

    movement.clear(bot)
    if game.tick >= (task.state.next_repair_tick or 0) then
      task.state.next_repair_tick = game.tick + 10
      local heal = math.min(25, repair_target.max_health - repair_target.health)
      if heal > 0 then
        repair_target.health = repair_target.health + heal
        drain_repair_pack(main_inv, heal)
        if repair_target.health >= repair_target.max_health then
          task.state.repaired_count = task.state.repaired_count + 1
        end
      end
    end
    return
  end

  -- Phase 2: Rebuild destroyed structures recorded by on_entity_died
  local rebuild_entry = nil
  for _, entry in ipairs(storage.destroyed_entities) do
    if entry.surface_name == surface.name
      and entry.force_name == force.name
      and dist(center, entry.position) <= radius
      and not task.state.skip_ids["lost:" .. tostring(entry.id)]
    then
      rebuild_entry = entry
      break
    end
  end

  if rebuild_entry then
    if main_inv.get_item_count(rebuild_entry.item_name) < 1 then
      if task.params.auto_supply and not task.state.failed_supply["fetch:" .. rebuild_entry.item_name] then
        ensure_item_via_subtask(bot, task, rebuild_entry.item_name, 1)
        if task.state.sub_task ~= nil then
          return
        end
      end
      if main_inv.get_item_count(rebuild_entry.item_name) < 1 then
        task.state.skip_ids["lost:" .. tostring(rebuild_entry.id)] = true
        return
      end
    end

    if movement.dist(entity.position, rebuild_entry.position) > 6.0 then
      local st, _reason = movement.step(bot, rebuild_entry.position, 4.5)
      if st == "failed" then
        task.state.skip_ids["lost:" .. tostring(rebuild_entry.id)] = true
      end
      return
    end

    movement.clear(bot)
    local can_place = surface.can_place_entity({
      name = rebuild_entry.name,
      position = rebuild_entry.position,
      direction = rebuild_entry.direction,
      force = force,
    })
    if can_place then
      local created = surface.create_entity({
        name = rebuild_entry.name,
        position = rebuild_entry.position,
        direction = rebuild_entry.direction,
        force = force,
        recipe = rebuild_entry.recipe,
        raise_built = true,
      })
      if created and created.valid then
        main_inv.remove({ name = rebuild_entry.item_name, count = 1 })
        task.state.rebuilt_count = task.state.rebuilt_count + 1
        maintenance.prune_destroyed(surface, force)
        return
      end
    end
    task.state.skip_ids["lost:" .. tostring(rebuild_entry.id)] = true
    return
  end

  finish_fn(bot, "completed", nil, {
    repaired = task.state.repaired_count,
    rebuilt = task.state.rebuilt_count,
  })
end

function maintenance.validate_fortify_area(bot, params)
  local p = type(params) == "table" and params or {}
  if not p.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end

  local anchor = resolve_landmark_or_pos(bot, p)

  local turret_count = math.min(math.max(math.floor(tonumber(p.turret_count or p.count) or 2), 1), 6)
  local ammo_per_turret = math.min(math.max(math.floor(tonumber(p.ammo_per_turret) or 15), 1), 100)
  local radius = math.min(math.max(tonumber(p.radius) or 10, 4), 32)
  local supply_radius = math.min(math.max(tonumber(p.supply_radius) or 64, 16), 128)

  local surface = bot.entity.surface
  local force = bot.entity.force
  local existing_turrets = surface.find_entities_filtered({
    name = "gun-turret",
    position = anchor,
    radius = radius,
    force = force,
  })

  local sites = {}
  local offsets = {
    { dx = 3, dy = 0 },
    { dx = -3, dy = 0 },
    { dx = 0, dy = 3 },
    { dx = 0, dy = -3 },
    { dx = 4, dy = 4 },
    { dx = -4, dy = -4 },
    { dx = 4, dy = -4 },
    { dx = -4, dy = 4 },
  }
  local to_build = math.max(0, turret_count - #existing_turrets)
  for _, off in ipairs(offsets) do
    if #sites >= to_build then
      break
    end
    local cand = {
      x = math.floor(anchor.x + off.dx) + 0.5,
      y = math.floor(anchor.y + off.dy) + 0.5,
    }
    if surface.can_place_entity({ name = "gun-turret", position = cand, force = force }) then
      sites[#sites + 1] = cand
    else
      local safe = surface.find_non_colliding_position("gun-turret", cand, 6, 1)
      if safe then
        sites[#sites + 1] = safe
      end
    end
  end

  return {
    anchor = anchor,
    turret_count = turret_count,
    ammo_per_turret = ammo_per_turret,
    radius = radius,
    supply_radius = supply_radius,
    auto_supply = (p.auto_supply ~= false),
    sites = sites,
  }, {
    site_idx = 1,
    turrets_built = 0,
    ammo_loaded = 0,
    sub_task = nil,
    failed_supply = {},
    loaded_units = {},
  }, nil
end

local PERSONAL_AMMO_RESERVE = 10

local function find_turret_ammo_source(entity, main_inv)
  if main_inv and main_inv.valid then
    for _, aname in ipairs(BULLET_AMMO_ORDER) do
      local cnt = main_inv.get_item_count(aname)
      if cnt > 0 then
        return aname, main_inv, cnt
      end
    end
  end
  local char_ammo = entity and entity.valid and entity.get_inventory(defines.inventory.character_ammo) or nil
  if char_ammo and char_ammo.valid then
    for _, aname in ipairs(BULLET_AMMO_ORDER) do
      local cnt = char_ammo.get_item_count(aname)
      if cnt > PERSONAL_AMMO_RESERVE then
        return aname, char_ammo, cnt - PERSONAL_AMMO_RESERVE
      end
    end
  end
  return nil, nil, 0
end

function maintenance.tick_fortify_area(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish_fn(bot, "failed", "bot_in_vehicle")
    return
  end

  if task.state.sub_task and task.state.sub_task.kind == "craft" then
    if entity.crafting_queue_size > 0 then
      return
    end
    task.state.sub_task = nil
  end

  local surface = entity.surface
  local force = entity.force
  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish_fn(bot, "failed", "missing_inventory")
    return
  end

  -- Phase 1: Build planned gun turrets
  local sites = task.params.sites or {}
  while task.state.site_idx <= #sites do
    local pos = sites[task.state.site_idx]
    if surface.count_entities_filtered({ name = "gun-turret", position = pos, radius = 1.0, force = force }) > 0 then
      task.state.site_idx = task.state.site_idx + 1
    else
      if main_inv.get_item_count("gun-turret") < 1 then
        if task.params.auto_supply and not task.state.failed_supply["fetch:gun-turret"] then
          ensure_item_via_subtask(bot, task, "gun-turret", 1)
          if task.state.sub_task ~= nil then
            return
          end
        end
        if main_inv.get_item_count("gun-turret") < 1 then
          -- Move on to ammo loading for any turrets already built or present.
          task.state.site_idx = #sites + 1
          break
        end
      end

      if movement.dist(entity.position, pos) > 6.0 then
        local st, _reason = movement.step(bot, pos, 4.5)
        if st == "failed" then
          task.state.site_idx = task.state.site_idx + 1
        end
        return
      end

      movement.clear(bot)
      if surface.can_place_entity({ name = "gun-turret", position = pos, force = force }) then
        local turret = surface.create_entity({
          name = "gun-turret",
          position = pos,
          force = force,
          raise_built = true,
        })
        if turret and turret.valid then
          main_inv.remove({ name = "gun-turret", count = 1 })
          task.state.turrets_built = task.state.turrets_built + 1
        end
      end
      task.state.site_idx = task.state.site_idx + 1
      return
    end
  end

  -- Phase 2: Load bullet ammo into all nearby gun turrets up to ammo_per_turret
  local turrets = surface.find_entities_filtered({
    name = "gun-turret",
    position = task.params.anchor,
    radius = task.params.radius + 4,
    force = force,
  })
  table.sort(turrets, function(a, b)
    return (a.unit_number or 0) < (b.unit_number or 0)
  end)

  for _, turret in ipairs(turrets) do
    if turret.valid and not task.state.loaded_units[turret.unit_number] then
      local ammo_inv = turret.get_inventory(defines.inventory.turret_ammo)
      local current_ammo = (ammo_inv and ammo_inv.valid) and ammo_inv.get_item_count() or 0
      local need = task.params.ammo_per_turret - current_ammo
      if need <= 0 then
        task.state.loaded_units[turret.unit_number] = true
      else
        local ammo_name = find_turret_ammo_source(entity, main_inv)
        if ammo_name == nil and task.params.auto_supply then
          for _, candidate_ammo in ipairs(BULLET_AMMO_ORDER) do
            if not task.state.failed_supply["fetch:" .. candidate_ammo] then
              ensure_item_via_subtask(bot, task, candidate_ammo, need)
              if task.state.sub_task ~= nil then
                return
              end
              ammo_name = find_turret_ammo_source(entity, main_inv)
              if ammo_name then
                break
              end
            end
          end
        end

        if ammo_name == nil then
          task.state.loaded_units[turret.unit_number] = true
        else
          if movement.dist_to_bbox(entity.position, turret.bounding_box) > 5.0 then
            local st, _reason = movement.step(bot, turret.position, 3.5)
            if st == "failed" then
              task.state.loaded_units[turret.unit_number] = true
            end
            return
          end
          movement.clear(bot)
          local cur_ammo_name, ammo_src, ammo_avail = find_turret_ammo_source(entity, main_inv)
          local give = math.min(ammo_avail, need)
          if cur_ammo_name and ammo_src and give > 0 and ammo_inv and ammo_inv.valid then
            local inserted = ammo_inv.insert({ name = cur_ammo_name, count = give })
            if inserted > 0 then
              ammo_src.remove({ name = cur_ammo_name, count = inserted })
              task.state.ammo_loaded = task.state.ammo_loaded + inserted
            end
          end
          task.state.loaded_units[turret.unit_number] = true
          return
        end
      end
    end
  end

  if #turrets == 0 and task.state.turrets_built == 0 then
    finish_fn(bot, "failed", "missing_gun_turrets")
    return
  end

  finish_fn(bot, "completed", nil, {
    turrets_built = task.state.turrets_built,
    ammo_loaded = task.state.ammo_loaded,
  })
end

-- Area Upgrade (upgrade_area) -----------------------------------------------

local EXTRA_UPGRADES = {
  ["wooden-chest"] = "iron-chest",
  ["iron-chest"] = "steel-chest",
  ["burner-inserter"] = "inserter",
  ["small-electric-pole"] = "medium-electric-pole",
}

local UPGRADE_TYPES_BY_CAT = {
  all = { "furnace", "transport-belt", "underground-belt", "splitter", "inserter", "assembling-machine", "container", "electric-pole" },
  belts = { "transport-belt", "underground-belt", "splitter" },
  furnaces = { "furnace" },
  assemblers = { "assembling-machine" },
  inserters = { "inserter" },
  chests = { "container" },
  poles = { "electric-pole" },
}

local function item_for_upgrade_proto(proto)
  if proto and proto.items_to_place_this and proto.items_to_place_this[1] then
    return proto.items_to_place_this[1].name
  end
  return nil
end

local function is_upgrade_unlocked(force, main_inv, target_item)
  if main_inv and main_inv.valid and main_inv.get_item_count(target_item) >= 1 then
    return true
  end
  local rec = force and force.recipes and force.recipes[target_item]
  return (rec and rec.valid and rec.enabled) == true
end

local function resolve_upgrade_target(ent, force, main_inv, p)
  if not (ent and ent.valid) then
    return nil, nil
  end
  if p.from_entity and ent.name ~= p.from_entity then
    return nil, nil
  end

  local target_name = nil
  if p.to_entity then
    local dst_proto = prototypes.entity[p.to_entity]
    local src_proto = ent.prototype
    if dst_proto and src_proto
      and ent.name ~= p.to_entity
      and ent.type == dst_proto.type
      and src_proto.fast_replaceable_group ~= nil
      and src_proto.fast_replaceable_group == dst_proto.fast_replaceable_group
    then
      target_name = p.to_entity
    end
  else
    local nu = ent.prototype and ent.prototype.next_upgrade
    if nu and nu.name then
      target_name = nu.name
    elseif EXTRA_UPGRADES[ent.name] then
      target_name = EXTRA_UPGRADES[ent.name]
    end
  end

  if not target_name then
    return nil, nil
  end
  local target_proto = prototypes.entity[target_name]
  local target_item = item_for_upgrade_proto(target_proto)
  if not target_item then
    return nil, nil
  end
  if not is_upgrade_unlocked(force, main_inv, target_item) then
    return nil, nil
  end
  return target_name, target_item
end

function maintenance.validate_upgrade_area(bot, params)
  local p = type(params) == "table" and params or {}
  if not p.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end

  local category = string.lower(tostring(p.category or "all"))
  if not UPGRADE_TYPES_BY_CAT[category] then
    return nil, nil, { ok = false, error = "invalid_category", category = category }
  end
  if p.to_entity ~= nil then
    if type(p.to_entity) ~= "string" or not prototypes.entity[p.to_entity] then
      return nil, nil, { ok = false, error = "unknown_entity", entity = tostring(p.to_entity) }
    end
  end

  local center = resolve_landmark_or_pos(bot, p)
  local radius = math.min(math.max(tonumber(p.radius) or 32, 4), 96)
  local max_upgrades = math.min(math.max(math.floor(tonumber(p.max_upgrades) or 60), 1), 200)
  local supply_radius = math.min(math.max(tonumber(p.supply_radius) or 64, 16), 128)

  return {
    center = center,
    radius = radius,
    max_upgrades = max_upgrades,
    supply_radius = supply_radius,
    category = category,
    from_entity = (type(p.from_entity) == "string" and p.from_entity ~= "") and p.from_entity or nil,
    to_entity = (type(p.to_entity) == "string" and p.to_entity ~= "") and p.to_entity or nil,
    auto_supply = (p.auto_supply ~= false),
  }, {
    upgraded_count = 0,
    upgraded_by_type = {},
    missing_items = {},
    sub_task = nil,
    failed_supply = {},
    skip_ids = {},
  }, nil
end

function maintenance.tick_upgrade_area(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish_fn(bot, "failed", "bot_in_vehicle")
    return
  end

  if task.state.sub_task and task.state.sub_task.kind == "craft" then
    if entity.crafting_queue_size > 0 then
      return
    end
    task.state.sub_task = nil
  end

  if task.state.upgraded_count >= task.params.max_upgrades then
    finish_fn(bot, "completed", nil, {
      upgraded = task.state.upgraded_count,
      upgraded_by_type = task.state.upgraded_by_type,
    })
    return
  end

  local surface = entity.surface
  local force = entity.force
  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish_fn(bot, "failed", "missing_inventory")
    return
  end

  local entity_types = UPGRADE_TYPES_BY_CAT[task.params.category] or UPGRADE_TYPES_BY_CAT.all
  local raw = surface.find_entities_filtered({
    position = task.params.center,
    radius = task.params.radius,
    type = entity_types,
    force = force,
  })

  local candidates = {}
  local missing_now = {}
  for _, ent in ipairs(raw) do
    if ent.valid and not task.state.skip_ids["upg:" .. tostring(ent.unit_number or (ent.position.x .. "," .. ent.position.y))] then
      local tname, titem = resolve_upgrade_target(ent, force, main_inv, task.params)
      if tname and titem then
        if task.state.failed_supply["upgrade:" .. titem] then
          missing_now[titem] = (missing_now[titem] or 0) + 1
        else
          candidates[#candidates + 1] = {
            entity = ent,
            target_name = tname,
            target_item = titem,
            d2 = dist(entity.position, ent.position),
          }
        end
      end
    end
  end

  table.sort(candidates, function(a, b)
    if math.abs(a.d2 - b.d2) > 0.01 then
      return a.d2 < b.d2
    end
    return (a.entity.unit_number or 0) < (b.entity.unit_number or 0)
  end)

  if #candidates == 0 then
    if next(missing_now) ~= nil then
      local status = (task.state.upgraded_count > 0) and "completed_partial" or "failed"
      finish_fn(bot, status, "missing_upgrade_items", {
        upgraded = task.state.upgraded_count,
        upgraded_by_type = task.state.upgraded_by_type,
        missing_items = missing_now,
      })
    else
      finish_fn(bot, "completed", nil, {
        upgraded = task.state.upgraded_count,
        upgraded_by_type = task.state.upgraded_by_type,
      })
    end
    return
  end

  local pick = candidates[1]
  local ent = pick.entity
  local target_name = pick.target_name
  local target_item = pick.target_item
  local skip_key = "upg:" .. tostring(ent.unit_number or (ent.position.x .. "," .. ent.position.y))

  if main_inv.get_item_count(target_item) < 1 then
    if task.params.auto_supply then
      ensure_item_via_subtask(bot, task, target_item, 1)
      if task.state.sub_task ~= nil then
        return
      end
    end
    if main_inv.get_item_count(target_item) < 1 then
      task.state.failed_supply["upgrade:" .. target_item] = true
      return
    end
  end

  if movement.dist_to_bbox(entity.position, ent.bounding_box) > 6.0 then
    local st, _reason = movement.step(bot, ent.position, 4.5)
    if st == "failed" then
      task.state.skip_ids[skip_key] = true
    end
    return
  end

  movement.clear(bot)
  local create_args = {
    name = target_name,
    position = { x = ent.position.x, y = ent.position.y },
    direction = ent.direction,
    force = force,
    fast_replace = true,
    character = entity,
    spill = true,
    raise_built = true,
  }
  if ent.type == "underground-belt" then
    create_args.type = ent.belt_to_ground_type
  end

  local ok_up, created = pcall(surface.create_entity, create_args)
  if ok_up and created and created.valid then
    main_inv.remove({ name = target_item, count = 1 })
    task.state.upgraded_count = task.state.upgraded_count + 1
    task.state.upgraded_by_type[target_name] = (task.state.upgraded_by_type[target_name] or 0) + 1
    local created_key = "upg:" .. tostring(created.unit_number or (created.position.x .. "," .. created.position.y))
    task.state.skip_ids[created_key] = true
  else
    task.state.skip_ids[skip_key] = true
  end
end

--- Non-blocking per-tick repair and turret-refill service around a patrol waypoint.
--- Returns true while actively moving/servicing, false when nothing nearby needs attention.
function maintenance.tick_quick_area_service(bot, center, radius, state_tbl, ammo_per_turret)
  local entity = bot.entity
  if not (entity and entity.valid) or entity.vehicle ~= nil then
    return false
  end
  local surface = entity.surface
  local force = entity.force
  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    return false
  end

  state_tbl.service_skips = state_tbl.service_skips or {}
  local target_ammo = tonumber(ammo_per_turret) or 15

  -- 1. Repair damaged friendly structures with repair-packs in inventory
  if main_inv.get_item_count("repair-pack") >= 1 then
    local damaged = find_damaged_entities(surface, force, center, radius)
    for _, d_ent in ipairs(damaged) do
      local skey = "dmg:" .. tostring(d_ent.unit_number or (d_ent.position.x .. "," .. d_ent.position.y))
      if not state_tbl.service_skips[skey] then
        if movement.dist_to_bbox(entity.position, d_ent.bounding_box) > 4.5 then
          local st, _ = movement.step(bot, d_ent.position, 3.0)
          if st == "failed" then
            state_tbl.service_skips[skey] = true
          end
          return true
        end
        movement.clear(bot)
        if game.tick >= (state_tbl.next_repair_tick or 0) then
          state_tbl.next_repair_tick = game.tick + 10
          local heal = math.min(25, d_ent.max_health - d_ent.health)
          if heal > 0 then
            d_ent.health = d_ent.health + heal
            drain_repair_pack(main_inv, heal)
            if d_ent.health >= d_ent.max_health then
              state_tbl.repaired_count = (state_tbl.repaired_count or 0) + 1
            end
          end
        end
        return true
      end
    end
  end

  -- 2. Refill low gun-turrets using bullet ammo currently held by bot
  local ammo_name = find_turret_ammo_source(entity, main_inv)
  if ammo_name ~= nil then
    local turrets = surface.find_entities_filtered({
      name = "gun-turret",
      position = center,
      radius = radius,
      force = force,
    })
    table.sort(turrets, function(a, b)
      return (a.unit_number or 0) < (b.unit_number or 0)
    end)
    for _, turret in ipairs(turrets) do
      if turret.valid then
        local skey = "tur:" .. tostring(turret.unit_number or 0)
        if not state_tbl.service_skips[skey] then
          local ammo_inv = turret.get_inventory(defines.inventory.turret_ammo)
          local cur = (ammo_inv and ammo_inv.valid) and ammo_inv.get_item_count() or 0
          local need = target_ammo - cur
          if need > 0 and ammo_inv and ammo_inv.valid then
            if movement.dist_to_bbox(entity.position, turret.bounding_box) > 5.0 then
              local st, _ = movement.step(bot, turret.position, 3.5)
              if st == "failed" then
                state_tbl.service_skips[skey] = true
              end
              return true
            end
            movement.clear(bot)
            local cur_ammo_name, ammo_src, ammo_avail = find_turret_ammo_source(entity, main_inv)
            local give = math.min(ammo_avail, need)
            if cur_ammo_name and ammo_src and give > 0 then
              local inserted = ammo_inv.insert({ name = cur_ammo_name, count = give })
              if inserted > 0 then
                ammo_src.remove({ name = cur_ammo_name, count = inserted })
                state_tbl.ammo_loaded = (state_tbl.ammo_loaded or 0) + inserted
              end
            end
            state_tbl.service_skips[skey] = true
            return true
          end
        end
      end
    end
  end

  return false
end

return maintenance
