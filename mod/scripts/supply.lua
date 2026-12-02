-- Self-sufficient item scanning, fetching (chests, outputs, belts, ground),
-- furnace smelting, and burner refueling.
-- Strictly NO mutable file-local state in this module; all state lives in `storage`.

local state = require("scripts.state")
local movement = require("scripts.movement")
local vehicles = require("scripts.vehicles")
local combat = require("scripts.combat")

local supply = {}

local DEFAULT_SOURCES = { "chest", "output", "belt", "ground" }
local VALID_SOURCES = {
  chest = true,
  output = true,
  belt = true,
  ground = true,
}

local FUEL_PRIORITY = {
  ["nuclear-fuel"] = 400,
  ["rocket-fuel"] = 300,
  ["solid-fuel"] = 200,
  ["coal"] = 100,
  ["wood"] = 50,
}

local ORE_ITEMS = {
  ["iron-ore"] = true,
  ["copper-ore"] = true,
  ["coal"] = true,
  ["stone"] = true,
  ["uranium-ore"] = true,
  ["wood"] = true,
}

local REFUEL_TYPES_BY_FILTER = {
  all = { "furnace", "mining-drill", "boiler", "inserter", "car" },
  furnace = { "furnace" },
  ["mining-drill"] = { "mining-drill" },
  drill = { "mining-drill" },
  boiler = { "boiler" },
  inserter = { "inserter" },
  car = { "car" },
}

local function clamp(val, default_val, min_val, max_val)
  local n = tonumber(val)
  if n == nil then
    return default_val
  end
  if n < min_val then
    return min_val
  end
  if n > max_val then
    return max_val
  end
  return n
end

local function is_friendly(entity, force)
  if not (entity and entity.valid) then
    return false
  end
  return entity.force == force or entity.force.name == "neutral"
end

local function entity_sort_less(a, b, ref_pos)
  local ax, ay = a.position.x, a.position.y
  local bx, by = b.position.x, b.position.y
  local ad2 = (ax - ref_pos.x) ^ 2 + (ay - ref_pos.y) ^ 2
  local bd2 = (bx - ref_pos.x) ^ 2 + (by - ref_pos.y) ^ 2
  if ad2 ~= bd2 then
    return ad2 < bd2
  end
  if ax ~= bx then
    return ax < bx
  end
  if ay ~= by then
    return ay < by
  end
  return (a.unit_number or 0) < (b.unit_number or 0)
end

local function entity_key(ent, prefix)
  if ent.unit_number then
    return string.format("%s:%d", prefix or ent.type, ent.unit_number)
  end
  return string.format("%s:%.2f,%.2f", prefix or ent.type, ent.position.x, ent.position.y)
end

--- Resolve explicit coordinates or near_player anchor; returns nil when defaulting to near_bot.
function supply.resolve_center(_bot, params)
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

  local anchor = params.anchor
  if type(anchor) == "table" then
    local x = anchor.x or anchor[1]
    local y = anchor.y or anchor[2]
    if type(x) == "number" and type(y) == "number" then
      return { x = x, y = y }
    end
  elseif type(anchor) == "string" then
    local raw = anchor:match("^%s*(.-)%s*$")
    local low = string.lower(raw)
    if low == "near_player" or low:sub(1, 12) == "near_player:" then
      local pname = (low:sub(1, 12) == "near_player:") and raw:sub(13) or params.player_name
      local pl = vehicles.find_player(pname)
      if pl and pl.valid and pl.connected then
        local ppos = (pl.character and pl.character.valid) and pl.character.position or pl.position
        return { x = ppos.x, y = ppos.y }
      end
    end
  elseif type(params.player_name) == "string" and params.player_name ~= "" then
    local pl = vehicles.find_player(params.player_name)
    if pl and pl.valid and pl.connected then
      local ppos = (pl.character and pl.character.valid) and pl.character.position or pl.position
      return { x = ppos.x, y = ppos.y }
    end
  end

  return nil
end

local function parse_sources(raw_sources)
  if type(raw_sources) ~= "table" or #raw_sources == 0 then
    local copy = {}
    for i, v in ipairs(DEFAULT_SOURCES) do
      copy[i] = v
    end
    return copy
  end
  local result = {}
  local seen = {}
  for _, raw in ipairs(raw_sources) do
    local norm = string.lower(tostring(raw or ""):match("^%s*(.-)%s*$"))
    if VALID_SOURCES[norm] and not seen[norm] then
      seen[norm] = true
      result[#result + 1] = norm
    end
  end
  if #result == 0 then
    for i, v in ipairs(DEFAULT_SOURCES) do
      result[i] = v
    end
  end
  return result
end

local function item_matches_category(item_name, category, item_filter)
  if item_filter ~= nil then
    return item_name == item_filter
  end
  local cat = string.lower(tostring(category or "all"))
  if cat == "" or cat == "all" then
    return true
  end
  local proto = prototypes.item[item_name]
  if not proto then
    return false
  end
  if cat == "combat" or cat == "weapons" or cat == "gear" then
    return proto.type == "gun" or proto.type == "ammo" or proto.type == "armor"
  elseif cat == "fuel" then
    return (proto.fuel_value or 0) > 0
  elseif cat == "ore" then
    return ORE_ITEMS[item_name] == true
  elseif cat == "gun" or cat == "ammo" or cat == "armor" then
    return proto.type == cat
  end
  return true
end

local function item_type_of(item_name)
  local proto = prototypes.item[item_name]
  return proto and proto.type or "item"
end

local function serialize_filtered_inv_counts(inv, category, item_filter)
  local counts = {}
  if not (inv and inv.valid) then
    return {}, counts
  end
  for _, st in ipairs(inv.get_contents()) do
    local n = st.name
    local c = st.count or 0
    if n and c > 0 and item_matches_category(n, category, item_filter) then
      counts[n] = (counts[n] or 0) + c
    end
  end
  local items = {}
  for _, n in ipairs(state.sorted_keys(counts)) do
    items[#items + 1] = {
      name = n,
      type = item_type_of(n),
      count = counts[n],
    }
  end
  return items, counts
end

local function transfer_named_items(src_inv, dst_inv, item_name, want)
  if not (src_inv and src_inv.valid and dst_inv and dst_inv.valid) or want < 1 then
    return 0
  end
  local proto = prototypes.item[item_name]
  if proto and proto.stack_size == 1 then
    local moved = 0
    for idx = 1, #src_inv do
      if moved >= want then
        break
      end
      local s = src_inv[idx]
      if s.valid_for_read and s.name == item_name then
        for k = 1, #dst_inv do
          if not dst_inv[k].valid_for_read then
            if dst_inv[k].transfer_stack(s, 1) then
              moved = moved + 1
              break
            end
          end
        end
      end
    end
    return moved
  end

  local avail = src_inv.get_item_count(item_name)
  local to_move = math.min(avail, want)
  if to_move < 1 then
    return 0
  end
  local inserted = dst_inv.insert({ name = item_name, count = to_move })
  if inserted <= 0 then
    return 0
  end
  local removed = src_inv.remove({ name = item_name, count = inserted })
  if removed < inserted then
    dst_inv.remove({ name = item_name, count = inserted - removed })
  end
  return removed
end

local function is_fuel_compatible(item_proto, burner_proto)
  if not (item_proto and (item_proto.fuel_value or 0) > 0) then
    return false
  end
  if not (burner_proto and burner_proto.fuel_categories) then
    return false
  end
  local item_cats = item_proto.fuel_categories
  if type(item_cats) == "table" then
    for _, cat in ipairs(item_cats) do
      if burner_proto.fuel_categories[cat] == true then
        return true
      end
    end
  end
  return false
end

local function fuel_rank(item_proto)
  local preset = FUEL_PRIORITY[item_proto.name]
  if preset then
    return preset
  end
  return (item_proto.fuel_value or 0) / 1000000.0
end

local function pick_best_fuel_in_inv(main_inv, burner_proto, preferred_fuel)
  if not (main_inv and main_inv.valid and burner_proto) then
    return nil
  end
  if preferred_fuel ~= nil then
    local proto = prototypes.item[preferred_fuel]
    if proto and is_fuel_compatible(proto, burner_proto) and main_inv.get_item_count(preferred_fuel) > 0 then
      return preferred_fuel
    end
    return nil
  end

  local best_name = nil
  local best_score = -1
  for _, st in ipairs(main_inv.get_contents()) do
    local n = st.name
    local c = st.count or 0
    if n and c > 0 then
      local proto = prototypes.item[n]
      if proto and is_fuel_compatible(proto, burner_proto) then
        local sc = fuel_rank(proto)
        if sc > best_score or (sc == best_score and best_name and n < best_name) then
          best_score = sc
          best_name = n
        end
      end
    end
  end
  return best_name
end

local function finish(finish_fn, bot, status, reason, details)
  if finish_fn then
    finish_fn(bot, status, reason, details)
  end
end

-- 1. Read-only inspection: scan_nearby_items -------------------------------

function supply.scan_nearby_items(bot, params)
  if not (bot and bot.entity and bot.entity.valid) then
    return { ok = false, error = "bot_invalid", bot_id = bot and bot.id or nil }
  end
  local p = type(params) == "table" and params or {}
  local entity = bot.entity
  local surface = entity.surface
  local force = entity.force

  local center = supply.resolve_center(bot, p) or { x = entity.position.x, y = entity.position.y }
  local radius = clamp(p.radius, 24, 4, 64)
  local category = string.lower(tostring(p.category or "all"))
  local item_filter = nil
  if type(p.item) == "string" and p.item ~= "" then
    item_filter = p.item:match("^%s*(.-)%s*$")
    if not prototypes.item[item_filter] then
      return { ok = false, error = "unknown_item", item = item_filter }
    end
  end

  local totals = {}
  local function add_totals(counts)
    for k, v in pairs(counts) do
      totals[k] = (totals[k] or 0) + v
    end
  end

  -- Chests
  local raw_chests = surface.find_entities_filtered({
    position = center,
    radius = radius,
    type = { "container", "logistic-container" },
  })
  table.sort(raw_chests, function(a, b)
    return entity_sort_less(a, b, center)
  end)
  local chests = {}
  for _, ent in ipairs(raw_chests) do
    if #chests >= 12 then
      break
    end
    if is_friendly(ent, force) then
      local inv = ent.get_inventory(defines.inventory.chest)
      local items, counts = serialize_filtered_inv_counts(inv, category, item_filter)
      if #items > 0 then
        add_totals(counts)
        chests[#chests + 1] = {
          unit_number = ent.unit_number,
          name = ent.name,
          position = state.round_pos(ent.position),
          distance = state.round2(movement.dist(center, ent.position)),
          items = items,
        }
      end
    end
  end

  -- Machine outputs
  local raw_machines = surface.find_entities_filtered({
    position = center,
    radius = radius,
    type = { "furnace", "assembling-machine", "mining-drill" },
  })
  table.sort(raw_machines, function(a, b)
    return entity_sort_less(a, b, center)
  end)
  local outputs = {}
  for _, ent in ipairs(raw_machines) do
    if #outputs >= 12 then
      break
    end
    if is_friendly(ent, force) then
      local inv = ent.get_output_inventory()
      local items, counts = serialize_filtered_inv_counts(inv, category, item_filter)
      if #items > 0 then
        add_totals(counts)
        outputs[#outputs + 1] = {
          unit_number = ent.unit_number,
          name = ent.name,
          position = state.round_pos(ent.position),
          distance = state.round2(movement.dist(center, ent.position)),
          items = items,
        }
      end
    end
  end

  -- Ground items aggregated
  local raw_ground = surface.find_entities_filtered({
    position = center,
    radius = radius,
    type = "item-entity",
  })
  local ground_agg = {}
  for _, ent in ipairs(raw_ground) do
    if ent.valid and ent.stack and ent.stack.valid_for_read then
      local n = ent.stack.name
      local c = ent.stack.count or 0
      if c > 0 and item_matches_category(n, category, item_filter) then
        totals[n] = (totals[n] or 0) + c
        local d = movement.dist(center, ent.position)
        local g = ground_agg[n]
        if not g then
          ground_agg[n] = {
            name = n,
            type = item_type_of(n),
            count = c,
            nearest_position = state.round_pos(ent.position),
            distance = state.round2(d),
            _d = d,
          }
        else
          g.count = g.count + c
          if d < g._d then
            g._d = d
            g.distance = state.round2(d)
            g.nearest_position = state.round_pos(ent.position)
          end
        end
      end
    end
  end
  local ground = {}
  for _, n in ipairs(state.sorted_keys(ground_agg)) do
    local entry = ground_agg[n]
    entry._d = nil
    ground[#ground + 1] = entry
  end
  table.sort(ground, function(a, b)
    if a.distance ~= b.distance then
      return a.distance < b.distance
    end
    return a.name < b.name
  end)

  -- Transport belts aggregated
  local raw_belts = surface.find_entities_filtered({
    position = center,
    radius = radius,
    type = { "transport-belt", "underground-belt", "splitter" },
  })
  local belt_agg = {}
  for _, ent in ipairs(raw_belts) do
    if is_friendly(ent, force) then
      local d = movement.dist(center, ent.position)
      local max_idx = ent.get_max_transport_line_index()
      for line_idx = 1, max_idx do
        local line = ent.get_transport_line(line_idx)
        if line and line.valid then
          for _, st in ipairs(line.get_contents()) do
            local n = st.name
            local c = st.count or 0
            if n and c > 0 and item_matches_category(n, category, item_filter) then
              totals[n] = (totals[n] or 0) + c
              local b = belt_agg[n]
              if not b then
                belt_agg[n] = {
                  name = n,
                  type = item_type_of(n),
                  count = c,
                  nearest_position = state.round_pos(ent.position),
                  distance = state.round2(d),
                  _d = d,
                }
              else
                b.count = b.count + c
                if d < b._d then
                  b._d = d
                  b.distance = state.round2(d)
                  b.nearest_position = state.round_pos(ent.position)
                end
              end
            end
          end
        end
      end
    end
  end
  local belts = {}
  for _, n in ipairs(state.sorted_keys(belt_agg)) do
    local entry = belt_agg[n]
    entry._d = nil
    belts[#belts + 1] = entry
  end
  table.sort(belts, function(a, b)
    if a.distance ~= b.distance then
      return a.distance < b.distance
    end
    return a.name < b.name
  end)

  return {
    ok = true,
    bot_id = bot.id,
    center = state.round_pos(center),
    radius = radius,
    category = category,
    chests = chests,
    outputs = outputs,
    ground = ground,
    belts = belts,
    totals = totals,
    tick = game.tick,
  }
end

-- 2. Task: fetch_items -----------------------------------------------------

function supply.validate_fetch_items(bot, params)
  if not params.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end
  local item = params.item or params.item_name
  if type(item) ~= "string" or item == "" then
    return nil, nil, { ok = false, error = "missing_item_name" }
  end
  item = item:match("^%s*(.-)%s*$")
  if not prototypes.item[item] then
    return nil, nil, { ok = false, error = "unknown_item", item = item }
  end
  local count = math.floor(tonumber(params.count) or 1)
  if count < 1 then
    return nil, nil, { ok = false, error = "invalid_count" }
  end
  local radius = clamp(params.radius, 48, 4, 128)
  local sources = parse_sources(params.sources)
  local equip = (params.equip == true)
  local center = supply.resolve_center(bot, params)

  local task_params = {
    item = item,
    count = count,
    radius = radius,
    sources = sources,
    equip = equip,
    center = center,
  }
  local task_state = {
    center = center,
    target_entity = nil,
    target_source = nil,
    collected = 0,
    sources_used = {},
    excluded = {},
  }
  return task_params, task_state, nil
end

local function entity_has_fetch_item(ent, source_kind, item_name, force)
  if not (ent and ent.valid) then
    return false
  end
  if source_kind == "chest" then
    if not is_friendly(ent, force) then
      return false
    end
    local inv = ent.get_inventory(defines.inventory.chest)
    return inv and inv.valid and inv.get_item_count(item_name) > 0
  elseif source_kind == "output" then
    if not is_friendly(ent, force) then
      return false
    end
    local inv = ent.get_output_inventory()
    return inv and inv.valid and inv.get_item_count(item_name) > 0
  elseif source_kind == "belt" then
    if not is_friendly(ent, force) then
      return false
    end
    local max_idx = ent.get_max_transport_line_index()
    for i = 1, max_idx do
      local line = ent.get_transport_line(i)
      if line and line.valid and line.get_item_count(item_name) > 0 then
        return true
      end
    end
    return false
  elseif source_kind == "ground" then
    return ent.stack and ent.stack.valid_for_read and ent.stack.name == item_name and ent.stack.count > 0
  end
  return false
end

local SOURCE_ENTITY_TYPES = {
  chest = { "container", "logistic-container" },
  output = { "furnace", "assembling-machine", "mining-drill" },
  belt = { "transport-belt", "underground-belt", "splitter" },
  ground = { "item-entity" },
}

local function find_next_fetch_target(surface, center, radius, sources, item_name, bot_pos, force, excluded)
  for _, skind in ipairs(sources) do
    local ents = surface.find_entities_filtered({
      position = center,
      radius = radius,
      type = SOURCE_ENTITY_TYPES[skind],
    })
    local best = nil
    local best_d2 = math.huge
    for _, ent in ipairs(ents) do
      if ent.valid then
        local ekey = entity_key(ent, skind)
        if not (excluded and excluded[ekey]) and entity_has_fetch_item(ent, skind, item_name, force) then
          local dx = ent.position.x - bot_pos.x
          local dy = ent.position.y - bot_pos.y
          local d2 = dx * dx + dy * dy
          if d2 < best_d2 or (d2 == best_d2 and best and entity_sort_less(ent, best, bot_pos)) then
            best = ent
            best_d2 = d2
          end
        end
      end
    end
    if best then
      return best, skind
    end
  end
  return nil, nil
end

local function extract_from_fetch_target(target, skind, main_inv, item_name, need)
  if skind == "chest" then
    return transfer_named_items(target.get_inventory(defines.inventory.chest), main_inv, item_name, need)
  elseif skind == "output" then
    return transfer_named_items(target.get_output_inventory(), main_inv, item_name, need)
  elseif skind == "belt" then
    local total_moved = 0
    local max_idx = target.get_max_transport_line_index()
    for line_idx = 1, max_idx do
      if total_moved >= need then
        break
      end
      local line = target.get_transport_line(line_idx)
      if line and line.valid then
        local avail = line.get_item_count(item_name)
        if avail > 0 then
          local want = math.min(need - total_moved, avail)
          local ins = main_inv.insert({ name = item_name, count = want })
          if ins > 0 then
            local rem = line.remove_item({ name = item_name, count = ins })
            if rem < ins then
              main_inv.remove({ name = item_name, count = ins - rem })
            end
            total_moved = total_moved + rem
          end
        end
      end
    end
    return total_moved
  elseif skind == "ground" then
    if not (target.valid and target.stack and target.stack.valid_for_read) then
      return 0
    end
    local st = target.stack
    local before_cnt = st.count
    local want = math.min(need, before_cnt)
    if want < 1 then
      return 0
    end
    if want == before_cnt then
      for k = 1, #main_inv do
        if not main_inv[k].valid_for_read then
          if main_inv[k].transfer_stack(st) then
            if target.valid and (not target.stack.valid_for_read or target.stack.count <= 0) then
              target.destroy()
            end
            return want
          end
        end
      end
      local ins = main_inv.insert(st)
      if ins > 0 then
        if ins >= before_cnt then
          target.destroy()
        else
          st.count = before_cnt - ins
        end
      end
      return ins
    else
      local ins = main_inv.insert({ name = item_name, count = want })
      if ins > 0 then
        if ins >= before_cnt then
          target.destroy()
        else
          st.count = before_cnt - ins
        end
      end
      return ins
    end
  end
  return 0
end

local function apply_fetch_auto_equip(bot, task)
  local item = task.params.item
  local proto = prototypes.item[item]
  if not proto then
    return
  end
  if task.params.equip then
    if proto.type == "gun" then
      combat.equip_best_gear(bot, item)
    elseif combat.is_equipment_item(item) then
      combat.equip_best_gear(bot)
    end
  elseif combat.is_equipment_item(item) and combat.ensure_bot(bot).auto_equip ~= false then
    combat.equip_best_gear(bot)
  end
end

local function list_used_sources(used_map)
  local list = {}
  for _, skind in ipairs(DEFAULT_SOURCES) do
    if used_map[skind] then
      list[#list + 1] = skind
    end
  end
  return list
end

function supply.tick_fetch_items(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish(finish_fn, bot, "failed", "bot_in_vehicle")
    return
  end

  if task.state.center == nil then
    task.state.center = { x = entity.position.x, y = entity.position.y }
  end

  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish(finish_fn, bot, "failed", "missing_inventory")
    return
  end

  if task.state.collected >= task.params.count then
    apply_fetch_auto_equip(bot, task)
    finish(finish_fn, bot, "completed", nil, {
      item = task.params.item,
      collected = task.state.collected,
      requested = task.params.count,
      sources_used = list_used_sources(task.state.sources_used),
    })
    return
  end

  local target = task.state.target_entity
  local skind = task.state.target_source
  if not (target and target.valid and skind and entity_has_fetch_item(target, skind, task.params.item, entity.force)) then
    target, skind = find_next_fetch_target(
      entity.surface,
      task.state.center,
      task.params.radius,
      task.params.sources,
      task.params.item,
      entity.position,
      entity.force,
      task.state.excluded
    )
    task.state.target_entity = target
    task.state.target_source = skind
  end

  if not target then
    if task.state.collected > 0 then
      apply_fetch_auto_equip(bot, task)
      finish(finish_fn, bot, "completed_partial", "insufficient_supply", {
        item = task.params.item,
        collected = task.state.collected,
        requested = task.params.count,
        sources_used = list_used_sources(task.state.sources_used),
      })
    else
      finish(finish_fn, bot, "failed", "item_not_found", {
        item = task.params.item,
        collected = 0,
        requested = task.params.count,
      })
    end
    return
  end

  local max_reach = (skind == "chest" or skind == "output") and 5.5 or 2.6
  local d = (skind == "chest" or skind == "output")
    and movement.dist_to_bbox(entity.position, target.bounding_box)
    or movement.dist(entity.position, target.position)

  if d > max_reach then
    local goal_r = (skind == "chest" or skind == "output") and 4.0 or 1.8
    local st, _reason = movement.step(bot, target.position, goal_r)
    if st == "failed" then
      task.state.excluded[entity_key(target, skind)] = true
      task.state.target_entity = nil
      task.state.target_source = nil
    end
    return
  end

  movement.clear(bot)
  local need = task.params.count - task.state.collected
  local moved = extract_from_fetch_target(target, skind, main_inv, task.params.item, need)

  if moved > 0 then
    task.state.collected = task.state.collected + moved
    task.state.sources_used[skind] = true
    if not entity_has_fetch_item(target, skind, task.params.item, entity.force) then
      task.state.target_entity = nil
      task.state.target_source = nil
    end
    if task.state.collected >= task.params.count then
      apply_fetch_auto_equip(bot, task)
      finish(finish_fn, bot, "completed", nil, {
        item = task.params.item,
        collected = task.state.collected,
        requested = task.params.count,
        sources_used = list_used_sources(task.state.sources_used),
      })
    end
    return
  end

  -- Bot inventory full before completing
  if task.state.collected > 0 then
    apply_fetch_auto_equip(bot, task)
  end
  finish(finish_fn, bot, (task.state.collected > 0) and "completed_partial" or "failed", "bot_inventory_full", {
    item = task.params.item,
    collected = task.state.collected,
    requested = task.params.count,
    sources_used = list_used_sources(task.state.sources_used),
  })
end

-- 3. Task: smelt_items -----------------------------------------------------

local function find_smelting_recipe(force, output_item)
  local rec_names = {}
  for rec_name, _ in pairs(force.recipes) do
    rec_names[#rec_names + 1] = rec_name
  end
  table.sort(rec_names)
  for _, rec_name in ipairs(rec_names) do
    local rec = force.recipes[rec_name]
    if rec and rec.valid and rec.enabled then
      local is_smelting = false
      for _, cat in ipairs(rec.categories or {}) do
        if cat == "smelting" then
          is_smelting = true
          break
        end
      end
      if is_smelting and rec.ingredients and #rec.ingredients == 1 and rec.ingredients[1].type == "item" then
        for _, prod in ipairs(rec.products or {}) do
          if prod.type == "item" and prod.name == output_item then
            return {
              recipe_name = rec.name,
              input_item = rec.ingredients[1].name,
              input_per_craft = rec.ingredients[1].amount or 1,
              output_per_craft = prod.amount or prod.amount_min or 1,
            }
          end
        end
      end
    end
  end
  return nil
end

function supply.validate_smelt_items(bot, params)
  if not params.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end
  local item = params.item or params.item_name
  if type(item) ~= "string" or item == "" then
    return nil, nil, { ok = false, error = "missing_item_name" }
  end
  item = item:match("^%s*(.-)%s*$")
  if not prototypes.item[item] then
    return nil, nil, { ok = false, error = "unknown_item", item = item }
  end
  local srec = find_smelting_recipe(bot.entity.force, item)
  if not srec then
    return nil, nil, { ok = false, error = "not_smeltable", item = item }
  end
  local count = math.floor(tonumber(params.count) or 1)
  if count < 1 then
    return nil, nil, { ok = false, error = "invalid_count" }
  end
  local radius = clamp(params.radius, 32, 4, 96)
  local center = supply.resolve_center(bot, params)

  local task_params = {
    output_item = item,
    input_item = srec.input_item,
    input_per_craft = srec.input_per_craft,
    output_per_craft = srec.output_per_craft,
    count = count,
    radius = radius,
    fuel = type(params.fuel) == "string" and params.fuel ~= "" and params.fuel or nil,
    center = center,
  }
  local task_state = {
    center = center,
    collected = 0,
    last_progress_tick = nil,
    progress_sig = "",
    excluded = {},
  }
  return task_params, task_state, nil
end

local function is_furnace_compatible(f, input_item, output_item, force)
  if not is_friendly(f, force) then
    return false
  end
  local cats = f.prototype.crafting_categories
  if not (cats and cats["smelting"]) then
    return false
  end
  local in_inv = f.get_inventory(defines.inventory.crafter_input)
  local out_inv = f.get_output_inventory()
  if not (in_inv and in_inv.valid and out_inv and out_inv.valid) then
    return false
  end
  if not in_inv.is_empty() and in_inv.get_item_count(input_item) == 0 then
    return false
  end
  if not out_inv.is_empty() and out_inv.get_item_count(output_item) == 0 then
    return false
  end
  return true
end

function supply.tick_smelt_items(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish(finish_fn, bot, "failed", "bot_in_vehicle")
    return
  end

  if task.state.center == nil then
    task.state.center = { x = entity.position.x, y = entity.position.y }
  end
  if task.state.last_progress_tick == nil then
    task.state.last_progress_tick = game.tick
  end

  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish(finish_fn, bot, "failed", "missing_inventory")
    return
  end

  local output_item = task.params.output_item
  local input_item = task.params.input_item
  local in_per = task.params.input_per_craft
  local out_per = task.params.output_per_craft

  if task.state.collected >= task.params.count then
    finish(finish_fn, bot, "completed", nil, {
      item = output_item,
      collected = task.state.collected,
      requested = task.params.count,
    })
    return
  end

  local raw_furnaces = entity.surface.find_entities_filtered({
    position = task.state.center,
    radius = task.params.radius,
    type = "furnace",
  })
  local furnaces = {}
  for _, f in ipairs(raw_furnaces) do
    local ekey = entity_key(f, "furnace")
    if not task.state.excluded[ekey] and is_furnace_compatible(f, input_item, output_item, entity.force) then
      furnaces[#furnaces + 1] = f
    end
  end
  table.sort(furnaces, function(a, b)
    return entity_sort_less(a, b, entity.position)
  end)

  if #furnaces == 0 then
    finish(finish_fn, bot, (task.state.collected > 0) and "completed_partial" or "failed", "no_furnace_found", {
      item = output_item,
      collected = task.state.collected,
      requested = task.params.count,
    })
    return
  end

  -- Step A: Collect ready smelted output first
  for _, f in ipairs(furnaces) do
    local out_inv = f.get_output_inventory()
    if out_inv.get_item_count(output_item) > 0 then
      if movement.dist_to_bbox(entity.position, f.bounding_box) > 5.5 then
        local st, _reason = movement.step(bot, f.position, 4.0)
        if st == "failed" then
          task.state.excluded[entity_key(f, "furnace")] = true
        end
        return
      end
      movement.clear(bot)
      local want = task.params.count - task.state.collected
      local moved = transfer_named_items(out_inv, main_inv, output_item, want)
      if moved > 0 then
        task.state.collected = task.state.collected + moved
        task.state.last_progress_tick = game.tick
        if task.state.collected >= task.params.count then
          finish(finish_fn, bot, "completed", nil, {
            item = output_item,
            collected = task.state.collected,
            requested = task.params.count,
          })
          return
        end
      else
        finish(finish_fn, bot, (task.state.collected > 0) and "completed_partial" or "failed", "bot_inventory_full", {
          item = output_item,
          collected = task.state.collected,
          requested = task.params.count,
        })
        return
      end
    end
  end

  -- Measure current in-flight input ore across compatible furnaces
  local remaining_out = task.params.count - task.state.collected
  local crafts_needed = math.ceil(remaining_out / out_per)
  local input_needed_total = crafts_needed * in_per
  local input_in_furnaces = 0
  local progress_parts = {}

  for _, f in ipairs(furnaces) do
    local in_inv = f.get_inventory(defines.inventory.crafter_input)
    local cnt = in_inv.get_item_count(input_item)
    local prog = f.crafting_progress or 0
    if prog > 0 then
      cnt = cnt + in_per
    end
    input_in_furnaces = input_in_furnaces + cnt
    progress_parts[#progress_parts + 1] = string.format("%d:%.4f", f.unit_number or 0, prog)
  end

  local sig = table.concat(progress_parts, ";")
  if sig ~= task.state.progress_sig then
    task.state.progress_sig = sig
    task.state.last_progress_tick = game.tick
  end

  -- Step B: Load ore into least-loaded compatible furnace if needed
  local ore_in_inv = main_inv.get_item_count(input_item)
  if input_in_furnaces < input_needed_total and ore_in_inv >= in_per then
    local chosen = furnaces[1]
    local chosen_in = math.huge
    local active_cap = math.min(#furnaces, 4)
    for i = 1, active_cap do
      local f = furnaces[i]
      local cnt = f.get_inventory(defines.inventory.crafter_input).get_item_count(input_item)
      if cnt < chosen_in then
        chosen = f
        chosen_in = cnt
      end
    end

    if movement.dist_to_bbox(entity.position, chosen.bounding_box) > 5.5 then
      local st, _reason = movement.step(bot, chosen.position, 4.0)
      if st == "failed" then
        task.state.excluded[entity_key(chosen, "furnace")] = true
      end
      return
    end

    movement.clear(bot)
    local gap = input_needed_total - input_in_furnaces
    local batch = math.min(gap, ore_in_inv)
    batch = math.floor(batch / in_per) * in_per
    if active_cap > 1 then
      local share = math.max(in_per, math.ceil(input_needed_total / active_cap / in_per) * in_per)
      batch = math.min(batch, share)
    end
    if batch >= in_per then
      local moved = transfer_named_items(main_inv, chosen.get_inventory(defines.inventory.crafter_input), input_item, batch)
      if moved > 0 then
        task.state.last_progress_tick = game.tick
        return
      end
    end
  end

  -- Step C: Fuel any loaded burner furnace that has no fuel left
  local loaded_needs_fuel = false
  local any_loaded_running = false
  for _, f in ipairs(furnaces) do
    local has_work = (f.get_inventory(defines.inventory.crafter_input).get_item_count(input_item) > 0)
      or ((f.crafting_progress or 0) > 0)
    if has_work then
      local finv = f.get_fuel_inventory()
      if finv and finv.valid then
        local has_fuel = (not finv.is_empty()) or (f.burner and f.burner.remaining_burning_fuel > 0)
        if not has_fuel then
          local fuel_name = pick_best_fuel_in_inv(main_inv, f.prototype.burner_prototype, task.params.fuel)
          if fuel_name then
            if movement.dist_to_bbox(entity.position, f.bounding_box) > 5.5 then
              local st, _reason = movement.step(bot, f.position, 4.0)
              if st == "failed" then
                task.state.excluded[entity_key(f, "furnace")] = true
              end
              return
            end
            movement.clear(bot)
            local moved = transfer_named_items(main_inv, finv, fuel_name, 5)
            if moved > 0 then
              task.state.last_progress_tick = game.tick
              return
            end
          else
            loaded_needs_fuel = true
          end
        else
          any_loaded_running = true
        end
      else
        -- Electric furnace (no fuel inventory)
        if (f.energy or 0) > 0 or (f.crafting_progress or 0) > 0 then
          any_loaded_running = true
        end
      end
    end
  end

  if any_loaded_running then
    movement.clear(bot)
    if game.tick - task.state.last_progress_tick > 240 then
      finish(finish_fn, bot, (task.state.collected > 0) and "completed_partial" or "failed", "furnace_stalled", {
        item = output_item,
        collected = task.state.collected,
        requested = task.params.count,
      })
    end
    return
  end

  local reason = loaded_needs_fuel and "missing_fuel" or "missing_input_ore"
  finish(finish_fn, bot, (task.state.collected > 0) and "completed_partial" or "failed", reason, {
    item = output_item,
    input_item = input_item,
    collected = task.state.collected,
    requested = task.params.count,
  })
end

-- 4. Task: refuel_machines -------------------------------------------------

function supply.validate_refuel_machines(bot, params)
  if not params.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end
  local radius = clamp(params.radius, 32, 4, 96)
  local amount = math.floor(clamp(params.amount, 10, 1, 50))
  local mtype = string.lower(tostring(params.machine_type or "all"):match("^%s*(.-)%s*$"))
  if not REFUEL_TYPES_BY_FILTER[mtype] then
    return nil, nil, { ok = false, error = "invalid_machine_type", machine_type = mtype }
  end
  local fuel = nil
  if type(params.fuel) == "string" and params.fuel ~= "" then
    fuel = params.fuel:match("^%s*(.-)%s*$")
    local fproto = prototypes.item[fuel]
    if not (fproto and (fproto.fuel_value or 0) > 0) then
      return nil, nil, { ok = false, error = "invalid_fuel", fuel = fuel }
    end
  end
  local center = supply.resolve_center(bot, params)

  local task_params = {
    radius = radius,
    amount = amount,
    machine_type = mtype,
    fuel = fuel,
    center = center,
  }
  local task_state = {
    center = center,
    target_entity = nil,
    refueled_units = {},
    fuel_inserted = 0,
    excluded = {},
  }
  return task_params, task_state, nil
end

local function machine_needs_fuel(ent, amount, force)
  if not is_friendly(ent, force) then
    return false, 0
  end
  local finv = ent.get_fuel_inventory()
  if not (finv and finv.valid) then
    return false, 0
  end
  local cur = finv.get_item_count()
  if cur >= amount then
    return false, 0
  end
  return true, amount - cur
end

local function find_next_refuel_target(surface, center, radius, types, amount, main_inv, preferred_fuel, bot_pos, force, excluded)
  local candidates = surface.find_entities_filtered({
    position = center,
    radius = radius,
    type = types,
  })
  local best = nil
  local best_fuel = nil
  local best_d2 = math.huge
  local any_hungry_without_fuel = false

  for _, ent in ipairs(candidates) do
    local ekey = entity_key(ent, "burner")
    if ent.valid and not (excluded and excluded[ekey]) then
      local hungry, _need = machine_needs_fuel(ent, amount, force)
      if hungry then
        local fuel_name = pick_best_fuel_in_inv(main_inv, ent.prototype.burner_prototype, preferred_fuel)
        if fuel_name then
          local dx = ent.position.x - bot_pos.x
          local dy = ent.position.y - bot_pos.y
          local d2 = dx * dx + dy * dy
          if d2 < best_d2 or (d2 == best_d2 and best and entity_sort_less(ent, best, bot_pos)) then
            best = ent
            best_fuel = fuel_name
            best_d2 = d2
          end
        else
          any_hungry_without_fuel = true
        end
      end
    end
  end

  return best, best_fuel, any_hungry_without_fuel
end

local function count_refueled(units_map)
  local n = 0
  for _, v in pairs(units_map) do
    if v then
      n = n + 1
    end
  end
  return n
end

function supply.tick_refuel_machines(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish(finish_fn, bot, "failed", "bot_in_vehicle")
    return
  end

  if task.state.center == nil then
    task.state.center = { x = entity.position.x, y = entity.position.y }
  end

  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish(finish_fn, bot, "failed", "missing_inventory")
    return
  end

  local types = REFUEL_TYPES_BY_FILTER[task.params.machine_type] or REFUEL_TYPES_BY_FILTER.all
  local target = task.state.target_entity
  local fuel_name = nil
  local any_hungry_no_fuel = false

  if target and target.valid then
    local hungry, _ = machine_needs_fuel(target, task.params.amount, entity.force)
    if hungry then
      fuel_name = pick_best_fuel_in_inv(main_inv, target.prototype.burner_prototype, task.params.fuel)
    end
    if not (hungry and fuel_name) then
      target = nil
      task.state.target_entity = nil
    end
  end

  if not target then
    target, fuel_name, any_hungry_no_fuel = find_next_refuel_target(
      entity.surface,
      task.state.center,
      task.params.radius,
      types,
      task.params.amount,
      main_inv,
      task.params.fuel,
      entity.position,
      entity.force,
      task.state.excluded
    )
    task.state.target_entity = target
  end

  if not target then
    local refueled = count_refueled(task.state.refueled_units)
    if any_hungry_no_fuel then
      finish(finish_fn, bot, (refueled > 0) and "completed_partial" or "failed", "missing_fuel", {
        refueled = refueled,
        fuel_inserted = task.state.fuel_inserted,
      })
    else
      finish(finish_fn, bot, "completed", nil, {
        refueled = refueled,
        fuel_inserted = task.state.fuel_inserted,
      })
    end
    return
  end

  if movement.dist_to_bbox(entity.position, target.bounding_box) > 5.5 then
    local st, _reason = movement.step(bot, target.position, 4.0)
    if st == "failed" then
      task.state.excluded[entity_key(target, "burner")] = true
      task.state.target_entity = nil
    end
    return
  end

  movement.clear(bot)
  local _, need = machine_needs_fuel(target, task.params.amount, entity.force)
  local moved = transfer_named_items(main_inv, target.get_fuel_inventory(), fuel_name, need)
  if moved > 0 then
    task.state.fuel_inserted = task.state.fuel_inserted + moved
    task.state.refueled_units[target.unit_number or entity_key(target, "burner")] = true
  end
  task.state.excluded[entity_key(target, "burner")] = true
  task.state.target_entity = nil
end

return supply
