-- Headless Factorio 2.1 test scenario for ai-companion (Milestone 1 + 2).
-- Uses `storage` only and signals completion via script.finish_test(passed).

local function fail(msg)
  log("[AI_COMPANION_TEST] FAILED: " .. tostring(msg))
  script.finish_test(false)
end

local function assert_true(cond, msg)
  if not cond then
    error(msg or "assertion failed", 2)
  end
end

local function assert_eq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("%s (expected %s, got %s)", msg or "equality failed", tostring(expected), tostring(actual)), 2)
  end
end

local function dist(a, b)
  local dx = b.x - a.x
  local dy = b.y - a.y
  return math.sqrt(dx * dx + dy * dy)
end

local function call_ai(action, params)
  return remote.call("ai_companion", "dispatch", action, params or {})
end

local function find_bot_entity(surface, bot_id)
  local st = call_ai("get_state", { bot_id = bot_id })
  assert_true(st and st.ok == true and st.valid == true, "bot state invalid for " .. tostring(bot_id))
  if st.vehicle and st.vehicle.unit_number then
    local vehs = surface.find_entities_filtered({
      type = { "car", "locomotive", "spider-vehicle" },
      position = st.position,
      radius = 5,
    })
    for _, v in ipairs(vehs) do
      if v.valid and v.unit_number == st.vehicle.unit_number then
        local drv = v.get_driver()
        if drv and drv.valid and drv.unit_number == st.unit_number then
          return drv
        end
        if v.type == "car" or v.type == "spider-vehicle" then
          local pass = v.get_passenger()
          if pass and pass.valid and pass.unit_number == st.unit_number then
            return pass
          end
        end
      end
    end
  end
  local chars = surface.find_entities_filtered({
    name = "character",
    position = st.position,
    radius = 3,
  })
  for _, ent in ipairs(chars) do
    if ent.valid and ent.unit_number == st.unit_number then
      return ent
    end
  end
  error("failed to locate character entity for bot " .. tostring(bot_id), 2)
end

local function find_entity_by_unit(surface, name, unit_number)
  local ents = surface.find_entities_filtered({ name = name })
  for _, ent in ipairs(ents) do
    if ent.valid and ent.unit_number == unit_number then
      return ent
    end
  end
  return nil
end

local function get_first_connected_player()
  local list = {}
  for _, p in pairs(game.connected_players) do
    if p and p.valid and p.connected then
      list[#list + 1] = p
    end
  end
  table.sort(list, function(a, b)
    return a.index < b.index
  end)
  return list[1]
end

local function prepare_arena(surface)
  surface.request_to_generate_chunks({ x = 0, y = 0 }, 3)
  surface.force_generate_chunk_requests()

  local tiles = {}
  for x = -35, 60 do
    for y = -28, 28 do
      local t = surface.get_tile(x, y)
      if not t.valid or t.collides_with("water_tile") or t.collides_with("player") then
        tiles[#tiles + 1] = { name = "grass-1", position = { x = x, y = y } }
      end
    end
  end
  if #tiles > 0 then
    surface.set_tiles(tiles)
  end

  local blockers = surface.find_entities_filtered({
    area = { { -35, -28 }, { 60, 28 } },
    type = { "tree", "simple-entity", "cliff", "resource" },
  })
  for _, ent in ipairs(blockers) do
    if ent.valid then
      ent.destroy()
    end
  end
end

-- Stage 1: Milestone 1 basics & entity destruction ---------------------------

local function start_m1_basics(t)
  assert_true(remote.interfaces["ai_companion"] ~= nil, "ai_companion remote interface missing")

  local ping = remote.call("ai_companion", "ping")
  assert_true(ping and ping.ok == true, "ping failed")

  local initial_list = call_ai("list_bots")
  assert_true(initial_list and initial_list.ok == true, "initial list_bots failed")
  assert_eq(#initial_list.bots, 0, "expected 0 bots initially")

  local spawn_bob = call_ai("spawn", {
    name = "Bob",
    role = "miner",
    mode = "autonomous",
    position = { x = 4, y = 0 },
  })
  assert_true(spawn_bob and spawn_bob.ok == true and spawn_bob.bot_id == "bob", "spawn Bob failed")

  local spawn_ada = call_ai("spawn", {
    name = "Ada",
    role = "builder",
    mode = "autonomous",
    position = { x = -4, y = 0 },
  })
  assert_true(spawn_ada and spawn_ada.ok == true and spawn_ada.bot_id == "ada", "spawn Ada failed")

  local list_res = call_ai("list_bots")
  assert_eq(#list_res.bots, 2, "expected 2 bots")
  assert_eq(list_res.bots[1].bot_id, "ada", "first sorted bot must be ada")
  assert_eq(list_res.bots[2].bot_id, "bob", "second sorted bot must be bob")

  local dup = call_ai("spawn", { name = "ada" })
  assert_true(dup and dup.ok == false and dup.error == "bot_already_exists", "duplicate spawn must fail")

  local ada_state = call_ai("get_state", { bot_id = "ada" })
  assert_true(ada_state and ada_state.ok == true and ada_state.valid == true, "get_state ada failed")
  assert_eq(ada_state.mode, "autonomous", "ada initial mode")
  assert_eq(ada_state.vehicle, nil, "ada vehicle must initially be nil")
  local encoded = helpers.table_to_json(ada_state)
  assert_true(type(encoded) == "string" and #encoded > 10, "table_to_json failed on ada state")

  local m1 = call_ai("set_mode", { bot_id = "ada", mode = "manual" })
  assert_true(m1 and m1.ok == true and m1.mode == "manual", "set_mode manual failed")
  local m_bad = call_ai("set_mode", { bot_id = "ada", mode = "invalid_mode" })
  assert_true(m_bad and m_bad.ok == false, "invalid_mode must fail")

  local stop_bob = call_ai("stop", { bot_id = "bob" })
  assert_true(stop_bob and stop_bob.ok == true and stop_bob.mode == "stopped", "stop bob failed")

  local say_res = call_ai("say", { bot_id = "ada", message = "Testing M2!" })
  assert_true(say_res and say_res.ok == true, "say failed")

  -- Chat addressing & small-talk filtering checks
  local c_small = call_ai("simulate_chat", {
    player_name = "Alice",
    player_index = 1,
    position = { x = 3, y = -2 },
    message = "Should we expand iron production?",
  })
  assert_true(c_small and c_small.ok == true, "simulate_chat small talk failed")
  assert_eq(#c_small.entry.addressed_bots, 0, "small talk must address 0 bots")

  local c_ada = call_ai("simulate_chat", {
    player_name = "Alice",
    player_index = 1,
    position = { x = 3, y = -2 },
    message = "@Ada go to 2, 2",
  })
  assert_true(c_ada and c_ada.ok == true, "simulate_chat @Ada failed")
  assert_eq(#c_ada.entry.addressed_bots, 1, "@Ada must address exactly 1 bot")
  assert_eq(c_ada.entry.addressed_bots[1], "ada", "@Ada must resolve to ada")

  local c_all = call_ai("simulate_chat", {
    player_name = "Alice",
    player_index = 1,
    position = { x = 3, y = -2 },
    message = "@all stop",
  })
  assert_true(c_all and c_all.ok == true, "simulate_chat @all failed")
  assert_eq(#c_all.entry.addressed_bots, 2, "@all must address both ada and bob")
  assert_eq(c_all.entry.addressed_bots[1], "ada", "@all sorted first bot ada")
  assert_eq(c_all.entry.addressed_bots[2], "bob", "@all sorted second bot bob")

  local polled = call_ai("poll_chat", { since_id = 0 })
  assert_true(polled and polled.ok == true and #polled.messages >= 3, "poll_chat missing messages")
  assert_eq(polled.messages[#polled.messages - 1].player_name, "Alice", "sender name preserved")
  assert_eq(polled.messages[#polled.messages - 1].position.x, 3, "sender x preserved")
  assert_eq(polled.messages[#polled.messages - 1].position.y, -2, "sender y preserved")

  local bad_json = remote.call("ai_companion", "dispatch_json", nil, "{bad json")
  assert_true(bad_json and bad_json.ok == false and bad_json.error == "invalid_json", "malformed JSON must fail")

  local bad_action = remote.call("ai_companion", "dispatch_json", nil, '{"action":"nonexistent"}')
  assert_true(bad_action and bad_action.ok == false and bad_action.error == "unknown_action", "unknown action must fail")

  local surface = game.surfaces["nauvis"]
  local bob_ent = find_bot_entity(surface, "bob")
  bob_ent.destroy()
  t.stage = "m1_await_destroy"
  t.stage_start_tick = game.tick
end

local function step_m1_await_destroy(t)
  if game.tick < t.stage_start_tick + 2 then
    return
  end
  local bob_after = call_ai("get_state", { bot_id = "bob" })
  assert_true(bob_after and bob_after.ok == true, "get_state bob after destroy failed")
  assert_eq(bob_after.valid, false, "bob valid must be false after destroy")
  assert_eq(bob_after.mode, "stopped", "bob mode must be stopped after destroy")

  local surface = game.surfaces["nauvis"]
  prepare_arena(surface)
  local player = get_first_connected_player()
  if player and player.character and player.character.valid then
    player.character.teleport({ -25, -20 })
  end

  local ada_ent = find_bot_entity(surface, "ada")
  ada_ent.teleport({ 0, 0 })
  assert_true(call_ai("set_mode", { bot_id = "ada", mode = "autonomous" }).ok, "reset ada autonomous failed")

  -- Stage 2: move_to pathfinding around stone-wall obstacle
  for wy = -3, 3 do
    surface.create_entity({ name = "stone-wall", position = { x = 5, y = wy }, force = "player" })
  end
  local mv = call_ai("move_to", { bot_id = "ada", x = 12, y = 0, radius = 0.9 })
  assert_true(mv and mv.ok == true, "move_to dispatch failed")
  t.stage = "move_to_wait"
  t.stage_start_tick = game.tick
end

-- Stage 2: move_to pathfinding -----------------------------------------------

local function step_move_to_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "move_to did not complete")
    assert_true(dist(st.position, { x = 12, y = 0 }) <= 1.2, "ada did not reach move_to goal")

    -- Clean up wall
    local surface = game.surfaces["nauvis"]
    for _, w in ipairs(surface.find_entities_filtered({ name = "stone-wall" })) do
      if w.valid then
        w.destroy()
      end
    end

    -- Stage 3: start long move + queued task, then interrupt with stop
    local m1 = call_ai("move_to", { bot_id = "ada", x = 50, y = 0 })
    assert_true(m1 and m1.ok == true, "long move_to failed")
    local m2 = call_ai("move_to", { bot_id = "ada", x = 50, y = 10, queue = true })
    assert_true(m2 and m2.ok == true and m2.queued == true, "queued move_to failed")
    t.stage = "stop_wait_move"
    t.stage_start_tick = game.tick
    return
  end

  assert_true(game.tick - t.stage_start_tick < 360, "move_to pathfinding timed out")
end

-- Stage 3: stop interruption + 60-tick stationary verification ---------------

local function step_stop_wait_move(t)
  if game.tick < t.stage_start_tick + 20 then
    return
  end
  local st = call_ai("get_state", { bot_id = "ada" })
  assert_true(st.active_task ~= nil, "ada should still be moving before stop")
  assert_eq(st.task_queue_length, 1, "expected 1 queued task before stop")
  assert_true(st.position.x > 12.5, "ada should have progressed east before stop")

  local stop_res = call_ai("stop", { bot_id = "ada" })
  assert_true(stop_res and stop_res.ok == true and stop_res.mode == "stopped", "stop failed")

  local st_after = call_ai("get_state", { bot_id = "ada" })
  assert_eq(st_after.mode, "stopped", "mode must be stopped")
  assert_eq(st_after.active_task, nil, "active_task must be nil after stop")
  assert_eq(st_after.task_queue_length, 0, "task_queue must be empty after stop")

  local rejected = call_ai("move_to", { bot_id = "ada", x = 0, y = 0 })
  assert_true(rejected and rejected.ok == false and rejected.error == "bot_is_stopped", "stopped bot must reject orders")

  local surface = game.surfaces["nauvis"]
  local ada_ent = find_bot_entity(surface, "ada")
  t.stop_pos = { x = ada_ent.position.x, y = ada_ent.position.y }
  t.stage = "stop_verify_still"
  t.stage_start_tick = game.tick
end

local function step_stop_verify_still(t)
  local surface = game.surfaces["nauvis"]
  local ada_ent = find_bot_entity(surface, "ada")
  assert_true(dist(ada_ent.position, t.stop_pos) < 0.001, "bot moved while stopped")
  assert_eq(ada_ent.walking_state.walking, false, "walking_state must remain false while stopped")

  if game.tick - t.stage_start_tick < 60 then
    return
  end

  assert_true(call_ai("set_mode", { bot_id = "ada", mode = "autonomous" }).ok, "re-enable autonomous failed")

  -- Stage 4: mine_resource
  local ax = math.floor(ada_ent.position.x)
  local ay = math.floor(ada_ent.position.y)
  for dx = 4, 5 do
    for dy = 0, 1 do
      surface.create_entity({
        name = "iron-ore",
        position = { x = ax + dx + 0.5, y = ay + dy + 0.5 },
        amount = 500,
      })
    end
  end

  local mine_res = call_ai("mine_resource", { bot_id = "ada", resource_name = "iron-ore", count = 3 })
  assert_true(mine_res and mine_res.ok == true, "mine_resource dispatch failed")
  t.stage = "mine_wait"
  t.stage_start_tick = game.tick
end

-- Stage 4: mine_resource -----------------------------------------------------

local function step_mine_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "mine_resource failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    assert_true(ada_ent.get_item_count("iron-ore") >= 3, "ada did not receive >= 3 iron-ore")

    -- Stage 5: craft_item
    ada_ent.insert({ name = "iron-plate", count = 20 })
    local bad_craft = call_ai("craft_item", { bot_id = "ada", recipe_name = "iron-gear-wheel", count = 50 })
    assert_true(bad_craft and bad_craft.ok == false and bad_craft.error == "missing_ingredients", "expected missing_ingredients")

    local craft_res = call_ai("craft_item", { bot_id = "ada", recipe_name = "iron-gear-wheel", count = 3 })
    assert_true(craft_res and craft_res.ok == true, "craft_item dispatch failed")
    t.stage = "craft_wait"
    t.stage_start_tick = game.tick
    return
  end

  assert_true(game.tick - t.stage_start_tick < 600, "mine_resource timed out")
end

-- Stage 5: craft_item --------------------------------------------------------

local function step_craft_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "craft_item did not complete")
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    assert_true(ada_ent.get_item_count("iron-gear-wheel") >= 3, "crafted gears missing")
    assert_eq(ada_ent.get_item_count("iron-plate"), 14, "expected 14 remaining iron-plate")

    -- Stage 6: place_entity
    ada_ent.insert({ name = "stone-furnace", count = 1 })
    local ppos = surface.find_non_colliding_position("stone-furnace", {
      x = ada_ent.position.x + 5,
      y = ada_ent.position.y,
    }, 10, 1)
    assert_true(ppos ~= nil, "no valid place_entity position found")
    t.place_pos = ppos
    local place_res = call_ai("place_entity", {
      bot_id = "ada",
      name = "stone-furnace",
      x = ppos.x,
      y = ppos.y,
      direction = "north",
    })
    assert_true(place_res and place_res.ok == true, "place_entity dispatch failed")
    t.stage = "place_wait"
    t.stage_start_tick = game.tick
    return
  end

  assert_true(game.tick - t.stage_start_tick < 250, "craft_item timed out")
end

-- Stage 6: place_entity ------------------------------------------------------

local function step_place_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "place_entity did not complete")
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(ada_ent.get_item_count("stone-furnace"), 0, "stone-furnace not consumed from inventory")
    local furnaces = surface.find_entities_filtered({
      name = "stone-furnace",
      position = t.place_pos,
      radius = 1.5,
      force = "player",
    })
    assert_true(#furnaces >= 1, "placed stone-furnace not found on surface")

    -- Stage 7: vehicles (car passenger, occupied check, exit, driver, locomotive rejection)
    local car_pos = surface.find_non_colliding_position("car", {
      x = ada_ent.position.x + 6,
      y = ada_ent.position.y + 4,
    }, 12, 1)
    assert_true(car_pos ~= nil, "failed to find car spawn pos")
    local car = surface.create_entity({ name = "car", position = car_pos, force = "player" })
    assert_true(car and car.valid, "failed to spawn car")
    t.car_unit = car.unit_number

    local ent_pass = call_ai("enter_vehicle", {
      bot_id = "ada",
      vehicle_unit_number = car.unit_number,
      seat = "passenger",
    })
    assert_true(ent_pass and ent_pass.ok == true, "enter_vehicle passenger dispatch failed")
    t.stage = "car_passenger_wait"
    t.stage_start_tick = game.tick
    return
  end

  assert_true(game.tick - t.stage_start_tick < 250, "place_entity timed out")
end

-- Stage 7: vehicles enter/exit -----------------------------------------------

local function step_car_passenger_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "enter_vehicle passenger failed")
    local surface = game.surfaces["nauvis"]
    local car = find_entity_by_unit(surface, "car", t.car_unit)
    local ada_ent = find_bot_entity(surface, "ada")
    assert_true(car and car.valid, "car missing")
    assert_eq(ada_ent.vehicle, car, "ada.vehicle must be car")
    assert_eq(car.get_passenger(), ada_ent, "ada must be passenger")
    assert_true(st.vehicle and st.vehicle.seat == "passenger", "state.vehicle.seat must be passenger")

    local cara_spawn = call_ai("spawn", {
      name = "Cara",
      position = { x = car.position.x - 3, y = car.position.y },
    })
    assert_true(cara_spawn and cara_spawn.ok == true, "spawn Cara failed")
    local occ = call_ai("enter_vehicle", {
      bot_id = "cara",
      vehicle_unit_number = car.unit_number,
      seat = "passenger",
    })
    assert_true(occ and occ.ok == false and occ.error == "seat_occupied", "occupied passenger seat must fail")

    local exit_res = call_ai("exit_vehicle", { bot_id = "ada" })
    assert_true(exit_res and exit_res.ok == true, "exit_vehicle passenger failed")
    assert_eq(ada_ent.vehicle, nil, "ada must have exited car")
    assert_true(ada_ent.valid, "ada must remain valid after exit")
    local tile = surface.get_tile(math.floor(ada_ent.position.x), math.floor(ada_ent.position.y))
    assert_true(tile.valid and not tile.collides_with("player") and not tile.collides_with("water_tile"), "invalid exit tile")

    local ent_drv = call_ai("enter_vehicle", {
      bot_id = "ada",
      vehicle_unit_number = car.unit_number,
      seat = "driver",
    })
    assert_true(ent_drv and ent_drv.ok == true, "enter_vehicle driver dispatch failed")
    t.stage = "car_driver_wait"
    t.stage_start_tick = game.tick
    return
  end

  assert_true(game.tick - t.stage_start_tick < 250, "enter_vehicle passenger timed out")
end

local function step_car_driver_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "enter_vehicle driver failed")
    local surface = game.surfaces["nauvis"]
    local car = find_entity_by_unit(surface, "car", t.car_unit)
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(car.get_driver(), ada_ent, "ada must be driver")
    assert_true(st.vehicle and st.vehicle.seat == "driver", "state.vehicle.seat must be driver")

    assert_true(call_ai("exit_vehicle", { bot_id = "ada" }).ok, "exit_vehicle driver failed")
    assert_eq(ada_ent.vehicle, nil, "ada must have exited driver seat")

    -- Spawn rail + locomotive and verify passenger seat rejection
    for ry = -16, -10, 2 do
      surface.create_entity({
        name = "straight-rail",
        position = { x = 0, y = ry },
        direction = defines.direction.north,
        force = "player",
      })
    end
    local loco = surface.create_entity({
      name = "locomotive",
      position = { x = 0, y = -13 },
      direction = defines.direction.north,
      force = "player",
    })
    assert_true(loco and loco.valid, "failed to spawn locomotive")
    local loco_pass = call_ai("enter_vehicle", {
      bot_id = "ada",
      vehicle_unit_number = loco.unit_number,
      seat = "passenger",
    })
    assert_true(
      loco_pass and loco_pass.ok == false and loco_pass.error == "vehicle_has_no_passenger_seat",
      "locomotive passenger request must fail with vehicle_has_no_passenger_seat"
    )

    -- Stage 8: follow_player automatic ride-along and auto-exit
    local player = get_first_connected_player()
    assert_true(player and player.valid and player.connected and player.character and player.character.valid,
      "connected player with character required for follow_player ride-along test")

    local ride_car = surface.create_entity({
      name = "car",
      position = { x = -15, y = -12 },
      force = "player",
    })
    assert_true(ride_car and ride_car.valid, "failed to spawn ride_car")
    ride_car.set_driver(player.character)
    assert_eq(player.vehicle, ride_car, "player must be driving ride_car")
    t.ride_car_unit = ride_car.unit_number

    ada_ent.teleport({ -22, -12 })
    local follow_res = call_ai("follow_player", {
      bot_id = "ada",
      player_name = player.name,
      player_index = player.index,
      distance = 4,
    })
    assert_true(
      follow_res and follow_res.ok == true,
      "follow_player dispatch failed: " .. helpers.table_to_json(follow_res or {})
    )
    t.stage = "follow_board_wait"
    t.stage_start_tick = game.tick
    return
  end

  assert_true(game.tick - t.stage_start_tick < 250, "enter_vehicle driver timed out")
end

-- Stage 8: follow_player ride-along & auto-exit ------------------------------

local function step_follow_board_wait(t)
  local surface = game.surfaces["nauvis"]
  local ride_car = find_entity_by_unit(surface, "car", t.ride_car_unit)
  local ada_ent = find_bot_entity(surface, "ada")
  if ada_ent.vehicle == ride_car and ride_car.get_passenger() == ada_ent then
    ride_car.set_driver(nil)
    t.stage = "follow_exit_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "follow_player auto-boarding timed out")
end

local function clear_test_rect(surface, x1, y1, x2, y2)
  local tiles = {}
  for x = x1, x2 do
    for y = y1, y2 do
      tiles[#tiles + 1] = { name = "grass-1", position = { x = x, y = y } }
    end
  end
  surface.set_tiles(tiles)
  local ents = surface.find_entities_filtered({ area = { { x1, y1 }, { x2, y2 } } })
  for _, ent in ipairs(ents) do
    if ent.valid and ent.name ~= "character" then
      ent.destroy()
    end
  end
end

local function step_follow_exit_wait(t)
  local surface = game.surfaces["nauvis"]
  local ada_ent = find_bot_entity(surface, "ada")
  if ada_ent.vehicle == nil and ada_ent.valid then
    assert_true(call_ai("stop", { bot_id = "ada" }).ok, "stop ada before m4 failed")
    assert_true(call_ai("set_mode", { bot_id = "ada", mode = "autonomous" }).ok, "enable ada for m4 failed")

    -- Stage 9: get_factory_summary
    local fsum = call_ai("get_factory_summary", { bot_id = "ada" })
    assert_true(fsum and fsum.ok == true, "get_factory_summary failed")
    assert_true(type(fsum.power) == "table" and type(fsum.production) == "table", "factory summary missing fields")
    assert_true(type(fsum.nearest_resources) == "table" and type(fsum.entity_counts) == "table", "factory summary missing tables")
    assert_true(type(helpers.table_to_json(fsum)) == "string", "factory summary JSON serialization failed")

    -- Stage 10: build_module smelting_column (count = 2)
    clear_test_rect(surface, -26, 2, 10, 28)
    ada_ent.teleport({ -12, 12 })
    ada_ent.get_main_inventory().clear()
    ada_ent.insert({ name = "stone-furnace", count = 2 })
    ada_ent.insert({ name = "inserter", count = 4 })
    ada_ent.insert({ name = "transport-belt", count = 8 })
    ada_ent.insert({ name = "small-electric-pole", count = 2 })

    local b_smelt = call_ai("build_module", {
      bot_id = "ada",
      module_type = "smelting_column",
      anchor = "near_bot",
      count = 2,
    })
    assert_true(b_smelt and b_smelt.ok == true, "build_module smelting_column failed: " .. helpers.table_to_json(b_smelt or {}))
    t.build_origin = b_smelt.origin
    t.stage = "m4_smelting_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 30, "follow_player auto-exit timed out")
end

-- Stage 10..13: Milestone 4 build_module tests --------------------------------

local function step_m4_smelting_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "smelting_column did not complete: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local orig = t.build_origin
    assert_eq(surface.count_entities_filtered({ name = "stone-furnace", position = orig, radius = 8, force = "player" }), 2, "expected 2 furnaces")
    local ins = surface.find_entities_filtered({ name = "inserter", position = orig, radius = 8, force = "player" })
    assert_eq(#ins, 4, "expected 4 inserters")
    for _, ent in ipairs(ins) do
      assert_eq(ent.direction, defines.direction.west, "smelting inserters must face west (pickup west -> drop east)")
    end
    assert_eq(surface.count_entities_filtered({ name = "transport-belt", position = orig, radius = 8, force = "player" }), 8, "expected 8 belts")
    assert_eq(surface.count_entities_filtered({ name = "small-electric-pole", position = orig, radius = 8, force = "player" }), 2, "expected 2 poles")
    assert_eq(ada_ent.get_item_count("stone-furnace"), 0, "furnaces should be consumed")

    -- Stage 11: assembler_line with tree clearing & recipe check
    clear_test_rect(surface, 0, -2, 16, 18)
    ada_ent.teleport({ 2, 2 })
    ada_ent.insert({ name = "assembling-machine-1", count = 2 })
    ada_ent.insert({ name = "inserter", count = 4 })
    ada_ent.insert({ name = "transport-belt", count = 12 })
    ada_ent.insert({ name = "small-electric-pole", count = 2 })
    surface.create_entity({ name = "tree-01", position = { x = 6.5, y = 4.5 } })

    local b_asm = call_ai("build_module", {
      bot_id = "ada",
      module_type = "assembler_line",
      anchor = { x = 6.5, y = 4.5 },
      recipe = "iron-gear-wheel",
      count = 2,
    })
    assert_true(b_asm and b_asm.ok == true, "build_module assembler_line failed: " .. helpers.table_to_json(b_asm or {}))
    t.build_origin = b_asm.origin
    t.stage = "m4_assembler_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 450, "smelting_column timed out")
end

local function step_m4_assembler_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "assembler_line did not complete: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local orig = t.build_origin
    assert_eq(surface.count_entities_filtered({ type = "tree", position = orig, radius = 6 }), 0, "tree obstacle should be cleared")
    local asms = surface.find_entities_filtered({ name = "assembling-machine-1", position = orig, radius = 8, force = "player" })
    assert_eq(#asms, 2, "expected 2 assembling-machine-1")
    for _, ent in ipairs(asms) do
      local rec = ent.get_recipe()
      assert_true(rec ~= nil and rec.name == "iron-gear-wheel", "assembler recipe must be iron-gear-wheel")
    end
    assert_eq(surface.count_entities_filtered({ name = "inserter", position = orig, radius = 8, force = "player" }), 4, "expected 4 inserters")
    assert_eq(surface.count_entities_filtered({ name = "transport-belt", position = orig, radius = 8, force = "player" }), 12, "expected 12 belts")
    assert_eq(ada_ent.get_item_count("assembling-machine-1"), 0, "assemblers should be consumed")

    -- Stage 12a: burner_drill_furnace on iron-ore patch
    clear_test_rect(surface, 17, 4, 34, 22)
    for ox = 20, 30 do
      for oy = 8, 13 do
        surface.create_entity({ name = "iron-ore", position = { x = ox + 0.5, y = oy + 0.5 }, amount = 1000 })
      end
    end
    ada_ent.teleport({ 18, 10 })
    ada_ent.insert({ name = "burner-mining-drill", count = 1 })
    ada_ent.insert({ name = "stone-furnace", count = 1 })

    local b_burn = call_ai("build_module", {
      bot_id = "ada",
      module_type = "burner_drill_furnace",
      anchor = "near_resource:iron-ore",
      count = 1,
    })
    assert_true(b_burn and b_burn.ok == true, "build_module burner_drill_furnace failed: " .. helpers.table_to_json(b_burn or {}))
    t.build_origin = b_burn.origin
    t.stage = "m4_burner_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 500, "assembler_line timed out")
end

local function step_m4_burner_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "burner_drill_furnace failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local orig = t.build_origin
    assert_eq(surface.count_entities_filtered({ name = "burner-mining-drill", position = orig, radius = 6, force = "player" }), 1, "expected 1 burner-mining-drill")
    assert_eq(surface.count_entities_filtered({ name = "stone-furnace", position = orig, radius = 6, force = "player" }), 1, "expected 1 stone-furnace")

    -- Stage 12b: electric_miner_row on same iron-ore patch
    ada_ent.insert({ name = "electric-mining-drill", count = 2 })
    ada_ent.insert({ name = "transport-belt", count = 6 })
    ada_ent.insert({ name = "small-electric-pole", count = 2 })
    local b_em = call_ai("build_module", {
      bot_id = "ada",
      module_type = "electric_miner_row",
      anchor = "near_resource:iron-ore",
      count = 2,
    })
    assert_true(b_em and b_em.ok == true, "build_module electric_miner_row failed: " .. helpers.table_to_json(b_em or {}))
    t.build_origin = b_em.origin
    t.stage = "m4_miner_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 300, "burner_drill_furnace timed out")
end

local function step_m4_miner_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "electric_miner_row failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local orig = t.build_origin
    assert_eq(surface.count_entities_filtered({ name = "electric-mining-drill", position = orig, radius = 10, force = "player" }), 2, "expected 2 electric drills")
    assert_eq(surface.count_entities_filtered({ name = "transport-belt", position = orig, radius = 10, force = "player" }), 6, "expected 6 miner belts")
    assert_eq(surface.count_entities_filtered({ name = "small-electric-pole", position = orig, radius = 10, force = "player" }), 2, "expected 2 miner poles")

    -- Stage 12c: steam_power_block on shoreline
    clear_test_rect(surface, 28, -24, 52, 8)
    local water_tiles = {}
    for wx = 34, 42 do
      for wy = -18, -12 do
        water_tiles[#water_tiles + 1] = { name = "water", position = { x = wx, y = wy } }
      end
    end
    surface.set_tiles(water_tiles)

    ada_ent.teleport({ 35, -8 })
    ada_ent.insert({ name = "offshore-pump", count = 1 })
    ada_ent.insert({ name = "pipe", count = 1 })
    ada_ent.insert({ name = "boiler", count = 1 })
    ada_ent.insert({ name = "steam-engine", count = 2 })
    ada_ent.insert({ name = "small-electric-pole", count = 2 })

    local b_steam = call_ai("build_module", {
      bot_id = "ada",
      module_type = "steam_power_block",
      anchor = "near_water",
    })
    assert_true(b_steam and b_steam.ok == true, "build_module steam_power_block failed: " .. helpers.table_to_json(b_steam or {}))
    t.build_origin = b_steam.origin
    t.stage = "m4_steam_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 400, "electric_miner_row timed out")
end

local function step_m4_steam_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "steam_power_block failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local orig = t.build_origin
    assert_eq(surface.count_entities_filtered({ name = "offshore-pump", position = orig, radius = 16, force = "player" }), 1, "expected 1 offshore-pump")
    assert_eq(surface.count_entities_filtered({ name = "pipe", position = orig, radius = 16, force = "player" }), 1, "expected 1 pipe")
    assert_eq(surface.count_entities_filtered({ name = "boiler", position = orig, radius = 16, force = "player" }), 1, "expected 1 boiler")
    assert_eq(surface.count_entities_filtered({ name = "steam-engine", position = orig, radius = 16, force = "player" }), 2, "expected 2 steam-engines")
    assert_eq(surface.count_entities_filtered({ name = "small-electric-pole", position = orig, radius = 16, force = "player" }), 2, "expected 2 steam poles")

    -- Stage 13: missing materials leaves ghosts & reports missing_materials
    clear_test_rect(surface, -32, -8, -16, 8)
    ada_ent.teleport({ -24, 0 })
    ada_ent.get_main_inventory().clear()
    local b_miss = call_ai("build_module", {
      bot_id = "ada",
      module_type = "smelting_column",
      anchor = "near_bot",
      count = 1,
      auto_supply = false,
    })
    assert_true(b_miss and b_miss.ok == true, "build_module missing_materials dispatch failed")
    t.build_origin = b_miss.origin
    t.stage = "m4_missing_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 450, "steam_power_block timed out")
end

local function step_m4_missing_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result ~= nil, "missing_materials last_task_result missing")
    assert_eq(st.last_task_result.reason, "missing_materials", "expected missing_materials reason")
    local missing = st.last_task_result.details and st.last_task_result.details.missing_items
    assert_true(missing and missing["stone-furnace"] == 1, "expected missing stone-furnace == 1")
    local surface = game.surfaces["nauvis"]
    assert_true(
      surface.count_entities_filtered({ name = "entity-ghost", position = t.build_origin, radius = 6, force = "player" }) >= 1,
      "ghosts should remain on surface when materials are missing"
    )

    -- Stage 14: transfer_items (chest deposit/withdraw, bot-to-bot, error checks)
    clear_test_rect(surface, -30, 10, -10, 26)
    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.teleport({ -24, 16 })
    ada_ent.get_main_inventory().clear()
    ada_ent.insert({ name = "iron-plate", count = 20 })

    local chest = surface.create_entity({
      name = "wooden-chest",
      position = { x = -19.5, y = 16.5 },
      force = "player",
    })
    assert_true(chest and chest.valid, "failed to spawn wooden-chest")
    t.chest_unit = chest.unit_number

    local err_self = call_ai("transfer_items", { bot_id = "ada", target_id = "ada", item = "iron-plate", count = 1 })
    assert_true(err_self and err_self.ok == false and err_self.error == "cannot_transfer_to_self", "self transfer must fail")
    local err_item = call_ai("transfer_items", { bot_id = "ada", target_id = chest.unit_number, item = "bad-item", count = 1 })
    assert_true(err_item and err_item.ok == false and err_item.error == "unknown_item", "unknown item must fail")
    local err_miss = call_ai("transfer_items", { bot_id = "ada", target_id = chest.unit_number, item = "copper-plate", count = 1 })
    assert_true(err_miss and err_miss.ok == false and err_miss.error == "missing_item", "missing item must fail")

    local dep_res = call_ai("transfer_items", {
      bot_id = "ada",
      target_id = chest.unit_number,
      item = "iron-plate",
      count = 8,
      direction = "deposit",
    })
    assert_true(dep_res and dep_res.ok == true, "transfer deposit dispatch failed")
    t.stage = "m5_transfer_deposit_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "missing_materials wait timed out")
end

-- Stage 14 & 15: Milestone 5 transfer_items & multi-bot concurrency ----------

local function step_m5_transfer_deposit_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "chest deposit failed")
    local surface = game.surfaces["nauvis"]
    local chest = find_entity_by_unit(surface, "wooden-chest", t.chest_unit)
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(chest.get_item_count("iron-plate"), 8, "chest must contain 8 iron-plate")
    assert_eq(ada_ent.get_item_count("iron-plate"), 12, "ada must have 12 iron-plate left")

    local wd_res = call_ai("transfer_items", {
      bot_id = "ada",
      target_id = chest.unit_number,
      item = "iron-plate",
      count = 5,
      direction = "withdraw",
    })
    assert_true(wd_res and wd_res.ok == true, "transfer withdraw dispatch failed")
    t.stage = "m5_transfer_withdraw_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "transfer deposit timed out")
end

local function step_m5_transfer_withdraw_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "chest withdraw failed")
    local surface = game.surfaces["nauvis"]
    local chest = find_entity_by_unit(surface, "wooden-chest", t.chest_unit)
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(chest.get_item_count("iron-plate"), 3, "chest must contain 3 iron-plate after withdraw")
    assert_eq(ada_ent.get_item_count("iron-plate"), 17, "ada must have 17 iron-plate after withdraw")

    assert_true(call_ai("set_mode", { bot_id = "cara", mode = "autonomous" }).ok, "set Cara autonomous failed")
    local cara_ent = find_bot_entity(surface, "cara")
    cara_ent.teleport({ -21, 12 })
    cara_ent.get_main_inventory().clear()

    local bot_dep = call_ai("transfer_items", {
      bot_id = "ada",
      target_id = "cara",
      item = "iron-plate",
      count = 6,
      direction = "deposit",
    })
    assert_true(bot_dep and bot_dep.ok == true, "bot-to-bot transfer dispatch failed")
    t.stage = "m5_transfer_bot_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "transfer withdraw timed out")
end

local function step_m5_transfer_bot_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "bot-to-bot transfer failed")
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local cara_ent = find_bot_entity(surface, "cara")
    assert_eq(cara_ent.get_item_count("iron-plate"), 6, "cara must have 6 iron-plate")
    assert_eq(ada_ent.get_item_count("iron-plate"), 11, "ada must have 11 iron-plate")

    -- Stage 15: 3 bots working concurrently
    local spawn_dan = call_ai("spawn", {
      name = "Dan",
      role = "logistics",
      mode = "autonomous",
      position = { x = -26, y = 20 },
    })
    assert_true(spawn_dan and spawn_dan.ok == true, "spawn Dan failed")
    local dan_ent = find_bot_entity(surface, "dan")
    dan_ent.insert({ name = "iron-plate", count = 5 })
    cara_ent.insert({ name = "iron-plate", count = 10 })

    assert_true(call_ai("move_to", { bot_id = "ada", x = -15, y = 22 }).ok, "concurrent ada move_to failed")
    assert_true(call_ai("craft_item", { bot_id = "cara", recipe_name = "iron-gear-wheel", count = 2 }).ok, "concurrent cara craft failed")
    assert_true(call_ai("transfer_items", {
      bot_id = "dan",
      target_id = t.chest_unit,
      item = "iron-plate",
      count = 5,
      direction = "deposit",
    }).ok, "concurrent dan transfer failed")

    t.stage = "m5_concurrent_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "bot-to-bot transfer timed out")
end

local function step_m5_concurrent_wait(t)
  local st_ada = call_ai("get_state", { bot_id = "ada" })
  local st_cara = call_ai("get_state", { bot_id = "cara" })
  local st_dan = call_ai("get_state", { bot_id = "dan" })
  if st_ada.active_task == nil and st_cara.active_task == nil and st_dan.active_task == nil then
    assert_true(st_ada.last_task_result and st_ada.last_task_result.status == "completed", "ada concurrent move failed")
    assert_true(st_cara.last_task_result and st_cara.last_task_result.status == "completed", "cara concurrent craft failed")
    assert_true(st_dan.last_task_result and st_dan.last_task_result.status == "completed", "dan concurrent transfer failed")

    assert_true(dist(st_ada.position, { x = -15, y = 22 }) <= 1.2, "ada did not reach concurrent target")
    local surface = game.surfaces["nauvis"]
    local cara_ent = find_bot_entity(surface, "cara")
    local dan_ent = find_bot_entity(surface, "dan")
    local chest = find_entity_by_unit(surface, "wooden-chest", t.chest_unit)
    assert_true(cara_ent.get_item_count("iron-gear-wheel") >= 2, "cara did not craft gears concurrently")
    assert_eq(dan_ent.get_item_count("iron-plate"), 0, "dan should have deposited all iron-plate")
    assert_eq(chest.get_item_count("iron-plate"), 8, "chest should now contain 8 iron-plate")

    -- Stage 16: Milestone 6 pickup_items, equip_gear, defend_area, fish healing & combat stop
    clear_test_rect(surface, -46, -34, -10, -6)
    local ada_ent = find_bot_entity(surface, "ada")
    assert_true(ada_ent and ada_ent.valid, "ada entity invalid before m6")
    ada_ent.teleport({ -32, -20 })
    ada_ent.get_main_inventory().clear()
    ada_ent.get_inventory(defines.inventory.character_guns).clear()
    ada_ent.get_inventory(defines.inventory.character_ammo).clear()
    ada_ent.get_inventory(defines.inventory.character_armor).clear()
    ada_ent.health = ada_ent.max_health

    surface.create_entity({ name = "item-on-ground", position = { x = -29, y = -20 }, stack = { name = "pistol", count = 1 } })
    surface.create_entity({ name = "item-on-ground", position = { x = -28, y = -20 }, stack = { name = "submachine-gun", count = 1 } })
    surface.create_entity({ name = "item-on-ground", position = { x = -29, y = -19 }, stack = { name = "firearm-magazine", count = 20 } })
    surface.create_entity({ name = "item-on-ground", position = { x = -28, y = -19 }, stack = { name = "light-armor", count = 1 } })
    surface.create_entity({ name = "item-on-ground", position = { x = -27, y = -20 }, stack = { name = "raw-fish", count = 2 } })

    local pk_res = call_ai("pickup_items", { bot_id = "ada", radius = 16 })
    assert_true(pk_res and pk_res.ok == true, "pickup_items dispatch failed: " .. helpers.table_to_json(pk_res or {}))
    t.stage = "m6_pickup_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 350, "concurrent multi-bot stage timed out")
end

-- Stage 16: Milestone 6 combat, pickup, auto-equip & defense ------------------

local function step_m6_pickup_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "pickup_items failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    assert_true(
      st.last_task_result.details and st.last_task_result.details.picked_count >= 24,
      "expected >= 24 picked items: " .. helpers.table_to_json(st.last_task_result or {})
    )
    assert_true(st.combat ~= nil, "missing combat summary in get_state")
    assert_eq(st.combat.weapon, "submachine-gun", "expected auto-equipped submachine-gun")
    assert_eq(st.combat.armor, "light-armor", "expected auto-equipped light-armor")
    assert_eq(st.combat.ammo_name, "firearm-magazine", "expected compatible firearm-magazine")
    assert_eq(st.combat.ammo_count, 20, "expected all 20 magazines loaded")

    local eq_pistol = call_ai("equip_gear", { bot_id = "ada", weapon = "pistol" })
    assert_true(eq_pistol and eq_pistol.ok == true, "equip_gear pistol switch failed")
    assert_eq(eq_pistol.weapon, "pistol", "explicit switch to pistol failed")

    local eq_best = call_ai("equip_gear", { bot_id = "ada", weapon = "best" })
    assert_true(eq_best and eq_best.ok == true, "equip_gear best switch failed")
    assert_eq(eq_best.weapon, "submachine-gun", "switch back to best weapon must pick SMG")

    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.health = 90

    local b1 = surface.create_entity({ name = "small-biter", position = { x = -22, y = -20 }, force = "enemy" })
    local b2 = surface.create_entity({ name = "small-biter", position = { x = -22, y = -22 }, force = "enemy" })
    assert_true(b1 and b1.valid and b2 and b2.valid, "failed to spawn test biters")

    local def_res = call_ai("defend_area", {
      bot_id = "ada",
      x = -32,
      y = -20,
      radius = 24,
      clear_only = true,
    })
    assert_true(def_res and def_res.ok == true, "defend_area clear_only dispatch failed")
    t.stage = "m6_defend_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "pickup_items timed out")
end

local function step_m6_defend_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "defend_area did not complete: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local kills = st.last_task_result.details and st.last_task_result.details.kills or 0
    assert_true(kills >= 2, "expected >= 2 biter kills, got " .. tostring(kills))
    local surface = game.surfaces["nauvis"]
    assert_eq(
      surface.count_entities_filtered({ name = "small-biter", position = { x = -28, y = -20 }, radius = 25, force = "enemy" }),
      0,
      "biters must be eliminated"
    )
    local ada_ent = find_bot_entity(surface, "ada")
    assert_true(ada_ent.health > 130, "expected raw-fish healing to raise health > 130, got " .. tostring(ada_ent.health))
    assert_eq(ada_ent.shooting_state.state, defines.shooting.not_shooting, "must stop shooting once clear")

    -- Verify immediate combat halt on stop()
    ada_ent.teleport({ -32, -20 })
    local b3 = surface.create_entity({ name = "small-biter", position = { x = -23, y = -20 }, force = "enemy" })
    assert_true(b3 and b3.valid, "failed to spawn biter for stop test")
    local def2 = call_ai("defend_area", {
      bot_id = "ada",
      x = -32,
      y = -20,
      radius = 24,
      clear_only = false,
    })
    assert_true(def2 and def2.ok == true, "defend_area persistent dispatch failed")
    t.stage = "m6_stop_combat_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 500, "defend_area biter combat timed out")
end

local function step_m6_stop_combat_wait(t)
  local surface = game.surfaces["nauvis"]
  local ada_ent = find_bot_entity(surface, "ada")
  local st = call_ai("get_state", { bot_id = "ada" })
  if (st.combat and st.combat.in_combat) or ada_ent.shooting_state.state == defines.shooting.shooting_enemies then
    local stop_one = call_ai("stop", { bot_id = "ada" })
    assert_true(stop_one and stop_one.ok == true, "stop ada in combat failed")
    local st_after = call_ai("get_state", { bot_id = "ada" })
    assert_eq(st_after.mode, "stopped", "ada mode must be stopped")
    assert_true(st_after.active_task == nil, "active_task must be cleared on combat stop")
    assert_eq(ada_ent.shooting_state.state, defines.shooting.not_shooting, "shooting_state must clear immediately on stop")

    for _, foe in ipairs(surface.find_entities_filtered({ force = "enemy", position = { x = -28, y = -20 }, radius = 40 })) do
      if foe.valid then
        foe.destroy()
      end
    end

    -- Stage 17: Milestone 8 scan_nearby_items, fetch_items (4 sources + equip), refuel_machines & smelt_items
    clear_test_rect(surface, -70, -40, -46, -12)
    assert_true(call_ai("set_mode", { bot_id = "ada", mode = "autonomous" }).ok, "enable ada for m8 failed")
    ada_ent.teleport({ -58, -26 })
    ada_ent.get_main_inventory().clear()
    ada_ent.get_inventory(defines.inventory.character_guns).clear()
    ada_ent.get_inventory(defines.inventory.character_ammo).clear()
    ada_ent.get_inventory(defines.inventory.character_armor).clear()

    local m8_chest = surface.create_entity({ name = "wooden-chest", position = { x = -53.5, y = -26.5 }, force = "player" })
    assert_true(m8_chest and m8_chest.valid, "failed to create m8 wooden-chest")
    m8_chest.insert({ name = "shotgun", count = 1 })
    m8_chest.insert({ name = "shotgun-shell", count = 10 })
    m8_chest.insert({ name = "iron-plate", count = 5 })
    t.m8_chest_unit = m8_chest.unit_number

    local m8_furn1 = surface.create_entity({ name = "stone-furnace", position = { x = -51, y = -24 }, force = "player" })
    assert_true(m8_furn1 and m8_furn1.valid, "failed to create m8 stone-furnace 1")
    m8_furn1.get_output_inventory().insert({ name = "iron-plate", count = 4 })
    t.m8_furn1_unit = m8_furn1.unit_number

    local m8_belt = surface.create_entity({
      name = "transport-belt",
      position = { x = -53.5, y = -23.5 },
      direction = defines.direction.north,
      force = "player",
    })
    assert_true(m8_belt and m8_belt.valid, "failed to create m8 transport-belt")
    assert_true(m8_belt.get_transport_line(1).insert_at(0.25, { name = "iron-plate" }), "belt insert 1 failed")
    assert_true(m8_belt.get_transport_line(1).insert_at(0.75, { name = "iron-plate" }), "belt insert 2 failed")
    assert_true(m8_belt.get_transport_line(2).insert_at(0.50, { name = "iron-plate" }), "belt insert 3 failed")
    t.m8_belt_unit = m8_belt.unit_number

    surface.create_entity({
      name = "item-on-ground",
      position = { x = -55.5, y = -24.5 },
      stack = { name = "iron-plate", count = 2 },
    })

    local scan_combat = call_ai("scan_nearby_items", {
      bot_id = "ada",
      x = -53.5,
      y = -26.5,
      radius = 12,
      category = "combat",
    })
    assert_true(scan_combat and scan_combat.ok == true, "scan_nearby_items combat failed")
    assert_eq(scan_combat.totals["shotgun"], 1, "scan combat must find 1 shotgun in chest")
    assert_eq(scan_combat.totals["shotgun-shell"], 10, "scan combat must find 10 shotgun-shell in chest")
    assert_eq(#scan_combat.chests, 1, "expected 1 combat chest in scan")
    assert_eq(scan_combat.chests[1].items[1].type, "gun", "chest scan must report prototype type")

    local scan_all = call_ai("scan_nearby_items", { bot_id = "ada", radius = 24, category = "all" })
    assert_eq(scan_all.totals["iron-plate"], 14, "expected 14 total iron-plate across 4 sources")

    local fg_res = call_ai("fetch_items", {
      bot_id = "ada",
      item = "shotgun",
      count = 1,
      x = -53.5,
      y = -26.5,
      radius = 12,
      equip = true,
    })
    assert_true(fg_res and fg_res.ok == true, "fetch_items shotgun dispatch failed")
    t.stage = "m8_fetch_gear_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "m6_stop_combat_wait timed out waiting for combat")
end

-- Stage 17: Milestone 8 supply scanning, multi-source fetch, refuel & smelt --

local function step_m8_fetch_gear_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "fetch_items shotgun failed")
    assert_eq(st.combat.weapon, "shotgun", "fetched gun with equip=true must become active weapon")

    local fm_res = call_ai("fetch_items", {
      bot_id = "ada",
      item = "iron-plate",
      count = 14,
      radius = 24,
    })
    assert_true(fm_res and fm_res.ok == true, "fetch_items iron-plate dispatch failed")
    t.stage = "m8_fetch_multi_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "m8_fetch_gear_wait timed out")
end

local function step_m8_fetch_multi_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "fetch_items 4-source failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local details = st.last_task_result.details or {}
    assert_eq(details.collected, 14, "expected all 14 iron-plate collected across 4 sources")
    assert_eq(#(details.sources_used or {}), 4, "expected all 4 source kinds (chest, output, belt, ground)")

    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(ada_ent.get_item_count("iron-plate"), 14, "ada must hold 14 iron-plate")
    local scan_after = call_ai("scan_nearby_items", { bot_id = "ada", radius = 24, item = "iron-plate" })
    assert_true(scan_after.totals["iron-plate"] == nil, "all 14 iron-plate must be consumed from sources")

    -- Refuel 2 furnaces + 1 burner drill
    local m8_furn2 = surface.create_entity({ name = "stone-furnace", position = { x = -63, y = -24 }, force = "player" })
    local m8_drill = surface.create_entity({ name = "burner-mining-drill", position = { x = -63, y = -28 }, force = "player" })
    assert_true(m8_furn2 and m8_furn2.valid and m8_drill and m8_drill.valid, "failed to create m8 burner machines")
    t.m8_furn2_unit = m8_furn2.unit_number
    t.m8_drill_unit = m8_drill.unit_number

    ada_ent.insert({ name = "coal", count = 30 })
    ada_ent.insert({ name = "iron-ore", count = 4 })

    local rf_res = call_ai("refuel_machines", { bot_id = "ada", radius = 24, amount = 5 })
    assert_true(rf_res and rf_res.ok == true, "refuel_machines dispatch failed")
    t.stage = "m8_refuel_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 350, "m8_fetch_multi_wait timed out")
end

local function step_m8_refuel_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "refuel_machines failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local details = st.last_task_result.details or {}
    assert_eq(details.refueled, 3, "expected 3 machines refueled")
    assert_eq(details.fuel_inserted, 15, "expected 15 coal inserted (3 * 5)")

    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(ada_ent.get_item_count("coal"), 15, "ada must have 15 coal remaining")
    local f1 = find_entity_by_unit(surface, "stone-furnace", t.m8_furn1_unit)
    local f2 = find_entity_by_unit(surface, "stone-furnace", t.m8_furn2_unit)
    local dr = find_entity_by_unit(surface, "burner-mining-drill", t.m8_drill_unit)
    assert_eq(f1.get_fuel_inventory().get_item_count("coal"), 5, "furnace 1 must have 5 coal")
    assert_eq(f2.get_fuel_inventory().get_item_count("coal"), 5, "furnace 2 must have 5 coal")
    assert_eq(dr.get_fuel_inventory().get_item_count("coal"), 5, "drill must have 5 coal")

    -- Smelt 2 iron-plate using the fueled furnaces
    ada_ent.remove_item({ name = "iron-plate", count = 14 })
    local sm_res = call_ai("smelt_items", { bot_id = "ada", item = "iron-plate", count = 2, radius = 24 })
    assert_true(sm_res and sm_res.ok == true, "smelt_items dispatch failed")
    t.stage = "m8_smelt_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 300, "m8_refuel_wait timed out")
end

local function step_m8_smelt_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "smelt_items failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local details = st.last_task_result.details or {}
    assert_eq(details.collected, 2, "expected 2 iron-plate smelted and collected")
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(ada_ent.get_item_count("iron-plate"), 2, "ada must hold 2 smelted iron-plate")

    -- Stage 18a: Milestone 9 autonomous end-to-end build_module (mine + fetch + craft + smelt + build)
    game.forces["player"].technologies["electronics"].researched = true
    clear_test_rect(surface, -100, -44, -72, -12)
    ada_ent.teleport({ -86, -28 })
    ada_ent.get_main_inventory().clear()

    for sx = -94, -92 do
      for sy = -30, -28 do
        surface.create_entity({ name = "stone", position = { x = sx + 0.5, y = sy + 0.5 }, amount = 1000 })
      end
      for sy = -26, -24 do
        surface.create_entity({ name = "iron-ore", position = { x = sx + 0.5, y = sy + 0.5 }, amount = 1000 })
      end
      for sy = -34, -32 do
        surface.create_entity({ name = "coal", position = { x = sx + 0.5, y = sy + 0.5 }, amount = 1000 })
      end
    end
    surface.create_entity({ name = "tree-01", position = { x = -90.5, y = -21.5 } })
    surface.create_entity({ name = "tree-01", position = { x = -92.5, y = -21.5 } })

    local m9_chest = surface.create_entity({ name = "wooden-chest", position = { x = -80.5, y = -28.5 }, force = "player" })
    assert_true(m9_chest and m9_chest.valid, "failed to create m9 chest")
    m9_chest.insert({ name = "copper-plate", count = 4 })
    m9_chest.insert({ name = "iron-plate", count = 6 })

    local m9_belt = surface.create_entity({
      name = "transport-belt",
      position = { x = -80.5, y = -25.5 },
      direction = defines.direction.north,
      force = "player",
    })
    assert_true(m9_belt and m9_belt.valid, "failed to create m9 belt")
    assert_true(m9_belt.get_transport_line(1).insert_at(0.25, { name = "iron-plate" }), "m9 belt ins 1 failed")
    assert_true(m9_belt.get_transport_line(1).insert_at(0.75, { name = "iron-plate" }), "m9 belt ins 2 failed")
    assert_true(m9_belt.get_transport_line(2).insert_at(0.25, { name = "iron-plate" }), "m9 belt ins 3 failed")
    assert_true(m9_belt.get_transport_line(2).insert_at(0.75, { name = "iron-plate" }), "m9 belt ins 4 failed")

    local b_m9 = call_ai("build_module", {
      bot_id = "ada",
      module_type = "smelting_column",
      anchor = { x = -86, y = -28 },
      count = 1,
      auto_supply = true,
      supply_radius = 22,
    })
    assert_true(b_m9 and b_m9.ok == true, "m9 autonomous build_module dispatch failed")
    t.m9_origin = b_m9.origin
    t.stage = "m9_autonomous_build_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 700, "m8_smelt_wait timed out")
end

-- Stage 18: Milestone 9 end-to-end auto-supply build_module & resume_ghosts --

local function step_m9_autonomous_build_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "m9 build_module auto_supply failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local details = st.last_task_result.details or {}
    assert_true((details.supply_steps or 0) >= 4, "expected >= 4 autonomous supply_steps, got " .. tostring(details.supply_steps))

    local surface = game.surfaces["nauvis"]
    local orig = t.m9_origin
    assert_eq(surface.count_entities_filtered({ name = "entity-ghost", position = orig, radius = 8, force = "player" }), 0, "no ghosts may remain after m9 build_module")
    assert_true(surface.count_entities_filtered({ name = "stone-furnace", position = orig, radius = 8, force = "player" }) >= 1, "expected >=1 furnace")
    assert_eq(surface.count_entities_filtered({ name = "inserter", position = orig, radius = 8, force = "player" }), 2, "expected 2 inserters")
    assert_true(surface.count_entities_filtered({ name = "transport-belt", position = orig, radius = 8, force = "player" }) >= 4, "expected >=4 belts")
    assert_eq(surface.count_entities_filtered({ name = "small-electric-pole", position = orig, radius = 8, force = "player" }), 2, "expected 2 poles")

    -- Stage 18b: analyze_bom + resume_ghosts on player-placed blueprint ghosts
    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.get_main_inventory().clear()
    local g_chest = surface.create_entity({ name = "wooden-chest", position = { x = -82.5, y = -18.5 }, force = "player" })
    assert_true(g_chest and g_chest.valid, "failed to create m9b supply chest")
    g_chest.insert({ name = "wood", count = 4 })
    g_chest.insert({ name = "stone", count = 5 })

    local gh1 = surface.create_entity({ name = "entity-ghost", inner_name = "wooden-chest", position = { x = -86.5, y = -17.5 }, force = "player" })
    local gh2 = surface.create_entity({ name = "entity-ghost", inner_name = "stone-furnace", position = { x = -88, y = -18 }, force = "player" })
    assert_true(gh1 and gh1.valid and gh2 and gh2.valid, "failed to create player ghosts")

    local bom = call_ai("analyze_bom", { bot_id = "ada", x = -87, y = -18, radius = 8, supply_radius = 16 })
    assert_true(bom and bom.ok == true, "analyze_bom failed")
    assert_eq(bom.ghost_count, 2, "analyze_bom must find 2 ghosts")
    assert_eq(bom.missing_direct["wooden-chest"], 1, "missing_direct must count 1 wooden-chest")
    assert_eq(bom.missing_direct["stone-furnace"], 1, "missing_direct must count 1 stone-furnace")
    assert_true(bom.next_action ~= nil, "analyze_bom must suggest next_action")

    local rg_res = call_ai("resume_ghosts", {
      bot_id = "ada",
      x = -87,
      y = -18,
      radius = 8,
      auto_supply = true,
      supply_radius = 16,
    })
    assert_true(rg_res and rg_res.ok == true, "resume_ghosts dispatch failed")
    t.stage = "m9_resume_ghosts_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 2800, "m9_autonomous_build_wait timed out")
end

local function step_m9_resume_ghosts_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(
      st.last_task_result and st.last_task_result.status == "completed",
      "resume_ghosts failed: " .. helpers.table_to_json(st.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    assert_eq(surface.count_entities_filtered({ name = "entity-ghost", position = { x = -87, y = -18 }, radius = 8, force = "player" }), 0, "all player ghosts must be built")
    assert_eq(surface.count_entities_filtered({ name = "wooden-chest", position = { x = -86.5, y = -17.5 }, radius = 1, force = "player" }), 1, "ghost wooden-chest must be built")
    assert_eq(surface.count_entities_filtered({ name = "stone-furnace", position = { x = -88, y = -18 }, radius = 1, force = "player" }), 1, "ghost stone-furnace must be built")

    -- Stage 19: Milestone 10 team requests, fulfill_request, zone reservations & auto-request
    clear_test_rect(surface, -126, -38, -102, 2)
    assert_true(call_ai("set_mode", { bot_id = "cara", mode = "autonomous" }).ok, "enable cara for m10 failed")
    assert_true(call_ai("cancel_request", { bot_id = "ada" }).ok, "cancel prior requests failed")

    local ada_ent = find_bot_entity(surface, "ada")
    local cara_ent = find_bot_entity(surface, "cara")
    ada_ent.teleport({ -116, -28 })
    cara_ent.teleport({ -110, -28 })
    ada_ent.get_main_inventory().clear()
    cara_ent.get_main_inventory().clear()

    local m10_chest = surface.create_entity({ name = "wooden-chest", position = { x = -108.5, y = -28.5 }, force = "player" })
    assert_true(m10_chest and m10_chest.valid, "failed to create m10 chest")
    m10_chest.insert({ name = "iron-plate", count = 15 })
    t.m10_chest_unit = m10_chest.unit_number

    local req1 = call_ai("request_items", { bot_id = "ada", item = "iron-plate", count = 12, priority = "high", note = "m10 test" })
    assert_true(req1 and req1.ok == true and req1.request ~= nil, "request_items failed")
    t.m10_req_id = req1.request.id

    local team_st = call_ai("get_team_status")
    assert_true(team_st and team_st.ok == true and team_st.open_count >= 1, "get_team_status must show >= 1 open request")

    local fulfill_res = call_ai("fulfill_request", { bot_id = "cara", request_id = t.m10_req_id, supply_radius = 18 })
    assert_true(fulfill_res and fulfill_res.ok == true, "fulfill_request dispatch failed")
    t.stage = "m10_fulfill_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 600, "m9_resume_ghosts_wait timed out")
end

-- Stage 19: Milestone 10 team coordination & zone reservations --------------

local function step_m10_fulfill_wait(t)
  local st_cara = call_ai("get_state", { bot_id = "cara" })
  if st_cara.active_task == nil then
    assert_true(
      st_cara.last_task_result and st_cara.last_task_result.status == "completed",
      "fulfill_request failed: " .. helpers.table_to_json(st_cara.last_task_result or {})
    )
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local chest = find_entity_by_unit(surface, "wooden-chest", t.m10_chest_unit)
    assert_eq(ada_ent.get_item_count("iron-plate"), 12, "ada must receive 12 iron-plate from cara")
    assert_eq(chest.get_item_count("iron-plate"), 3, "chest must have 3 iron-plate left")

    local req_list = call_ai("list_requests", { status = "all" })
    local found_done = false
    for _, r in ipairs(req_list.requests or {}) do
      if r.id == t.m10_req_id and r.status == "completed" then
        found_done = true
        break
      end
    end
    assert_true(found_done, "fulfilled request must be marked completed")

    -- Test zone reservation conflict and auto-request on missing materials
    ada_ent.teleport({ -116, -8 })
    ada_ent.get_main_inventory().clear()
    local b_ada = call_ai("build_module", {
      bot_id = "ada",
      module_type = "smelting_column",
      anchor = { x = -116, y = -8 },
      count = 1,
      auto_supply = false,
      auto_request = true,
    })
    assert_true(b_ada and b_ada.ok == true, "ada m10 build_module dispatch failed")

    local conflict = call_ai("build_module", {
      bot_id = "cara",
      module_type = "smelting_column",
      anchor = { x = -115, y = -8 },
      count = 1,
      auto_supply = false,
    })
    assert_true(conflict and conflict.ok == false and conflict.error == "zone_reserved_by_other_bot", "cara must be blocked by ada zone reservation")
    assert_eq(conflict.reserved_by, "ada", "conflict must identify ada")

    t.stage = "m10_auto_req_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 350, "m10_fulfill_wait timed out")
end

local function step_m10_auto_req_wait(t)
  local st_ada = call_ai("get_state", { bot_id = "ada" })
  if st_ada.active_task == nil then
    assert_eq(st_ada.last_task_result.reason, "missing_materials", "expected missing_materials in m10")
    local open_reqs = call_ai("list_requests", { status = "open", bot_id = "ada" })
    local has_furnace_req = false
    for _, r in ipairs(open_reqs.requests or {}) do
      if r.item == "stone-furnace" and r.count >= 1 then
        has_furnace_req = true
        break
      end
    end
    assert_true(has_furnace_req, "missing_materials must auto-create open logistics request when teammate exists")
    assert_eq(#(open_reqs.reservations or {}), 0, "ada zone reservation must release when build finishes")

    -- Verify explicit stop releases active zone reservation
    local b_cara = call_ai("build_module", {
      bot_id = "cara",
      module_type = "smelting_column",
      anchor = { x = -115, y = -18 },
      count = 1,
      auto_supply = false,
    })
    assert_true(b_cara and b_cara.ok == true, "cara reservation build failed")
    assert_true(#(call_ai("get_team_status").reservations or {}) >= 1, "expected active reservation for cara")

    local stop_all = call_ai("stop", { bot_id = "all" })
    assert_true(stop_all and stop_all.ok == true, "stop all failed")
    assert_eq(#(call_ai("get_team_status").reservations or {}), 0, "stop all must release all reservations")
    assert_eq(call_ai("get_state", { bot_id = "ada" }).mode, "stopped", "ada must be stopped")
    assert_eq(call_ai("get_state", { bot_id = "cara" }).mode, "stopped", "cara must be stopped")
    assert_eq(call_ai("get_state", { bot_id = "dan" }).mode, "stopped", "dan must be stopped")

    t.stage = "done"
    log("[AI_COMPANION_TEST] ALL_TESTS_PASSED")
    script.finish_test(true)
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "m10_auto_req_wait timed out")
end

local STAGE_HANDLERS = {
  m1_await_destroy = step_m1_await_destroy,
  move_to_wait = step_move_to_wait,
  stop_wait_move = step_stop_wait_move,
  stop_verify_still = step_stop_verify_still,
  mine_wait = step_mine_wait,
  craft_wait = step_craft_wait,
  place_wait = step_place_wait,
  car_passenger_wait = step_car_passenger_wait,
  car_driver_wait = step_car_driver_wait,
  follow_board_wait = step_follow_board_wait,
  follow_exit_wait = step_follow_exit_wait,
  m4_smelting_wait = step_m4_smelting_wait,
  m4_assembler_wait = step_m4_assembler_wait,
  m4_burner_wait = step_m4_burner_wait,
  m4_miner_wait = step_m4_miner_wait,
  m4_steam_wait = step_m4_steam_wait,
  m4_missing_wait = step_m4_missing_wait,
  m5_transfer_deposit_wait = step_m5_transfer_deposit_wait,
  m5_transfer_withdraw_wait = step_m5_transfer_withdraw_wait,
  m5_transfer_bot_wait = step_m5_transfer_bot_wait,
  m5_concurrent_wait = step_m5_concurrent_wait,
  m6_pickup_wait = step_m6_pickup_wait,
  m6_defend_wait = step_m6_defend_wait,
  m6_stop_combat_wait = step_m6_stop_combat_wait,
  m8_fetch_gear_wait = step_m8_fetch_gear_wait,
  m8_fetch_multi_wait = step_m8_fetch_multi_wait,
  m8_refuel_wait = step_m8_refuel_wait,
  m8_smelt_wait = step_m8_smelt_wait,
  m9_autonomous_build_wait = step_m9_autonomous_build_wait,
  m9_resume_ghosts_wait = step_m9_resume_ghosts_wait,
  m10_fulfill_wait = step_m10_fulfill_wait,
  m10_auto_req_wait = step_m10_auto_req_wait,
}

script.on_init(function()
  storage.test = {
    stage = "pending",
    stage_start_tick = 0,
    stop_pos = nil,
    place_pos = nil,
    car_unit = nil,
    ride_car_unit = nil,
    build_origin = nil,
    chest_unit = nil,
    m8_chest_unit = nil,
    m8_furn1_unit = nil,
    m8_furn2_unit = nil,
    m8_belt_unit = nil,
    m8_drill_unit = nil,
    m9_origin = nil,
    m10_chest_unit = nil,
    m10_req_id = nil,
  }
end)

script.on_event(defines.events.on_tick, function(event)
  local t = storage.test
  if not t or t.stage == "done" then
    return
  end

  if event.tick >= 7200 then
    local stalled_stage = t.stage
    t.stage = "done"
    fail("timeout reached at stage=" .. tostring(stalled_stage) .. " tick=" .. tostring(event.tick))
    return
  end

  if t.stage == "pending" then
    if event.tick < 10 then
      return
    end
    local ok, err = pcall(start_m1_basics, t)
    if not ok then
      t.stage = "done"
      fail("m1_basics: " .. tostring(err))
    end
    return
  end

  local handler = STAGE_HANDLERS[t.stage]
  if handler then
    local ok, err = pcall(handler, t)
    if not ok then
      local failed_stage = t.stage
      t.stage = "done"
      fail(failed_stage .. ": " .. tostring(err))
    end
  end
end)
