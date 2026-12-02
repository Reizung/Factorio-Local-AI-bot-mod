-- Technology / research awareness and automated science pack lab supplying.
-- Strictly NO mutable file-local state in this module.

local state = require("scripts.state")
local movement = require("scripts.movement")
local supply = require("scripts.supply")

local research = {}

local function is_trigger_tech(tech)
  local ok_proto, proto = pcall(function()
    return tech.prototype
  end)
  if ok_proto and proto then
    local ok_trig, trig = pcall(function()
      return proto.research_trigger
    end)
    if ok_trig and trig ~= nil then
      return true
    end
  end
  return false
end

local function is_tech_researchable(tech)
  if not (tech and tech.valid and tech.enabled and not tech.researched) then
    return false
  end
  if is_trigger_tech(tech) then
    return false
  end
  for _, prereq in pairs(tech.prerequisites) do
    if prereq and prereq.valid and not prereq.researched then
      return false
    end
  end
  return true
end

local function extract_required_packs(tech)
  local packs = {}
  if not (tech and tech.valid) then
    return packs
  end
  for _, ing in ipairs(tech.research_unit_ingredients or {}) do
    if ing and ing.name and (ing.amount or 0) > 0 then
      packs[#packs + 1] = ing.name
    end
  end
  return packs
end

--- Build a compact deterministic research summary for FactorySummary & alerts.
function research.get_summary(surface, force)
  if not (force and force.valid) then
    return { current = nil, labs = 0, required_packs = {}, available = {} }
  end

  local labs = (surface and surface.valid) and surface.count_entities_filtered({
    type = "lab",
    force = force,
  }) or 0

  local cur_tech = force.current_research
  local current = nil
  local req_packs = {}
  if cur_tech and cur_tech.valid then
    current = {
      name = cur_tech.name,
      progress = state.round2((force.research_progress or 0) * 100),
      level = cur_tech.level,
    }
    req_packs = extract_required_packs(cur_tech)
  end

  local available = {}
  local all_techs = force.technologies
  for _, tname in ipairs(state.sorted_keys(all_techs)) do
    local t = all_techs[tname]
    if is_tech_researchable(t) then
      local pack_count = #(t.research_unit_ingredients or {})
      available[#available + 1] = {
        name = t.name,
        pack_tiers = pack_count,
        unit_count = t.research_unit_count,
      }
    end
  end

  table.sort(available, function(a, b)
    if a.pack_tiers ~= b.pack_tiers then
      return a.pack_tiers < b.pack_tiers
    end
    if a.unit_count ~= b.unit_count then
      return a.unit_count < b.unit_count
    end
    return a.name < b.name
  end)

  local top_avail = {}
  for i = 1, math.min(#available, 6) do
    top_avail[i] = available[i].name
  end

  return {
    current = current,
    labs = labs,
    required_packs = req_packs,
    available = top_avail,
  }
end

--- Set or enqueue active technology research for a force.
function research.set_research(force, params)
  if not (force and force.valid) then
    return { ok = false, error = "invalid_force" }
  end
  local p = type(params) == "table" and params or {}
  local tech_name = p.technology or p.tech_name or p.name
  if type(tech_name) ~= "string" or tech_name == "" then
    return { ok = false, error = "missing_technology" }
  end
  tech_name = tech_name:match("^%s*(.-)%s*$")
  local tech = force.technologies[tech_name]
  if not (tech and tech.valid) then
    return { ok = false, error = "unknown_technology", technology = tech_name }
  end
  if not tech.enabled then
    return { ok = false, error = "technology_disabled", technology = tech_name }
  end
  if tech.researched then
    return { ok = false, error = "already_researched", technology = tech_name }
  end
  if is_trigger_tech(tech) then
    return { ok = false, error = "trigger_technology_not_queueable", technology = tech_name }
  end
  for _, prereq in pairs(tech.prerequisites) do
    if prereq and prereq.valid and not prereq.researched then
      return {
        ok = false,
        error = "missing_prerequisite",
        technology = tech_name,
        prerequisite = prereq.name,
      }
    end
  end

  if p.replace == true then
    pcall(function()
      force.research_queue = {}
    end)
  end

  local added = force.add_research(tech)
  if not added then
    return { ok = false, error = "add_research_failed", technology = tech_name }
  end

  local cur = force.current_research
  return {
    ok = true,
    technology = tech.name,
    current_research = cur and cur.name or nil,
    required_packs = extract_required_packs(cur or tech),
    tick = game.tick,
  }
end

function research.validate_supply_labs(bot, params)
  local p = type(params) == "table" and params or {}
  if not p.queue and bot.entity.vehicle ~= nil then
    return nil, nil, { ok = false, error = "bot_in_vehicle" }
  end

  local force = bot.entity.force
  local packs = {}
  if type(p.packs) == "table" and #p.packs > 0 then
    for _, pname in ipairs(p.packs) do
      if type(pname) == "string" and prototypes.item[pname] then
        packs[#packs + 1] = pname
      end
    end
  elseif type(p.pack) == "string" and prototypes.item[p.pack] then
    packs = { p.pack }
  elseif force.current_research and force.current_research.valid then
    packs = extract_required_packs(force.current_research)
  end
  if #packs == 0 then
    packs = { "automation-science-pack" }
  end

  local packs_per_lab = math.min(math.max(math.floor(tonumber(p.packs_per_lab or p.count) or 10), 1), 100)
  local radius = math.min(math.max(tonumber(p.radius) or 64, 8), 128)
  local supply_radius = math.min(math.max(tonumber(p.supply_radius) or 64, 16), 128)

  return {
    packs = packs,
    packs_per_lab = packs_per_lab,
    radius = radius,
    supply_radius = supply_radius,
  }, {
    packs_loaded = 0,
    sub_task = nil,
    failed_fetch = {},
    visited_labs = {},
  }, nil
end

function research.tick_supply_labs(bot, task, finish_fn)
  local entity = bot.entity
  if entity.vehicle ~= nil then
    finish_fn(bot, "failed", "bot_in_vehicle")
    return
  end

  local surface = entity.surface
  local force = entity.force
  local main_inv = entity.get_main_inventory()
  if not (main_inv and main_inv.valid) then
    finish_fn(bot, "failed", "missing_inventory")
    return
  end

  if task.state.sub_task ~= nil then
    supply.tick_fetch_items(bot, task.state.sub_task.task, function(sub_bot, status, _reason, _details)
      movement.clear(sub_bot)
      local key = task.state.sub_task.key
      task.state.sub_task = nil
      if status ~= "completed" then
        task.state.failed_fetch[key] = true
      end
    end)
    return
  end

  local labs = surface.find_entities_filtered({
    type = "lab",
    position = entity.position,
    radius = task.params.radius,
    force = force,
  })
  if #labs == 0 then
    finish_fn(bot, "failed", "no_labs_found")
    return
  end

  table.sort(labs, function(a, b)
    return (a.unit_number or 0) < (b.unit_number or 0)
  end)

  for _, lab in ipairs(labs) do
    if lab.valid and not task.state.visited_labs[lab.unit_number] then
      local lab_inv = lab.get_inventory(defines.inventory.lab_input)
      local missing_here = {}
      if lab_inv and lab_inv.valid then
        for _, pname in ipairs(task.params.packs) do
          local cur = lab_inv.get_item_count(pname)
          local need = task.params.packs_per_lab - cur
          if need > 0 then
            missing_here[#missing_here + 1] = { name = pname, need = need }
          end
        end
      end

      if #missing_here == 0 then
        task.state.visited_labs[lab.unit_number] = true
      else
        -- Try fetching any missing science packs we don't carry yet
        for _, m in ipairs(missing_here) do
          local have = main_inv.get_item_count(m.name)
          if have < m.need and not task.state.failed_fetch[m.name] then
            local tp, ts, err = supply.validate_fetch_items(bot, {
              item = m.name,
              count = m.need - have,
              radius = task.params.supply_radius,
            })
            if not err then
              task.state.sub_task = { key = m.name, task = { type = "fetch_items", params = tp, state = ts } }
              return
            else
              task.state.failed_fetch[m.name] = true
            end
          end
        end

        local can_insert_any = false
        for _, m in ipairs(missing_here) do
          if main_inv.get_item_count(m.name) > 0 then
            can_insert_any = true
            break
          end
        end

        if not can_insert_any then
          task.state.visited_labs[lab.unit_number] = true
        else
          if movement.dist_to_bbox(entity.position, lab.bounding_box) > 5.0 then
            local st, _reason = movement.step(bot, lab.position, 3.5)
            if st == "failed" then
              task.state.visited_labs[lab.unit_number] = true
            end
            return
          end

          movement.clear(bot)
          for _, m in ipairs(missing_here) do
            local have = main_inv.get_item_count(m.name)
            local give = math.min(have, m.need)
            if give > 0 and lab_inv and lab_inv.valid then
              local inserted = lab_inv.insert({ name = m.name, count = give })
              if inserted > 0 then
                main_inv.remove({ name = m.name, count = inserted })
                task.state.packs_loaded = task.state.packs_loaded + inserted
              end
            end
          end
          task.state.visited_labs[lab.unit_number] = true
          return
        end
      end
    end
  end

  if task.state.packs_loaded == 0 then
    -- Check if labs were already full vs packs missing
    local all_satisfied = true
    for _, lab in ipairs(labs) do
      if lab.valid then
        local lab_inv = lab.get_inventory(defines.inventory.lab_input)
        if lab_inv and lab_inv.valid then
          for _, pname in ipairs(task.params.packs) do
            if lab_inv.get_item_count(pname) == 0 then
              all_satisfied = false
              break
            end
          end
        end
      end
      if not all_satisfied then break end
    end
    if not all_satisfied then
      finish_fn(bot, "failed", "science_packs_not_found", { packs = task.params.packs })
      return
    end
  end

  finish_fn(bot, "completed", nil, {
    packs_loaded = task.state.packs_loaded,
    labs = #labs,
  })
end

return research
