-- Deterministic combat, auto-equipping, reflexive self-defense, and kiting.
-- Strictly NO mutable file-local state in this module; all state lives in `storage`.

local state = require("scripts.state")
local movement = require("scripts.movement")
local chat = require("scripts.chat")

local combat = {}

local GUN_SCORES = {
  ["submachine-gun"] = 100,
  ["combat-shotgun"] = 85,
  ["shotgun"] = 70,
  ["rocket-launcher"] = 65,
  ["flamethrower"] = 60,
  ["pistol"] = 40,
}

local AMMO_SCORES = {
  ["uranium-rounds-magazine"] = 300,
  ["piercing-rounds-magazine"] = 200,
  ["firearm-magazine"] = 100,
  ["piercing-shotgun-shell"] = 200,
  ["shotgun-shell"] = 100,
  ["flamethrower-ammo"] = 100,
  ["rocket"] = 100,
}

local EXCLUDED_AUTO_AMMO = {
  ["atomic-bomb"] = true,
  ["explosive-rocket"] = true,
}

local ARMOR_SCORES = {
  ["power-armor-mk2"] = 500,
  ["power-armor"] = 400,
  ["modular-armor"] = 300,
  ["heavy-armor"] = 200,
  ["light-armor"] = 100,
}

--- Return initial per-bot combat state stored inside storage.bots[id].
function combat.new_state()
  return {
    auto_defend = true,
    auto_equip = true,
    preferred_weapon = nil,
    equip_dirty = true,
    in_combat = false,
    target_entity = nil,
    last_heal_tick = 0,
    last_alert_tick = 0,
    last_equip_tick = 0,
    last_health = nil,
  }
end

--- Lazily ensure bot.combat exists (safe for existing saves loaded without migration).
function combat.ensure_bot(bot)
  if type(bot.combat) ~= "table" then
    bot.combat = combat.new_state()
  end
  return bot.combat
end

local function gun_score(name)
  return GUN_SCORES[name] or 50
end

local function ammo_score(name)
  return AMMO_SCORES[name] or 50
end

local function armor_score(name)
  return ARMOR_SCORES[name] or 50
end

local function get_gun_ammo_categories(proto)
  local cats = {}
  local ap = proto and proto.attack_parameters
  if not ap then
    return cats
  end
  if type(ap.ammo_categories) == "table" then
    for _, cname in ipairs(ap.ammo_categories) do
      cats[cname] = true
    end
  end
  if type(ap.ammo_category) == "string" then
    cats[ap.ammo_category] = true
  elseif type(ap.ammo_category) == "table" and ap.ammo_category.name then
    cats[ap.ammo_category.name] = true
  end
  return cats
end

local function is_ammo_compatible(gun_proto, ammo_proto)
  if not (gun_proto and ammo_proto and ammo_proto.type == "ammo") then
    return false
  end
  if EXCLUDED_AUTO_AMMO[ammo_proto.name] then
    return false
  end
  local acat = ammo_proto.ammo_category
  if not acat then
    return false
  end
  local cats = get_gun_ammo_categories(gun_proto)
  return cats[acat.name] == true
end

--- Return true when item prototype is combat gear worth auto-equipping.
function combat.is_equipment_item(item_name)
  local proto = prototypes.item[item_name]
  if not proto then
    return false
  end
  return proto.type == "gun" or proto.type == "ammo" or proto.type == "armor"
end

local function move_stack_to_inventory(src_stack, dst_inv)
  if not (src_stack and src_stack.valid_for_read and dst_inv and dst_inv.valid) then
    return false
  end
  for k = 1, #dst_inv do
    if not dst_inv[k].valid_for_read then
      if dst_inv[k].transfer_stack(src_stack) then
        return true
      end
    end
  end
  local count = src_stack.count
  local inserted = dst_inv.insert(src_stack)
  if inserted >= count then
    src_stack.clear()
    return true
  elseif inserted > 0 then
    src_stack.count = count - inserted
  end
  return false
end

local function inv_has_compat_ammo(gun_proto, inv)
  if not (inv and inv.valid) then
    return false
  end
  for idx = 1, #inv do
    local st = inv[idx]
    if st.valid_for_read and is_ammo_compatible(gun_proto, st.prototype) then
      return true
    end
  end
  return false
end

local function find_best_gun_in_main(main_inv, equipped_names, ammo_inv, guns_inv, preferred_weapon)
  local best_idx = nil
  local best_score = -1
  local best_name = nil

  for idx = 1, #main_inv do
    local st = main_inv[idx]
    if st.valid_for_read and st.prototype.type == "gun" then
      local gname = st.name
      if not equipped_names[gname] then
        local has_ammo = inv_has_compat_ammo(st.prototype, main_inv)
        if not has_ammo and ammo_inv and guns_inv then
          for j = 1, #guns_inv do
            if ammo_inv[j].valid_for_read and is_ammo_compatible(st.prototype, ammo_inv[j].prototype) then
              has_ammo = true
              break
            end
          end
        end
        local score = gun_score(gname)
        if has_ammo then
          score = score + 1000
        end
        if preferred_weapon == gname then
          score = score + 10000
        end
        if score > best_score or (score == best_score and best_name and gname < best_name) then
          best_idx = idx
          best_score = score
          best_name = gname
        end
      end
    end
  end

  return best_idx, best_score, best_name
end

local function find_worst_equipped_slot(guns_inv, ammo_inv, main_inv, preferred_weapon)
  local worst_slot = nil
  local worst_score = math.huge
  local worst_name = nil

  for slot = 1, #guns_inv do
    local st = guns_inv[slot]
    if st.valid_for_read then
      local gname = st.name
      local has_ammo = (ammo_inv[slot].valid_for_read and is_ammo_compatible(st.prototype, ammo_inv[slot].prototype))
        or inv_has_compat_ammo(st.prototype, main_inv)
      local score = gun_score(gname)
      if has_ammo then
        score = score + 1000
      end
      if preferred_weapon == gname then
        score = score + 10000
      end
      if score < worst_score or (score == worst_score and worst_name and gname > worst_name) then
        worst_slot = slot
        worst_score = score
        worst_name = gname
      end
    end
  end

  return worst_slot, worst_score
end

local function equip_best_armor(armor_inv, main_inv)
  if not (armor_inv and armor_inv.valid) then
    return nil
  end
  local best_idx = nil
  local best_score = armor_inv[1].valid_for_read and armor_score(armor_inv[1].name) or -1
  local best_name = armor_inv[1].valid_for_read and armor_inv[1].name or nil

  for idx = 1, #main_inv do
    local st = main_inv[idx]
    if st.valid_for_read and st.prototype.type == "armor" then
      local sc = armor_score(st.name)
      if sc > best_score or (sc == best_score and best_name and st.name < best_name) then
        best_idx = idx
        best_score = sc
        best_name = st.name
      end
    end
  end

  if best_idx then
    armor_inv[1].swap_stack(main_inv[best_idx])
  end
  return armor_inv[1].valid_for_read and armor_inv[1].name or nil
end

local function find_best_ammo_in_main(gun_proto, main_inv)
  local best_idx = nil
  local best_score = -1
  local best_name = nil
  for idx = 1, #main_inv do
    local st = main_inv[idx]
    if st.valid_for_read and is_ammo_compatible(gun_proto, st.prototype) then
      local sc = ammo_score(st.name)
      if sc > best_score or (sc == best_score and best_name and st.name < best_name) then
        best_idx = idx
        best_score = sc
        best_name = st.name
      end
    end
  end
  return best_idx, best_score, best_name
end

local function top_up_ammo_slot(ammo_slot, main_inv)
  if not ammo_slot.valid_for_read then
    return
  end
  local target_name = ammo_slot.name
  local max_stack = ammo_slot.prototype.stack_size or 200
  if ammo_slot.count >= max_stack then
    return
  end
  for idx = 1, #main_inv do
    if ammo_slot.count >= max_stack then
      break
    end
    local st = main_inv[idx]
    if st.valid_for_read and st.name == target_name then
      local need = max_stack - ammo_slot.count
      local amt = math.min(need, st.count)
      if amt > 0 then
        ammo_slot.transfer_stack(st, amt)
      end
    end
  end
end

local function get_gun_range(gun_proto)
  local ap = gun_proto and gun_proto.attack_parameters
  if ap and type(ap.range) == "number" and ap.range > 0 then
    return ap.range
  end
  return 15
end

--- Inspect entity's currently selected gun slot, compatible ammo, and effective range.
function combat.get_active_weapon_info(entity)
  if not (entity and entity.valid) then
    return { slot = nil, gun_name = nil, ammo_name = nil, ammo_count = 0, range = 15, has_ammo = false }
  end
  local guns_inv = entity.get_inventory(defines.inventory.character_guns)
  local ammo_inv = entity.get_inventory(defines.inventory.character_ammo)
  local slot = entity.selected_gun_index or 1
  if not (guns_inv and guns_inv.valid and ammo_inv and ammo_inv.valid) then
    return { slot = slot, gun_name = nil, ammo_name = nil, ammo_count = 0, range = 15, has_ammo = false }
  end

  local gstack = guns_inv[slot]
  if not (gstack and gstack.valid_for_read) then
    return { slot = slot, gun_name = nil, ammo_name = nil, ammo_count = 0, range = 15, has_ammo = false }
  end

  local astack = ammo_inv[slot]
  local ammo_name = nil
  local ammo_count = 0
  local has_ammo = false
  if astack and astack.valid_for_read and is_ammo_compatible(gstack.prototype, astack.prototype) then
    ammo_name = astack.name
    ammo_count = astack.count
    has_ammo = ammo_count > 0
  end

  return {
    slot = slot,
    gun_name = gstack.name,
    ammo_name = ammo_name,
    ammo_count = ammo_count,
    range = get_gun_range(gstack.prototype),
    has_ammo = has_ammo,
  }
end

--- Return a JSON-safe summary table of bot combat equipment and state.
function combat.get_combat_info(bot)
  local c = combat.ensure_bot(bot)
  local entity = bot.entity
  if not (entity and entity.valid) then
    return {
      weapon = nil,
      selected_gun_index = nil,
      ammo_name = nil,
      ammo_count = 0,
      armor = nil,
      max_health = nil,
      in_combat = false,
      auto_defend = c.auto_defend ~= false,
      preferred_weapon = c.preferred_weapon,
    }
  end

  local active = combat.get_active_weapon_info(entity)
  local armor_inv = entity.get_inventory(defines.inventory.character_armor)
  local armor_name = (armor_inv and armor_inv.valid and armor_inv[1].valid_for_read) and armor_inv[1].name or nil

  return {
    weapon = active.gun_name,
    selected_gun_index = active.slot,
    ammo_name = active.ammo_name,
    ammo_count = active.ammo_count,
    armor = armor_name,
    max_health = state.round2(entity.max_health),
    in_combat = c.in_combat == true,
    auto_defend = c.auto_defend ~= false,
    preferred_weapon = c.preferred_weapon,
  }
end

--- Immediately equip best armor, guns, and safe compatible ammo; select active gun slot.
function combat.equip_best_gear(bot, preferred_weapon)
  if not (bot and bot.entity and bot.entity.valid) then
    return { ok = false, error = "bot_invalid", bot_id = bot and bot.id or nil }
  end
  local c = combat.ensure_bot(bot)

  if preferred_weapon ~= nil then
    if type(preferred_weapon) ~= "string" then
      return { ok = false, error = "invalid_weapon" }
    end
    local trimmed = preferred_weapon:match("^%s*(.-)%s*$")
    local lower = string.lower(trimmed)
    if lower == "" or lower == "best" or lower == "auto" then
      c.preferred_weapon = nil
    else
      local proto = prototypes.item[lower]
      if not (proto and proto.type == "gun") then
        return { ok = false, error = "unknown_weapon", weapon = trimmed }
      end
      c.preferred_weapon = lower
    end
  end

  local entity = bot.entity
  local main_inv = entity.get_main_inventory()
  local guns_inv = entity.get_inventory(defines.inventory.character_guns)
  local ammo_inv = entity.get_inventory(defines.inventory.character_ammo)
  local armor_inv = entity.get_inventory(defines.inventory.character_armor)
  if not (main_inv and main_inv.valid and guns_inv and guns_inv.valid and ammo_inv and ammo_inv.valid) then
    return { ok = false, error = "missing_inventories" }
  end

  local pref = c.preferred_weapon
  local armor_name = equip_best_armor(armor_inv, main_inv)

  -- Return orphan or incompatible ammo back to main inventory first.
  for j = 1, #ammo_inv do
    local astack = ammo_inv[j]
    local gstack = guns_inv[j]
    if astack.valid_for_read then
      if not (gstack and gstack.valid_for_read) or not is_ammo_compatible(gstack.prototype, astack.prototype) then
        move_stack_to_inventory(astack, main_inv)
      end
    end
  end

  -- Track distinct currently equipped guns.
  local equipped_names = {}
  for slot = 1, #guns_inv do
    if guns_inv[slot].valid_for_read then
      equipped_names[guns_inv[slot].name] = true
    end
  end

  -- Fill empty gun slots with best distinct guns from main inventory.
  for slot = 1, #guns_inv do
    if not guns_inv[slot].valid_for_read then
      local cand_idx, _, cand_name = find_best_gun_in_main(main_inv, equipped_names, ammo_inv, guns_inv, pref)
      if not cand_idx then
        break
      end
      if guns_inv[slot].transfer_stack(main_inv[cand_idx], 1) then
        equipped_names[cand_name] = true
      end
    end
  end

  -- Replace lower-ranked equipped guns if main inventory holds strictly better ones.
  for _ = 1, #guns_inv do
    local cand_idx, cand_score, cand_name = find_best_gun_in_main(main_inv, equipped_names, ammo_inv, guns_inv, pref)
    if not cand_idx then
      break
    end
    local worst_slot, worst_score = find_worst_equipped_slot(guns_inv, ammo_inv, main_inv, pref)
    if not worst_slot or cand_score <= worst_score then
      break
    end
    local old_name = guns_inv[worst_slot].name
    if ammo_inv[worst_slot].valid_for_read then
      move_stack_to_inventory(ammo_inv[worst_slot], main_inv)
    end
    if move_stack_to_inventory(guns_inv[worst_slot], main_inv) then
      equipped_names[old_name] = nil
      if guns_inv[worst_slot].transfer_stack(main_inv[cand_idx], 1) then
        equipped_names[cand_name] = true
      end
    else
      break
    end
  end

  -- Pair compatible safe ammo into gun slots in weapon priority order.
  local slot_order = {}
  for slot = 1, #guns_inv do
    if guns_inv[slot].valid_for_read then
      slot_order[#slot_order + 1] = slot
    end
  end
  table.sort(slot_order, function(a, b)
    local ga = guns_inv[a].name
    local gb = guns_inv[b].name
    local sa = gun_score(ga) + ((pref == ga) and 10000 or 0)
    local sb = gun_score(gb) + ((pref == gb) and 10000 or 0)
    if sa ~= sb then
      return sa > sb
    end
    return a < b
  end)

  for order_idx, slot in ipairs(slot_order) do
    local gstack = guns_inv[slot]
    local gproto = gstack.prototype
    local astack = ammo_inv[slot]
    local best_idx, best_ammo_sc, best_ammo_name = find_best_ammo_in_main(gproto, main_inv)
    if best_idx then
      if astack.valid_for_read and astack.name ~= best_ammo_name and best_ammo_sc > ammo_score(astack.name) then
        move_stack_to_inventory(astack, main_inv)
      end
      if not astack.valid_for_read then
        local src_idx = find_best_ammo_in_main(gproto, main_inv)
        if src_idx then
          astack.transfer_stack(main_inv[src_idx])
        end
      end
      top_up_ammo_slot(astack, main_inv)
    end

    -- Reclaim compatible ammo from lower-priority gun slots if this higher-priority gun has none.
    if not astack.valid_for_read then
      for later_idx = #slot_order, order_idx + 1, -1 do
        local other_slot = slot_order[later_idx]
        local other_ammo = ammo_inv[other_slot]
        if other_ammo.valid_for_read and is_ammo_compatible(gproto, other_ammo.prototype) then
          if astack.transfer_stack(other_ammo) then
            break
          end
        end
      end
    end
  end

  -- Select best loaded gun slot (or explicit preferred_weapon if present).
  local selected_slot = entity.selected_gun_index or 1
  local best_sel_score = -1
  for slot = 1, #guns_inv do
    local gstack = guns_inv[slot]
    if gstack.valid_for_read then
      local astack = ammo_inv[slot]
      local has_ammo = astack.valid_for_read and is_ammo_compatible(gstack.prototype, astack.prototype)
      local score = gun_score(gstack.name)
      if has_ammo then
        score = score + 10000 + ammo_score(astack.name)
      end
      if pref == gstack.name then
        score = score + 100000
      end
      if score > best_sel_score then
        best_sel_score = score
        selected_slot = slot
      end
    end
  end
  if selected_slot >= 1 and selected_slot <= #guns_inv then
    entity.selected_gun_index = selected_slot
  end

  c.equip_dirty = false
  c.last_equip_tick = game.tick

  local active = combat.get_active_weapon_info(entity)
  return {
    ok = true,
    bot_id = bot.id,
    weapon = active.gun_name,
    selected_gun_index = active.slot,
    ammo_name = active.ammo_name,
    ammo_count = active.ammo_count,
    armor = armor_name,
    preferred_weapon = c.preferred_weapon,
    tick = game.tick,
  }
end

--- Clear character shooting state and in_combat tracking.
function combat.stop_shooting(bot)
  if not bot then
    return
  end
  local c = combat.ensure_bot(bot)
  c.in_combat = false
  c.target_entity = nil
  if bot.entity and bot.entity.valid then
    bot.entity.shooting_state = {
      state = defines.shooting.not_shooting,
      position = bot.entity.position,
    }
  end
end

local function emit_combat_alert(bot, c, msg)
  if game.tick - (c.last_alert_tick or 0) >= 600 then
    c.last_alert_tick = game.tick
    chat.say(bot.id, msg)
  end
end

--- Automatically consume 1 raw-fish from main inventory when injured below 65% HP.
function combat.maybe_heal(bot)
  local entity = bot.entity
  if not (entity and entity.valid) then
    return false
  end
  local c = combat.ensure_bot(bot)
  if entity.max_health <= 0 or entity.health >= entity.max_health * 0.65 then
    return false
  end
  if game.tick - (c.last_heal_tick or 0) < 30 then
    return false
  end
  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) or main_inv.get_item_count("raw-fish") < 1 then
    return false
  end
  local removed = main_inv.remove({ name = "raw-fish", count = 1 })
  if removed > 0 then
    entity.health = math.min(entity.max_health, entity.health + 80)
    c.last_heal_tick = game.tick
    return true
  end
  return false
end

--- Keep weapon armed and topped up when gear changed or magazine emptied.
function combat.ensure_loaded_weapon(bot)
  local entity = bot.entity
  if not (entity and entity.valid) then
    return combat.get_active_weapon_info(entity)
  end
  local c = combat.ensure_bot(bot)
  local info = combat.get_active_weapon_info(entity)
  if c.auto_equip ~= false then
    local periodic = ((game.tick + (bot.unit_number or 0)) % 60) == 0
    local empty_retry = (not info.has_ammo) and (game.tick - (c.last_equip_tick or 0) >= 30)
    if c.equip_dirty or empty_retry or periodic then
      combat.equip_best_gear(bot)
      info = combat.get_active_weapon_info(entity)
    end
  end
  return info
end

--- Find nearest military enemy within radius of center_pos.
function combat.find_nearest_threat(entity, center_pos, radius)
  if not (entity and entity.valid and center_pos) then
    return nil
  end
  return entity.surface.find_nearest_enemy({
    position = center_pos,
    max_distance = radius,
    force = entity.force,
  })
end

--- Compute a safe kiting position ~4.5 tiles directly away from enemy_pos.
function combat.compute_kite_pos(entity, enemy_pos, anchor_pos, max_radius)
  local pos = entity.position
  local dx = pos.x - enemy_pos.x
  local dy = pos.y - enemy_pos.y
  local len = math.sqrt(dx * dx + dy * dy)
  if len < 0.05 then
    dx = 1
    dy = 0
    len = 1
  end
  local step_dist = 4.5
  local tx = pos.x + (dx / len) * step_dist
  local ty = pos.y + (dy / len) * step_dist

  if anchor_pos and max_radius then
    local adx = tx - anchor_pos.x
    local ady = ty - anchor_pos.y
    local alen = math.sqrt(adx * adx + ady * ady)
    local cap = math.max(max_radius, 6)
    if alen > cap and alen > 0.05 then
      tx = anchor_pos.x + (adx / alen) * (cap - 1.0)
      ty = anchor_pos.y + (ady / alen) * (cap - 1.0)
    end
  end

  local safe = entity.surface.find_non_colliding_position("character", { x = tx, y = ty }, 4, 0.5)
  return safe or { x = tx, y = ty }
end

--- Actively engage a specific enemy entity (advance, shoot in range, kite if too close).
function combat.engage_target(bot, enemy, anchor_pos, anchor_radius)
  local entity = bot.entity
  local c = combat.ensure_bot(bot)
  if not (entity and entity.valid and enemy and enemy.valid) then
    combat.stop_shooting(bot)
    return "no_target"
  end

  combat.maybe_heal(bot)
  local info = combat.ensure_loaded_weapon(bot)
  local d = movement.dist(entity.position, enemy.position)

  if not info.has_ammo then
    combat.stop_shooting(bot)
    c.target_entity = enemy
    emit_combat_alert(bot, c, "Out of ammo! Need weapon/ammo.")
    if entity.vehicle == nil and d < 10.0 then
      local kite_pos = combat.compute_kite_pos(entity, enemy.position, anchor_pos, anchor_radius)
      movement.step(bot, kite_pos, 1.0)
    end
    return "no_ammo"
  end

  c.target_entity = enemy
  local range = info.range or 15

  if d <= range then
    entity.shooting_state = {
      state = defines.shooting.shooting_enemies,
      position = enemy.position,
    }
    c.in_combat = true
    if entity.vehicle == nil then
      if d < math.min(6.0, range * 0.45) then
        local kite_pos = combat.compute_kite_pos(entity, enemy.position, anchor_pos, anchor_radius)
        movement.step(bot, kite_pos, 1.0)
      else
        movement.clear(bot)
      end
    end
    return "shooting"
  end

  entity.shooting_state = {
    state = defines.shooting.not_shooting,
    position = entity.position,
  }
  c.in_combat = true
  if entity.vehicle == nil then
    local approach_radius = math.max(range - 3.0, 4.0)
    movement.step(bot, enemy.position, approach_radius)
  end
  return "advancing"
end

--- Reflexive self-defense for bots not running defend_area or guard_player.
function combat.tick_self_defense(bot)
  local entity = bot.entity
  if not (entity and entity.valid) then
    return
  end
  local c = combat.ensure_bot(bot)

  local damaged = (c.last_health ~= nil and entity.health < c.last_health - 0.1)
  c.last_health = entity.health

  combat.maybe_heal(bot)
  local info = combat.ensure_loaded_weapon(bot)

  if c.auto_defend == false then
    combat.stop_shooting(bot)
    return
  end

  local enemy = c.target_entity
  local scan_range = math.max((info.range or 15) + 2, 16)
  local rescan = (enemy == nil) or (not enemy.valid) or (((game.tick + (bot.unit_number or 0)) % 6) == 0)
  if rescan then
    enemy = combat.find_nearest_threat(entity, entity.position, scan_range)
    c.target_entity = enemy
  end

  if not (enemy and enemy.valid) then
    local was_in_combat = c.in_combat
    if was_in_combat or entity.shooting_state.state ~= defines.shooting.not_shooting then
      combat.stop_shooting(bot)
      if was_in_combat and bot.active_task == nil then
        movement.clear(bot)
      end
    end
    return
  end

  local d = movement.dist(entity.position, enemy.position)
  if info.has_ammo and d <= (info.range or 15) then
    entity.shooting_state = {
      state = defines.shooting.shooting_enemies,
      position = enemy.position,
    }
    c.in_combat = true
    if damaged then
      emit_combat_alert(bot, c, "Under attack! Returning fire.")
    end
    if bot.active_task == nil and entity.vehicle == nil and d < 5.5 then
      local kite_pos = combat.compute_kite_pos(entity, enemy.position, nil, nil)
      movement.step(bot, kite_pos, 1.0)
    end
  else
    entity.shooting_state = {
      state = defines.shooting.not_shooting,
      position = entity.position,
    }
    c.in_combat = false
    if not info.has_ammo and d <= 12.0 then
      emit_combat_alert(bot, c, "Enemies nearby, but I'm out of ammo!")
    end
  end
end

return combat
