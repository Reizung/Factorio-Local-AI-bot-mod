-- Deterministic factory state, power, item production, and resource/water summaries.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local research = require("scripts.research")
local maintenance = require("scripts.maintenance")

local factory = {}

local RESOURCE_NAMES = {
  "iron-ore",
  "copper-ore",
  "coal",
  "stone",
  "crude-oil",
  "uranium-ore",
}

local WATER_TILE_NAMES = {
  "water",
  "deepwater",
}

local TRACKED_ENTITIES = {
  "assembling-machine-1",
  "assembling-machine-2",
  "boiler",
  "burner-mining-drill",
  "electric-mining-drill",
  "entity-ghost",
  "lab",
  "offshore-pump",
  "steam-engine",
  "steel-furnace",
  "stone-furnace",
}

local SEARCH_RADII = { 32, 96, 160 }
local WATER_RADII = { 24, 64, 144 }

--- Find the nearest valid resource entity of a given prototype name around ref_pos.
function factory.find_nearest_resource(surface, ref_pos, resource_name)
  if not (surface and surface.valid) or type(resource_name) ~= "string" or resource_name == "" then
    return nil
  end

  local rx = ref_pos.x or ref_pos[1] or 0
  local ry = ref_pos.y or ref_pos[2] or 0

  for _, radius in ipairs(SEARCH_RADII) do
    local entities = surface.find_entities_filtered({
      position = { x = rx, y = ry },
      radius = radius,
      name = resource_name,
    })

    local best = nil
    local best_d2 = math.huge
    for _, ent in ipairs(entities) do
      if ent.valid and (ent.type ~= "resource" or ent.amount > 0) then
        local dx = ent.position.x - rx
        local dy = ent.position.y - ry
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

    if best then
      return {
        resource = resource_name,
        distance = state.round2(math.sqrt(best_d2)),
        position = state.round_pos(best.position),
      }
    end
  end

  return nil
end

--- Find the nearest water tile center around ref_pos.
function factory.find_nearest_water(surface, ref_pos)
  if not (surface and surface.valid) then
    return nil
  end

  local rx = ref_pos.x or ref_pos[1] or 0
  local ry = ref_pos.y or ref_pos[2] or 0

  for _, radius in ipairs(WATER_RADII) do
    local tiles = surface.find_tiles_filtered({
      position = { x = rx, y = ry },
      radius = radius,
      name = WATER_TILE_NAMES,
    })

    local best_x = nil
    local best_y = nil
    local best_d2 = math.huge
    for _, tile in ipairs(tiles) do
      if tile.valid then
        local tx = tile.position.x + 0.5
        local ty = tile.position.y + 0.5
        local dx = tx - rx
        local dy = ty - ry
        local d2 = dx * dx + dy * dy
        if d2 < best_d2 then
          best_x = tx
          best_y = ty
          best_d2 = d2
        elseif d2 == best_d2 and best_x ~= nil then
          if tx < best_x or (tx == best_x and ty < best_y) then
            best_x = tx
            best_y = ty
          end
        end
      end
    end

    if best_x ~= nil then
      return {
        distance = state.round2(math.sqrt(best_d2)),
        position = state.round_pos({ x = best_x, y = best_y }),
      }
    end
  end

  return nil
end

--- Summarize electric production vs consumption in kW across unique electric networks.
function factory.get_power_summary(surface, force)
  local poles = surface.find_entities_filtered({
    type = "electric-pole",
    force = force,
  })

  local seen_networks = {}
  local network_ids = {}
  for _, pole in ipairs(poles) do
    if pole.valid then
      local net_id = pole.electric_network_id
      if net_id and not seen_networks[net_id] then
        seen_networks[net_id] = pole
        network_ids[#network_ids + 1] = net_id
      end
    end
  end
  table.sort(network_ids)

  local total_prod_j_tick = 0
  local total_cons_j_tick = 0

  for _, net_id in ipairs(network_ids) do
    local pole = seen_networks[net_id]
    local stats = pole.electric_network_statistics
    if stats and stats.valid then
      local key_set = {}
      for k, _ in pairs(stats.input_counts) do
        key_set[k] = true
      end
      for k, _ in pairs(stats.output_counts) do
        key_set[k] = true
      end
      for _, name in ipairs(state.sorted_keys(key_set)) do
        total_cons_j_tick = total_cons_j_tick + stats.get_flow_count({
          name = name,
          category = "input",
          precision_index = defines.flow_precision_index.five_seconds,
        })
        total_prod_j_tick = total_prod_j_tick + stats.get_flow_count({
          name = name,
          category = "output",
          precision_index = defines.flow_precision_index.five_seconds,
        })
      end
    end
  end

  local prod_kw = state.round2(total_prod_j_tick * 60 / 1000)
  local cons_kw = state.round2(total_cons_j_tick * 60 / 1000)
  local satisfaction = 0
  if cons_kw > 0 then
    satisfaction = state.round2(math.min(1.0, prod_kw / cons_kw))
  elseif prod_kw > 0 then
    satisfaction = 1.0
  end

  return {
    networks = #network_ids,
    production_kw = prod_kw,
    consumption_kw = cons_kw,
    satisfaction = satisfaction,
  }
end

--- Summarize per-minute item production and consumption using Factorio 2.1 flow stats.
function factory.get_item_production(surface, force)
  local stats = force.get_item_production_statistics(surface)
  if not (stats and stats.valid) then
    return {}
  end

  local input_counts = stats.input_counts
  local output_counts = stats.output_counts
  local key_set = {}
  for k, _ in pairs(input_counts) do
    key_set[k] = true
  end
  for k, _ in pairs(output_counts) do
    key_set[k] = true
  end

  local entries = {}
  for _, name in ipairs(state.sorted_keys(key_set)) do
    local prod = stats.get_flow_count({
      name = name,
      category = "input",
      precision_index = defines.flow_precision_index.one_minute,
    })
    local cons = stats.get_flow_count({
      name = name,
      category = "output",
      precision_index = defines.flow_precision_index.one_minute,
    })
    local total_prod = input_counts[name] or 0
    if prod > 0 or cons > 0 or total_prod > 0 then
      entries[#entries + 1] = {
        name = name,
        produced_per_min = state.round2(prod),
        consumed_per_min = state.round2(cons),
        net_per_min = state.round2(prod - cons),
        total_produced = total_prod,
      }
    end
  end

  table.sort(entries, function(a, b)
    local a_act = a.produced_per_min + a.consumed_per_min
    local b_act = b.produced_per_min + b.consumed_per_min
    if a_act ~= b_act then
      return a_act > b_act
    end
    if a.total_produced ~= b.total_produced then
      return a.total_produced > b.total_produced
    end
    return a.name < b.name
  end)

  local top = {}
  local limit = math.min(#entries, 25)
  for i = 1, limit do
    top[i] = entries[i]
  end
  return top
end

--- Count key factory buildings and ghosts on surface for force.
function factory.get_entity_counts(surface, force)
  local counts = {}
  for _, name in ipairs(TRACKED_ENTITIES) do
    counts[name] = surface.count_entities_filtered({
      name = name,
      force = force,
    })
  end
  return counts
end

--- Build complete compact factory summary JSON table.
function factory.get_summary(params)
  local p = type(params) == "table" and params or {}
  local surface_name = p.surface or "nauvis"
  local surface = game.surfaces[surface_name]
  if not (surface and surface.valid) then
    return { ok = false, error = "invalid_surface", surface = tostring(surface_name) }
  end

  local force_name = p.force or "player"
  local force = game.forces[force_name]
  if not (force and force.valid) then
    return { ok = false, error = "invalid_force", force = tostring(force_name) }
  end

  local ref_pos = { x = 0, y = 0 }
  local bot_id = state.normalize_id(p.bot_id or p.name)
  if bot_id then
    local bot = storage.bots[bot_id]
    if bot and bot.entity and bot.entity.valid and bot.entity.surface.name == surface.name then
      ref_pos = { x = bot.entity.position.x, y = bot.entity.position.y }
    end
  elseif type(p.position) == "table" then
    ref_pos = {
      x = p.position.x or p.position[1] or 0,
      y = p.position.y or p.position[2] or 0,
    }
  end

  local nearest_resources = {}
  for _, rname in ipairs(RESOURCE_NAMES) do
    local found = factory.find_nearest_resource(surface, ref_pos, rname)
    if found then
      nearest_resources[rname] = found
    end
  end

  return {
    ok = true,
    tick = game.tick,
    surface = surface.name,
    force = force.name,
    power = factory.get_power_summary(surface, force),
    production = factory.get_item_production(surface, force),
    nearest_resources = nearest_resources,
    nearest_water = factory.find_nearest_water(surface, ref_pos),
    entity_counts = factory.get_entity_counts(surface, force),
    research = research.get_summary(surface, force),
    maintenance = maintenance.get_summary(surface, force, ref_pos, 64),
  }
end

return factory
