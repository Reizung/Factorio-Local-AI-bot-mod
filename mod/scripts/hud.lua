-- Collapsible in-game AI Companion HUD with live spawner and 1-click bot controls.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local bots = require("scripts.bots")
local tasks = require("scripts.tasks")
local visuals = require("scripts.visuals")
local coord = require("scripts.coord")
local supply = require("scripts.supply")

local hud = {}

local ROLES = { "builder", "miner", "logistics", "defender", "general" }
local MODES = { "autonomous", "manual" }

local HUD_STATUS_COLORS = {
  idle = { r = 0.8, g = 0.85, b = 0.9 },
  stopped = { r = 0.65, g = 0.65, b = 0.7 },
  combat = { r = 1.0, g = 0.45, b = 0.4 },
  thinking = { r = 1.0, g = 0.88, b = 0.4 },
  working = { r = 0.55, g = 0.95, b = 0.55 },
  moving = { r = 0.55, g = 0.85, b = 1.0 },
  building = { r = 0.98, g = 0.8, b = 0.4 },
}

local function ensure_player_state(player_index)
  state.ensure()
  local entry = storage.hud_players[player_index]
  if type(entry) ~= "table" then
    entry = { open = false }
    storage.hud_players[player_index] = entry
  end
  return entry
end

local function count_bots()
  local total = 0
  local active = 0
  for _, bot_id in ipairs(storage.bot_order) do
    local bot = storage.bots[bot_id]
    if bot and bot.entity and bot.entity.valid then
      total = total + 1
      if bot.mode ~= "stopped" then
        active = active + 1
      end
    end
  end
  return total, active
end

local function get_player_pos(player)
  if player.character and player.character.valid then
    return { x = player.character.position.x, y = player.character.position.y }
  end
  return { x = player.position.x, y = player.position.y }
end

local function find_descendant(parent, name)
  if not (parent and parent.valid) then
    return nil
  end
  for _, child in ipairs(parent.children) do
    if child.valid then
      if child.name == name then
        return child
      end
      local nested = find_descendant(child, name)
      if nested then
        return nested
      end
    end
  end
  return nil
end

local function make_small_btn(parent, caption, tags, tooltip)
  local btn = parent.add({
    type = "button",
    caption = caption,
    tags = tags,
    tooltip = tooltip,
  })
  btn.style.minimal_width = 0
  btn.style.height = 24
  btn.style.top_padding = 0
  btn.style.bottom_padding = 0
  btn.style.left_padding = 6
  btn.style.right_padding = 6
  return btn
end

local function populate_bots_scroll(frame)
  local scroll = frame["ai_bots_scroll"]
  if not (scroll and scroll.valid) then
    return
  end
  scroll.clear()

  if #storage.bot_order == 0 then
    local empty = scroll.add({
      type = "label",
      caption = "No companions spawned yet. Add one above or via bridge.",
    })
    empty.style.font_color = { r = 0.75, g = 0.75, b = 0.8 }
    return
  end

  for _, bot_id in ipairs(storage.bot_order) do
    local bot = storage.bots[bot_id]
    if bot then
      local valid = (bot.entity and bot.entity.valid) == true
      local summary = bots.get_summary(bot)

      local card = scroll.add({
        type = "frame",
        direction = "vertical",
      })
      card.style.horizontally_stretchable = true
      card.style.padding = 6
      card.style.bottom_margin = 4

      local header = card.add({ type = "flow", direction = "horizontal" })
      local title = header.add({
        type = "label",
        caption = string.format("%s [%s] — %s", bot.name, bot.role or "general", bot.mode or "stopped"),
      })
      title.style.font = "default-bold"
      if bot.mode == "stopped" then
        title.style.font_color = { r = 0.7, g = 0.7, b = 0.72 }
      else
        local bc = visuals.get_bot_color(bot)
        title.style.font_color = {
          r = math.min(1.0, bc.r * 0.78 + 0.22),
          g = math.min(1.0, bc.g * 0.78 + 0.22),
          b = math.min(1.0, bc.b * 0.78 + 0.22),
        }
      end

      local combat = summary.combat or {}
      local hp = summary.health and string.format("%.0f/%.0f", summary.health, combat.max_health or summary.health) or "0"
      local weapon = combat.weapon or "none"
      local ammo = combat.ammo_count or 0
      local vitals = card.add({
        type = "label",
        caption = valid
          and string.format("HP: %s | Weapon: %s (%d ammo)", hp, weapon, ammo)
          or ((bot.pending_respawn == true) and "Respawning shortly..." or "Entity destroyed (respawn or dismiss)"),
      })
      vitals.style.font_color = { r = 0.82, g = 0.84, b = 0.88 }

      local status_text, skey = visuals.format_status(bot)
      local st_lbl = card.add({
        type = "label",
        caption = "Status: " .. status_text,
      })
      st_lbl.style.font_color = HUD_STATUS_COLORS[skey] or HUD_STATUS_COLORS.idle

      if bot.plan_summary and bot.plan_summary ~= "" then
        local plan_lbl = card.add({
          type = "label",
          caption = "Plan: " .. bot.plan_summary,
        })
        plan_lbl.style.font_color = { r = 0.85, g = 0.8, b = 1.0 }
      end

      if valid then
        local items = state.serialize_inventory(bot.entity)
        table.sort(items, function(a, b)
          if (a.count or 0) ~= (b.count or 0) then
            return (a.count or 0) > (b.count or 0)
          end
          return tostring(a.name) < tostring(b.name)
        end)

        local inv_row = card.add({ type = "flow", direction = "horizontal" })
        inv_row.style.top_padding = 2
        inv_row.style.vertical_align = "center"
        local max_show = math.min(#items, 8)
        for i = 1, max_show do
          local entry = items[i]
          local spath = "item/" .. tostring(entry.name)
          if helpers.is_valid_sprite_path(spath) then
            local sb = inv_row.add({
              type = "sprite-button",
              sprite = spath,
              number = entry.count,
              tooltip = string.format("%s x%d (click to take 1 stack)", entry.name, entry.count),
              tags = { ai_hud = "take_item", bot_id = bot_id, item = entry.name },
            })
            sb.style.width = 28
            sb.style.height = 28
          end
        end
        local bag_lbl = inv_row.add({
          type = "label",
          caption = string.format(
            "Bag: %d/%d free",
            summary.inventory_free_slots or 0,
            summary.inventory_total_slots or 0
          ),
        })
        bag_lbl.style.font_color = (summary.inventory_free_slots or 99) <= 8
          and { r = 1.0, g = 0.72, b = 0.35 }
          or { r = 0.72, g = 0.76, b = 0.82 }
      end

      local btn_row = card.add({ type = "flow", direction = "horizontal" })
      btn_row.style.top_padding = 3
      if valid then
        make_small_btn(btn_row, "Come", { ai_hud = "come", bot_id = bot_id }, "Walk to your current position")
        make_small_btn(btn_row, "Follow", { ai_hud = "follow", bot_id = bot_id }, "Follow and ride in your vehicle")
        make_small_btn(btn_row, "Guard", { ai_hud = "guard", bot_id = bot_id }, "Escort you and fight nearby biters")
        local mode_cap = (bot.mode == "autonomous") and "Manual" or "Auto"
        make_small_btn(btn_row, mode_cap, { ai_hud = "toggle_mode", bot_id = bot_id }, "Toggle autonomous/manual mode")
        make_small_btn(btn_row, "Stop", { ai_hud = "stop", bot_id = bot_id }, "Stop this bot immediately")
        make_small_btn(btn_row, "X", { ai_hud = "despawn", bot_id = bot_id }, "Dismiss bot and return its inventory")

        local btn_row2 = card.add({ type = "flow", direction = "horizontal" })
        btn_row2.style.top_padding = 2
        make_small_btn(btn_row2, "Give Me", { ai_hud = "give_all", bot_id = bot_id }, "Hand all non-gear inventory items to you (or walk over)")
        make_small_btn(btn_row2, "Dump Junk", { ai_hud = "dump_junk", bot_id = bot_id }, "Deposit wood/stone/ore into nearest unfiltered chest or furnaces")
      else
        if bot.pending_respawn ~= true then
          make_small_btn(btn_row, "Respawn", { ai_hud = "respawn", bot_id = bot_id }, "Respawn this bot now")
        end
        make_small_btn(btn_row, "X", { ai_hud = "despawn", bot_id = bot_id }, "Dismiss bot entry")
      end
    end
  end

  local team = coord.get_team_status()
  if (team.open_count or 0) > 0 or (team.claimed_count or 0) > 0 then
    local req_lbl = scroll.add({
      type = "label",
      caption = string.format(
        "Team requests: %d open, %d in delivery",
        team.open_count or 0,
        team.claimed_count or 0
      ),
    })
    req_lbl.style.font_color = { r = 0.95, g = 0.85, b = 0.5 }
  end
end

local function build_hud_frame(player)
  local existing = player.gui.left["ai_companion_hud_frame"]
  if existing and existing.valid then
    existing.destroy()
  end

  local frame = player.gui.left.add({
    type = "frame",
    name = "ai_companion_hud_frame",
    direction = "vertical",
    caption = "AI Companions",
  })
  frame.style.padding = 8
  frame.style.minimal_width = 360

  local global_bar = frame.add({ type = "flow", direction = "horizontal" })
  global_bar.style.bottom_padding = 4
  make_small_btn(global_bar, "Stop All", { ai_hud = "stop_all" }, "Emergency stop all companions")
  make_small_btn(global_bar, "Auto All", { ai_hud = "auto_all" }, "Set all active companions to autonomous mode")
  make_small_btn(global_bar, "Refresh", { ai_hud = "refresh" }, "Refresh companion list")

  frame.add({ type = "line" })

  -- Static spawn section: never cleared on periodic tick refresh so textfield focus persists.
  local spawn_sec = frame.add({
    type = "flow",
    name = "ai_spawn_section",
    direction = "vertical",
  })
  spawn_sec.style.top_padding = 4
  spawn_sec.style.bottom_padding = 4

  local spawn_hdr = spawn_sec.add({
    type = "label",
    caption = "Spawn Companion:",
  })
  spawn_hdr.style.font = "default-bold"

  local spawn_row = spawn_sec.add({
    type = "flow",
    name = "ai_spawn_row",
    direction = "horizontal",
  })
  local name_tf = spawn_row.add({
    type = "textfield",
    name = "ai_spawn_name",
    text = "",
    tooltip = "Companion name (e.g. Nova)",
  })
  name_tf.style.width = 110

  local role_dd = spawn_row.add({
    type = "drop-down",
    name = "ai_spawn_role",
    items = ROLES,
    selected_index = 1,
    tooltip = "Role focus",
  })
  role_dd.style.width = 95

  local mode_dd = spawn_row.add({
    type = "drop-down",
    name = "ai_spawn_mode",
    items = MODES,
    selected_index = 1,
    tooltip = "Initial mode",
  })
  mode_dd.style.width = 95

  make_small_btn(spawn_row, "+ Spawn", { ai_hud = "spawn" }, "Spawn companion next to you")

  local fb = spawn_sec.add({
    type = "label",
    name = "ai_spawn_feedback",
    caption = "",
  })
  fb.style.font_color = { r = 0.7, g = 0.95, b = 0.7 }

  frame.add({ type = "line" })

  local scroll = frame.add({
    type = "scroll-pane",
    name = "ai_bots_scroll",
    horizontal_scroll_policy = "never",
    vertical_scroll_policy = "auto",
  })
  scroll.style.maximal_height = 420
  scroll.style.minimal_width = 344
  scroll.style.top_padding = 4

  populate_bots_scroll(frame)
end

--- Ensure the top toggle button and collapsible left HUD exist cleanly for one player.
function hud.ensure_player_gui(player)
  if not (player and player.valid and player.connected) then
    return
  end
  local pstate = ensure_player_state(player.index)
  local total, active = count_bots()
  local toggle_caption = string.format("AI Bots (%d/%d)", active, total)

  local top_btn = player.gui.top["ai_companion_toggle_btn"]
  if not (top_btn and top_btn.valid) then
    top_btn = player.gui.top.add({
      type = "button",
      name = "ai_companion_toggle_btn",
      caption = toggle_caption,
      tags = { ai_hud = "toggle_panel" },
      tooltip = "Open/collapse AI Companions panel",
    })
  elseif top_btn.caption ~= toggle_caption then
    top_btn.caption = toggle_caption
  end

  local frame = player.gui.left["ai_companion_hud_frame"]
  if pstate.open then
    if not (frame and frame.valid) then
      build_hud_frame(player)
    else
      populate_bots_scroll(frame)
    end
  elseif frame and frame.valid then
    frame.destroy()
  end
end

--- Ensure HUD elements exist for all currently connected players.
function hud.ensure_all_players()
  state.ensure()
  for _, player in pairs(game.connected_players) do
    hud.ensure_player_gui(player)
  end
end

--- Refresh HUD contents for all connected players.
function hud.refresh_all()
  hud.ensure_all_players()
end

local function handle_spawn_from_hud(player)
  local frame = player.gui.left["ai_companion_hud_frame"]
  if not (frame and frame.valid) then
    return
  end
  local name_tf = find_descendant(frame, "ai_spawn_name")
  local role_dd = find_descendant(frame, "ai_spawn_role")
  local mode_dd = find_descendant(frame, "ai_spawn_mode")
  local fb = find_descendant(frame, "ai_spawn_feedback")

  local raw_name = name_tf and name_tf.text or ""
  local trimmed = raw_name:match("^%s*(.-)%s*$")
  if trimmed == "" then
    if fb and fb.valid then
      fb.style.font_color = { r = 1.0, g = 0.65, b = 0.35 }
      fb.caption = "Enter a companion name first."
    end
    return
  end

  local role = (role_dd and role_dd.valid and ROLES[role_dd.selected_index]) or "builder"
  local mode = (mode_dd and mode_dd.valid and MODES[mode_dd.selected_index]) or "autonomous"
  local ppos = get_player_pos(player)
  local res = bots.spawn({
    name = trimmed,
    role = role,
    mode = mode,
    surface = player.surface.name,
    force = player.force.name,
    position = { x = ppos.x + 2.0, y = ppos.y },
  })

  if res.ok then
    if name_tf and name_tf.valid then
      name_tf.text = ""
    end
    if fb and fb.valid then
      fb.style.font_color = { r = 0.55, g = 0.95, b = 0.55 }
      fb.caption = string.format("Spawned %s [%s].", trimmed, role)
    end
  elseif fb and fb.valid then
    fb.style.font_color = { r = 1.0, g = 0.45, b = 0.4 }
    fb.caption = "Spawn failed: " .. tostring(res.error or "unknown_error")
  end

  hud.refresh_all()
end

--- Handle defines.events.on_gui_click for AI Companion HUD controls.
function hud.on_gui_click(event)
  local el = event.element
  if not (el and el.valid) then
    return
  end
  local tags = el.tags
  if type(tags) ~= "table" or not tags.ai_hud then
    return
  end
  local player = game.get_player(event.player_index)
  if not (player and player.valid and player.connected) then
    return
  end

  local action = tags.ai_hud
  if action == "toggle_panel" then
    local pstate = ensure_player_state(player.index)
    pstate.open = not pstate.open
    hud.ensure_player_gui(player)
    return
  elseif action == "refresh" then
    hud.ensure_player_gui(player)
    return
  elseif action == "stop_all" then
    bots.stop({})
    hud.refresh_all()
    return
  elseif action == "auto_all" then
    for _, bot_id in ipairs(storage.bot_order) do
      local b = storage.bots[bot_id]
      if b and b.entity and b.entity.valid then
        b.mode = "autonomous"
        visuals.update_bot(b)
      end
    end
    hud.refresh_all()
    return
  elseif action == "spawn" then
    handle_spawn_from_hud(player)
    return
  end

  local bot_id = tags.bot_id
  local bot = bot_id and storage.bots[bot_id]
  if not bot then
    hud.refresh_all()
    return
  end

  if action == "stop" then
    bots.stop({ bot_id = bot_id })
  elseif action == "despawn" then
    bots.despawn({ bot_id = bot_id, return_to_player_index = player.index })
  elseif action == "toggle_mode" then
    local next_mode = (bot.mode == "autonomous") and "manual" or "autonomous"
    bots.set_mode({ bot_id = bot_id, mode = next_mode })
  elseif action == "come" then
    if bot.mode == "stopped" then
      bot.mode = "manual"
    end
    local pos = get_player_pos(player)
    tasks.enqueue(bot, "move_to", { x = pos.x, y = pos.y, issued_by = player.name })
    visuals.update_bot(bot)
  elseif action == "follow" then
    if bot.mode == "stopped" then
      bot.mode = "manual"
    end
    tasks.enqueue(bot, "follow_player", { player_name = player.name, distance = 4, issued_by = player.name })
    visuals.update_bot(bot)
  elseif action == "guard" then
    if bot.mode == "stopped" then
      bot.mode = "manual"
    end
    tasks.enqueue(bot, "guard_player", { player_name = player.name, issued_by = player.name })
    visuals.update_bot(bot)
  elseif action == "respawn" then
    bots.respawn({ bot_id = bot_id })
  elseif action == "dump_junk" then
    if bot.mode == "stopped" then
      bot.mode = "manual"
    end
    tasks.enqueue(bot, "dump_excess", { mode = "junk", burn_wood = true, issued_by = player.name })
    visuals.update_bot(bot)
  elseif action == "give_all" or action == "take_item" then
    if bot.entity and bot.entity.valid then
      local ppos = get_player_pos(player)
      local bpos = bot.entity.position
      local dx = bpos.x - ppos.x
      local dy = bpos.y - ppos.y
      if (dx * dx + dy * dy) > (20 * 20) then
        if bot.mode == "stopped" then
          bot.mode = "manual"
        end
        tasks.enqueue(bot, "move_to", { x = ppos.x, y = ppos.y, issued_by = player.name })
        game.print(string.format("[%s]: Coming over to hand items to %s!", bot.name, player.name))
        visuals.update_bot(bot)
      else
        local main_inv = bot.entity.get_main_inventory()
        if main_inv and main_inv.valid then
          if action == "take_item" and type(tags.item) == "string" and tags.item ~= "" then
            local proto = prototypes.item[tags.item]
            local stack_sz = (proto and proto.stack_size) or 50
            local have = main_inv.get_item_count(tags.item)
            local want = math.min(have, stack_sz)
            if want > 0 then
              local inserted = player.insert({ name = tags.item, count = want })
              if inserted > 0 then
                main_inv.remove({ name = tags.item, count = inserted })
              end
            end
          elseif action == "give_all" then
            local given_total = 0
            for _, st in ipairs(state.serialize_inventory(bot.entity)) do
              if not supply.is_protected_item(st.name) and st.count > 0 then
                local inserted = player.insert({ name = st.name, count = st.count })
                if inserted > 0 then
                  main_inv.remove({ name = st.name, count = inserted })
                  given_total = given_total + inserted
                end
              end
            end
            if given_total > 0 then
              game.print(string.format("[%s]: Handed %d item(s) to %s.", bot.name, given_total, player.name))
            end
          end
        end
      end
    end
  end

  hud.refresh_all()
end

--- Handle Enter pressed inside the HUD spawn textfield.
function hud.on_gui_confirmed(event)
  local el = event.element
  if not (el and el.valid and el.name == "ai_spawn_name") then
    return
  end
  local player = game.get_player(event.player_index)
  if player and player.valid and player.connected then
    handle_spawn_from_hud(player)
  end
end

--- Handle player creation / join events.
function hud.on_player_joined(event)
  local player = game.get_player(event.player_index)
  if player then
    hud.ensure_player_gui(player)
  end
end

--- Periodic HUD refresh (throttled to every 30 ticks).
function hud.on_tick()
  if game.tick % 30 ~= 0 then
    return
  end
  hud.ensure_all_players()
end

return hud
