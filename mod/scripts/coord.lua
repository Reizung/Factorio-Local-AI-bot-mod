-- Multi-bot coordination: shared logistics requests, delivery fulfillment,
-- zone reservations, and team status overview.
-- Strictly NO mutable file-local state in this module; all state lives in `storage`.

local state = require("scripts.state")
local movement = require("scripts.movement")
local supply = require("scripts.supply")

local coord = {}

local PRIORITY_RANK = {
  high = 1,
  normal = 2,
  low = 3,
}

local DEFAULT_ZONE_TTL = 3600
local MAX_HISTORY_REQUESTS = 50

local function serialize_request(req)
  return {
    id = req.id,
    requester_bot_id = req.requester_bot_id,
    item = req.item,
    count = req.count,
    delivered = req.delivered or 0,
    remaining = math.max(0, req.count - (req.delivered or 0)),
    priority = req.priority,
    status = req.status,
    claimed_by = req.claimed_by,
    target_chest_unit = req.target_chest_unit,
    note = req.note,
    created_tick = req.created_tick,
    updated_tick = req.updated_tick,
  }
end

local function serialize_reservation(res)
  return {
    bot_id = res.bot_id,
    kind = res.kind,
    center = state.round_pos(res.center),
    radius = res.radius,
    label = res.label,
    expires_tick = res.expires_tick,
  }
end

local function is_bot_active(bot_id)
  if not bot_id then
    return false
  end
  local b = storage.bots[bot_id]
  return b ~= nil and b.mode ~= "stopped" and b.entity ~= nil and b.entity.valid
end

--- Clean stale claims, expired reservations, and trim old completed/cancelled requests.
function coord.prune_stale()
  state.ensure()

  -- Prune expired or stopped-bot zone reservations
  for _, bid in ipairs(state.sorted_keys(storage.zone_reservations)) do
    local res = storage.zone_reservations[bid]
    if not res or not is_bot_active(res.bot_id) or (res.expires_tick or 0) <= game.tick then
      storage.zone_reservations[bid] = nil
    end
  end

  -- Re-open stale claims & trim finished history deterministically
  local finished_count = 0
  for _, req in ipairs(storage.logistics_requests) do
    if req.status == "claimed" and not is_bot_active(req.claimed_by) then
      req.status = "open"
      req.claimed_by = nil
      req.updated_tick = game.tick
    end
    if req.status == "open" or req.status == "claimed" then
      local rq = storage.bots[req.requester_bot_id]
      if not (rq and rq.entity and rq.entity.valid) and req.target_chest_unit == nil then
        req.status = "cancelled"
        req.claimed_by = nil
        req.updated_tick = game.tick
      end
    end
    if req.status == "completed" or req.status == "cancelled" then
      finished_count = finished_count + 1
    end
  end

  if finished_count > MAX_HISTORY_REQUESTS then
    local to_drop = finished_count - MAX_HISTORY_REQUESTS
    local kept = {}
    for _, req in ipairs(storage.logistics_requests) do
      if (req.status == "completed" or req.status == "cancelled") and to_drop > 0 then
        to_drop = to_drop - 1
      else
        kept[#kept + 1] = req
      end
    end
    storage.logistics_requests = kept
  end
end

--- Release zone reservations and any claimed logistics requests held by bot_id.
function coord.release_bot_claims(bot_id)
  state.ensure()
  if not bot_id then
    return
  end
  storage.zone_reservations[bot_id] = nil
  for _, req in ipairs(storage.logistics_requests) do
    if req.status == "claimed" and req.claimed_by == bot_id then
      req.status = "open"
      req.claimed_by = nil
      req.updated_tick = game.tick
    end
  end
end

--- Create or deduplicate an open logistics request for bot.
function coord.create_request(bot, params)
  state.ensure()
  coord.prune_stale()

  if not (bot and bot.entity and bot.entity.valid) then
    return { ok = false, error = "bot_invalid", bot_id = bot and bot.id or nil }
  end
  local p = type(params) == "table" and params or {}
  local item = p.item or p.item_name
  if type(item) ~= "string" or item == "" then
    return { ok = false, error = "missing_item_name" }
  end
  item = item:match("^%s*(.-)%s*$")
  if not prototypes.item[item] then
    return { ok = false, error = "unknown_item", item = item }
  end

  local count = math.floor(tonumber(p.count) or 1)
  if count < 1 then
    return { ok = false, error = "invalid_count" }
  end

  local prio = string.lower(tostring(p.priority or "normal"):match("^%s*(.-)%s*$"))
  if not PRIORITY_RANK[prio] then
    return { ok = false, error = "invalid_priority", priority = prio }
  end

  local chest_unit = tonumber(p.target_chest_unit)
  local note = (type(p.note) == "string" and p.note ~= "") and p.note:sub(1, 120) or nil

  for _, existing in ipairs(storage.logistics_requests) do
    if existing.requester_bot_id == bot.id and existing.item == item
      and (existing.status == "open" or existing.status == "claimed")
    then
      existing.count = math.max(existing.count, count)
      if PRIORITY_RANK[prio] < PRIORITY_RANK[existing.priority] then
        existing.priority = prio
      end
      if chest_unit then
        existing.target_chest_unit = chest_unit
      end
      if note then
        existing.note = note
      end
      existing.updated_tick = game.tick
      return {
        ok = true,
        deduplicated = true,
        request = serialize_request(existing),
        tick = game.tick,
      }
    end
  end

  local req_id = storage.next_request_id
  storage.next_request_id = req_id + 1
  local req = {
    id = req_id,
    requester_bot_id = bot.id,
    item = item,
    count = count,
    delivered = 0,
    priority = prio,
    status = "open",
    claimed_by = nil,
    target_chest_unit = chest_unit,
    note = note,
    created_tick = game.tick,
    updated_tick = game.tick,
  }
  storage.logistics_requests[#storage.logistics_requests + 1] = req

  return {
    ok = true,
    deduplicated = false,
    request = serialize_request(req),
    tick = game.tick,
  }
end

--- Automatically create high-priority teammate requests when another valid bot exists.
function coord.auto_request_missing(bot, missing_items, note)
  if not (bot and type(missing_items) == "table") then
    return {}
  end
  local has_teammate = false
  for _, other_id in ipairs(storage.bot_order) do
    if other_id ~= bot.id then
      local ob = storage.bots[other_id]
      if ob and ob.entity and ob.entity.valid then
        has_teammate = true
        break
      end
    end
  end
  if not has_teammate then
    return {}
  end

  local created = {}
  for _, item_name in ipairs(state.sorted_keys(missing_items)) do
    local qty = math.floor(tonumber(missing_items[item_name]) or 0)
    if qty > 0 then
      local res = coord.create_request(bot, {
        item = item_name,
        count = qty,
        priority = "high",
        note = note,
      })
      if res.ok and res.request then
        created[#created + 1] = res.request
      end
    end
  end
  return created
end

--- Cancel a specific request_id or all active requests owned by bot.
function coord.cancel_request(bot, params)
  state.ensure()
  coord.prune_stale()

  local p = type(params) == "table" and params or {}
  local req_id = tonumber(p.request_id)
  local cancelled = {}

  for _, req in ipairs(storage.logistics_requests) do
    local active = (req.status == "open" or req.status == "claimed")
    if active then
      if req_id ~= nil then
        if req.id == req_id and (not bot or req.requester_bot_id == bot.id or req.claimed_by == bot.id) then
          req.status = "cancelled"
          req.claimed_by = nil
          req.updated_tick = game.tick
          cancelled[#cancelled + 1] = req.id
        end
      elseif bot and req.requester_bot_id == bot.id then
        req.status = "cancelled"
        req.claimed_by = nil
        req.updated_tick = game.tick
        cancelled[#cancelled + 1] = req.id
      end
    end
  end

  return {
    ok = true,
    cancelled_ids = cancelled,
    tick = game.tick,
  }
end

local function compare_requests(a, b)
  local pa = PRIORITY_RANK[a.priority] or 9
  local pb = PRIORITY_RANK[b.priority] or 9
  if pa ~= pb then
    return pa < pb
  end
  return a.id < b.id
end

--- List active (or filtered) logistics requests and zone reservations deterministically.
function coord.list_requests(params)
  state.ensure()
  coord.prune_stale()

  local p = type(params) == "table" and params or {}
  local status_filter = string.lower(tostring(p.status or "active"):match("^%s*(.-)%s*$"))
  local bot_filter = p.bot_id and state.normalize_id(p.bot_id) or nil

  local filtered = {}
  for _, req in ipairs(storage.logistics_requests) do
    local st_ok = (status_filter == "all")
      or (status_filter == "active" and (req.status == "open" or req.status == "claimed"))
      or (req.status == status_filter)
    local bot_ok = (bot_filter == nil)
      or (req.requester_bot_id == bot_filter)
      or (req.claimed_by == bot_filter)
    if st_ok and bot_ok then
      filtered[#filtered + 1] = req
    end
  end

  table.sort(filtered, compare_requests)

  local out = {}
  for _, req in ipairs(filtered) do
    out[#out + 1] = serialize_request(req)
  end

  return {
    ok = true,
    tick = game.tick,
    requests = out,
    reservations = coord.list_reservations(),
  }
end

--- Reserve a spatial work zone for a bot.
function coord.reserve_zone(bot, kind, center, radius, label, ttl_ticks)
  state.ensure()
  if not (bot and center) then
    return
  end
  storage.zone_reservations[bot.id] = {
    bot_id = bot.id,
    kind = kind or "build",
    center = { x = center.x or center[1] or 0, y = center.y or center[2] or 0 },
    radius = radius or 8,
    label = label or "",
    expires_tick = game.tick + (ttl_ticks or DEFAULT_ZONE_TTL),
  }
end

--- Release any zone reservation held by bot_id.
function coord.release_zone(bot_id)
  state.ensure()
  if bot_id then
    storage.zone_reservations[bot_id] = nil
  end
end

--- Return first conflicting active reservation from another bot, or nil.
function coord.find_zone_conflict(bot_id, center, radius, kind)
  state.ensure()
  coord.prune_stale()
  if not center then
    return nil
  end
  local k = kind or "build"
  local r = radius or 8
  for _, other_id in ipairs(state.sorted_keys(storage.zone_reservations)) do
    if other_id ~= bot_id then
      local res = storage.zone_reservations[other_id]
      if res and res.kind == k and movement.dist(center, res.center) < (r + (res.radius or 8)) then
        return serialize_reservation(res)
      end
    end
  end
  return nil
end

--- List active spatial zone reservations deterministically.
function coord.list_reservations()
  state.ensure()
  coord.prune_stale()
  local out = {}
  for _, bid in ipairs(state.sorted_keys(storage.zone_reservations)) do
    local res = storage.zone_reservations[bid]
    if res then
      out[#out + 1] = serialize_reservation(res)
    end
  end
  return out
end

--- Compact deterministic team status (bots, active requests, and reservations).
function coord.get_team_status()
  state.ensure()
  coord.prune_stale()

  local bots_out = {}
  for _, bot_id in ipairs(storage.bot_order) do
    local b = storage.bots[bot_id]
    if b then
      local valid = (b.entity ~= nil and b.entity.valid)
      bots_out[#bots_out + 1] = {
        bot_id = b.id,
        name = b.name,
        role = b.role,
        mode = b.mode,
        valid = valid,
        position = valid and state.round_pos(b.entity.position) or nil,
        active_task_type = b.active_task and b.active_task.type or nil,
      }
    end
  end

  local open_reqs = {}
  local claimed_reqs = {}
  local all_active = {}
  for _, req in ipairs(storage.logistics_requests) do
    if req.status == "open" then
      open_reqs[#open_reqs + 1] = req
    elseif req.status == "claimed" then
      claimed_reqs[#claimed_reqs + 1] = req
    end
  end
  table.sort(open_reqs, compare_requests)
  table.sort(claimed_reqs, compare_requests)
  for _, r in ipairs(open_reqs) do
    all_active[#all_active + 1] = serialize_request(r)
  end
  for _, r in ipairs(claimed_reqs) do
    all_active[#all_active + 1] = serialize_request(r)
  end

  return {
    ok = true,
    tick = game.tick,
    bots = bots_out,
    open_count = #open_reqs,
    claimed_count = #claimed_reqs,
    requests = all_active,
    reservations = coord.list_reservations(),
  }
end

-- Logistics fulfillment task -------------------------------------------------

local function find_request_by_id(req_id)
  for _, req in ipairs(storage.logistics_requests) do
    if req.id == req_id then
      return req
    end
  end
  return nil
end

local function pick_best_open_request(bot_id)
  local candidates = {}
  for _, req in ipairs(storage.logistics_requests) do
    if req.status == "open" and req.requester_bot_id ~= bot_id then
      candidates[#candidates + 1] = req
    end
  end
  if #candidates == 0 then
    return nil
  end
  table.sort(candidates, compare_requests)
  return candidates[1]
end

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

function coord.validate_fulfill_request(bot, params)
  coord.prune_stale()
  if not params.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end

  local target_req = nil
  if params.request_id ~= nil then
    local rid = tonumber(params.request_id)
    if not rid then
      return nil, nil, { ok = false, error = "invalid_request_id" }
    end
    target_req = find_request_by_id(rid)
    if not target_req then
      return nil, nil, { ok = false, error = "request_not_found", request_id = rid }
    end
    if target_req.status ~= "open" then
      return nil, nil, { ok = false, error = "request_not_open", status = target_req.status }
    end
    if target_req.requester_bot_id == bot.id then
      return nil, nil, { ok = false, error = "cannot_fulfill_own_request" }
    end
  else
    target_req = pick_best_open_request(bot.id)
    if not target_req then
      return nil, nil, { ok = false, error = "no_open_requests" }
    end
  end

  -- Claim on first run tick (after cancel_active_work has released previous claims)
  local supply_radius = clamp(params.supply_radius, 64, 16, 128)
  local task_params = {
    request_id = target_req.id,
    supply_radius = supply_radius,
  }
  local task_state = {
    claimed = false,
    fetch_done = false,
    fetch_sub = nil,
    delivered_this_run = 0,
  }
  return task_params, task_state, nil
end

local function find_chest_by_unit(surface, force, unit_num)
  local chests = surface.find_entities_filtered({
    type = { "container", "logistic-container" },
  })
  for _, c in ipairs(chests) do
    if c.valid and c.unit_number == unit_num and (c.force == force or c.force.name == "neutral") then
      return c
    end
  end
  return nil
end

local function resolve_delivery_target(bot, req)
  if req.target_chest_unit ~= nil then
    local chest = find_chest_by_unit(bot.entity.surface, bot.entity.force, req.target_chest_unit)
    if not chest then
      return nil, "target_chest_invalid"
    end
    return chest, nil
  end
  local rq_bot = storage.bots[req.requester_bot_id]
  if not (rq_bot and rq_bot.entity and rq_bot.entity.valid) then
    return nil, "requester_invalid"
  end
  if rq_bot.entity.surface.name ~= bot.entity.surface.name then
    return nil, "different_surface"
  end
  return rq_bot.entity, nil
end

local function release_claim(req)
  if req and req.status == "claimed" then
    req.status = "open"
    req.claimed_by = nil
    req.updated_tick = game.tick
  end
end

function coord.tick_fulfill_request(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    local req0 = find_request_by_id(task.params.request_id)
    release_claim(req0)
    finish_fn(bot, "failed", "bot_in_vehicle")
    return
  end

  local req = find_request_by_id(task.params.request_id)
  if not req or req.status == "completed" or req.status == "cancelled" then
    finish_fn(bot, "failed", "request_no_longer_valid")
    return
  end

  if not task.state.claimed then
    if req.status ~= "open" then
      finish_fn(bot, "failed", "request_already_claimed")
      return
    end
    req.status = "claimed"
    req.claimed_by = bot.id
    req.updated_tick = game.tick
    task.state.claimed = true
  elseif req.claimed_by ~= bot.id then
    finish_fn(bot, "failed", "claim_lost")
    return
  end

  local remaining = math.max(0, req.count - (req.delivered or 0))
  if remaining <= 0 then
    req.status = "completed"
    req.updated_tick = game.tick
    finish_fn(bot, "completed", nil, {
      request_id = req.id,
      item = req.item,
      delivered = task.state.delivered_this_run,
      requester = req.requester_bot_id,
    })
    return
  end

  local delivery_target, target_err = resolve_delivery_target(bot, req)
  if not delivery_target then
    req.status = "cancelled"
    req.claimed_by = nil
    req.updated_tick = game.tick
    finish_fn(bot, "failed", target_err, { request_id = req.id })
    return
  end

  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    release_claim(req)
    finish_fn(bot, "failed", "missing_inventory")
    return
  end

  -- Phase 1: Fetch missing items if helper doesn't already carry enough
  local have = main_inv.get_item_count(req.item)
  if have < remaining and not task.state.fetch_done then
    if task.state.fetch_sub == nil then
      local tp, ts, err = supply.validate_fetch_items(bot, {
        item = req.item,
        count = remaining - have,
        radius = task.params.supply_radius,
      })
      if err then
        task.state.fetch_done = true
      else
        if req.target_chest_unit ~= nil then
          ts.excluded["chest:" .. tostring(req.target_chest_unit)] = true
        end
        task.state.fetch_sub = { type = "fetch_items", params = tp, state = ts }
      end
    end

    if task.state.fetch_sub ~= nil then
      supply.tick_fetch_items(bot, task.state.fetch_sub, function(sub_bot, _status, _reason, _details)
        movement.clear(sub_bot)
        task.state.fetch_sub = nil
        task.state.fetch_done = true
      end)
      return
    end
  end

  have = main_inv.get_item_count(req.item)
  if have < 1 then
    release_claim(req)
    finish_fn(bot, "failed", "item_not_found", {
      request_id = req.id,
      item = req.item,
    })
    return
  end

  -- Phase 2: Walk to requester (or target chest) and deliver items
  if movement.dist_to_bbox(entity.position, delivery_target.bounding_box) > 5.5 then
    local st, reason = movement.step(bot, delivery_target.position, 4.0)
    if st == "failed" then
      release_claim(req)
      finish_fn(bot, "failed", reason or "target_unreachable", { request_id = req.id })
    end
    return
  end

  movement.clear(bot)
  local to_give = math.min(have, remaining)
  local inserted = delivery_target.insert({ name = req.item, count = to_give })
  if inserted <= 0 then
    release_claim(req)
    finish_fn(bot, "failed", "target_inventory_full", { request_id = req.id, item = req.item })
    return
  end

  local removed = main_inv.remove({ name = req.item, count = inserted })
  if removed < inserted then
    delivery_target.remove_item({ name = req.item, count = inserted - removed })
  end

  req.delivered = (req.delivered or 0) + removed
  req.updated_tick = game.tick
  task.state.delivered_this_run = task.state.delivered_this_run + removed

  if req.delivered >= req.count then
    req.status = "completed"
    finish_fn(bot, "completed", nil, {
      request_id = req.id,
      item = req.item,
      delivered = task.state.delivered_this_run,
      requester = req.requester_bot_id,
    })
  else
    release_claim(req)
    finish_fn(bot, "completed_partial", "partial_delivery", {
      request_id = req.id,
      item = req.item,
      delivered = task.state.delivered_this_run,
      remaining = req.count - req.delivered,
      requester = req.requester_bot_id,
    })
  end
end

return coord
