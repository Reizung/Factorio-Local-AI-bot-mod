-- Multiplayer-safe storage initialization and deterministic pure helpers.
-- Strictly NO mutable file-local state in this module.

local state = {}

state.SCHEMA_VERSION = 1
state.MAX_CHAT_QUEUE = 100
state.VALID_MODES = {
  autonomous = true,
  manual = true,
  stopped = true,
}

--- Initialize storage from scratch on new save/scenario.
function state.init()
  storage.schema_version = state.SCHEMA_VERSION
  storage.next_chat_id = 1
  storage.next_task_id = 1
  storage.next_request_id = 1
  storage.bots = {}
  storage.bot_order = {}
  storage.path_requests = {}
  storage.chat_queue = {}
  storage.object_registrations = {}
  storage.logistics_requests = {}
  storage.zone_reservations = {}
  storage.hud_players = {}
  storage.landmarks = {}
  storage.destroyed_entities = {}
  storage.next_destroyed_id = 1
  storage.player_pings = {}
  storage.last_ping = nil
end

--- Lazily ensure all expected storage keys exist (safe on config change or runtime calls).
--- Never call this from script.on_load.
function state.ensure()
  if storage.schema_version == nil then
    storage.schema_version = state.SCHEMA_VERSION
  end
  if storage.next_chat_id == nil then
    storage.next_chat_id = 1
  end
  if storage.next_task_id == nil then
    storage.next_task_id = 1
  end
  if storage.next_request_id == nil then
    storage.next_request_id = 1
  end
  if storage.bots == nil then
    storage.bots = {}
  end
  if storage.bot_order == nil then
    storage.bot_order = {}
  end
  if storage.path_requests == nil then
    storage.path_requests = {}
  end
  if storage.chat_queue == nil then
    storage.chat_queue = {}
  end
  if storage.object_registrations == nil then
    storage.object_registrations = {}
  end
  if storage.logistics_requests == nil then
    storage.logistics_requests = {}
  end
  if storage.zone_reservations == nil then
    storage.zone_reservations = {}
  end
  if storage.hud_players == nil then
    storage.hud_players = {}
  end
  if storage.landmarks == nil then
    storage.landmarks = {}
  end
  if storage.destroyed_entities == nil then
    storage.destroyed_entities = {}
  end
  if storage.next_destroyed_id == nil then
    storage.next_destroyed_id = 1
  end
  if storage.player_pings == nil then
    storage.player_pings = {}
  end
end

--- Look up the freshest recent map ping for a player index/name or latest ping globally.
function state.get_latest_ping(player_ref, surface_name, max_age_ticks)
  if type(storage.player_pings) ~= "table" then
    return nil
  end
  local limit = tonumber(max_age_ticks) or 18000
  local entry = nil

  if type(player_ref) == "number" then
    entry = storage.player_pings[player_ref]
  elseif type(player_ref) == "string" and player_ref ~= "" then
    local target = state.normalize_id(player_ref)
    if target then
      local best_tick = -1
      for _, p_entry in pairs(storage.player_pings) do
        if type(p_entry) == "table" and state.normalize_id(p_entry.player_name) == target then
          if (p_entry.tick or 0) >= best_tick then
            best_tick = p_entry.tick or 0
            entry = p_entry
          end
        end
      end
    end
  end

  if entry == nil and (player_ref == nil or player_ref == "") then
    entry = storage.last_ping
  end

  if type(entry) ~= "table" or type(entry.position) ~= "table" then
    return nil
  end
  if surface_name and entry.surface and entry.surface ~= surface_name then
    return nil
  end
  local age = game.tick - (entry.tick or 0)
  if age < 0 or age > limit then
    return nil
  end
  return {
    position = { x = entry.position.x, y = entry.position.y },
    surface = entry.surface,
    tick = entry.tick,
    player_index = entry.player_index,
    player_name = entry.player_name,
  }
end

--- Trim whitespace and lowercase a bot identifier. Returns nil if empty/invalid.
function state.normalize_id(name)
  if type(name) ~= "string" then
    return nil
  end
  local trimmed = name:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return nil
  end
  return string.lower(trimmed)
end

--- Return a deterministically sorted array of string keys from a table.
function state.sorted_keys(tbl)
  local keys = {}
  if type(tbl) ~= "table" then
    return keys
  end
  for k, _ in pairs(tbl) do
    keys[#keys + 1] = tostring(k)
  end
  table.sort(keys)
  return keys
end

--- Rebuild storage.bot_order sorted deterministically by bot_id.
function state.rebuild_bot_order()
  local order = {}
  for bot_id, _ in pairs(storage.bots) do
    order[#order + 1] = bot_id
  end
  table.sort(order)
  storage.bot_order = order
end

--- Round a number to 2 decimal places for compact deterministic JSON.
function state.round2(n)
  if type(n) ~= "number" then
    return 0
  end
  return math.floor(n * 100 + 0.5) / 100
end

--- Serialize a position table with 2-decimal rounding.
function state.round_pos(pos)
  if type(pos) ~= "table" then
    return nil
  end
  return {
    x = state.round2(pos.x or pos[1] or 0),
    y = state.round2(pos.y or pos[2] or 0),
  }
end

--- Serialize an entity's main inventory into a sorted array of {name, count}.
function state.serialize_inventory(entity)
  local result = {}
  if not (entity and entity.valid) then
    return result
  end
  local inv = entity.get_main_inventory()
  if not (inv and inv.valid) then
    return result
  end
  local contents = inv.get_contents()
  local counts = {}
  for _, stack in ipairs(contents) do
    local item_name = stack.name
    local count = stack.count or 0
    if item_name and count > 0 then
      counts[item_name] = (counts[item_name] or 0) + count
    end
  end
  for _, item_name in ipairs(state.sorted_keys(counts)) do
    result[#result + 1] = {
      name = item_name,
      count = counts[item_name],
    }
  end
  return result
end

return state
