-- Parameterized, grid-aligned factory module ("stamp") blueprints and placement planner.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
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
  "ammo-turret",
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
  "logistic-container",
  "mining-drill",
  "offshore-pump",
  "pipe",
  "transport-belt",
  "wall",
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

-- Tier resolution helpers ----------------------------------------------------

local function has_or_unlocked(force, main_inv, item_name)
  if main_inv and main_inv.valid and main_inv.get_item_count(item_name) >= 1 then
    return true
  end
  local rec = force and force.recipes and force.recipes[item_name]
  return (rec and rec.valid and rec.enabled) == true
end

local function has_grid_power(surface, force, main_inv)
  if surface and surface.valid and force and force.valid then
    local gens = surface.count_entities_filtered({
      type = { "generator", "solar-panel" },
      force = force,
      limit = 1,
    })
    if gens > 0 then
      return true
    end
  end
  if main_inv and main_inv.valid then
    if main_inv.get_item_count("electric-mining-drill") >= 1 or main_inv.get_item_count("electric-furnace") >= 1 then
      return true
    end
  end
  return false
end

--- Resolve equipment tiers dynamically from unlocked tech, inventory, and base power (or explicit overrides).
function modules.resolve_tiers(bot, params)
  local p = type(params) == "table" and params or {}
  local entity = bot and bot.entity
  local surface = (entity and entity.valid) and entity.surface or nil
  local force = (entity and entity.valid) and entity.force or nil
  local main_inv = (entity and entity.valid) and entity.get_main_inventory() or nil

  local raw_tier = string.lower(tostring(p.tier or "auto"):match("^%s*(.-)%s*$"))
  if raw_tier == "" then
    raw_tier = "auto"
  end

  local grid_power = has_grid_power(surface, force, main_inv)

  local drill = p.drill_tier
  if not drill then
    if raw_tier == "burner" or raw_tier == "basic" then
      drill = (raw_tier == "basic" and has_or_unlocked(force, main_inv, "electric-mining-drill") and grid_power)
        and "electric-mining-drill"
        or "burner-mining-drill"
    elseif raw_tier == "electric" then
      drill = has_or_unlocked(force, main_inv, "electric-mining-drill") and "electric-mining-drill" or "burner-mining-drill"
    else
      drill = (has_or_unlocked(force, main_inv, "electric-mining-drill") and grid_power)
        and "electric-mining-drill"
        or "burner-mining-drill"
    end
  end

  local furnace = p.furnace_tier
  if not furnace then
    if raw_tier == "burner" or raw_tier == "basic" then
      furnace = "stone-furnace"
    elseif raw_tier == "steel" then
      furnace = has_or_unlocked(force, main_inv, "steel-furnace") and "steel-furnace" or "stone-furnace"
    elseif raw_tier == "electric" then
      if has_or_unlocked(force, main_inv, "electric-furnace") then
        furnace = "electric-furnace"
      elseif has_or_unlocked(force, main_inv, "steel-furnace") then
        furnace = "steel-furnace"
      else
        furnace = "stone-furnace"
      end
    else
      local can_elec = has_or_unlocked(force, main_inv, "electric-furnace")
        and (grid_power or (main_inv and main_inv.valid and main_inv.get_item_count("electric-furnace") >= 1))
      if can_elec then
        furnace = "electric-furnace"
      elseif has_or_unlocked(force, main_inv, "steel-furnace") then
        furnace = "steel-furnace"
      else
        furnace = "stone-furnace"
      end
    end
  end

  local belt = p.belt_tier
  if not belt then
    if raw_tier == "burner" or raw_tier == "basic" then
      belt = "transport-belt"
    elseif has_or_unlocked(force, main_inv, "express-transport-belt") and (raw_tier == "electric" or raw_tier == "express") then
      belt = "express-transport-belt"
    elseif has_or_unlocked(force, main_inv, "fast-transport-belt") then
      belt = "fast-transport-belt"
    else
      belt = "transport-belt"
    end
  end

  local inserter = p.inserter_tier
  if not inserter then
    if raw_tier == "burner" or (drill == "burner-mining-drill" and not grid_power) then
      inserter = "burner-inserter"
    elseif raw_tier ~= "basic" and has_or_unlocked(force, main_inv, "fast-inserter") and (grid_power or raw_tier == "electric") then
      inserter = "fast-inserter"
    else
      inserter = "inserter"
    end
  end

  local chest = p.chest_tier
  if not chest then
    if raw_tier == "burner" then
      chest = "wooden-chest"
    elseif raw_tier ~= "basic" and has_or_unlocked(force, main_inv, "steel-chest") then
      chest = "steel-chest"
    elseif has_or_unlocked(force, main_inv, "iron-chest") and raw_tier ~= "basic" then
      chest = "iron-chest"
    else
      chest = "wooden-chest"
    end
  end

  local pole = p.pole_tier
  if not pole then
    if raw_tier ~= "basic" and raw_tier ~= "burner" and p.tier ~= nil and has_or_unlocked(force, main_inv, "medium-electric-pole") then
      pole = "medium-electric-pole"
    else
      pole = "small-electric-pole"
    end
  end

  local assembler = p.assembler_tier
  if not assembler then
    if raw_tier == "basic" then
      assembler = "assembling-machine-1"
    elseif has_or_unlocked(force, main_inv, "assembling-machine-2") and raw_tier ~= "burner" and p.tier ~= nil then
      assembler = "assembling-machine-2"
    else
      assembler = "assembling-machine-1"
    end
  end

  return {
    tier = raw_tier,
    drill = drill,
    furnace = furnace,
    belt = belt,
    inserter = inserter,
    chest = chest,
    pole = pole,
    assembler = assembler,
    has_grid_power = grid_power,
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
  local t = opts.tiers or {}
  local belt_name = opts.explicit_tier and (t.belt or "transport-belt") or "transport-belt"
  local pole_name = opts.explicit_tier and (t.pole or "small-electric-pole") or "small-electric-pole"
  local ins_name = opts.explicit_tier and (t.inserter or "inserter") or "inserter"
  local chest_name = t.chest or "iron-chest"
  local ents = {}
  local bounds = make_bounds()

  local max_x = ox + (count - 1) * 3
  for i = 0, count - 1 do
    add_ent(ents, bounds, "electric-mining-drill", ox + i * 3, oy, defines.direction.south)
  end

  for bx = ox - 1, max_x + 1, 1 do
    add_ent(ents, bounds, belt_name, bx, oy + 2, defines.direction.east)
  end

  local last_pole_x = ox
  local px = ox
  while px <= max_x do
    add_ent(ents, bounds, pole_name, px, oy - 2, defines.direction.north)
    last_pole_x = px
    px = px + 5
  end
  if max_x - last_pole_x > 2 then
    add_ent(ents, bounds, pole_name, max_x, oy - 2, defines.direction.north)
  end

  if opts.output_chest == true then
    add_ent(ents, bounds, ins_name, max_x + 2, oy + 2, defines.direction.west)
    add_ent(ents, bounds, chest_name, max_x + 3, oy + 2, defines.direction.north)
    add_ent(ents, bounds, pole_name, max_x + 2, oy + 1, defines.direction.north)
  end

  return { origin = { x = ox, y = oy }, entities = ents, bounds = bounds }
end

local function stamp_smelting_column(origin, opts)
  local count = clamp_int(opts.count, 4, 1, 8)
  local t = opts.tiers or {}
  local furnace_name = opts.explicit_tier and (t.furnace or "stone-furnace") or "stone-furnace"
  local belt_name = opts.explicit_tier and (t.belt or "transport-belt") or "transport-belt"
  local ins_name = opts.explicit_tier and (t.inserter or "inserter") or "inserter"
  local pole_name = opts.explicit_tier and (t.pole or "small-electric-pole") or "small-electric-pole"
  local chest_name = t.chest or "iron-chest"
  local ents = {}
  local bounds = make_bounds()

  if furnace_name == "electric-furnace" then
    local ox = snap_half(origin.x)
    local oy = snap_half(origin.y)
    if ins_name == "burner-inserter" then
      ins_name = "inserter"
    end
    for i = 0, count - 1 do
      local ay = oy + i * 3
      add_ent(ents, bounds, "electric-furnace", ox, ay, defines.direction.north)
      add_ent(ents, bounds, ins_name, ox - 2, ay, defines.direction.west)
      add_ent(ents, bounds, ins_name, ox + 2, ay, defines.direction.west)
      if i % 2 == 0 then
        add_ent(ents, bounds, pole_name, ox - 2, ay + 1, defines.direction.north)
        add_ent(ents, bounds, pole_name, ox + 2, ay + 1, defines.direction.north)
      end
    end
    for k = 0, count * 3 - 1 do
      local by = oy - 1 + k
      add_ent(ents, bounds, belt_name, ox - 3, by, defines.direction.south)
      add_ent(ents, bounds, belt_name, ox + 3, by, defines.direction.south)
    end
    if opts.output_chest == true then
      local end_y = oy + count * 3 - 1
      add_ent(ents, bounds, ins_name, ox + 3, end_y, defines.direction.north)
      add_ent(ents, bounds, chest_name, ox + 3, end_y + 1, defines.direction.north)
      add_ent(ents, bounds, pole_name, ox + 2, end_y, defines.direction.north)
    end
    return { origin = { x = ox, y = oy }, entities = ents, bounds = bounds }
  end

  local ix = snap_int(origin.x)
  local iy = snap_int(origin.y)
  for i = 0, count - 1 do
    local fy = iy + i * 2
    add_ent(ents, bounds, furnace_name, ix, fy, defines.direction.north)
    add_ent(ents, bounds, ins_name, ix - 1.5, fy - 0.5, defines.direction.west)
    add_ent(ents, bounds, ins_name, ix + 1.5, fy - 0.5, defines.direction.west)
    if i % 2 == 0 then
      add_ent(ents, bounds, pole_name, ix - 1.5, fy + 0.5, defines.direction.north)
      add_ent(ents, bounds, pole_name, ix + 1.5, fy + 0.5, defines.direction.north)
    end
  end

  for k = 0, count * 2 - 1 do
    local by = iy - 0.5 + k
    add_ent(ents, bounds, belt_name, ix - 2.5, by, defines.direction.south)
    add_ent(ents, bounds, belt_name, ix + 2.5, by, defines.direction.south)
  end

  if opts.output_chest == true then
    local end_y = iy + count * 2 - 0.5
    add_ent(ents, bounds, ins_name, ix + 2.5, end_y, defines.direction.north)
    add_ent(ents, bounds, chest_name, ix + 2.5, end_y + 1, defines.direction.north)
    add_ent(ents, bounds, pole_name, ix + 1.5, end_y, defines.direction.north)
  end

  return { origin = { x = ix, y = iy }, entities = ents, bounds = bounds }
end

local function stamp_assembler_line(origin, opts)
  local ox = snap_half(origin.x)
  local oy = snap_half(origin.y)
  local count = clamp_int(opts.count, 2, 1, 6)
  local recipe = opts.recipe or "iron-gear-wheel"
  local t = opts.tiers or {}
  local assem_name = opts.explicit_tier and (t.assembler or "assembling-machine-1") or "assembling-machine-1"
  local belt_name = opts.explicit_tier and (t.belt or "transport-belt") or "transport-belt"
  local ins_name = opts.explicit_tier and (t.inserter or "inserter") or "inserter"
  local pole_name = opts.explicit_tier and (t.pole or "small-electric-pole") or "small-electric-pole"
  local chest_name = t.chest or "iron-chest"
  local ents = {}
  local bounds = make_bounds()

  for i = 0, count - 1 do
    local ay = oy + i * 3
    add_ent(ents, bounds, assem_name, ox, ay, defines.direction.north, recipe)
    add_ent(ents, bounds, ins_name, ox - 2, ay, defines.direction.west)
    add_ent(ents, bounds, ins_name, ox + 2, ay, defines.direction.west)
    if i % 2 == 0 then
      add_ent(ents, bounds, pole_name, ox - 2, ay + 1, defines.direction.north)
      add_ent(ents, bounds, pole_name, ox + 2, ay + 1, defines.direction.north)
    end
  end

  for k = 0, count * 3 - 1 do
    local by = oy - 1 + k
    add_ent(ents, bounds, belt_name, ox - 3, by, defines.direction.south)
    add_ent(ents, bounds, belt_name, ox + 3, by, defines.direction.south)
  end

  if opts.output_chest == true then
    local end_y = oy + count * 3 - 1
    add_ent(ents, bounds, ins_name, ox + 3, end_y, defines.direction.north)
    add_ent(ents, bounds, chest_name, ox + 3, end_y + 1, defines.direction.north)
    add_ent(ents, bounds, pole_name, ox + 2, end_y, defines.direction.north)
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
    if module_type == "burner_drill_furnace" or module_type == "electric_miner_row" or module_type == "mining_outpost" then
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

  if type(anchor_param) == "table" then
    local ax = anchor_param.x or anchor_param[1]
    local ay = anchor_param.y or anchor_param[2]
    if type(ax) == "number" and type(ay) == "number" then
      return { x = ax, y = ay }, nil
    end
  end

  if type(anchor_param) ~= "string" then
    return nil, "invalid_anchor"
  end

  local trimmed = anchor_param:match("^%s*(.-)%s*$")
  local lower = string.lower(trimmed)

  if lower == "near_bot" then
    return bot_pos, nil
  elseif lower == "ping" or lower == "last_ping" or lower:sub(1, 5) == "ping:" or lower:sub(1, 10) == "last_ping:" then
    local pname = nil
    if lower:sub(1, 5) == "ping:" then
      pname = trimmed:sub(6):match("^%s*(.-)%s*$")
    elseif lower:sub(1, 10) == "last_ping:" then
      pname = trimmed:sub(11):match("^%s*(.-)%s*$")
    end
    local lp = state.get_latest_ping(pname, surface.name)
    if not lp then
      return nil, "ping_not_found"
    end
    return { x = lp.position.x, y = lp.position.y }, nil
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

  local lm_raw = (lower:sub(1, 9) == "landmark:") and trimmed:sub(10) or trimmed
  local norm_lm = state.normalize_id(lm_raw)
  if norm_lm and type(storage.landmarks) == "table" and storage.landmarks[norm_lm] then
    local lm = storage.landmarks[norm_lm]
    if lm.surface == surface.name and lm.position then
      return { x = lm.position.x, y = lm.position.y }, nil
    end
  end
  if lower:sub(1, 9) == "landmark:" then
    return nil, "landmark_not_found"
  end

  local sx, sy = trimmed:match("^(-?%d+%.?%d*)%s*,%s*(-?%d+%.?%d*)$")
  if sx and sy then
    return { x = tonumber(sx), y = tonumber(sy) }, nil
  end

  return nil, "invalid_anchor"
end

local function tiles_clear_for_entity(surface, ent_name, pos, dir)
  if ent_name == "offshore-pump" then
    return true
  end
  local proto = prototypes.entity[ent_name]
  local cb = proto and proto.collision_box
  local min_dx, min_dy, max_dx, max_dy = -0.4, -0.4, 0.4, 0.4
  if cb and cb.left_top and cb.right_bottom then
    local x1 = cb.left_top.x or cb.left_top[1] or -0.4
    local y1 = cb.left_top.y or cb.left_top[2] or -0.4
    local x2 = cb.right_bottom.x or cb.right_bottom[1] or 0.4
    local y2 = cb.right_bottom.y or cb.right_bottom[2] or 0.4
    if dir == defines.direction.east or dir == defines.direction.west then
      min_dx, max_dx = -y2, -y1
      min_dy, max_dy = x1, x2
    else
      min_dx, max_dx = x1, x2
      min_dy, max_dy = y1, y2
    end
  end
  local tx1 = math.floor(pos.x + min_dx)
  local tx2 = math.floor(pos.x + max_dx)
  local ty1 = math.floor(pos.y + min_dy)
  local ty2 = math.floor(pos.y + max_dy)
  for tx = tx1, tx2 do
    for ty = ty1, ty2 do
      local tile = surface.get_tile(tx, ty)
      if not (tile and tile.valid) or tile.collides_with("water_tile") or tile.collides_with("out_of_map") then
        return false
      end
    end
  end
  return true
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
    if not tiles_clear_for_entity(surface, ent.name, ent.position, ent.direction) then
      return false
    end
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

local function find_nearest_solid_resource(surface, anchor_pos, preferred_name)
  local filter = {
    position = anchor_pos,
    radius = 32,
    type = "resource",
  }
  if type(preferred_name) == "string" and preferred_name ~= "" then
    filter = {
      position = anchor_pos,
      radius = 32,
      name = preferred_name,
    }
  end
  local ores = surface.find_entities_filtered(filter)
  local by_name = {}
  for _, ent in ipairs(ores) do
    if ent.valid and ent.name ~= "crude-oil" and ent.amount > 0 then
      local dx = ent.position.x - anchor_pos.x
      local dy = ent.position.y - anchor_pos.y
      local d2 = dx * dx + dy * dy
      by_name[ent.name] = by_name[ent.name] or { count = 0, best_d2 = math.huge, sample = nil }
      local bucket = by_name[ent.name]
      bucket.count = bucket.count + 1
      if d2 < bucket.best_d2 then
        bucket.best_d2 = d2
        bucket.sample = ent
      end
    end
  end

  local best_name = nil
  local best_d2 = math.huge
  for name, bucket in pairs(by_name) do
    if bucket.best_d2 < best_d2 or (math.abs(bucket.best_d2 - best_d2) < 0.01 and best_name and name < best_name) then
      best_d2 = bucket.best_d2
      best_name = name
    end
  end
  return best_name
end

local function make_outpost_stamp(pivot, turns, count, opts)
  local px = snap_int(pivot.x)
  local py = snap_int(pivot.y)
  local t = opts.tiers or {}
  local drill_name = t.drill or "burner-mining-drill"
  local furnace_name = t.furnace or "stone-furnace"
  local belt_name = t.belt or "transport-belt"
  local ins_name = t.inserter or "inserter"
  local chest_name = t.chest or "iron-chest"
  local pole_name = t.pole or "small-electric-pole"
  local include_smelting = (opts.include_smelting ~= false)
  local include_chests = (opts.include_chests ~= false)

  local ents = {}
  local bounds = make_bounds()
  local drill_positions = {}

  local function put(name, ldx, ldy, ldir)
    local rx, ry = rotate_offset(ldx, ldy, turns)
    local wx = px + rx
    local wy = py + ry
    local wdir = rotate_dir(ldir, turns)
    add_ent(ents, bounds, name, wx, wy, wdir)
    if name == drill_name then
      drill_positions[#drill_positions + 1] = { x = wx, y = wy }
    end
  end

  if drill_name == "burner-mining-drill" then
    for i = 0, count - 1 do
      local ly = i * 2
      put("burner-mining-drill", 0, ly, defines.direction.east)
      if include_smelting then
        put("stone-furnace", 2, ly, defines.direction.north)
        if include_chests then
          put("burner-inserter", 3.5, ly - 0.5, defines.direction.west)
          put(chest_name, 4.5, ly - 0.5, defines.direction.north)
        end
      elseif include_chests then
        put(chest_name, 1.5, ly - 0.5, defines.direction.north)
      end
    end
    return {
      origin = { x = px, y = py },
      entities = ents,
      bounds = bounds,
      drill_positions = drill_positions,
      drill_name = drill_name,
    }
  end

  -- Electric mining drills (1 row or 2 facing rows when >=5 drills)
  local split_rows = (count >= 5)
  local row1 = split_rows and math.ceil(count / 2) or count
  local row2 = split_rows and (count - row1) or 0
  local row1_max_x = 0.5 + (row1 - 1) * 3
  local belt_turn_x = row1_max_x + 2

  for i = 0, row1 - 1 do
    put("electric-mining-drill", 0.5 + i * 3, 0.5, defines.direction.south)
  end
  for i = 0, row2 - 1 do
    put("electric-mining-drill", 0.5 + i * 3, 4.5, defines.direction.north)
  end

  for bx = -0.5, belt_turn_x - 1, 1 do
    put(belt_name, bx, 2.5, defines.direction.east)
  end

  local pole_step = (pole_name == "medium-electric-pole") and 6 or 5
  local last_px = -999
  for p_off = 0.5, row1_max_x, pole_step do
    put(pole_name, p_off, -1.5, defines.direction.north)
    last_px = p_off
  end
  if row1_max_x - last_px > 2 then
    put(pole_name, row1_max_x, -1.5, defines.direction.north)
  end

  if row2 > 0 then
    local row2_max_x = 0.5 + (row2 - 1) * 3
    local last2 = -999
    for p_off = 0.5, row2_max_x, pole_step do
      put(pole_name, p_off, 6.5, defines.direction.north)
      last2 = p_off
    end
    if row2_max_x - last2 > 2 then
      put(pole_name, row2_max_x, 6.5, defines.direction.north)
    end
  end

  if not include_smelting then
    put(belt_name, belt_turn_x, 2.5, defines.direction.east)
    if include_chests then
      local chest_ins = (ins_name == "burner-inserter") and "inserter" or ins_name
      put(chest_ins, belt_turn_x + 1, 2.5, defines.direction.west)
      put(chest_name, belt_turn_x + 2, 2.5, defines.direction.north)
      put(pole_name, belt_turn_x + 1, 1.5, defines.direction.north)
    end
  else
    local fcount = opts.furnace_count or count
    local smelt_ins = (ins_name == "burner-inserter") and "inserter" or ins_name
    put(pole_name, belt_turn_x + 1, 1.5, defines.direction.north)

    if furnace_name == "electric-furnace" then
      local belt_len = fcount * 3
      for k = 0, belt_len - 1 do
        put(belt_name, belt_turn_x, 2.5 + k, defines.direction.south)
        put(belt_name, belt_turn_x + 6, 2.5 + k, defines.direction.south)
      end
      for j = 0, fcount - 1 do
        local fy = 2.5 + j * 3
        put("electric-furnace", belt_turn_x + 3, fy, defines.direction.north)
        put(smelt_ins, belt_turn_x + 1, fy, defines.direction.west)
        put(smelt_ins, belt_turn_x + 5, fy, defines.direction.west)
        if j % 2 == 0 then
          put(pole_name, belt_turn_x + 1, fy + 1, defines.direction.north)
          put(pole_name, belt_turn_x + 5, fy + 1, defines.direction.north)
        end
      end
      if include_chests then
        local end_y = 2.5 + belt_len
        put(smelt_ins, belt_turn_x + 6, end_y, defines.direction.north)
        put(chest_name, belt_turn_x + 6, end_y + 1, defines.direction.north)
        put(pole_name, belt_turn_x + 5, end_y, defines.direction.north)
      end
    else
      -- 2x2 fuel furnace (stone-furnace or steel-furnace) + optional fuel hopper chest onto ore belt
      if include_chests then
        put(chest_name, belt_turn_x, 0.5, defines.direction.north)
        put(smelt_ins, belt_turn_x, 1.5, defines.direction.north)
      end
      local belt_len = fcount * 2
      for k = 0, belt_len - 1 do
        put(belt_name, belt_turn_x, 2.5 + k, defines.direction.south)
        put(belt_name, belt_turn_x + 5, 2.5 + k, defines.direction.south)
      end
      for j = 0, fcount - 1 do
        local fy = 3.0 + j * 2
        put(furnace_name, belt_turn_x + 2.5, fy, defines.direction.north)
        put(smelt_ins, belt_turn_x + 1, 2.5 + j * 2, defines.direction.west)
        put(smelt_ins, belt_turn_x + 4, 2.5 + j * 2, defines.direction.west)
        if j % 2 == 0 then
          put(pole_name, belt_turn_x + 1, 3.5 + j * 2, defines.direction.north)
          put(pole_name, belt_turn_x + 4, 3.5 + j * 2, defines.direction.north)
        end
      end
      if include_chests then
        local end_y = 2.5 + belt_len
        put(smelt_ins, belt_turn_x + 5, end_y, defines.direction.north)
        put(chest_name, belt_turn_x + 5, end_y + 1, defines.direction.north)
        put(pole_name, belt_turn_x + 4, end_y, defines.direction.north)
      end
    end
  end

  return {
    origin = { x = px, y = py },
    entities = ents,
    bounds = bounds,
    drill_positions = drill_positions,
    drill_name = drill_name,
  }
end

local function append_outpost_defense(surface, force, main_inv, stamp, turret_count, include_walls)
  local want_turrets = clamp_int(turret_count, 2, 1, 4)
  local b = stamp.bounds
  local corners = {
    { x = snap_int(b.min_x - 3), y = snap_int(b.min_y - 3), wdx = -1, wdy = -1 },
    { x = snap_int(b.max_x + 3), y = snap_int(b.max_y + 3), wdx = 1, wdy = 1 },
    { x = snap_int(b.max_x + 3), y = snap_int(b.min_y - 3), wdx = 1, wdy = -1 },
    { x = snap_int(b.min_x - 3), y = snap_int(b.max_y + 3), wdx = -1, wdy = 1 },
  }

  local placed_turrets = {}
  local allow_walls = (include_walls ~= false) and has_or_unlocked(force, main_inv, "stone-wall")

  for _, c in ipairs(corners) do
    if #placed_turrets >= want_turrets then
      break
    end
    local pos = { x = c.x, y = c.y }
    local too_close = false
    for _, prev in ipairs(placed_turrets) do
      if math.abs(prev.x - pos.x) < 3 and math.abs(prev.y - pos.y) < 3 then
        too_close = true
        break
      end
    end
    if not too_close and surface.count_entities_filtered({
      area = { { pos.x - 1.2, pos.y - 1.2 }, { pos.x + 1.2, pos.y + 1.2 } },
      type = STRUCTURAL_TYPES,
    }) == 0 and tiles_clear_for_entity(surface, "gun-turret", pos, defines.direction.north)
      and surface.can_place_entity({
        name = "gun-turret",
        position = pos,
        force = force,
        build_check_type = defines.build_check_type.script_ghost,
        forced = true,
      }) then
      placed_turrets[#placed_turrets + 1] = pos
      add_ent(stamp.entities, stamp.bounds, "gun-turret", pos.x, pos.y, defines.direction.north)

      if allow_walls then
        local wall_offsets = {
          { dx = c.wdx * 1.5, dy = c.wdy * 1.5 },
          { dx = c.wdx * 1.5, dy = c.wdy * 0.5 },
          { dx = c.wdx * 1.5, dy = -c.wdy * 0.5 },
          { dx = c.wdx * 0.5, dy = c.wdy * 1.5 },
          { dx = -c.wdx * 0.5, dy = c.wdy * 1.5 },
        }
        for _, wo in ipairs(wall_offsets) do
          local wp = { x = pos.x + wo.dx, y = pos.y + wo.dy }
          if surface.count_entities_filtered({ position = wp, radius = 0.45, type = STRUCTURAL_TYPES }) == 0
            and tiles_clear_for_entity(surface, "stone-wall", wp, defines.direction.north)
            and surface.can_place_entity({
              name = "stone-wall",
              position = wp,
              force = force,
              build_check_type = defines.build_check_type.script_ghost,
              forced = true,
            })
          then
            add_ent(stamp.entities, stamp.bounds, "stone-wall", wp.x, wp.y, defines.direction.north)
          end
        end
      end
    end
  end

  return #placed_turrets
end

local function plan_mining_outpost(bot, surface, force, anchor_pos, preferred_resource, opts)
  local rname = preferred_resource or find_nearest_solid_resource(surface, anchor_pos, opts.resource) or opts.resource or "iron-ore"
  local ores = surface.find_entities_filtered({
    position = anchor_pos,
    radius = 32,
    name = rname,
  })
  if #ores == 0 then
    local any_res = find_nearest_solid_resource(surface, anchor_pos, nil)
    if any_res then
      rname = any_res
      ores = surface.find_entities_filtered({ position = anchor_pos, radius = 32, name = rname })
    end
  end
  if #ores == 0 then
    return nil, rname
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
    if math.abs(a.d2 - b.d2) > 0.01 then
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

  local size_str = string.lower(tostring(opts.size or "medium"))
  local default_cnt = (size_str == "small" and 2) or (size_str == "large" and 6) or 4
  local desired = clamp_int(opts.count, default_cnt, 1, 6)
  local pivot_shifts = {
    { 0, 0 }, { -1, -1 }, { -3, 0 }, { 0, -3 }, { 1, 0 }, { 0, 1 },
  }

  local main_inv = (bot.entity and bot.entity.valid) and bot.entity.get_main_inventory() or nil
  local mine_r = (opts.tiers.drill == "electric-mining-drill") and 2.4 or 0.95

  for trial_cnt = desired, 1, -1 do
    local trial_opts = {}
    for k, v in pairs(opts) do trial_opts[k] = v end
    if not opts.furnace_count then
      trial_opts.furnace_count = trial_cnt
    end

    local best_stamp = nil
    local best_score = -math.huge
    local checks = 0
    for i = 1, math.min(#sorted_ores, 10) do
      local ore = sorted_ores[i]
      for _, sh in ipairs(pivot_shifts) do
        local piv = { x = ore.x + sh[1], y = ore.y + sh[2] }
        for turns = 0, 3 do
          checks = checks + 1
          if checks > 320 then
            break
          end
          local stamp = make_outpost_stamp(piv, turns, trial_cnt, trial_opts)
          if modules.can_stamp_fit(surface, force, stamp) then
            local covered = 0
            for _, dp in ipairs(stamp.drill_positions) do
              if surface.count_entities_filtered({
                area = { { dp.x - mine_r, dp.y - mine_r }, { dp.x + mine_r, dp.y + mine_r } },
                name = rname,
              }) > 0 then
                covered = covered + 1
              end
            end
            if covered >= 1 then
              local dx = stamp.origin.x - anchor_pos.x
              local dy = stamp.origin.y - anchor_pos.y
              local score = covered * 100 - math.sqrt(dx * dx + dy * dy)
              if score > best_score then
                best_score = score
                best_stamp = stamp
              end
            end
          end
        end
        if checks > 320 then
          break
        end
      end
      if checks > 320 or (best_stamp and best_score >= trial_cnt * 100 - 4) then
        break
      end
    end

    if best_stamp then
      local turrets_placed = 0
      if opts.include_defense == true then
        turrets_placed = append_outpost_defense(
          surface,
          force,
          main_inv,
          best_stamp,
          opts.turret_count,
          opts.include_walls
        )
      end
      best_stamp.turrets_placed = turrets_placed
      return best_stamp, rname
    end
  end

  return nil, rname
end

local STAMP_BUILDERS = {
  burner_drill_furnace = stamp_burner_drill_furnace,
  electric_miner_row = stamp_electric_miner_row,
  smelting_column = stamp_smelting_column,
  assembler_line = stamp_assembler_line,
  steam_power_block = stamp_steam_power_block,
  mining_outpost = make_outpost_stamp,
}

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

  local tiers = modules.resolve_tiers(bot, p)
  local recipe = p.recipe
  if module_type == "assembler_line" then
    recipe = recipe or "iron-gear-wheel"
    local f_rec = bot.entity.force.recipes[recipe]
    if not (f_rec and f_rec.valid and f_rec.enabled) then
      return { ok = false, error = "unknown_or_disabled_recipe", recipe = tostring(recipe) }
    end
    local aproto = prototypes.entity[tiers.assembler or "assembling-machine-1"]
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
      tiers.assembler = "assembling-machine-1"
      aproto = prototypes.entity["assembling-machine-1"]
      if aproto and aproto.crafting_categories then
        for _, cat in ipairs(f_rec.categories or {}) do
          if aproto.crafting_categories[cat] then
            can_craft = true
            break
          end
        end
      end
    end
    if not can_craft then
      return { ok = false, error = "recipe_not_craftable_in_assembler", recipe = tostring(recipe) }
    end
  end

  local anchor_pos, res_name_or_err
  if type(p.x) == "number" and type(p.y) == "number" then
    anchor_pos, res_name_or_err = { x = p.x, y = p.y }, nil
  else
    anchor_pos, res_name_or_err = modules.resolve_anchor(bot, module_type, p.anchor or p.landmark)
  end
  if not anchor_pos then
    return { ok = false, error = res_name_or_err }
  end

  local explicit_tier = (p.tier ~= nil or p.furnace_tier ~= nil or p.belt_tier ~= nil
    or p.inserter_tier ~= nil or p.chest_tier ~= nil or p.pole_tier ~= nil
    or p.assembler_tier ~= nil or p.drill_tier ~= nil)

  local surface = bot.entity.surface
  local force = bot.entity.force
  local opts = {
    count = p.count,
    size = p.size,
    recipe = recipe,
    resource = p.resource,
    output_chest = (p.output_chest == true),
    tiers = tiers,
    explicit_tier = explicit_tier,
    include_smelting = (p.include_smelting ~= false),
    include_chests = (p.include_chests ~= false),
    include_defense = (p.include_defense == true),
    turret_count = p.turret_count,
    include_walls = (p.include_walls ~= false),
  }

  local stamp = nil
  local detected_resource = res_name_or_err or p.resource
  if module_type == "steam_power_block" then
    stamp = plan_steam_stamp(surface, force, anchor_pos, opts)
  elseif module_type == "mining_outpost" then
    stamp, detected_resource = plan_mining_outpost(bot, surface, force, anchor_pos, res_name_or_err, opts)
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

  local auto_landmark = nil
  if module_type == "mining_outpost" and p.save_landmark ~= false then
    local base_name = nil
    if type(p.landmark_name) == "string" and p.landmark_name ~= "" then
      base_name = p.landmark_name:match("^%s*(.-)%s*$")
    else
      local prefix = (detected_resource or "ore"):gsub("%-ore$", "") .. "_outpost"
      local idx = 1
      while storage.landmarks and storage.landmarks[state.normalize_id(prefix .. "_" .. idx)] do
        idx = idx + 1
      end
      base_name = prefix .. "_" .. idx
    end
    auto_landmark = {
      name = base_name,
      kind = opts.include_defense and "defense" or "mine",
    }
  end

  local b = stamp.bounds
  local span_x = (b.max_x or 0) - (b.min_x or 0)
  local span_y = (b.max_y or 0) - (b.min_y or 0)
  local half_diag = math.sqrt(span_x * span_x + span_y * span_y) * 0.5
  local def_radius = math.min(math.max(math.ceil(half_diag) + 6, 16), 32)
  local def_center = {
    x = ((b.min_x or stamp.origin.x) + (b.max_x or stamp.origin.x)) * 0.5,
    y = ((b.min_y or stamp.origin.y) + (b.max_y or stamp.origin.y)) * 0.5,
  }

  return {
    ok = true,
    module_type = module_type,
    origin = stamp.origin,
    entities = stamp.entities,
    bounds = stamp.bounds,
    required_items = required,
    resource = detected_resource,
    tiers = tiers,
    auto_landmark = auto_landmark,
    post_load_turrets = (opts.include_defense and (stamp.turrets_placed or 0) > 0),
    turret_count = stamp.turrets_placed or 0,
    defense_radius = def_radius,
    defense_center = def_center,
  }
end

return modules
