-- Vehicle lookup, seat resolution, boarding, and safe exit helpers.
-- Strictly NO mutable file-local state in this module.

local movement = require("scripts.movement")

local vehicles = {}

local VEHICLE_TYPES = { "car", "locomotive", "spider-vehicle" }
local ENTER_RANGE = 2.8

--- Check whether a vehicle prototype type supports a passenger seat.
function vehicles.has_passenger_seat(vehicle)
  if not (vehicle and vehicle.valid) then
    return false
  end
  return vehicle.type == "car" or vehicle.type == "spider-vehicle"
end

--- Deterministically find a player by numeric player_index or case-insensitive name.
function vehicles.find_player(player_name_or_index)
  if type(player_name_or_index) == "number" then
    local p = game.get_player(player_name_or_index)
    if p and p.valid then
      return p
    end
    return nil
  end

  if type(player_name_or_index) ~= "string" then
    return nil
  end
  local needle = string.lower(player_name_or_index:match("^%s*(.-)%s*$"))
  if needle == "" then
    return nil
  end

  local players = {}
  for _, p in pairs(game.players) do
    if p and p.valid then
      players[#players + 1] = p
    end
  end
  table.sort(players, function(a, b)
    return a.index < b.index
  end)

  for _, p in ipairs(players) do
    if string.lower(p.name) == needle then
      return p
    end
  end
  return nil
end

--- Resolve target vehicle entity from unit number, player name, or nearest vehicle.
--- Returns (vehicle, targeted_player_or_nil) or (nil, error_code).
function vehicles.find_target(bot, params)
  if not (bot and bot.entity and bot.entity.valid) then
    return nil, "bot_invalid"
  end
  local surface = bot.entity.surface
  local p = type(params) == "table" and params or {}

  local unit_num = tonumber(p.vehicle_unit_number)
  if unit_num == nil and type(p.target) == "number" then
    unit_num = p.target
  elseif unit_num == nil and type(p.target) == "string" and p.target:match("^%d+$") then
    unit_num = tonumber(p.target)
  end

  if unit_num ~= nil then
    local found = surface.find_entities_filtered({ type = VEHICLE_TYPES })
    for _, v in ipairs(found) do
      if v.valid and v.unit_number == unit_num then
        return v, nil
      end
    end
    return nil, "vehicle_not_found"
  end

  local player_ref = (type(p.player_name) == "string" and p.player_name ~= "") and p.player_name or p.player_index
  if player_ref == nil and type(p.target) == "string" and p.target ~= "" and string.lower(p.target) ~= "nearest" then
    player_ref = p.target
  end

  if player_ref ~= nil then
    local player = vehicles.find_player(player_ref)
    if not (player and player.valid and player.connected) then
      return nil, "player_not_found"
    end
    if player.surface.name ~= surface.name then
      return nil, "different_surface"
    end
    if not (player.vehicle and player.vehicle.valid) then
      return nil, "player_not_in_vehicle"
    end
    return player.vehicle, player
  end

  local candidates = surface.find_entities_filtered({
    position = bot.entity.position,
    radius = 64,
    type = VEHICLE_TYPES,
  })

  local best = nil
  local best_d2 = math.huge
  for _, v in ipairs(candidates) do
    if v.valid and (v.force == bot.entity.force or v.force.name == "neutral") then
      local dx = v.position.x - bot.entity.position.x
      local dy = v.position.y - bot.entity.position.y
      local d2 = dx * dx + dy * dy
      if d2 < best_d2 or (d2 == best_d2 and best and v.unit_number < best.unit_number) then
        best = v
        best_d2 = d2
      end
    end
  end

  if not best then
    return nil, "vehicle_not_found"
  end
  return best, nil
end

--- Validate and choose seat ("driver" or "passenger") for bot_entity on vehicle.
function vehicles.resolve_seat(bot_entity, vehicle, requested_seat, targeted_player)
  if not (bot_entity and bot_entity.valid) then
    return nil, "bot_invalid"
  end
  if not (vehicle and vehicle.valid) then
    return nil, "vehicle_invalid"
  end

  local req = requested_seat or "auto"
  if type(req) == "string" then
    req = string.lower(req)
  end
  if req ~= "auto" and req ~= "passenger" and req ~= "driver" then
    return nil, "invalid_seat"
  end

  local has_pass = vehicles.has_passenger_seat(vehicle)

  if req == "passenger" then
    if not has_pass then
      return nil, "vehicle_has_no_passenger_seat"
    end
    local existing = vehicle.get_passenger()
    if existing ~= nil and existing ~= bot_entity then
      return nil, "seat_occupied"
    end
    return "passenger"
  end

  if req == "driver" then
    local existing = vehicle.get_driver()
    if existing ~= nil and existing ~= bot_entity then
      return nil, "seat_occupied"
    end
    return "driver"
  end

  -- req == "auto"
  local driver = vehicle.get_driver()
  if driver ~= nil and driver ~= bot_entity then
    if not has_pass then
      return nil, "vehicle_has_no_passenger_seat"
    end
    local passenger = vehicle.get_passenger()
    if passenger ~= nil and passenger ~= bot_entity then
      return nil, "seat_occupied"
    end
    return "passenger"
  end

  if targeted_player and has_pass then
    local passenger = vehicle.get_passenger()
    if passenger == nil or passenger == bot_entity then
      return "passenger"
    end
  end

  return "driver"
end

--- Return true if bot_entity is within boarding distance of vehicle's bounding box.
function vehicles.is_in_enter_range(bot_entity, vehicle)
  if not (bot_entity and bot_entity.valid and vehicle and vehicle.valid) then
    return false
  end
  return movement.dist_to_bbox(bot_entity.position, vehicle.bounding_box) <= ENTER_RANGE
end

--- Exit any current vehicle safely and verify bot lands on valid walkable ground.
function vehicles.exit_now(bot)
  if not (bot and bot.entity and bot.entity.valid) then
    return false, "bot_invalid"
  end
  local v = bot.entity.vehicle
  if not (v and v.valid) then
    return true, { already_outside = true }
  end

  local surface = bot.entity.surface
  local vpos = { x = v.position.x, y = v.position.y }

  local driver = v.get_driver()
  if driver and driver == bot.entity then
    v.set_driver(nil)
  elseif vehicles.has_passenger_seat(v) then
    local passenger = v.get_passenger()
    if passenger and passenger == bot.entity then
      v.set_passenger(nil)
    end
  end

  if not bot.entity.valid then
    return false, "bot_invalid"
  end
  if bot.entity.vehicle ~= nil then
    return false, "exit_failed"
  end

  local pos = bot.entity.position
  local tile = surface.get_tile(math.floor(pos.x), math.floor(pos.y))
  if tile and tile.valid and (tile.collides_with("player") or tile.collides_with("water_tile") or tile.collides_with("out_of_map")) then
    local safe_pos = surface.find_non_colliding_position("character", vpos, 16, 0.5)
    if safe_pos then
      bot.entity.teleport(safe_pos)
    else
      return false, "no_valid_exit_ground"
    end
  end

  return true, { exited = true }
end

--- Board vehicle in the specified seat ("driver" or "passenger").
function vehicles.board_now(bot, vehicle, seat)
  if not (bot and bot.entity and bot.entity.valid) then
    return false, "bot_invalid"
  end
  if not (vehicle and vehicle.valid) then
    return false, "vehicle_invalid"
  end

  if bot.entity.vehicle and bot.entity.vehicle.valid and bot.entity.vehicle ~= vehicle then
    local ok_exit, exit_err = vehicles.exit_now(bot)
    if not ok_exit then
      return false, exit_err
    end
  end

  if seat == "passenger" then
    if not vehicles.has_passenger_seat(vehicle) then
      return false, "vehicle_has_no_passenger_seat"
    end
    local existing = vehicle.get_passenger()
    if existing ~= nil and existing ~= bot.entity then
      return false, "seat_occupied"
    end
    vehicle.set_passenger(bot.entity)
  elseif seat == "driver" then
    local existing = vehicle.get_driver()
    if existing ~= nil and existing ~= bot.entity then
      return false, "seat_occupied"
    end
    vehicle.set_driver(bot.entity)
  else
    return false, "invalid_seat"
  end

  if bot.entity.valid and bot.entity.vehicle == vehicle then
    return true
  end
  return false, "board_failed"
end

return vehicles
