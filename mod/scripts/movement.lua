-- Deterministic character pathfinding, waypoint walking, and stuck recovery.
-- Strictly NO mutable file-local state in this module; all state lives in `storage`.

local movement = {}

local STUCK_CHECK_INTERVAL = 20
local STUCK_MIN_MOVE = 0.25
local STUCK_FAIL_TICKS = 120
local MAX_REPATH_ATTEMPTS = 5
local PATH_REQUEST_TIMEOUT = 180

local OCTANT_DIRS = {
  [0] = defines.direction.east,
  [1] = defines.direction.southeast,
  [2] = defines.direction.south,
  [3] = defines.direction.southwest,
  [4] = defines.direction.west,
  [5] = defines.direction.northwest,
  [6] = defines.direction.north,
  [7] = defines.direction.northeast,
}

local function atan2_fn(dy, dx)
  if math.atan2 then
    return math.atan2(dy, dx)
  end
  return math.atan(dy, dx)
end

--- Euclidean distance between two {x, y} positions.
function movement.dist(a, b)
  local dx = (b.x or b[1]) - (a.x or a[1])
  local dy = (b.y or b[2]) - (a.y or a[2])
  return math.sqrt(dx * dx + dy * dy)
end

--- Shortest distance from a position to a BoundingBox (0 if inside).
function movement.dist_to_bbox(pos, bbox)
  local px = pos.x or pos[1]
  local py = pos.y or pos[2]
  local min_x = bbox.left_top.x or bbox.left_top[1]
  local min_y = bbox.left_top.y or bbox.left_top[2]
  local max_x = bbox.right_bottom.x or bbox.right_bottom[1]
  local max_y = bbox.right_bottom.y or bbox.right_bottom[2]

  local dx = 0
  if px < min_x then
    dx = min_x - px
  elseif px > max_x then
    dx = px - max_x
  end

  local dy = 0
  if py < min_y then
    dy = min_y - py
  elseif py > max_y then
    dy = py - max_y
  end

  return math.sqrt(dx * dx + dy * dy)
end

local function octant_index(from_pos, to_pos)
  local dx = (to_pos.x or to_pos[1]) - (from_pos.x or from_pos[1])
  local dy = (to_pos.y or to_pos[2]) - (from_pos.y or from_pos[2])
  local angle = atan2_fn(dy, dx)
  return math.floor((angle / (math.pi / 4)) + 0.5) % 8
end

--- Compute the closest 8-way defines.direction from from_pos to to_pos.
function movement.direction_to(from_pos, to_pos)
  return OCTANT_DIRS[octant_index(from_pos, to_pos)]
end

--- Clear active navigation state, pending path requests, and walking_state.
function movement.clear(bot)
  if not bot then
    return
  end
  if bot.nav and bot.nav.path_request_id ~= nil then
    storage.path_requests[bot.nav.path_request_id] = nil
  end
  if bot.path_request_id ~= nil then
    storage.path_requests[bot.path_request_id] = nil
    bot.path_request_id = nil
  end
  bot.nav = nil
  if bot.entity and bot.entity.valid then
    bot.entity.walking_state = { walking = false, direction = defines.direction.north }
  end
end

--- Issue an asynchronous surface.request_path for a bot.
function movement.request_path(bot, goal_pos, arrival_radius, repath_attempts, options)
  if not (bot and bot.entity and bot.entity.valid) then
    return nil
  end

  if bot.nav and bot.nav.path_request_id ~= nil then
    storage.path_requests[bot.nav.path_request_id] = nil
  end

  local radius = math.max(arrival_radius or 0.8, 0.5)
  if options and options.radius then
    radius = math.max(radius, options.radius)
  end
  local attempts = repath_attempts or 0
  local use_cache = (attempts == 0)
  if options and options.cache ~= nil then
    use_cache = options.cache
  end

  local collision_mask = bot.entity.prototype.collision_mask
  if not collision_mask then
    collision_mask = { layers = { player = true, train = true, is_object = true, water_tile = true, cliff = true } }
  end

  local goal_copy = { x = goal_pos.x or goal_pos[1], y = goal_pos.y or goal_pos[2] }
  local pos = bot.entity.position

  local req_id = bot.entity.surface.request_path({
    bounding_box = { { -0.35, -0.35 }, { 0.35, 0.35 } },
    collision_mask = collision_mask,
    entity_to_ignore = bot.entity,
    can_open_gates = true,
    force = bot.entity.force,
    start = { x = pos.x, y = pos.y },
    goal = goal_copy,
    radius = radius,
    pathfind_flags = {
      cache = use_cache,
      prefer_straight_paths = true,
      allow_destroy_friendly_entities = false,
    },
  })

  local prev_stuck = (bot.nav and bot.nav.stuck_ticks) or 0
  bot.nav = {
    goal = goal_copy,
    radius = arrival_radius or 0.8,
    waypoints = nil,
    waypoint_index = 1,
    path_request_id = req_id,
    path_requested_tick = game.tick,
    repath_attempts = attempts,
    stuck_ticks = prev_stuck,
    detour_ticks = 0,
    detour_dir = nil,
    last_check_pos = { x = pos.x, y = pos.y },
    last_check_tick = game.tick,
    failed = false,
    fail_reason = nil,
  }
  storage.path_requests[req_id] = bot.id
  return req_id
end

--- Handle defines.events.on_script_path_request_finished.
function movement.on_script_path_request_finished(event)
  local req_id = event.id
  local bot_id = storage.path_requests[req_id]
  storage.path_requests[req_id] = nil
  if not bot_id then
    return
  end

  local bot = storage.bots[bot_id]
  if not bot or bot.mode == "stopped" or not bot.nav or bot.nav.path_request_id ~= req_id then
    return
  end

  bot.nav.path_request_id = nil

  if event.try_again_later then
    if bot.nav.repath_attempts < MAX_REPATH_ATTEMPTS then
      movement.request_path(bot, bot.nav.goal, bot.nav.radius, bot.nav.repath_attempts + 1, { cache = false })
    else
      bot.nav.failed = true
      bot.nav.fail_reason = "path_busy"
    end
    return
  end

  if event.path and #event.path > 0 then
    local waypoints = {}
    for i, wp in ipairs(event.path) do
      waypoints[i] = { x = wp.position.x, y = wp.position.y }
    end
    bot.nav.waypoints = waypoints
    bot.nav.waypoint_index = 1
    bot.nav.stuck_ticks = 0
    return
  end

  if bot.nav.repath_attempts < 2 then
    movement.request_path(bot, bot.nav.goal, bot.nav.radius, bot.nav.repath_attempts + 1, {
      cache = false,
      radius = math.max(bot.nav.radius, 2.0),
    })
  else
    bot.nav.failed = true
    bot.nav.fail_reason = "no_path"
  end
end

--- Advance bot movement one tick toward goal_pos.
--- Returns status ("arrived" | "moving" | "waiting_path" | "in_vehicle" | "failed") and optional reason.
function movement.step(bot, goal_pos, arrival_radius)
  if not (bot and bot.entity and bot.entity.valid) then
    return "failed", "bot_invalid"
  end
  if bot.entity.vehicle ~= nil then
    return "in_vehicle", "bot_in_vehicle"
  end

  local radius = arrival_radius or 0.8
  local pos = bot.entity.position

  if movement.dist(pos, goal_pos) <= radius then
    movement.clear(bot)
    return "arrived"
  end

  if not bot.nav or movement.dist(bot.nav.goal, goal_pos) > 1.5 then
    movement.request_path(bot, goal_pos, radius, 0)
    return "waiting_path"
  end

  if bot.nav.failed then
    local reason = bot.nav.fail_reason or "no_path"
    movement.clear(bot)
    return "failed", reason
  end

  if bot.nav.path_request_id ~= nil then
    if game.tick - bot.nav.path_requested_tick > PATH_REQUEST_TIMEOUT then
      if bot.nav.repath_attempts < MAX_REPATH_ATTEMPTS then
        movement.request_path(bot, goal_pos, radius, bot.nav.repath_attempts + 1, { cache = false })
        return "waiting_path"
      end
      movement.clear(bot)
      return "failed", "path_timeout"
    end
    return "waiting_path"
  end

  if bot.nav.detour_ticks > 0 then
    bot.nav.detour_ticks = bot.nav.detour_ticks - 1
    bot.entity.walking_state = {
      walking = true,
      direction = bot.nav.detour_dir or defines.direction.north,
    }
    if bot.nav.detour_ticks == 0 then
      movement.request_path(bot, goal_pos, radius, bot.nav.repath_attempts, { cache = false })
    end
    return "moving"
  end

  local waypoints = bot.nav.waypoints
  while waypoints and bot.nav.waypoint_index <= #waypoints do
    local wp = waypoints[bot.nav.waypoint_index]
    if movement.dist(pos, wp) <= 0.45 then
      bot.nav.waypoint_index = bot.nav.waypoint_index + 1
    else
      break
    end
  end

  local next_target = (waypoints and waypoints[bot.nav.waypoint_index]) or goal_pos
  local dir = movement.direction_to(pos, next_target)
  bot.entity.walking_state = { walking = true, direction = dir }

  if game.tick - bot.nav.last_check_tick >= STUCK_CHECK_INTERVAL then
    if movement.dist(pos, bot.nav.last_check_pos) < STUCK_MIN_MOVE then
      bot.nav.stuck_ticks = bot.nav.stuck_ticks + STUCK_CHECK_INTERVAL
      if bot.nav.stuck_ticks >= STUCK_FAIL_TICKS then
        movement.clear(bot)
        return "failed", "stuck"
      end
      local base_idx = octant_index(pos, next_target)
      local offset = (bot.nav.repath_attempts % 2 == 0) and 2 or -2
      bot.nav.detour_dir = OCTANT_DIRS[(base_idx + offset) % 8]
      bot.nav.detour_ticks = 15
      bot.nav.repath_attempts = bot.nav.repath_attempts + 1
    else
      bot.nav.stuck_ticks = 0
    end
    bot.nav.last_check_pos = { x = pos.x, y = pos.y }
    bot.nav.last_check_tick = game.tick
  end

  return "moving"
end

return movement
