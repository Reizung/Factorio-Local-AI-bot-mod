-- Parameterized, grid-aligned factory module ("stamp") blueprints and placement planner.
-- Strictly NO mutable file-local state in this module.

local factory = require("scripts.factory")
local vehicles = require("scripts.vehicles")

local modules = {}

local CARDINALS = {
  [0] = defines.direction.north,
  [1] = defines.direction.east,
  [2] = defines.direction.south,
  [3] = defines.direction.west,
}

local DIR_TO_INDEX = {
  [defines.direction.north] = 0,
  [defines.direction.east] = 1,
  [defines.direction.south] = 2,
  [defines.direction.west] = 3,
}

local STRUCTURAL_TYPES = {
  "assembling-machine",
  "boiler",
  "cliff",
  "container",
  "electric-pole",
  "entity-ghost",
  "furnace",
  "generator",
  "inserter",
  "lab",
  "mining-drill",
  "offshore-pump",
  "pipe",
  "transport-belt",
}

local function snap_int(v)
  return math.floor(v + 0.5)
end

local function snap_half(v)
  return math.floor(v) + 0.5
end

local function rotate_offset(dx, dy, turns)
  local x, y = dx, dy
  for _ = 1, (turns % 4) do
    x, y = -y, x
  end
  return x, y
end

local function rotate_dir(dir, turns)
  local idx = DIR_TO_INDEX[dir] or 0
  return CARDINALS[(idx + turns) % 4]
end

local function clamp_int(val, default_val, min_val, max_val)
  local n = tonumber(val)
  if n == nil then
    return default_val
  end
  n = math.floor(n)
  if n < min_val then
    return min_val
  end
  if n > max_val then
    return max_val
  end
  return n
end

local function item_for_entity(entity_name)
  local proto = prototypes.entity[entity_name]
  if proto and proto.items_to_place_this and proto.items_to_place_this[1] then
    return proto.items_to_place_this[1].name
  end
  return entity_name
end

local function add_ent(list, bounds, name, x, y, direction, recipe)
  list[#list + 1] = {
    name = name,
    item_name = item_for_entity(name),
    position = { x = x, y = y },
    direction = direction,
    recipe = recipe,
  }
  if x < bounds.min_x then bounds.min_x = x end
  if y < bounds.min_y then bounds.min_y = y end
  if x > bounds.max_x then bounds.max_x = x end
  if y > bounds.max_y then bounds.max_y = y end
end

local function make_bounds()
  return {
    min_x = math.huge,
    min_y = math.huge,
    max_x = -math.huge,
    max_y = -math.huge,
  }
end

-- Stamp builders -------------------------------------------------------------

local function stamp_burner_drill_furnace(origin, opts)
  local ix = snap_int(origin.x)
  local iy = snap_int(origin.y)
  local count = clamp_int(opts.count, 1, 1, 4)
  local ents = {}
  local bounds = make_bounds()

  for i = 0, count - 1 do
    local y = iy + i * 2
    add_ent(ents, bounds, "burner-mining-drill", ix, y, defines.direction.east)
    add_ent(ents, bounds, "stone-furnace", ix + 2, y, defines.direction.north)
  end

  return { origin = { x = ix, y = iy }, entities = ents, bounds = bounds }
end

local function stamp_electric_miner_row(origin, opts)
  local ox = snap_half(origin.x)
  local oy = snap_half(origin.y)
  local count = clamp_int(opts.count, 3, 1, 6)
  local ents = {}
  local bounds = make_bounds()

  local max_x = ox + (count - 1) * 3
  for i = 0, count - 1 do
    add_ent(ents, bounds, "electric-mining-drill", ox + i * 3, oy, defines.direction.south)
  end

  for bx = ox - 1, max_x + 1, 1 do
    add_ent(ents, bounds, "transport-belt", bx, oy + 2, defines.direction.east)
  end

  local last_pole_x = ox
  local px = ox
  while px <= max_x do
    add_ent(ents, bounds, "small-electric-pole", px, oy - 2, defines.direction.north)
    last_pole_x = px
    px = px + 5
  end
  if max_x - last_pole_x > 2 then
    add_ent(ents, bounds, "small-electric-pole", max_x, oy - 2, defines.direction.north)
  end

  return { origin = { x = ox, y = oy }, entities = ents, bounds = bounds }
end

local function stamp_smelting_column(origin, opts)
  local ix = snap_int(origin.x)
  local iy = snap_int(origin.y)
  local count = clamp_int(opts.count, 4, 1, 8)
  local ents = {}
  local bounds = make_bounds()

  for i = 0, count - 1 do
    local fy = iy + i * 2
    add_ent(ents, bounds, "stone-furnace", ix, fy, defines.direction.north)
    add_ent(ents, bounds, "inserter", ix - 1.5, fy - 0.5, defines.direction.west)
    add_ent(ents, bounds, "inserter", ix + 1.5, fy - 0.5, defines.direction.west)
    if i % 2 == 0 then
      add_ent(ents, bounds, "small-electric-pole", ix - 1.5, fy + 0.5, defines.direction.north)
      add_ent(ents, bounds, "small-electric-pole", ix + 1.5, fy + 0.5, defines.direction.north)
    end
  end

  for k = 0, count * 2 - 1 do
    local by = iy - 0.5 + k
    add_ent(ents, bounds, "transport-belt", ix - 2.5, by, defines.direction.south)
    add_ent(ents, bounds, "transport-belt", ix + 2.5, by, defines.direction.south)
  end

  return { origin = { x = ix, y = iy }, entities = ents, bounds = bounds }
end

local function stamp_assembler_line(origin, opts)
  local ox = snap_half(origin.x)
  local oy = snap_half(origin.y)
  local count = clamp_int(opts.count, 2, 1, 6)
  local recipe = opts.recipe or "iron-gear-wheel"
  local ents = {}
  local bounds = make_bounds()

  for i = 0, count - 1 do
    local ay = oy + i * 3
    add_ent(ents, bounds, "assembling-machine-1", ox, ay, defines.direction.north, recipe)
    add_ent(ents, bounds, "inserter", ox - 2, ay, defines.direction.west)
    add_ent(ents, bounds, "inserter", ox + 2, ay, defines.direction.west)
    if i % 2 == 0 then
      add_ent(ents, bounds, "small-electric-pole", ox - 2, ay + 1, defines.direction.north)
      add_ent(ents, bounds, "small-electric-pole", ox + 2, ay + 1, defines.direction.north)
    end
  end

  for k = 0, count * 3 - 1 do
    local by = oy - 1 + k
    add_ent(ents, bounds, "transport-belt", ox - 3, by, defines.direction.south)
    add_ent(ents, bounds, "transport-belt", ox + 3, by, defines.direction.south)
  end

  return { origin = { x = ox, y = oy }, entities = ents, bounds = bounds }
end

local function stamp_steam_power_block(origin, opts)
  local px = snap_half(origin.x)
  local py = snap_half(origin.y)
  local turns = (tonumber(opts.turns) or 0) % 4
  local ents = {}
  local bounds = make_bounds()

  local layout = {
    { "offshore-pump", 0, 0, defines.direction.north },
    { "pipe", 0, 1, defines.direction.north },
    { "boiler", 2, 1.5, defines.direction.south },
    { "steam-engine", 2, 5, defines.direction.south },
    { "steam-engine", 2, 10, defines.direction.south },
    { "small-electric-pole", 0, 5, defines.direction.north },
    { "small-electric-pole", 0, 10, defines.direction.north },
  }

  for _, item in ipairs(layout) do
    local rx, ry = rotate_offset(item[2], item[3], turns)
    local rdir = rotate_dir(item[4], turns)
    add_ent(ents, bounds, item[1], px + rx, py + ry, rdir)
  end

  return { origin = { x = px, y = py }, entities = ents, bounds = bounds }
end

local STAMP_BUILDERS = {
  burner_drill_furnace = stamp_burner_drill_furnace,
  electric_miner_row = stamp_electric_miner_row,
  smelting_column = stamp_smelting_column,
  assembler_line = stamp_assembler_line,
  steam_power_block = stamp_steam_power_block,
}

-- Anchor resolution & validation ---------------------------------------------

local function first_connected_player()
  local list = {}
  for _, p in pairs(game.connected_players) do
    if p and p.valid and p.connected then
      list[#list + 1] = p
    end
  end
  table.sort(list, function(a, b)
    return a.index < b.index
  end)
  return list[1]
end

--- Resolve anchor specification into a {x, y} map position.
function modules.resolve_anchor(bot, module_type, anchor_param)
  local surface = bot.entity.surface
  local bot_pos = { x = bot.entity.position.x, y = bot.entity.position.y }

  if type(anchor_param) == "table" then
    local ax = anchor_param.x or anchor_param[1]
    local ay = anchor_param.y or anchor_param[2]
    if type(ax) == "number" and type(ay) == "number" then
      return { x = ax, y = ay }, nil
    end
    return nil, "invalid_anchor"
  end

  if anchor_param == nil or anchor_param == "" then
    if module_type == "burner_drill_furnace" or module_type == "electric_miner_row" then
      local found = factory.find_nearest_resource(surface, bot_pos, "iron-ore")
      if found then
        return found.position, "iron-ore"
      end
      return bot_pos, "iron-ore"
    elseif module_type == "steam_power_block" then
      local w = factory.find_nearest_water(surface, bot_pos)
      if not w then
        return nil, "water_not_found"
      end
      return w.position, nil
    end
    return bot_pos, nil
  end

  if type(anchor_param) ~= "string" then
    return nil, "invalid_anchor"
  end

  local trimmed = anchor_param:match("^%s*(.-)%s*$")
  local lower = string.lower(trimmed)

  if lower == "near_bot" then
    return bot_pos, nil
  elseif lower == "near_player" then
    local player = first_connected_player()
    if not player then
      return nil, "player_not_found"
    end
    local pos = (player.character and player.character.valid) and player.character.position or player.position
    return { x = pos.x, y = pos.y }, nil
  elseif lower:sub(1, 12) == "near_player:" then
    local pname = trimmed:sub(13)
    local player = vehicles.find_player(pname)
    if not (player and player.valid and player.connected) then
      return nil, "player_not_found"
    end
    local pos = (player.character and player.character.valid) and player.character.position or player.position
    return { x = pos.x, y = pos.y }, nil
  elseif lower:sub(1, 14) == "near_resource:" then
    local rname = trimmed:sub(15):match("^%s*(.-)%s*$")
    if rname == "" then
      return nil, "invalid_anchor"
    end
    local found = factory.find_nearest_resource(surface, bot_pos, rname)
    if not found then
      return nil, "resource_not_found"
    end
    return found.position, rname
  elseif lower == "near_water" then
    local w = factory.find_nearest_water(surface, bot_pos)
    if not w then
      return nil, "water_not_found"
    end
    return w.position, nil
  end

  local sx, sy = trimmed:match("^(-?%d+%.?%d*)%s*,%s*(-?%d+%.?%d*)$")
  if sx and sy then
    return { x = tonumber(sx), y = tonumber(sy) }, nil
  end

  return nil, "invalid_anchor"
end

--- Verify that all stamp entities fit on terrain without overlapping structures or ghosts.
function modules.can_stamp_fit(surface, force, stamp)
  local area = {
    { stamp.bounds.min_x - 1.0, stamp.bounds.min_y - 1.0 },
    { stamp.bounds.max_x + 1.0, stamp.bounds.max_y + 1.0 },
  }
  if surface.count_entities_filtered({ area = area, type = STRUCTURAL_TYPES }) > 0 then
    return false
  end

  for _, ent in ipairs(stamp.entities) do
    if not surface.can_place_entity({
      name = ent.name,
      position = ent.position,
      direction = ent.direction,
      force = force,
      build_check_type = defines.build_check_type.script_ghost,
      forced = true,
    }) then
      return false
    end
  end

  return true
end

local function plan_ground_stamp(surface, force, builder, anchor_pos, opts)
  local direct_pos = surface.find_non_colliding_position("assembling-machine-1", anchor_pos, 24, 1)
  if direct_pos then
    local stamp = builder(direct_pos, opts)
    if modules.can_stamp_fit(surface, force, stamp) then
      return stamp
    end
  end

  for r = 0, 32, 2 do
    if r == 0 then
      local stamp = builder(anchor_pos, opts)
      if modules.can_stamp_fit(surface, force, stamp) then
        return stamp
      end
    else
      for dx = -r, r, 2 do
        for _, dy in ipairs({ -r, r }) do
          local stamp = builder({ x = anchor_pos.x + dx, y = anchor_pos.y + dy }, opts)
          if modules.can_stamp_fit(surface, force, stamp) then
            return stamp
          end
        end
      end
      for dy = -r + 2, r - 2, 2 do
        for _, dx in ipairs({ -r, r }) do
          local stamp = builder({ x = anchor_pos.x + dx, y = anchor_pos.y + dy }, opts)
          if modules.can_stamp_fit(surface, force, stamp) then
            return stamp
          end
        end
      end
    end
  end

  return nil
end

local function plan_miner_stamp(surface, force, builder, anchor_pos, resource_name, opts)
  local rname = resource_name or "iron-ore"
  local ores = surface.find_entities_filtered({
    position = anchor_pos,
    radius = 24,
    name = rname,
  })
  if #ores == 0 then
    return nil
  end

  local sorted_ores = {}
  for _, ent in ipairs(ores) do
    if ent.valid and (ent.type ~= "resource" or ent.amount > 0) then
      local dx = ent.position.x - anchor_pos.x
      local dy = ent.position.y - anchor_pos.y
      sorted_ores[#sorted_ores + 1] = {
        x = ent.position.x,
        y = ent.position.y,
        d2 = dx * dx + dy * dy,
        unit = ent.unit_number or 0,
      }
    end
  end
  table.sort(sorted_ores, function(a, b)
    if a.d2 ~= b.d2 then
      return a.d2 < b.d2
    end
    if a.x ~= b.x then
      return a.x < b.x
    end
    if a.y ~= b.y then
      return a.y < b.y
    end
    return a.unit < b.unit
  end)

  local offsets = {
    { 0, 0 }, { -1, 0 }, { 1, 0 }, { 0, -1 }, { 0, 1 }, { -3, 0 }, { -2, 0 }, { 2, 0 },
  }
  local checked = 0
  for _, ore in ipairs(sorted_ores) do
    for _, off in ipairs(offsets) do
      local stamp = builder({ x = ore.x + off[1], y = ore.y + off[2] }, opts)
      if modules.can_stamp_fit(surface, force, stamp) then
        return stamp
      end
      checked = checked + 1
      if checked >= 400 then
        return nil
      end
    end
  end

  return nil
end

local function plan_steam_stamp(surface, force, anchor_pos, opts)
  for _, radius in ipairs({ 16, 48, 96 }) do
    local water_tiles = surface.find_tiles_filtered({
      position = anchor_pos,
      radius = radius,
      name = { "water", "deepwater" },
    })

    local sorted = {}
    for _, t in ipairs(water_tiles) do
      if t.valid then
        local wx = t.position.x + 0.5
        local wy = t.position.y + 0.5
        local dx = wx - anchor_pos.x
        local dy = wy - anchor_pos.y
        sorted[#sorted + 1] = { tx = t.position.x, ty = t.position.y, d2 = dx * dx + dy * dy }
      end
    end
    table.sort(sorted, function(a, b)
      if a.d2 ~= b.d2 then
        return a.d2 < b.d2
      end
      if a.tx ~= b.tx then
        return a.tx < b.tx
      end
      return a.ty < b.ty
    end)

    -- Adjacent land tile offsets relative to a water tile:
    -- south (+y) land -> pump faces north (turns=0), west (-x) land -> pump faces east (turns=1),
    -- north (-y) land -> pump faces south (turns=2), east (+x) land -> pump faces west (turns=3).
    local adj_specs = {
      { dx = 0, dy = 1, turns = 0 },
      { dx = -1, dy = 0, turns = 1 },
      { dx = 0, dy = -1, turns = 2 },
      { dx = 1, dy = 0, turns = 3 },
    }
    local checked = 0
    for _, wt in ipairs(sorted) do
      for _, spec in ipairs(adj_specs) do
        local lx = wt.tx + spec.dx
        local ly = wt.ty + spec.dy
        local land = surface.get_tile(lx, ly)
        if land and land.valid and not land.collides_with("water_tile") and not land.collides_with("player") then
          local stamp = stamp_steam_power_block(
            { x = lx + 0.5, y = ly + 0.5 },
            { turns = spec.turns, count = opts.count }
          )
          if modules.can_stamp_fit(surface, force, stamp) then
            return stamp
          end
          checked = checked + 1
          if checked >= 400 then
            return nil
          end
        end
      end
    end
  end

  return nil
end

--- Plan and validate a parameterized factory module near the requested anchor.
function modules.plan(bot, params)
  if not (bot and bot.entity and bot.entity.valid) then
    return { ok = false, error = "bot_invalid" }
  end
  local p = type(params) == "table" and params or {}
  local module_type = p.module_type or p.type or p.module
  if type(module_type) ~= "string" or module_type == "" then
    return { ok = false, error = "missing_module_type" }
  end
  module_type = string.lower(module_type:match("^%s*(.-)%s*$"))

  local builder = STAMP_BUILDERS[module_type]
  if not builder then
    return { ok = false, error = "unknown_module_type", module_type = module_type }
  end

  local recipe = p.recipe
  if module_type == "assembler_line" then
    recipe = recipe or "iron-gear-wheel"
    local f_rec = bot.entity.force.recipes[recipe]
    if not (f_rec and f_rec.valid and f_rec.enabled) then
      return { ok = false, error = "unknown_or_disabled_recipe", recipe = tostring(recipe) }
    end
    local aproto = prototypes.entity["assembling-machine-1"]
    local can_craft = false
    if aproto and aproto.crafting_categories then
      for _, cat in ipairs(f_rec.categories or {}) do
        if aproto.crafting_categories[cat] then
          can_craft = true
          break
        end
      end
    end
    if not can_craft then
      return { ok = false, error = "recipe_not_craftable_in_assembler", recipe = tostring(recipe) }
    end
  end

  local anchor_pos, res_name_or_err = modules.resolve_anchor(bot, module_type, p.anchor)
  if not anchor_pos then
    return { ok = false, error = res_name_or_err }
  end

  local surface = bot.entity.surface
  local force = bot.entity.force
  local opts = { count = p.count, recipe = recipe }

  local stamp = nil
  if module_type == "steam_power_block" then
    stamp = plan_steam_stamp(surface, force, anchor_pos, opts)
  elseif module_type == "burner_drill_furnace" or module_type == "electric_miner_row" then
    stamp = plan_miner_stamp(surface, force, builder, anchor_pos, res_name_or_err, opts)
  else
    stamp = plan_ground_stamp(surface, force, builder, anchor_pos, opts)
  end

  if not stamp then
    return { ok = false, error = "no_valid_placement", module_type = module_type }
  end

  local required = {}
  for _, ent in ipairs(stamp.entities) do
    required[ent.item_name] = (required[ent.item_name] or 0) + 1
  end

  return {
    ok = true,
    module_type = module_type,
    origin = stamp.origin,
    entities = stamp.entities,
    bounds = stamp.bounds,
    required_items = required,
  }
end

return modules
