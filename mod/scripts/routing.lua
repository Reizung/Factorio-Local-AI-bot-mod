-- Deterministic grid A* pathing for transport belts, pipes, and electric pole chains.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local landmarks = require("scripts.landmarks")

local routing = {}

local MAX_ROUTE_DIST = 96
local MAX_EXPANSIONS = 1400

local DIRS = {
  { dx = 0, dy = -1, dir = defines.direction.north },
  { dx = 1, dy = 0, dir = defines.direction.east },
  { dx = 0, dy = 1, dir = defines.direction.south },
  { dx = -1, dy = 0, dir = defines.direction.west },
}

local function tile_int(v)
  return math.floor(v)
end

local function tile_center(tx)
  return tx + 0.5
end

local function tile_key(tx, ty)
  return string.format("%d,%d", tx, ty)
end

local function item_for_entity(entity_name)
  local proto = prototypes.entity[entity_name]
  if proto and proto.items_to_place_this and proto.items_to_place_this[1] then
    return proto.items_to_place_this[1].name
  end
  return entity_name
end

local function count_required(entities)
  local req = {}
  for _, spec in ipairs(entities) do
    local item_name = spec.item_name
    req[item_name] = (req[item_name] or 0) + 1
  end
  return req
end

local function compute_bounds(entities, fallback_pos)
  if #entities == 0 then
    local fx = (fallback_pos and fallback_pos.x) or 0
    local fy = (fallback_pos and fallback_pos.y) or 0
    return { min_x = fx - 1, min_y = fy - 1, max_x = fx + 1, max_y = fy + 1 }
  end
  local min_x = math.huge
  local min_y = math.huge
  local max_x = -math.huge
  local max_y = -math.huge
  for _, spec in ipairs(entities) do
    local p = spec.position
    if p.x < min_x then min_x = p.x end
    if p.y < min_y then min_y = p.y end
    if p.x > max_x then max_x = p.x end
    if p.y > max_y then max_y = p.y end
  end
  return { min_x = min_x, min_y = min_y, max_x = max_x, max_y = max_y }
end

local function is_minable_obstacle(ent)
  local t = ent.type
  if t == "tree" or t == "simple-entity" then
    local mp = ent.prototype.mineable_properties
    return mp ~= nil and mp.minable == true
  end
  return false
end

local function tile_pass_cost(surface, force, entity_name, tx, ty, is_endpoint)
  local cx = tile_center(tx)
  local cy = tile_center(ty)
  local pos = { x = cx, y = cy }

  if surface.can_place_entity({
    name = entity_name,
    position = pos,
    direction = defines.direction.north,
    force = force,
  }) then
    return 1.0
  end

  local tile = surface.get_tile(tx, ty)
  if not (tile and tile.valid) or tile.collides_with("water_tile") then
    return nil
  end

  local blockers = surface.find_entities_filtered({
    area = { { cx - 0.45, cy - 0.45 }, { cx + 0.45, cy + 0.45 } },
  })

  local clear_cost = 1.0
  for _, ent in ipairs(blockers) do
    if ent.valid then
      local t = ent.type
      if t == "resource" or t == "item-entity" or t == "character" or t == "corpse" then
        -- Resources, ground items, and characters do not permanently block belt/pipe placement.
      elseif is_minable_obstacle(ent) then
        clear_cost = 4.0
      elseif is_endpoint and (ent.name == entity_name or t == "transport-belt" or t == "pipe") then
        -- Allow starting/ending right beside or onto matching conduit tile.
      else
        return nil
      end
    end
  end
  return clear_cost
end

local function find_nearest_open_tile(surface, force, entity_name, target_tx, target_ty)
  if tile_pass_cost(surface, force, entity_name, target_tx, target_ty, true) ~= nil then
    return target_tx, target_ty
  end
  for r = 1, 3 do
    for dy = -r, r do
      for dx = -r, r do
        if math.abs(dx) == r or math.abs(dy) == r then
          local nx, ny = target_tx + dx, target_ty + dy
          if tile_pass_cost(surface, force, entity_name, nx, ny, true) ~= nil then
            return nx, ny
          end
        end
      end
    end
  end
  return target_tx, target_ty
end

local function heap_push(heap, node)
  heap[#heap + 1] = node
  local i = #heap
  while i > 1 do
    local p = math.floor(i / 2)
    if heap[p].f <= heap[i].f then
      break
    end
    heap[p], heap[i] = heap[i], heap[p]
    i = p
  end
end

local function heap_pop(heap)
  local n = #heap
  if n == 0 then
    return nil
  end
  local top = heap[1]
  heap[1] = heap[n]
  heap[n] = nil
  local i = 1
  n = n - 1
  while true do
    local l = i * 2
    local r = l + 1
    local best = i
    if l <= n and heap[l].f < heap[best].f then
      best = l
    end
    if r <= n and heap[r].f < heap[best].f then
      best = r
    end
    if best == i then
      break
    end
    heap[i], heap[best] = heap[best], heap[i]
    i = best
  end
  return top
end

--- Bounded grid A* pathfinder returning ordered {tx, ty} tiles from start to goal.
function routing.astar_tiles(surface, force, entity_name, from_pos, to_pos)
  local sx, sy = find_nearest_open_tile(surface, force, entity_name, tile_int(from_pos.x), tile_int(from_pos.y))
  local gx, gy = find_nearest_open_tile(surface, force, entity_name, tile_int(to_pos.x), tile_int(to_pos.y))

  local manhattan = math.abs(gx - sx) + math.abs(gy - sy)
  if manhattan > MAX_ROUTE_DIST then
    return nil, "route_too_far"
  end

  local margin = 14
  local min_tx = math.min(sx, gx) - margin
  local max_tx = math.max(sx, gx) + margin
  local min_ty = math.min(sy, gy) - margin
  local max_ty = math.max(sy, gy) + margin

  local start_k = tile_key(sx, sy)
  local goal_k = tile_key(gx, gy)
  local cost_cache = {}
  local g_score = { [start_k] = 0 }
  local came_from = {}
  local came_dir = {}
  local closed = {}
  local heap = {}

  heap_push(heap, {
    tx = sx,
    ty = sy,
    key = start_k,
    g = 0,
    f = manhattan,
    dir_idx = 0,
  })

  local expansions = 0
  local found = false

  while #heap > 0 do
    local cur = heap_pop(heap)
    if cur.key == goal_k then
      found = true
      break
    end
    if not closed[cur.key] then
      closed[cur.key] = true
      expansions = expansions + 1
      if expansions > MAX_EXPANSIONS then
        break
      end

      for d_idx, d in ipairs(DIRS) do
        local nx = cur.tx + d.dx
        local ny = cur.ty + d.dy
        if nx >= min_tx and nx <= max_tx and ny >= min_ty and ny <= max_ty then
          local nk = tile_key(nx, ny)
          if not closed[nk] then
            local step_cost = cost_cache[nk]
            if step_cost == nil then
              local is_ep = (nk == start_k or nk == goal_k)
              step_cost = tile_pass_cost(surface, force, entity_name, nx, ny, is_ep) or -1
              cost_cache[nk] = step_cost
            end
            if step_cost > 0 then
              local turn_penalty = (cur.dir_idx ~= 0 and cur.dir_idx ~= d_idx) and 0.15 or 0.0
              local ng = cur.g + step_cost + turn_penalty
              if g_score[nk] == nil or ng < g_score[nk] then
                g_score[nk] = ng
                came_from[nk] = cur.key
                came_dir[nk] = d.dir
                local h = math.abs(gx - nx) + math.abs(gy - ny)
                heap_push(heap, {
                  tx = nx,
                  ty = ny,
                  key = nk,
                  g = ng,
                  f = ng + h,
                  dir_idx = d_idx,
                })
              end
            end
          end
        end
      end
    end
  end

  if not found then
    return nil, "no_route_found"
  end

  local rev = {}
  local k = goal_k
  while k ~= nil do
    local tx_s, ty_s = k:match("^(-?%d+),(-?%d+)$")
    rev[#rev + 1] = {
      tx = tonumber(tx_s),
      ty = tonumber(ty_s),
      key = k,
    }
    k = came_from[k]
  end

  local path = {}
  for i = #rev, 1, -1 do
    path[#path + 1] = rev[i]
  end
  return path, nil
end

local function dir_between(a, b)
  local dx = b.tx - a.tx
  local dy = b.ty - a.ty
  if dx > 0 then return defines.direction.east end
  if dx < 0 then return defines.direction.west end
  if dy > 0 then return defines.direction.south end
  return defines.direction.north
end

--- Plan a directed transport-belt line between two resolved endpoints.
function routing.plan_belts(bot, params)
  local p = type(params) == "table" and params or {}
  local belt_name = p.belt_name or p.entity_name or "transport-belt"
  local proto = prototypes.entity[belt_name]
  if not (proto and proto.type == "transport-belt" and proto.items_to_place_this and proto.items_to_place_this[1]) then
    return { ok = false, error = "invalid_belt_type", belt_name = tostring(belt_name) }
  end

  local from_pos, err_from = landmarks.resolve_point(bot, p.from or p.from_landmark or "near_bot")
  if not from_pos then
    return { ok = false, error = err_from or "invalid_from" }
  end
  local to_pos, err_to = landmarks.resolve_point(bot, p.to or p.to_landmark)
  if not to_pos then
    return { ok = false, error = err_to or "invalid_to" }
  end

  local surface = bot.entity.surface
  local force = bot.entity.force
  local path, route_err = routing.astar_tiles(surface, force, belt_name, from_pos, to_pos)
  if not path then
    return { ok = false, error = route_err or "no_route_found" }
  end

  local item_name = item_for_entity(belt_name)
  local entities = {}
  local prev_dir = defines.direction.east
  for i, node in ipairs(path) do
    local dir
    if i < #path then
      dir = dir_between(node, path[i + 1])
      prev_dir = dir
    else
      dir = prev_dir
    end
    local pos = { x = tile_center(node.tx), y = tile_center(node.ty) }
    local existing = surface.count_entities_filtered({
      name = belt_name,
      position = pos,
      radius = 0.4,
      force = force,
    })
    if existing == 0 then
      entities[#entities + 1] = {
        name = belt_name,
        item_name = item_name,
        position = pos,
        direction = dir,
        recipe = nil,
      }
    end
  end

  return {
    ok = true,
    module_type = "route_belts",
    origin = state.round_pos(from_pos),
    bounds = compute_bounds(entities, from_pos),
    narrow_clear = true,
    entities = entities,
    required_items = count_required(entities),
  }
end

--- Plan a pipe run between two resolved endpoints.
function routing.plan_pipes(bot, params)
  local p = type(params) == "table" and params or {}
  local pipe_name = p.pipe_name or p.entity_name or "pipe"
  local proto = prototypes.entity[pipe_name]
  if not (proto and (proto.type == "pipe" or proto.type == "pipe-to-ground") and proto.items_to_place_this and proto.items_to_place_this[1]) then
    return { ok = false, error = "invalid_pipe_type", pipe_name = tostring(pipe_name) }
  end

  local from_pos, err_from = landmarks.resolve_point(bot, p.from or p.from_landmark or "near_bot")
  if not from_pos then
    return { ok = false, error = err_from or "invalid_from" }
  end
  local to_pos, err_to = landmarks.resolve_point(bot, p.to or p.to_landmark)
  if not to_pos then
    return { ok = false, error = err_to or "invalid_to" }
  end

  local surface = bot.entity.surface
  local force = bot.entity.force
  local path, route_err = routing.astar_tiles(surface, force, pipe_name, from_pos, to_pos)
  if not path then
    return { ok = false, error = route_err or "no_route_found" }
  end

  local item_name = item_for_entity(pipe_name)
  local entities = {}
  for _, node in ipairs(path) do
    local pos = { x = tile_center(node.tx), y = tile_center(node.ty) }
    local existing = surface.count_entities_filtered({
      name = pipe_name,
      position = pos,
      radius = 0.4,
      force = force,
    })
    if existing == 0 then
      entities[#entities + 1] = {
        name = pipe_name,
        item_name = item_name,
        position = pos,
        direction = defines.direction.north,
        recipe = nil,
      }
    end
  end

  return {
    ok = true,
    module_type = "route_pipes",
    origin = state.round_pos(from_pos),
    bounds = compute_bounds(entities, from_pos),
    narrow_clear = true,
    entities = entities,
    required_items = count_required(entities),
  }
end

--- Plan an electric pole chain connecting two points within wire reach.
function routing.plan_power(bot, params)
  local p = type(params) == "table" and params or {}
  local pole_name = p.pole_name or p.entity_name or "small-electric-pole"
  local proto = prototypes.entity[pole_name]
  if not (proto and proto.type == "electric-pole" and proto.items_to_place_this and proto.items_to_place_this[1]) then
    return { ok = false, error = "invalid_pole_type", pole_name = tostring(pole_name) }
  end

  local from_pos, err_from = landmarks.resolve_point(bot, p.from or p.from_landmark or "near_bot")
  if not from_pos then
    return { ok = false, error = err_from or "invalid_from" }
  end
  local to_pos, err_to = landmarks.resolve_point(bot, p.to or p.to_landmark)
  if not to_pos then
    return { ok = false, error = err_to or "invalid_to" }
  end

  local dx = to_pos.x - from_pos.x
  local dy = to_pos.y - from_pos.y
  local total_dist = math.sqrt(dx * dx + dy * dy)
  if total_dist > MAX_ROUTE_DIST * 1.5 then
    return { ok = false, error = "route_too_far" }
  end

  local wire_reach = 7.5
  local ok_reach, measured_reach = pcall(function()
    return proto.get_max_wire_distance()
  end)
  if ok_reach and type(measured_reach) == "number" and measured_reach > 1.0 then
    wire_reach = measured_reach
  end

  local step_dist = math.max(wire_reach - 0.8, 3.0)
  local steps = math.max(1, math.ceil(total_dist / step_dist))
  local surface = bot.entity.surface
  local force = bot.entity.force
  local item_name = item_for_entity(pole_name)

  local entities = {}
  local seen_keys = {}
  for i = 0, steps do
    local frac = (steps == 0) and 0 or (i / steps)
    local wx = from_pos.x + dx * frac
    local wy = from_pos.y + dy * frac
    local wtx = tile_int(wx)
    local wty = tile_int(wy)

    -- Pick clean tile-centered candidate near waypoint
    local chosen = nil
    for r = 0, 3 do
      for oy = -r, r do
        for ox = -r, r do
          if math.abs(ox) == r or math.abs(oy) == r then
            local cand = { x = tile_center(wtx + ox), y = tile_center(wty + oy) }
            if tile_pass_cost(surface, force, pole_name, wtx + ox, wty + oy, false) ~= nil then
              chosen = cand
              break
            end
          end
        end
        if chosen then break end
      end
      if chosen then break end
    end

    if chosen then
      local nearby_poles = surface.count_entities_filtered({
        type = "electric-pole",
        position = chosen,
        radius = 2.5,
        force = force,
      })
      local pk = string.format("%.1f,%.1f", chosen.x, chosen.y)
      if nearby_poles == 0 and not seen_keys[pk] then
        seen_keys[pk] = true
        entities[#entities + 1] = {
          name = pole_name,
          item_name = item_name,
          position = chosen,
          direction = defines.direction.north,
          recipe = nil,
        }
      end
    end
  end

  return {
    ok = true,
    module_type = "route_power",
    origin = state.round_pos(from_pos),
    bounds = compute_bounds(entities, from_pos),
    narrow_clear = true,
    entities = entities,
    required_items = count_required(entities),
  }
end

return routing
