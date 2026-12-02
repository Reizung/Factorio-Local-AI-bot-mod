-- Multiplayer-safe chat filtering, addressing, and output helpers.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")

local chat = {}

local function escape_pattern(str)
  return (str:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

local function has_at_mention(padded_lower, token)
  local escaped = escape_pattern(token)
  return padded_lower:find("[%s%p]@" .. escaped .. "[%s%p]") ~= nil
end

local function has_word_token(lower_msg, padded_lower, token)
  local escaped = escape_pattern(token)
  if lower_msg:find("^" .. escaped .. "[:,%s]") or lower_msg == token then
    return true
  end
  if padded_lower:find("[%s%p]" .. escaped .. "[%s%p]") then
    return true
  end
  return false
end

--- Detect which bot IDs (sorted) are addressed by a chat message.
function chat.detect_addressed_bots(message)
  local matched = {}
  if type(message) ~= "string" or message == "" then
    return matched
  end

  local lower_msg = string.lower(message)
  local padded = " " .. lower_msg .. " "

  if padded:find("[%s%p]@all[%s%p]") or padded:find("[%s%p]@alla[%s%p]") then
    for _, bot_id in ipairs(storage.bot_order) do
      matched[#matched + 1] = bot_id
    end
    return matched
  end

  local at_matched = {}
  for _, bot_id in ipairs(storage.bot_order) do
    if has_at_mention(padded, bot_id) then
      at_matched[#at_matched + 1] = bot_id
    end
  end
  if #at_matched > 0 then
    return at_matched
  end

  for _, bot_id in ipairs(storage.bot_order) do
    if has_word_token(lower_msg, padded, bot_id) then
      matched[#matched + 1] = bot_id
    end
  end
  return matched
end

--- Record a player chat entry in storage.chat_queue with addressing metadata.
function chat.record_message(tick, player_index, player_name, position, message)
  local id = storage.next_chat_id
  storage.next_chat_id = id + 1

  local entry = {
    id = id,
    tick = tick,
    player_index = player_index,
    player_name = player_name,
    position = position,
    message = message or "",
    addressed_bots = chat.detect_addressed_bots(message),
  }

  storage.chat_queue[#storage.chat_queue + 1] = entry
  while #storage.chat_queue > state.MAX_CHAT_QUEUE do
    table.remove(storage.chat_queue, 1)
  end
  return entry
end

--- Handle defines.events.on_console_chat.
function chat.on_console_chat(event)
  if event.player_index == nil then
    -- Filter out server/console/bot game.print output.
    return
  end

  local player = game.get_player(event.player_index)
  if not (player and player.valid) then
    return
  end

  local pos = nil
  if player.connected then
    if player.character and player.character.valid then
      pos = state.round_pos(player.character.position)
    else
      pos = state.round_pos(player.position)
    end
  end

  chat.record_message(event.tick, event.player_index, player.name, pos, event.message or "")
end

--- Admin/RCON test hook to simulate a player chat message deterministically.
function chat.simulate_player_chat(params)
  if type(params) ~= "table" then
    return { ok = false, error = "invalid_params" }
  end
  if type(params.player_name) ~= "string" then
    return { ok = false, error = "missing_player_name" }
  end
  local pname = params.player_name:match("^%s*(.-)%s*$")
  if pname == "" then
    return { ok = false, error = "missing_player_name" }
  end
  if type(params.message) ~= "string" or params.message == "" then
    return { ok = false, error = "missing_message" }
  end

  local pindex = tonumber(params.player_index) or 1
  local pos = nil
  if type(params.position) == "table" then
    pos = state.round_pos(params.position)
  end

  local entry = chat.record_message(game.tick, pindex, pname, pos, params.message)
  return {
    ok = true,
    entry = entry,
    tick = game.tick,
  }
end

--- Post a chat message attributed to a named bot.
function chat.say(bot_id, message)
  local norm_id = state.normalize_id(bot_id)
  if not norm_id then
    return { ok = false, error = "invalid_bot_id" }
  end
  local bot = storage.bots[norm_id]
  if not bot then
    return { ok = false, error = "bot_not_found", bot_id = norm_id }
  end
  if type(message) ~= "string" then
    return { ok = false, error = "invalid_message" }
  end
  local trimmed = message:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return { ok = false, error = "empty_message" }
  end

  game.print(string.format("[%s]: %s", bot.name, trimmed))
  return {
    ok = true,
    bot_id = norm_id,
    tick = game.tick,
  }
end

--- Return chat entries with id > since_id (optionally filtered to a bot_id).
function chat.poll(since_id, bot_id, addressed_only)
  local min_id = tonumber(since_id) or 0
  local norm_id = nil
  if bot_id ~= nil and bot_id ~= "" then
    norm_id = state.normalize_id(bot_id)
  end

  local messages = {}
  local latest_id = storage.next_chat_id - 1

  for _, entry in ipairs(storage.chat_queue) do
    if entry.id > min_id then
      local include = true
      if norm_id and addressed_only then
        include = false
        for _, addr_id in ipairs(entry.addressed_bots or {}) do
          if addr_id == norm_id then
            include = true
            break
          end
        end
      end
      if include then
        messages[#messages + 1] = entry
      end
    end
  end

  return {
    ok = true,
    tick = game.tick,
    latest_id = latest_id,
    messages = messages,
  }
end

return chat
