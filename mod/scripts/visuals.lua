-- Overhead bot status labels, map tags, and dirty-checked visual updates.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")

local visuals = {}

local LABEL_COLORS = {
  autonomous = { r = 0.4, g = 0.9, b = 1.0 },
  manual = { r = 0.75, g = 0.85, b = 1.0 },
  stopped = { r = 0.6, g = 0.6, b = 0.65 },
  combat = { r = 1.0, g = 0.35, b = 0.3 },
}

visuals.ROLE_COLORS = {
  builder = { r = 1.0, g = 0.62, b = 0.15, a = 1.0 },
  engineer = { r = 1.0, g = 0.62, b = 0.15, a = 1.0 },
  miner = { r = 0.25, g = 0.62, b = 1.0, a = 1.0 },
  logistics = { r = 0.25, g = 0.88, b = 0.42, a = 1.0 },
  defender = { r = 0.96, g = 0.26, b = 0.24, a = 1.0 },
  general = { r = 0.22, g = 0.86, b = 0.92, a = 1.0 },
}

visuals.NAMED_COLORS = {
  orange = { r = 1.0, g = 0.62, b = 0.15, a = 1.0 },
  blue = { r = 0.25, g = 0.62, b = 1.0, a = 1.0 },
  green = { r = 0.25, g = 0.88, b = 0.42, a = 1.0 },
  red = { r = 0.96, g = 0.26, b = 0.24, a = 1.0 },
  cyan = { r = 0.22, g = 0.86, b = 0.92, a = 1.0 },
  purple = { r = 0.75, g = 0.4, b = 0.95, a = 1.0 },
  yellow = { r = 1.0, g = 0.88, b = 0.2, a = 1.0 },
  white = { r = 0.95, g = 0.95, b = 0.95, a = 1.0 },
}

local function clamp01(v, default_v)
  local n = tonumber(v)
  if n == nil then
    return default_v or 1.0
  end
  if n > 1.0 and n <= 255.0 then
    n = n / 255.0
  end
  if n < 0.0 then
    return 0.0
  end
  if n > 1.0 then
    return 1.0
  end
  return n
end

local function copy_color(c)
  return {
    r = clamp01(c.r or c[1], 1.0),
    g = clamp01(c.g or c[2], 1.0),
    b = clamp01(c.b or c[3], 1.0),
    a = clamp01(c.a or c[4], 1.0),
  }
end

--- Resolve a valid {r, g, b, a=1.0} color table from an optional custom color or role default.
function visuals.resolve_color(role, custom_color)
  if type(custom_color) == "table" then
    if custom_color.r ~= nil or custom_color.g ~= nil or custom_color.b ~= nil or custom_color[1] ~= nil then
      return copy_color(custom_color)
    end
  elseif type(custom_color) == "string" and custom_color ~= "" then
    local key = string.lower(custom_color:match("^%s*(.-)%s*$"))
    if visuals.NAMED_COLORS[key] then
      return copy_color(visuals.NAMED_COLORS[key])
    end
    if visuals.ROLE_COLORS[key] then
      return copy_color(visuals.ROLE_COLORS[key])
    end
  end
  local norm_role = state.normalize_id(role) or "general"
  return copy_color(visuals.ROLE_COLORS[norm_role] or visuals.ROLE_COLORS.general)
end

--- Return the effective character color for a bot record.
function visuals.get_bot_color(bot)
  if bot and type(bot.color) == "table" and (bot.color.r ~= nil or bot.color[1] ~= nil) then
    return copy_color(bot.color)
  end
  return visuals.resolve_color(bot and bot.role or "general", nil)
end

local STATUS_COLORS = {
  idle = { r = 0.78, g = 0.82, b = 0.86 },
  stopped = { r = 0.6, g = 0.6, b = 0.65 },
  combat = { r = 1.0, g = 0.4, b = 0.3 },
  thinking = { r = 1.0, g = 0.85, b = 0.35 },
  working = { r = 0.55, g = 0.95, b = 0.55 },
  moving = { r = 0.55, g = 0.85, b = 1.0 },
  building = { r = 0.95, g = 0.78, b = 0.35 },
}

local function format_task_progress(bot, task)
  local tp = task.params or {}
  local ts = task.state or {}
  local t = task.type

  if t == "build_module" then
    local mod_name = ts.module_type or "module"
    local total = #(bot.build_queue or {})
    local built = ts.built_count or 0
    if total > 0 then
      return string.format("Building %s (%d/%d)", mod_name, built, total), "building"
    end
    return string.format("Building %s", mod_name), "building"
  elseif t == "resume_ghosts" then
    local total = #(bot.build_queue or {})
    local built = ts.built_count or 0
    if total > 0 then
      return string.format("Building ghosts (%d/%d)", built, total), "building"
    end
    return "Building ghosts", "building"
  elseif t == "fetch_items" then
    return string.format("Fetching %s (%d/%d)", tp.item or "items", ts.collected or 0, tp.count or 0), "working"
  elseif t == "smelt_items" then
    return string.format("Smelting %s (%d/%d)", tp.item or "ore", ts.collected or 0, tp.count or 0), "working"
  elseif t == "mine_resource" then
    return string.format("Mining %s (%d/%d)", tp.resource_name or "ore", ts.mined_count or 0, tp.count or 0), "working"
  elseif t == "craft_item" then
    return string.format("Crafting %s x%d", tp.recipe_name or "item", tp.count or 1), "working"
  elseif t == "fulfill_request" then
    return string.format("Delivering req #%s", tostring(tp.request_id or "?")), "working"
  elseif t == "guard_player" then
    return string.format("Guarding %s", ts.target_player_name or "player"), "moving"
  elseif t == "defend_area" then
    return "Defending area", "combat"
  elseif t == "follow_player" then
    return string.format("Following %s", ts.target_player_name or "player"), "moving"
  elseif t == "move_to" then
    if tp.goal then
      return string.format("Moving (%.0f, %.0f)", tp.goal.x or 0, tp.goal.y or 0), "moving"
    end
    return "Moving", "moving"
  elseif t == "transfer_items" then
    return string.format("Transferring %s", tp.item or "items"), "working"
  elseif t == "refuel_machines" then
    return "Refueling machines", "working"
  elseif t == "pickup_items" then
    return "Picking up items", "working"
  elseif t == "place_entity" then
    return string.format("Placing %s", tp.entity_name or "entity"), "building"
  elseif t == "enter_vehicle" then
    return "Boarding vehicle", "moving"
  elseif t == "connect_belts" or t == "extend_power" or t == "connect_pipes" then
    local total = #(bot.build_queue or {})
    local built = ts.built_count or 0
    local verb = (t == "connect_belts" and "Routing belts")
      or (t == "extend_power" and "Extending power")
      or "Routing pipes"
    if total > 0 then
      return string.format("%s (%d/%d)", verb, built, total), "building"
    end
    return verb, "building"
  elseif t == "repair_and_rebuild" then
    return string.format("Repair/rebuild (%d/%d)", ts.repaired_count or 0, ts.rebuilt_count or 0), "working"
  elseif t == "fortify_area" then
    return string.format("Fortifying (%d turrets)", ts.turrets_built or 0), "combat"
  elseif t == "supply_labs" then
    return string.format("Supplying labs (%d)", ts.packs_loaded or 0), "working"
  elseif t == "dump_excess" then
    local total = (ts.dumped_total or 0) + (ts.burned_wood or 0)
    if total > 0 then
      return string.format("Tidying backpack (%d)", total), "working"
    end
    return "Tidying backpack", "working"
  elseif t == "upgrade_area" then
    return string.format("Upgrading (%d)", ts.upgraded_count or 0), "building"
  elseif t == "patrol_landmarks" then
    local wps = tp.waypoints or {}
    local cur = wps[ts.wp_idx or 1]
    local wp_label = (cur and cur.name) or "route"
    return string.format("Patrolling (%s)", wp_label), "moving"
  elseif t == "recover_corpse" then
    if ts.waiting_enemies then
      return "Waiting near corpse", "combat"
    end
    return "Recovering gear", "moving"
  end

  return tostring(t), "working"
end

--- Compute a concise status line and color key for a bot.
function visuals.format_status(bot)
  if not bot then
    return "Unknown", "idle"
  end
  if bot.pending_respawn == true then
    return "Respawning...", "moving"
  end
  if bot.mode == "stopped" then
    return "Stopped", "stopped"
  end
  if bot.combat and bot.combat.in_combat then
    return "In combat!", "combat"
  end

  if bot.bridge_status and bot.bridge_status ~= "" then
    if bot.bridge_status_expires_tick == nil or game.tick < bot.bridge_status_expires_tick then
      local kind = bot.bridge_status_kind
      if not kind or not STATUS_COLORS[kind] then
        kind = "thinking"
      end
      return bot.bridge_status, kind
    else
      bot.bridge_status = nil
      bot.bridge_status_kind = nil
      bot.bridge_status_expires_tick = nil
    end
  end

  if bot.active_task then
    return format_task_progress(bot, bot.active_task)
  end

  if bot.mode == "manual" then
    return "Manual (idle)", "idle"
  end
  return "Idle", "idle"
end

local function resolve_label_color(bot)
  if bot.mode == "stopped" then
    local c = LABEL_COLORS.stopped
    return c, "stopped"
  end
  if bot.combat and bot.combat.in_combat then
    local c = LABEL_COLORS.combat
    return c, "combat"
  end
  local col = visuals.get_bot_color(bot)
  -- Brighten dark colors slightly so overhead text stays readable against grass/concrete.
  local text_col = {
    r = math.min(1.0, col.r * 0.85 + 0.15),
    g = math.min(1.0, col.g * 0.85 + 0.15),
    b = math.min(1.0, col.b * 0.85 + 0.15),
  }
  local key = string.format("%s:%.2f,%.2f,%.2f", bot.mode or "autonomous", text_col.r, text_col.g, text_col.b)
  return text_col, key
end

--- Create overhead label render objects for a freshly spawned bot.
function visuals.attach_bot(bot)
  if not (bot and bot.entity and bot.entity.valid) then
    return
  end
  visuals.destroy_bot(bot)

  local entity = bot.entity
  entity.color = visuals.get_bot_color(bot)
  local surface = entity.surface
  local label_text = string.format("%s [%s]", bot.name, bot.role or "general")
  local lcol, lkey = resolve_label_color(bot)

  bot.label = rendering.draw_text({
    text = label_text,
    surface = surface,
    target = { type = "entity", entity = entity, offset = { 0, -2.2 } },
    color = lcol,
    alignment = "center",
    scale = 1.15,
  })
  bot.last_label_text = label_text
  bot.last_label_color_key = lkey

  local status_text, skey = visuals.format_status(bot)
  bot.status_label = rendering.draw_text({
    text = status_text,
    surface = surface,
    target = { type = "entity", entity = entity, offset = { 0, -1.6 } },
    color = STATUS_COLORS[skey] or STATUS_COLORS.idle,
    alignment = "center",
    scale = 0.85,
  })
  bot.last_status_text = status_text
  bot.last_status_color_key = skey
end

--- Destroy overhead labels and active map chart tag for a bot.
function visuals.destroy_bot(bot)
  if not bot then
    return
  end
  if bot.label then
    if bot.label.valid then
      bot.label.destroy()
    end
    bot.label = nil
  end
  if bot.status_label then
    if bot.status_label.valid then
      bot.status_label.destroy()
    end
    bot.status_label = nil
  end
  if bot.map_tag then
    if bot.map_tag.valid then
      bot.map_tag.destroy()
    end
    bot.map_tag = nil
  end
  bot.last_label_text = nil
  bot.last_label_color_key = nil
  bot.last_status_text = nil
  bot.last_status_color_key = nil
end

local function update_map_tag(bot)
  local entity = bot.entity
  local task = bot.active_task
  local want_pos = nil
  local want_text = nil

  if bot.mode ~= "stopped" and task and entity and entity.valid then
    local ts = task.state or {}
    local tp = task.params or {}
    if task.type == "build_module" and ts.origin then
      want_pos = ts.origin
      want_text = string.format("%s: %s", bot.name, ts.module_type or "build")
    elseif task.type == "resume_ghosts" and ts.origin then
      want_pos = ts.origin
      want_text = string.format("%s: ghosts", bot.name)
    elseif task.type == "defend_area" and tp.anchor_pos then
      want_pos = tp.anchor_pos
      want_text = string.format("%s: defend", bot.name)
    elseif task.type == "fortify_area" and tp.anchor then
      want_pos = tp.anchor
      want_text = string.format("%s: fortify", bot.name)
    elseif task.type == "repair_and_rebuild" and tp.center then
      want_pos = tp.center
      want_text = string.format("%s: repair", bot.name)
    elseif task.type == "upgrade_area" and tp.center then
      want_pos = tp.center
      want_text = string.format("%s: upgrade", bot.name)
    elseif task.type == "patrol_landmarks" and tp.waypoints then
      local cur = tp.waypoints[ts.wp_idx or 1]
      if cur and cur.position then
        want_pos = cur.position
        want_text = string.format("%s: patrol (%s)", bot.name, cur.name or "wp")
      end
    elseif task.type == "recover_corpse" and bot.corpse and bot.corpse.position then
      want_pos = bot.corpse.position
      want_text = string.format("%s: recover corpse", bot.name)
    end
  end

  if not want_pos then
    if bot.map_tag then
      if bot.map_tag.valid then
        bot.map_tag.destroy()
      end
      bot.map_tag = nil
    end
    return
  end

  local surface = entity.surface
  local force = entity.force
  local chunk_pos = { x = math.floor(want_pos.x / 32), y = math.floor(want_pos.y / 32) }
  if not force.is_chunk_charted(surface, chunk_pos) then
    return
  end

  if bot.map_tag and bot.map_tag.valid then
    local cur_pos = bot.map_tag.position
    local dx = cur_pos.x - want_pos.x
    local dy = cur_pos.y - want_pos.y
    if (dx * dx + dy * dy) < 9.0 then
      if bot.map_tag.text ~= want_text then
        bot.map_tag.text = want_text
      end
      return
    end
    bot.map_tag.destroy()
    bot.map_tag = nil
  end

  local ok_tag, tag = pcall(force.add_chart_tag, force, surface, {
    position = want_pos,
    text = want_text,
  })
  if ok_tag and tag and tag.valid then
    bot.map_tag = tag
  end
end

--- Update overhead labels and map tag for one bot (dirty-checked).
function visuals.update_bot(bot)
  if not (bot and bot.entity and bot.entity.valid) then
    visuals.destroy_bot(bot)
    return
  end

  if not (bot.label and bot.label.valid and bot.status_label and bot.status_label.valid) then
    visuals.attach_bot(bot)
    update_map_tag(bot)
    return
  end

  local want_label = string.format("%s [%s]", bot.name, bot.role or "general")
  local lcol, lkey = resolve_label_color(bot)
  if bot.last_label_text ~= want_label then
    bot.label.text = want_label
    bot.last_label_text = want_label
  end
  if bot.last_label_color_key ~= lkey then
    bot.label.color = lcol
    bot.last_label_color_key = lkey
  end

  local status_text, skey = visuals.format_status(bot)
  if bot.last_status_text ~= status_text then
    bot.status_label.text = status_text
    bot.last_status_text = status_text
  end
  if bot.last_status_color_key ~= skey then
    bot.status_label.color = STATUS_COLORS[skey] or STATUS_COLORS.idle
    bot.last_status_color_key = skey
  end

  update_map_tag(bot)
end

--- Periodic per-tick refresh (throttled to every 15 ticks).
function visuals.on_tick()
  if game.tick % 15 ~= 0 then
    return
  end
  for _, bot_id in ipairs(storage.bot_order) do
    local bot = storage.bots[bot_id]
    if bot then
      visuals.update_bot(bot)
    end
  end
end

return visuals
