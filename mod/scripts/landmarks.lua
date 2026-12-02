-- Named persistent base landmarks and unified endpoint resolution for routing & tasks.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local vehicles = require("scripts.vehicles")
local factory = require("scripts.factory")

local landmarks = {}

local function dist(a, b)
  local dx = (a.x or a[1] or 0) - (b.x or b[1] or 0)
  local dy = (a.y or a[2] or 0) - (b.y or b[2] or 0)
  return math.sqrt(dx * dx + dy * dy)
end

local function serialize_landmark(entry, ref_pos)
  local out = {
    id = entry.id,
    name = entry.name,
    position = state.round_pos(entry.position),
    surface = entry.surface,
    force = entry.force,
    kind = entry.kind or "general",
    note = entry.note,
    created_by = entry.created_by,
    tick = entry.tick,
  }
  if ref_pos then
    out.distance = state.round2(dist(ref_pos, entry.position))
  end
  return out
end

local function resolve_explicit_coords(bot, p)
  if type(p) ~= "table" then
    return nil
  end
  if type(p.x) == "number" and type(p.y) == "number" then
    return { x = p.x, y = p.y }
  end
  if type(p.position) == "table" then
    local x = p.position.x or p.position[1]
    local y = p.position.y or p.position[2]
    if type(x) == "number" and type(y) == "number" then
      return { x = x, y = y }
    end
  end
  if type(p.anchor) == "string" and p.anchor ~= "" then
    return landmarks.resolve_point(bot, p.anchor)
  end
  return nil
end

--- Create or update a named landmark stored cleanly in storage.landmarks.
function landmarks.set(bot, params)
  state.ensure()
  local p = type(params) == "table" and params or {}
  local raw_name = p.landmark_name or p.landmark or p.name
  if type(raw_name) ~= "string" then
    return { ok = false, error = "missing_landmark_name" }
  end
  local trimmed = raw_name:match("^%s*(.-)%s*$")
  local norm_id = state.normalize_id(trimmed)
  if not norm_id then
    return { ok = false, error = "invalid_landmark_name" }
  end

  local surface_name = p.surface or (bot and bot.surface_name) or "nauvis"
  local surface = game.surfaces[surface_name]
  if not (surface and surface.valid) then
    return { ok = false, error = "invalid_surface", surface = tostring(surface_name) }
  end
  local force_name = p.force or (bot and bot.force_name) or "player"
  local force = game.forces[force_name]
  if not (force and force.valid) then
    return { ok = false, error = "invalid_force", force = tostring(force_name) }
  end

  local pos = resolve_explicit_coords(bot, p)
  if not pos and type(p.target) == "string" and p.target ~= "" then
    pos = landmarks.resolve_point(bot, p.target)
  end
  if not pos then
    if bot and bot.entity and bot.entity.valid then
      pos = { x = bot.entity.position.x, y = bot.entity.position.y }
    elseif type(p.issued_by) == "string" and p.issued_by ~= "" then
      local pl = vehicles.find_player(p.issued_by)
      if pl and pl.valid and pl.connected then
        local ppos = (pl.character and pl.character.valid) and pl.character.position or pl.position
        pos = { x = ppos.x, y = ppos.y }
      end
    end
  end
  if not pos then
    return { ok = false, error = "invalid_position" }
  end

  local existing = storage.landmarks[norm_id]
  if existing and existing.map_tag and existing.map_tag.valid and existing.source ~= "map_tag" then
    existing.map_tag.destroy()
  end

  local tag = nil
  local chunk_pos = { x = math.floor(pos.x / 32), y = math.floor(pos.y / 32) }
  if force.is_chunk_charted(surface, chunk_pos) then
    local ok_tag, created_tag = pcall(force.add_chart_tag, force, surface, {
      position = pos,
      text = "[LM] " .. trimmed,
    })
    if ok_tag and created_tag and created_tag.valid then
      tag = created_tag
    end
  end

  local entry = {
    id = norm_id,
    name = trimmed,
    position = { x = state.round2(pos.x), y = state.round2(pos.y) },
    surface = surface.name,
    force = force.name,
    kind = (type(p.kind) == "string" and p.kind ~= "") and p.kind or "general",
    note = (type(p.note) == "string" and p.note ~= "") and p.note:sub(1, 120) or nil,
    map_tag = tag,
    created_by = p.issued_by or (bot and bot.id) or nil,
    tick = game.tick,
  }
  storage.landmarks[norm_id] = entry

  return {
    ok = true,
    landmark = serialize_landmark(entry, (bot and bot.entity and bot.entity.valid) and bot.entity.position or nil),
    tick = game.tick,
  }
end

--- Return sorted list of persistent landmarks.
function landmarks.list(params)
  state.ensure()
  local p = type(params) == "table" and params or {}
  local ref_pos = nil
  if p.bot_id or p.name then
    local bid = state.normalize_id(p.bot_id or p.name)
    local b = bid and storage.bots[bid]
    if b and b.entity and b.entity.valid then
      ref_pos = b.entity.position
    end
  end

  local out = {}
  for _, lid in ipairs(state.sorted_keys(storage.landmarks)) do
    local entry = storage.landmarks[lid]
    if entry then
      out[#out + 1] = serialize_landmark(entry, ref_pos)
    end
  end
  return {
    ok = true,
    landmarks = out,
    count = #out,
    tick = game.tick,
  }
end

--- Remove a named landmark and destroy its chart tag if any.
function landmarks.delete(params)
  state.ensure()
  local p = type(params) == "table" and params or {}
  local raw = p.landmark_name or p.landmark or p.name or p.id
  local lid = state.normalize_id(raw)
  if not lid then
    return { ok = false, error = "missing_landmark_name" }
  end
  local entry = storage.landmarks[lid]
  if not entry then
    return { ok = false, error = "landmark_not_found", id = lid }
  end
  if entry.map_tag and entry.map_tag.valid and entry.source ~= "map_tag" then
    entry.map_tag.destroy()
  end
  storage.landmarks[lid] = nil
  return {
    ok = true,
    deleted = lid,
    tick = game.tick,
  }
end

--- Unified endpoint resolver supporting coords tables, player/bot anchors, saved landmarks, or nearest entities/resources.
function landmarks.resolve_point(bot, spec)
  state.ensure()
  if type(spec) == "table" then
    local x = spec.x or spec[1]
    local y = spec.y or spec[2]
    if type(x) == "number" and type(y) == "number" then
      return { x = x, y = y }, nil
    end
    if type(spec.landmark) == "string" and spec.landmark ~= "" then
      return landmarks.resolve_point(bot, "landmark:" .. spec.landmark)
    end
    return nil, "invalid_point"
  end

  if type(spec) ~= "string" then
    return nil, "invalid_point"
  end

  local raw = spec:match("^%s*(.-)%s*$")
  if raw == "" then
    return nil, "invalid_point"
  end
  local low = string.lower(raw)

  if low == "near_bot" or low == "bot" then
    if bot and bot.entity and bot.entity.valid then
      return { x = bot.entity.position.x, y = bot.entity.position.y }, nil
    end
    return nil, "bot_invalid"
  end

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
      return { x = lp.position.x, y = lp.position.y }, nil
    end
    return nil, "ping_not_found"
  end

  local gx, gy = raw:match("^%[gps=%s*(-?%d+%.?%d*)%s*,%s*(-?%d+%.?%d*)")
  if gx and gy then
    return { x = tonumber(gx), y = tonumber(gy) }, nil
  end

  if low == "near_player" or low:sub(1, 12) == "near_player:" then
    local pname = (low:sub(1, 12) == "near_player:") and raw:sub(13) or nil
    local pl = vehicles.find_player(pname)
    if pl and pl.valid and pl.connected then
      local ppos = (pl.character and pl.character.valid) and pl.character.position or pl.position
      return { x = ppos.x, y = ppos.y }, nil
    end
    return nil, "player_not_found"
  end

  local lm_name = nil
  if low:sub(1, 9) == "landmark:" then
    lm_name = raw:sub(10)
  else
    lm_name = raw
  end
  local norm_lm = state.normalize_id(lm_name)
  if norm_lm and storage.landmarks[norm_lm] then
    local entry = storage.landmarks[norm_lm]
    if not (bot and bot.surface_name) or entry.surface == bot.surface_name then
      return { x = entry.position.x, y = entry.position.y }, nil
    end
  end
  if low:sub(1, 9) == "landmark:" then
    return nil, "landmark_not_found"
  end

  if low:sub(1, 8) == "nearest:" then
    local target = raw:sub(9):match("^%s*(.-)%s*$")
    local target_low = string.lower(target)
    local surface = (bot and bot.entity and bot.entity.valid) and bot.entity.surface or game.surfaces["nauvis"]
    local force = (bot and bot.entity and bot.entity.valid) and bot.entity.force or game.forces["player"]
    local ref = (bot and bot.entity and bot.entity.valid) and bot.entity.position or { x = 0, y = 0 }
    if not (surface and surface.valid) then
      return nil, "invalid_surface"
    end

    if target_low == "water" then
      local w = factory.find_nearest_water(surface, ref)
      if w and w.position then
        return { x = w.position.x, y = w.position.y }, nil
      end
      return nil, "water_not_found"
    end

    local res = factory.find_nearest_resource(surface, ref, target)
    if res and res.position then
      return { x = res.position.x, y = res.position.y }, nil
    end

    local ents = surface.find_entities_filtered({
      position = ref,
      radius = 96,
      name = target,
      force = force,
    })
    local best = nil
    local best_d2 = math.huge
    for _, ent in ipairs(ents) do
      if ent.valid then
        local dx = ent.position.x - ref.x
        local dy = ent.position.y - ref.y
        local d2 = dx * dx + dy * dy
        if d2 < best_d2 then
          best = ent
          best_d2 = d2
        end
      end
    end
    if best then
      return { x = best.position.x, y = best.position.y }, nil
    end
    return nil, "target_not_found"
  end

  return nil, "point_not_resolved"
end

-- Factorio Map Chart Tag Synchronization -------------------------------------

local function is_internal_tag_text(raw_text)
  if type(raw_text) ~= "string" then
    return true
  end
  local trimmed = raw_text:match("^%s*(.-)%s*$")
  if trimmed == "" then
    return true
  end
  local low = string.lower(trimmed)
  if low:sub(1, 4) == "[lm]" or low:sub(1, 8) == "[corpse]" then
    return true
  end
  for _, bot_id in ipairs(storage.bot_order or {}) do
    local prefix = bot_id .. ":"
    if low:sub(1, #prefix) == prefix then
      return true
    end
  end
  return false
end

local function parse_player_tag(raw_text)
  local trimmed = tostring(raw_text or ""):match("^%s*(.-)%s*$")
  local low = string.lower(trimmed)
  local kind = nil
  local name = trimmed

  for _, pref in ipairs({ "def:", "defense:", "vakt:", "guard:" }) do
    if low:sub(1, #pref) == pref then
      kind = "defense"
      local rest = trimmed:sub(#pref + 1):match("^%s*(.-)%s*$")
      if rest ~= "" then
        name = rest
      end
      break
    end
  end

  if kind == nil then
    local nlow = string.lower(name)
    if nlow:find("gate", 1, true) or nlow:find("wall", 1, true) or nlow:find("def", 1, true)
      or nlow:find("turret", 1, true) or nlow:find("vakt", 1, true) or nlow:find("mur", 1, true)
      or nlow:find("försvar", 1, true) or nlow:find("port", 1, true)
    then
      kind = "defense"
    elseif nlow:find("mine", 1, true) or nlow:find("ore", 1, true) or nlow:find("gruva", 1, true)
      or nlow:find("malm", 1, true) or nlow:find("outpost", 1, true) or nlow:find("utpost", 1, true)
    then
      kind = "mine"
    elseif nlow:find("smelt", 1, true) or nlow:find("ugn", 1, true) or nlow:find("smält", 1, true) then
      kind = "smelter"
    elseif nlow:find("armory", 1, true) or nlow:find("vapen", 1, true) or nlow:find("ammo", 1, true) then
      kind = "armory"
    else
      kind = "general"
    end
  end

  return name, kind
end

--- Handle defines.events.on_chart_tag_added: register player map tags as landmarks.
function landmarks.on_chart_tag_added(event)
  state.ensure()
  local tag = event and event.tag
  if not (tag and tag.valid) then
    return false
  end
  local force = event.force or tag.force
  if not (force and force.valid and force.name == "player") then
    return false
  end
  if is_internal_tag_text(tag.text) then
    return false
  end

  local surf = tag.surface
  if not (surf and surf.valid) then
    return false
  end

  local name, kind = parse_player_tag(tag.text)
  local norm_id = state.normalize_id(name)
  if not norm_id then
    return false
  end

  local creator = nil
  if tag.last_user and tag.last_user.valid then
    creator = tag.last_user.name
  elseif event.player_index then
    local pl = game.get_player(event.player_index)
    if pl and pl.valid then
      creator = pl.name
    end
  end

  storage.landmarks[norm_id] = {
    id = norm_id,
    name = name,
    position = state.round_pos(tag.position),
    surface = surf.name,
    force = force.name,
    kind = kind,
    note = nil,
    source = "map_tag",
    tag_number = tag.tag_number,
    map_tag = tag,
    created_by = creator,
    tick = event.tick or game.tick,
  }
  return true
end

--- Handle defines.events.on_chart_tag_modified: rename or update mapped landmark.
function landmarks.on_chart_tag_modified(event)
  state.ensure()
  local tag = event and event.tag
  local tag_num = (tag and tag.valid) and tag.tag_number or nil
  local old_norm = (type(event and event.old_text) == "string")
    and state.normalize_id(select(1, parse_player_tag(event.old_text)))
    or nil

  for lid, entry in pairs(storage.landmarks) do
    if entry and entry.source == "map_tag" then
      if (tag_num ~= nil and entry.tag_number == tag_num) or (old_norm ~= nil and lid == old_norm) then
        storage.landmarks[lid] = nil
      end
    end
  end

  if tag and tag.valid then
    landmarks.on_chart_tag_added(event)
  end
end

--- Handle defines.events.on_chart_tag_removed: clean up landmark tied to removed tag.
function landmarks.on_chart_tag_removed(event)
  state.ensure()
  local tag = event and event.tag
  if not tag then
    return
  end
  local tag_num = tag.valid and tag.tag_number or nil
  local text_norm = tag.valid and state.normalize_id(select(1, parse_player_tag(tag.text))) or nil

  for lid, entry in pairs(storage.landmarks) do
    if entry and entry.source == "map_tag" then
      if (tag_num ~= nil and entry.tag_number == tag_num) or (text_norm ~= nil and lid == text_norm) then
        storage.landmarks[lid] = nil
      end
    end
  end
end

--- Scan player-force chart tags across surfaces and sync them into storage.landmarks.
function landmarks.sync_map_tags(params)
  state.ensure()
  local p = type(params) == "table" and params or {}
  local force = game.forces[p.force or "player"]
  if not (force and force.valid) then
    return { ok = false, error = "invalid_force" }
  end

  local synced = 0
  for _, surface in pairs(game.surfaces) do
    if surface and surface.valid and (not p.surface or surface.name == p.surface) then
      local tags = force.find_chart_tags(surface)
      for _, tag in ipairs(tags) do
        if tag and tag.valid and landmarks.on_chart_tag_added({ tag = tag, force = force, tick = game.tick }) then
          synced = synced + 1
        end
      end
    end
  end

  return {
    ok = true,
    synced = synced,
    tick = game.tick,
  }
end

return landmarks
