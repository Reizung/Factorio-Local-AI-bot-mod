-- Deterministic Bill-of-Materials (BOM) resolver and autonomous supply planner.
-- Strictly NO mutable file-local state in this module; all state lives in `storage`.

local state = require("scripts.state")
local supply = require("scripts.supply")

local planner = {}

local MAX_BOM_DEPTH = 6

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

local function sorted_recipe_names(force)
  local names = {}
  for rname, _ in pairs(force.recipes) do
    names[#names + 1] = rname
  end
  table.sort(names)
  return names
end

local function recipe_matches_crafting_cats(recipe, allowed_cats)
  local cats = recipe.categories
  if type(cats) ~= "table" or #cats == 0 then
    return allowed_cats["crafting"] == true
  end
  for _, cat in ipairs(cats) do
    if allowed_cats[cat] then
      return true
    end
  end
  return false
end

local function recipe_item_output_amount(recipe, item_name)
  local total = 0
  for _, prod in ipairs(recipe.products or {}) do
    if prod.type == "item" and prod.name == item_name then
      local amt = prod.amount or prod.amount_min or 1
      if amt > 0 then
        total = total + amt
      end
    end
  end
  return total
end

local function recipe_only_item_ingredients(recipe)
  local ings = recipe.ingredients or {}
  if #ings == 0 then
    return nil
  end
  local out = {}
  for _, ing in ipairs(ings) do
    if ing.type ~= "item" or not ing.name then
      return nil
    end
    out[#out + 1] = {
      name = ing.name,
      amount = ing.amount or 1,
    }
  end
  table.sort(out, function(a, b)
    return a.name < b.name
  end)
  return out
end

--- Find an enabled hand-craftable recipe producing item_name using only item ingredients.
function planner.find_hand_recipe(entity, item_name)
  if not (entity and entity.valid and item_name) then
    return nil
  end
  local force = entity.force
  local allowed_cats = entity.prototype and entity.prototype.crafting_categories or { crafting = true }

  local function check_recipe(rec)
    if not (rec and rec.valid and rec.enabled) then
      return nil
    end
    if not recipe_matches_crafting_cats(rec, allowed_cats) then
      return nil
    end
    local out_amt = recipe_item_output_amount(rec, item_name)
    if out_amt <= 0 then
      return nil
    end
    local ings = recipe_only_item_ingredients(rec)
    if not ings then
      return nil
    end
    return {
      recipe_name = rec.name,
      ingredients = ings,
      output_per_craft = out_amt,
    }
  end

  local direct = check_recipe(force.recipes[item_name])
  if direct then
    return direct
  end

  for _, rname in ipairs(sorted_recipe_names(force)) do
    local res = check_recipe(force.recipes[rname])
    if res then
      return res
    end
  end
  return nil
end

--- Find an enabled smelting recipe producing item_name from a single item ingredient.
function planner.find_smelting_recipe(force, item_name)
  if not (force and force.valid and item_name) then
    return nil
  end

  local function check_smelt(rec)
    if not (rec and rec.valid and rec.enabled) then
      return nil
    end
    local is_smelting = false
    for _, cat in ipairs(rec.categories or {}) do
      if cat == "smelting" then
        is_smelting = true
        break
      end
    end
    if not is_smelting then
      return nil
    end
    local ings = rec.ingredients or {}
    if #ings ~= 1 or ings[1].type ~= "item" then
      return nil
    end
    local out_amt = recipe_item_output_amount(rec, item_name)
    if out_amt <= 0 then
      return nil
    end
    return {
      recipe_name = rec.name,
      input_item = ings[1].name,
      input_per_craft = ings[1].amount or 1,
      output_per_craft = out_amt,
    }
  end

  local direct = check_smelt(force.recipes[item_name])
  if direct then
    return direct
  end

  for _, rname in ipairs(sorted_recipe_names(force)) do
    local res = check_smelt(force.recipes[rname])
    if res then
      return res
    end
  end
  return nil
end

--- Return hand-mineable natural entity/resource argument for mine_resource, or nil if not a natural resource.
function planner.get_mineable_resource_name(item_name)
  if item_name == "wood" then
    return "wood"
  end
  if item_name == "stone" then
    return "stone"
  end
  local proto = prototypes.entity[item_name]
  if proto
    and (proto.type == "resource" or proto.type == "tree" or proto.type == "simple-entity")
    and proto.mineable_properties
    and proto.mineable_properties.minable
    and proto.mineable_properties.required_fluid == nil
  then
    return item_name
  end
  return nil
end

local function has_compatible_furnace(surface, force, center, radius, input_item, output_item)
  local furnaces = surface.find_entities_filtered({
    position = center,
    radius = radius,
    type = "furnace",
  })
  local found = false
  local all_need_fuel = true

  for _, f in ipairs(furnaces) do
    if f.valid and (f.force == force or f.force.name == "neutral") then
      local cats = f.prototype.crafting_categories
      if cats and cats["smelting"] then
        local in_inv = f.get_inventory(defines.inventory.crafter_input)
        local out_inv = f.get_output_inventory()
        if in_inv and in_inv.valid and out_inv and out_inv.valid then
          local in_ok = in_inv.is_empty() or in_inv.get_item_count(input_item) > 0
          local out_ok = out_inv.is_empty() or out_inv.get_item_count(output_item) > 0
          if in_ok and out_ok then
            found = true
            local finv = f.get_fuel_inventory()
            if not finv or not finv.valid then
              all_need_fuel = false
            elseif (not finv.is_empty()) or (f.burner and f.burner.remaining_burning_fuel > 0) then
              all_need_fuel = false
            end
          end
        end
      end
    end
  end

  return found, found and all_need_fuel
end

local function copy_inventory_counts(entity)
  local counts = {}
  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    return counts
  end
  for _, st in ipairs(main_inv.get_contents()) do
    if st.name and (st.count or 0) > 0 then
      counts[st.name] = (counts[st.name] or 0) + st.count
    end
  end
  return counts
end

local function needs_smelting_in_chain(entity, item_name, depth, visited)
  if depth > MAX_BOM_DEPTH or visited[item_name] then
    return false
  end
  if planner.get_mineable_resource_name(item_name) ~= nil then
    return false
  end
  if planner.find_smelting_recipe(entity.force, item_name) ~= nil then
    return true
  end
  local hrec = planner.find_hand_recipe(entity, item_name)
  if not hrec then
    return false
  end
  visited[item_name] = true
  for _, ing in ipairs(hrec.ingredients) do
    if needs_smelting_in_chain(entity, ing.name, depth + 1, visited) then
      visited[item_name] = nil
      return true
    end
  end
  visited[item_name] = nil
  return false
end

--- Order needed items deterministically, prioritizing raw-buildable foundations (e.g. stone-furnace) first.
function planner.order_needed_items(entity, needed_map)
  local items = state.sorted_keys(needed_map)
  local cache = {}
  for _, name in ipairs(items) do
    cache[name] = needs_smelting_in_chain(entity, name, 0, {})
  end
  table.sort(items, function(a, b)
    local a_is_furnace = (a == "stone-furnace" or a == "steel-furnace") and 0 or 1
    local b_is_furnace = (b == "stone-furnace" or b == "steel-furnace") and 0 or 1
    if a_is_furnace ~= b_is_furnace then
      return a_is_furnace < b_is_furnace
    end
    local a_smelt = cache[a] and 1 or 0
    local b_smelt = cache[b] and 1 or 0
    if a_smelt ~= b_smelt then
      return a_smelt < b_smelt
    end
    return a < b
  end)
  return items
end

--- Compute aggregate intermediate & raw material deficit map across all missing items.
local function estimate_bom_deficits(entity, needed_map, center, supply_radius, scan_totals)
  local inv_sim = copy_inventory_counts(entity)
  local total_needed = {}
  local raw_needed = {}

  local function expand(item_name, qty, depth)
    if qty <= 0 or depth > MAX_BOM_DEPTH then
      return
    end
    local have = inv_sim[item_name] or 0
    local used = math.min(have, qty)
    inv_sim[item_name] = have - used
    local miss = qty - used
    if miss <= 0 then
      return
    end

    total_needed[item_name] = (total_needed[item_name] or 0) + miss

    -- If already sitting in chests/belts/outputs nearby, don't expand further into smelting/ore for leaf counts
    local avail_world = scan_totals[item_name] or 0
    if depth > 0 and avail_world > 0 then
      local take = math.min(avail_world, miss)
      scan_totals[item_name] = avail_world - take
      miss = miss - take
      if miss <= 0 then
        return
      end
    end

    local hrec = planner.find_hand_recipe(entity, item_name)
    if hrec then
      local crafts = math.ceil(miss / hrec.output_per_craft)
      for _, ing in ipairs(hrec.ingredients) do
        expand(ing.name, crafts * ing.amount, depth + 1)
      end
      return
    end

    local srec = planner.find_smelting_recipe(entity.force, item_name)
    if srec then
      local crafts = math.ceil(miss / srec.output_per_craft)
      expand(srec.input_item, crafts * srec.input_per_craft, depth + 1)
      return
    end

    raw_needed[item_name] = (raw_needed[item_name] or 0) + miss
  end

  local world_copy = {}
  for k, v in pairs(scan_totals or {}) do
    world_copy[k] = v
  end
  scan_totals = world_copy

  for _, item_name in ipairs(planner.order_needed_items(entity, needed_map)) do
    local qty = needed_map[item_name] or 0
    if qty > 0 then
      expand(item_name, qty, 0)
    end
  end

  return total_needed, raw_needed
end

--- Choose the next concrete supply/craft/smelt/mine step to resolve needed_map.
function planner.decide_next_step(bot, needed_map, opts)
  if not (bot and bot.entity and bot.entity.valid) then
    return nil
  end
  local entity = bot.entity
  local surface = entity.surface
  local force = entity.force
  local o = type(opts) == "table" and opts or {}
  local center = o.center or { x = entity.position.x, y = entity.position.y }
  local supply_radius = clamp(o.supply_radius, 64, 16, 128)
  local failed = type(o.failed) == "table" and o.failed or {}

  local scan = supply.scan_nearby_items(bot, {
    x = center.x,
    y = center.y,
    radius = supply_radius,
    category = "all",
  })
  local world_pool = (scan and scan.ok and scan.totals) or {}
  local inv_pool = copy_inventory_counts(entity)
  local estimated_totals = estimate_bom_deficits(entity, needed_map, center, supply_radius, world_pool)

  local function resolve_item(item_name, need_qty, depth, visited)
    if need_qty <= 0 or depth > MAX_BOM_DEPTH or visited[item_name] then
      return nil
    end

    local have = inv_pool[item_name] or 0
    local used = math.min(have, need_qty)
    inv_pool[item_name] = have - used
    local missing = need_qty - used
    if missing <= 0 then
      return nil
    end

    -- 1. Check nearby chests / outputs / belts / ground first
    local in_world = world_pool[item_name] or 0
    if in_world > 0 and not failed["fetch:" .. item_name] then
      local want = math.min(in_world, math.max(missing, estimated_totals[item_name] or missing))
      return {
        action = "fetch_items",
        key = "fetch:" .. item_name,
        params = {
          item = item_name,
          count = math.max(1, want),
          x = center.x,
          y = center.y,
          radius = supply_radius,
        },
      }
    end

    visited[item_name] = true

    -- 2. Try hand-craftable recipe
    local hrec = planner.find_hand_recipe(entity, item_name)
    if hrec then
      local craftable = entity.get_craftable_count(hrec.recipe_name)
      local crafts_wanted = math.ceil(missing / hrec.output_per_craft)
      if depth == 0 and craftable >= 1 and not failed["craft:" .. hrec.recipe_name] then
        visited[item_name] = nil
        return {
          action = "craft_item",
          key = "craft:" .. hrec.recipe_name,
          params = {
            recipe_name = hrec.recipe_name,
            count = math.min(crafts_wanted, craftable),
          },
        }
      end

      for _, ing in ipairs(hrec.ingredients) do
        local sub = resolve_item(ing.name, crafts_wanted * ing.amount, depth + 1, visited)
        if sub then
          visited[item_name] = nil
          return sub
        end
      end

      craftable = entity.get_craftable_count(hrec.recipe_name)
      if craftable >= 1 and not failed["craft:" .. hrec.recipe_name] then
        visited[item_name] = nil
        return {
          action = "craft_item",
          key = "craft:" .. hrec.recipe_name,
          params = {
            recipe_name = hrec.recipe_name,
            count = math.min(crafts_wanted, craftable),
          },
        }
      end
    end

    -- 3. Try smelting recipe if a compatible furnace exists nearby
    local srec = planner.find_smelting_recipe(force, item_name)
    if srec and not failed["smelt:" .. item_name] then
      local has_furn, needs_fuel = has_compatible_furnace(surface, force, center, supply_radius, srec.input_item, item_name)
      if has_furn then
        local total_wanted = math.max(missing, estimated_totals[item_name] or missing)
        local crafts_needed = math.ceil(total_wanted / srec.output_per_craft)
        local ore_needed = crafts_needed * srec.input_per_craft

        local ore_sub = resolve_item(srec.input_item, ore_needed, depth + 1, visited)
        if ore_sub then
          visited[item_name] = nil
          return ore_sub
        end

        local fuel_avail = (inv_pool["coal"] or 0) + (inv_pool["wood"] or 0) + (inv_pool["solid-fuel"] or 0)
        if needs_fuel and fuel_avail < 2 then
          local coal_need = math.max(2, math.ceil(crafts_needed / 4))
          local fuel_sub = resolve_item("coal", coal_need, depth + 1, visited)
          if not fuel_sub then
            fuel_sub = resolve_item("wood", math.max(4, coal_need * 2), depth + 1, visited)
          end
          if fuel_sub then
            visited[item_name] = nil
            return fuel_sub
          end
        end

        visited[item_name] = nil
        return {
          action = "smelt_items",
          key = "smelt:" .. item_name,
          params = {
            item = item_name,
            count = total_wanted,
            x = center.x,
            y = center.y,
            radius = supply_radius,
          },
        }
      end
    end

    -- 4. Try hand-mining raw resources (stone, wood, iron-ore, copper-ore, coal)
    local rname = planner.get_mineable_resource_name(item_name)
    if rname and not failed["mine:" .. item_name] then
      local total_want = math.max(missing, estimated_totals[item_name] or missing)
      visited[item_name] = nil
      return {
        action = "mine_resource",
        key = "mine:" .. item_name,
        params = {
          resource_name = rname,
          count = math.min(total_want, 40),
        },
      }
    end

    visited[item_name] = nil
    return nil
  end

  for _, item_name in ipairs(planner.order_needed_items(entity, needed_map)) do
    local qty = needed_map[item_name] or 0
    if qty > 0 then
      local step = resolve_item(item_name, qty, 0, {})
      if step then
        return step
      end
    end
  end

  return nil
end

--- Read-only BOM inspection for explicit items or nearby player/module ghosts.
function planner.analyze_bom(bot, params)
  if not (bot and bot.entity and bot.entity.valid) then
    return { ok = false, error = "bot_invalid", bot_id = bot and bot.id or nil }
  end
  local p = type(params) == "table" and params or {}
  local entity = bot.entity
  local surface = entity.surface
  local force = entity.force

  local center = supply.resolve_center(bot, p) or { x = entity.position.x, y = entity.position.y }
  local radius = clamp(p.radius, 32, 4, 96)
  local supply_radius = clamp(p.supply_radius, 64, 16, 128)

  local required = {}
  local ghost_count = 0

  if type(p.items) == "table" and next(p.items) ~= nil then
    for k, v in pairs(p.items) do
      local n = math.floor(tonumber(v) or 0)
      if type(k) == "string" and prototypes.item[k] and n > 0 then
        required[k] = (required[k] or 0) + n
      end
    end
  else
    local ghosts = surface.find_entities_filtered({
      name = "entity-ghost",
      position = center,
      radius = radius,
      force = force,
    })
    for _, g in ipairs(ghosts) do
      if g.valid and g.ghost_prototype and g.ghost_prototype.items_to_place_this
        and g.ghost_prototype.items_to_place_this[1]
      then
        local item_name = g.ghost_prototype.items_to_place_this[1].name
        required[item_name] = (required[item_name] or 0) + 1
        ghost_count = ghost_count + 1
      end
    end
  end

  local inv_counts = copy_inventory_counts(entity)
  local in_inventory = {}
  local missing_direct = {}
  for _, item_name in ipairs(state.sorted_keys(required)) do
    local req_qty = required[item_name]
    local have = inv_counts[item_name] or 0
    in_inventory[item_name] = have
    if have < req_qty then
      missing_direct[item_name] = req_qty - have
    end
  end

  local scan = supply.scan_nearby_items(bot, {
    x = center.x,
    y = center.y,
    radius = supply_radius,
    category = "all",
  })
  local available_nearby = (scan and scan.ok and scan.totals) or {}
  local _tot, raw_needed = estimate_bom_deficits(entity, required, center, supply_radius, available_nearby)
  local next_action = planner.decide_next_step(bot, missing_direct, {
    center = center,
    supply_radius = supply_radius,
  })

  return {
    ok = true,
    bot_id = bot.id,
    center = state.round_pos(center),
    radius = radius,
    ghost_count = ghost_count,
    required = required,
    in_inventory = in_inventory,
    missing_direct = missing_direct,
    raw_needed = raw_needed,
    available_nearby = available_nearby,
    next_action = next_action,
    tick = game.tick,
  }
end

return planner
