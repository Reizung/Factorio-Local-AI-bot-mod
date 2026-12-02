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

    -- Stage 20: Visual overhead status, plan summary & clean despawn (v1.1.0)
    t.stage = "v11_visuals_and_despawn"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "m10_auto_req_wait timed out")
end

local function step_v11_visuals_and_despawn(t)
  assert_true(call_ai("set_mode", { bot_id = "ada", mode = "autonomous" }).ok == true, "re-enable ada for status test failed")
  local st1 = call_ai("set_status", { bot_id = "ada", status = "Thinking...", kind = "thinking", plan = "Expand iron (1/3)" })
  assert_true(st1 and st1.ok == true, "set_status Thinking failed")
  assert_eq(st1.status_text, "Thinking...", "expected status_text Thinking...")
  assert_eq(st1.plan_summary, "Expand iron (1/3)", "expected plan_summary Expand iron (1/3)")

  local ada_state = call_ai("get_state", { bot_id = "ada" })
  assert_eq(ada_state.status_text, "Thinking...", "get_state must expose overhead status_text")
  assert_eq(ada_state.plan_summary, "Expand iron (1/3)", "get_state must expose plan_summary")

  local st_clr = call_ai("set_status", { bot_id = "ada", status = "" })
  assert_true(st_clr and st_clr.ok == true, "clear set_status failed")
  assert_eq(st_clr.status_text, "Idle", "clearing bridge status on idle autonomous bot must return Idle")

  local sp_nova = call_ai("spawn", { name = "Nova", role = "defender", position = { x = 14, y = -6 } })
  assert_true(sp_nova and sp_nova.ok == true, "spawn Nova failed")
  assert_true(call_ai("get_state", { bot_id = "nova" }).valid == true, "Nova must be valid before despawn")

  local dsp_nova = call_ai("despawn", { bot_id = "nova" })
  assert_true(dsp_nova and dsp_nova.ok == true and dsp_nova.despawned == true, "despawn Nova failed")
  local after_dsp = call_ai("get_state", { bot_id = "nova" })
  assert_true(after_dsp and after_dsp.ok == false and after_dsp.error == "bot_not_found", "despawned bot must be removed")

  -- Stage 21: Stage 2 Autonomy (Landmarks, Routing, Research/Labs, Maintenance/Fortify)
  local surface = game.surfaces["nauvis"]
  surface.request_to_generate_chunks({ -125, 45 }, 2)
  surface.force_generate_chunk_requests()
  local arena_area = { { -145, 25 }, { -102, 62 } }
  for _, ent in ipairs(surface.find_entities_filtered({ area = arena_area })) do
    if ent.valid and ent.type ~= "character" then
      ent.destroy()
    end
  end
  local tiles = {}
  for tx = -145, -102 do
    for ty = 25, 62 do
      tiles[#tiles + 1] = { name = "grass-1", position = { tx, ty } }
    end
  end
  surface.set_tiles(tiles)

  local st_ada = call_ai("get_state", { bot_id = "ada" })
  local chars = surface.find_entities_filtered({ name = "character", position = st_ada.position, radius = 2 })
  local ada_ent = nil
  for _, ch in ipairs(chars) do
    if ch.valid and ch.unit_number == st_ada.unit_number then
      ada_ent = ch
      break
    end
  end
  assert_true(ada_ent and ada_ent.valid, "failed to locate ada character entity for v12 stage")
  ada_ent.teleport({ -134, 40 })
  ada_ent.insert({ name = "transport-belt", count = 20 })
  ada_ent.insert({ name = "small-electric-pole", count = 10 })
  ada_ent.insert({ name = "pipe", count = 15 })
  ada_ent.insert({ name = "automation-science-pack", count = 10 })
  ada_ent.insert({ name = "repair-pack", count = 2 })
  ada_ent.insert({ name = "wooden-chest", count = 2 })
  ada_ent.insert({ name = "gun-turret", count = 2 })
  ada_ent.insert({ name = "firearm-magazine", count = 25 })

  local lm1 = call_ai("set_landmark", { bot_id = "ada", landmark_name = "src_pad", x = -136.5, y = 40.5, kind = "mine" })
  assert_true(lm1 and lm1.ok == true, "set_landmark src_pad failed")
  local lm2 = call_ai("set_landmark", { bot_id = "ada", landmark_name = "dst_pad", x = -129.5, y = 40.5, kind = "smelter" })
  assert_true(lm2 and lm2.ok == true, "set_landmark dst_pad failed")
  local lms = call_ai("list_landmarks", { bot_id = "ada" })
  assert_true(lms and lms.ok == true and lms.count >= 2, "list_landmarks must return saved landmarks")

  local cb = call_ai("connect_belts", { bot_id = "ada", from = "src_pad", to = "dst_pad", auto_supply = false })
  assert_true(cb and cb.ok == true and (cb.entity_count or 0) >= 7, "connect_belts plan failed")

  t.stage = "v12_belts_wait"
  t.stage_start_tick = game.tick
end

local function step_v12_belts_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "connect_belts must complete cleanly")
    local surface = game.surfaces["nauvis"]
    local belt_cnt = surface.count_entities_filtered({
      name = "transport-belt",
      area = { { -138, 38 }, { -128, 43 } },
      force = "player",
    })
    assert_true(belt_cnt >= 7, "expected >=7 routed transport-belts placed, got " .. tostring(belt_cnt))

    local ep = call_ai("extend_power", { bot_id = "ada", from = { x = -136.5, y = 43.5 }, to = { x = -122.5, y = 43.5 }, auto_supply = false })
    assert_true(ep and ep.ok == true and (ep.entity_count or 0) >= 2, "extend_power plan failed")
    t.stage = "v12_power_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "v12_belts_wait timed out")
end

local function step_v12_power_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "extend_power must complete cleanly")
    local surface = game.surfaces["nauvis"]
    local pole_cnt = surface.count_entities_filtered({
      name = "small-electric-pole",
      area = { { -138, 41 }, { -120, 46 } },
      force = "player",
    })
    assert_true(pole_cnt >= 2, "expected >=2 electric poles placed, got " .. tostring(pole_cnt))

    local cp = call_ai("connect_pipes", { bot_id = "ada", from = { x = -136.5, y = 46.5 }, to = { x = -131.5, y = 46.5 }, auto_supply = false })
    assert_true(cp and cp.ok == true and (cp.entity_count or 0) >= 5, "connect_pipes plan failed")
    t.stage = "v12_pipes_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "v12_power_wait timed out")
end

local function step_v12_pipes_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "connect_pipes must complete cleanly")
    local surface = game.surfaces["nauvis"]
    local pipe_cnt = surface.count_entities_filtered({
      name = "pipe",
      area = { { -138, 45 }, { -130, 48 } },
      force = "player",
    })
    assert_true(pipe_cnt >= 5, "expected >=5 pipes placed, got " .. tostring(pipe_cnt))

    local lab = surface.create_entity({ name = "lab", position = { x = -126.5, y = 48.5 }, force = "player" })
    assert_true(lab and lab.valid, "failed to create test lab")
    t.v12_lab_unit = lab.unit_number

    for _, pre in ipairs({ "steam-power", "automation-science-pack" }) do
      if game.forces["player"].technologies[pre] then
        game.forces["player"].technologies[pre].researched = true
      end
    end
    local sr = call_ai("set_research", { bot_id = "ada", technology = "automation" })
    assert_true(sr and sr.ok == true and sr.current_research == "automation", "set_research automation failed: " .. helpers.table_to_json(sr or {}))
    local fsum = call_ai("get_factory_summary", { bot_id = "ada" })
    assert_true(fsum.research and fsum.research.current and fsum.research.current.name == "automation", "factory summary missing active research")
    assert_true(fsum.research.labs >= 1, "factory summary missing labs count")

    local sl = call_ai("supply_labs", { bot_id = "ada", packs_per_lab = 5, radius = 48 })
    assert_true(sl and sl.ok == true, "supply_labs enqueue failed")
    t.stage = "v12_labs_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "v12_pipes_wait timed out")
end

local function step_v12_labs_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "supply_labs must complete cleanly")
    local surface = game.surfaces["nauvis"]
    local labs = surface.find_entities_filtered({ name = "lab", position = { x = -126.5, y = 48.5 }, radius = 2, force = "player" })
    assert_true(#labs >= 1, "test lab missing")
    local lab_inv = labs[1].get_inventory(defines.inventory.lab_input)
    assert_true(lab_inv and lab_inv.get_item_count("automation-science-pack") >= 5, "lab must hold >=5 automation-science-pack")

    local furn = surface.create_entity({ name = "stone-furnace", position = { x = -120, y = 40 }, force = "player" })
    assert_true(furn and furn.valid, "failed to create test furnace for repair")
    furn.health = 50
    t.v12_furn_unit = furn.unit_number

    local doomed = surface.create_entity({ name = "wooden-chest", position = { x = -116.5, y = 40.5 }, force = "player" })
    assert_true(doomed and doomed.valid, "failed to create test chest for on_entity_died")
    doomed.die()

    local fsum = call_ai("get_factory_summary", { bot_id = "ada" })
    assert_true(fsum.maintenance and fsum.maintenance.damaged_count >= 1, "expected damaged_count >= 1")
    assert_true(fsum.maintenance.destroyed_count >= 1, "expected destroyed_count >= 1 after chest.die()")

    local rr = call_ai("repair_and_rebuild", { bot_id = "ada", x = -118, y = 40, radius = 20, auto_supply = false })
    assert_true(rr and rr.ok == true, "repair_and_rebuild enqueue failed")
    t.stage = "v12_repair_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "v12_labs_wait timed out")
end

local function step_v12_repair_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "repair_and_rebuild must complete cleanly")
    local surface = game.surfaces["nauvis"]
    local furns = surface.find_entities_filtered({ name = "stone-furnace", position = { x = -120, y = 40 }, radius = 1, force = "player" })
    assert_true(#furns >= 1 and furns[1].health == furns[1].max_health, "furnace must be fully repaired")
    local rebuilt = surface.count_entities_filtered({ name = "wooden-chest", position = { x = -116.5, y = 40.5 }, radius = 1, force = "player" })
    assert_true(rebuilt >= 1, "destroyed wooden-chest must be rebuilt")

    local lm_g = call_ai("set_landmark", { bot_id = "ada", landmark_name = "gate_north", x = -112.5, y = 48.5, kind = "defense" })
    assert_true(lm_g and lm_g.ok == true, "set_landmark gate_north failed")
    local fa = call_ai("fortify_area", { bot_id = "ada", landmark = "gate_north", turret_count = 2, ammo_per_turret = 10, auto_supply = false })
    assert_true(fa and fa.ok == true, "fortify_area enqueue failed")
    t.stage = "v12_fortify_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 300, "v12_repair_wait timed out")
end

local function step_v12_fortify_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "fortify_area must complete cleanly")
    local surface = game.surfaces["nauvis"]
    local turrets = surface.find_entities_filtered({
      name = "gun-turret",
      position = { x = -112.5, y = 48.5 },
      radius = 14,
      force = "player",
    })
    assert_true(#turrets >= 2, "expected >=2 gun-turrets placed at landmark gate_north")
    for _, turret in ipairs(turrets) do
      local inv = turret.get_inventory(defines.inventory.turret_ammo)
      assert_true(inv and inv.get_item_count() >= 10, "each fortified turret must be loaded with >=10 ammo")
    end

    assert_true(call_ai("delete_landmark", { landmark_name = "src_pad" }).ok == true, "delete_landmark src_pad failed")
    assert_true(call_ai("delete_landmark", { landmark_name = "dst_pad" }).ok == true, "delete_landmark dst_pad failed")
    assert_true(call_ai("delete_landmark", { landmark_name = "gate_north" }).ok == true, "delete_landmark gate_north failed")

    -- Stage 22: v1.4.0 Features (Role colors, Map pings, Strict unfiltered dump_excess, Upgrade area, Patrol, Auto-respawn + Corpse recovery)
    surface.request_to_generate_chunks({ x = -145, y = -48 }, 3)
    surface.force_generate_chunk_requests()
    clear_test_rect(surface, -172, -68, -118, -28)
    for _, enemy in ipairs(surface.find_entities_filtered({ position = { x = -145, y = -48 }, radius = 80, force = "enemy" })) do
      if enemy.valid then
        enemy.destroy()
      end
    end

    local ada_ent = find_bot_entity(surface, "ada")
    assert_true(ada_ent.color ~= nil and ada_ent.color.r > 0.9 and ada_ent.color.g > 0.45 and ada_ent.color.b < 0.3,
      "builder Ada should have orange role color on spawn")

    local sc1 = call_ai("set_color", { bot_id = "ada", color = "purple" })
    assert_true(sc1 and sc1.ok == true and ada_ent.color.b > 0.85, "set_color purple failed")
    local sc2 = call_ai("set_color", { bot_id = "ada", color = "default" })
    assert_true(sc2 and sc2.ok == true and ada_ent.color.r > 0.9 and ada_ent.color.b < 0.3, "set_color default reset failed")

    -- Inline [gps=x,y] map ping parsing + persistent last_ping + resolve_point("ping")
    local ping_chat = call_ai("simulate_chat", {
      player_name = "Alice",
      player_index = 1,
      position = { x = -158, y = -48 },
      message = "@Ada check here [gps=-154.5,-48.5]",
    })
    assert_true(ping_chat and ping_chat.ok == true and ping_chat.entry and ping_chat.entry.ping_position ~= nil,
      "simulate_chat must extract inline [gps=...] ping_position")
    assert_true(math.abs(ping_chat.entry.ping_position.x - (-154.5)) < 0.1, "parsed ping X mismatch")

    local followup_chat = call_ai("simulate_chat", {
      player_name = "Alice",
      player_index = 1,
      position = { x = -158, y = -48 },
      message = "@Ada walk to last ping",
    })
    assert_true(followup_chat and followup_chat.ok == true and followup_chat.entry and followup_chat.entry.last_ping ~= nil,
      "follow-up chat must attach persistent last_ping")

    ada_ent.teleport({ -162, -48 })
    local mp = call_ai("move_to", { bot_id = "ada", landmark = "ping" })
    assert_true(mp and mp.ok == true, "move_to landmark='ping' failed: " .. helpers.table_to_json(mp or {}))

    t.stage = "v14_ping_move_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 300, "v12_fortify_wait timed out")
end

-- Stage 22: v1.4.0 feature verifications ------------------------------------

local function step_v14_ping_move_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "move_to ping must complete")
    assert_true(dist(st.position, { x = -154.5, y = -48.5 }) <= 1.5, "ada did not reach ping coordinate")

    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.teleport({ -156, -42 })
    ada_ent.get_main_inventory().clear()
    ada_ent.get_inventory(defines.inventory.character_guns).clear()
    ada_ent.get_inventory(defines.inventory.character_ammo).clear()
    ada_ent.get_inventory(defines.inventory.character_armor).clear()
    ada_ent.insert({ name = "wood", count = 12 })
    ada_ent.insert({ name = "stone", count = 15 })
    ada_ent.insert({ name = "iron-ore", count = 8 })
    ada_ent.insert({ name = "submachine-gun", count = 1 })
    ada_ent.insert({ name = "firearm-magazine", count = 10 })
    ada_ent.insert({ name = "repair-pack", count = 1 })
    ada_ent.insert({ name = "raw-fish", count = 2 })
    call_ai("equip_gear", { bot_id = "ada" })
    ada_ent.insert({ name = "shotgun", count = 1 })

    -- Filtered & logistic chests placed CLOSER than the unfiltered wooden-chest: MUST NEVER receive dumped items!
    local c_stor = surface.create_entity({ name = "storage-chest", position = { x = -154.5, y = -42.5 }, force = "player" })
    assert_true(c_stor and c_stor.valid, "failed to create filtered storage-chest")
    c_stor.storage_filter = "copper-plate"
    t.v14_stor_unit = c_stor.unit_number

    local c_req = surface.create_entity({ name = "requester-chest", position = { x = -154.5, y = -40.5 }, force = "player" })
    assert_true(c_req and c_req.valid, "failed to create requester-chest")
    t.v14_req_unit = c_req.unit_number

    local c_prov = surface.create_entity({ name = "passive-provider-chest", position = { x = -153.5, y = -42.5 }, force = "player" })
    assert_true(c_prov and c_prov.valid, "failed to create passive-provider-chest")
    t.v14_prov_unit = c_prov.unit_number

    local furn_fuel = surface.create_entity({ name = "stone-furnace", position = { x = -152, y = -40 }, force = "player" })
    assert_true(furn_fuel and furn_fuel.valid, "failed to create fuel furnace for dump_excess")
    t.v14_fuel_furn_unit = furn_fuel.unit_number

    local c_ok = surface.create_entity({ name = "wooden-chest", position = { x = -146.5, y = -42.5 }, force = "player" })
    assert_true(c_ok and c_ok.valid, "failed to create unfiltered wooden-chest")
    t.v14_unfiltered_unit = c_ok.unit_number

    local de = call_ai("dump_excess", { bot_id = "ada", mode = "junk", burn_wood = true, radius = 32 })
    assert_true(de and de.ok == true, "dump_excess dispatch failed: " .. helpers.table_to_json(de or {}))
    t.stage = "v14_dump_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "v14_ping_move_wait timed out")
end

local function step_v14_dump_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed", "dump_excess must complete cleanly: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    local c_stor = find_entity_by_unit(surface, "storage-chest", t.v14_stor_unit)
    local c_req = find_entity_by_unit(surface, "requester-chest", t.v14_req_unit)
    local c_prov = find_entity_by_unit(surface, "passive-provider-chest", t.v14_prov_unit)
    local furn_fuel = find_entity_by_unit(surface, "stone-furnace", t.v14_fuel_furn_unit)
    local c_ok = find_entity_by_unit(surface, "wooden-chest", t.v14_unfiltered_unit)

    assert_eq(c_stor.get_inventory(defines.inventory.chest).get_item_count(), 0, "filtered storage-chest must stay EMPTY")
    assert_eq(c_req.get_inventory(defines.inventory.chest).get_item_count(), 0, "requester-chest must stay EMPTY")
    assert_eq(c_prov.get_inventory(defines.inventory.chest).get_item_count(), 0, "passive-provider-chest must stay EMPTY")

    assert_eq(furn_fuel.get_fuel_inventory().get_item_count("wood"), 10, "furnace must burn up to 10 excess wood")
    assert_eq(c_ok.get_item_count("wood"), 2, "remaining 2 wood must go into unfiltered chest")
    assert_eq(c_ok.get_item_count("stone"), 15, "15 stone must go into unfiltered chest")
    assert_eq(c_ok.get_item_count("iron-ore"), 8, "8 iron-ore must go into unfiltered chest")

    assert_eq(ada_ent.get_item_count("repair-pack"), 1, "repair-pack must NOT be dumped")
    assert_eq(ada_ent.get_item_count("raw-fish"), 2, "raw-fish must NOT be dumped")
    assert_eq(ada_ent.get_item_count("shotgun"), 1, "spare gun in backpack must NOT be dumped")
    assert_true(st.combat and st.combat.weapon == "submachine-gun" and (st.combat.ammo_count or 0) >= 1,
      "weapon & ammo must remain equipped: " .. helpers.table_to_json(st.combat or {}))

    -- Remove unfiltered chest & verify dump_excess strictly refuses filtered chests
    c_ok.destroy()
    ada_ent.insert({ name = "stone", count = 5 })
    local de_fail = call_ai("dump_excess", { bot_id = "ada", mode = "junk", burn_wood = false, radius = 32 })
    assert_true(de_fail and de_fail.ok == true, "dump_excess second dispatch failed")
    t.stage = "v14_dump_reject_filtered_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 250, "v14_dump_wait timed out")
end

local function step_v14_dump_reject_filtered_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "failed" and st.last_task_result.reason == "no_unfiltered_chest_available",
      "dump_excess must fail with no_unfiltered_chest_available when only filtered/logistic chests exist: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local c_stor = find_entity_by_unit(surface, "storage-chest", t.v14_stor_unit)
    local c_req = find_entity_by_unit(surface, "requester-chest", t.v14_req_unit)
    local c_prov = find_entity_by_unit(surface, "passive-provider-chest", t.v14_prov_unit)
    assert_eq(c_stor.get_inventory(defines.inventory.chest).get_item_count(), 0, "filtered storage-chest must STILL be empty")
    assert_eq(c_req.get_inventory(defines.inventory.chest).get_item_count(), 0, "requester-chest must STILL be empty")
    assert_eq(c_prov.get_inventory(defines.inventory.chest).get_item_count(), 0, "passive-provider-chest must STILL be empty")

    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(ada_ent.get_item_count("stone"), 5, "stone must remain safely in bot inventory")

    -- Upgrade area test (furnaces, belts, chests preserving contents)
    for _, tech in ipairs({ "steel-processing", "advanced-material-processing", "logistics", "logistics-2" }) do
      if game.forces["player"].technologies[tech] then
        game.forces["player"].technologies[tech].researched = true
      end
    end
    clear_test_rect(surface, -162, -62, -138, -48)
    ada_ent.teleport({ -156, -56 })
    ada_ent.get_main_inventory().clear()
    ada_ent.insert({ name = "steel-furnace", count = 2 })
    ada_ent.insert({ name = "fast-transport-belt", count = 2 })
    ada_ent.insert({ name = "iron-chest", count = 1 })

    local uf1 = surface.create_entity({ name = "stone-furnace", position = { x = -152, y = -56 }, force = "player" })
    local uf2 = surface.create_entity({ name = "stone-furnace", position = { x = -150, y = -56 }, force = "player" })
    local ub1 = surface.create_entity({ name = "transport-belt", position = { x = -152.5, y = -53.5 }, direction = defines.direction.east, force = "player" })
    local ub2 = surface.create_entity({ name = "transport-belt", position = { x = -151.5, y = -53.5 }, direction = defines.direction.east, force = "player" })
    local uc1 = surface.create_entity({ name = "wooden-chest", position = { x = -148.5, y = -56.5 }, force = "player" })
    assert_true(uf1 and uf2 and ub1 and ub2 and uc1, "failed to create entities for upgrade_area")
    uc1.insert({ name = "copper-plate", count = 7 })

    local ug = call_ai("upgrade_area", { bot_id = "ada", x = -151, y = -55, radius = 12, auto_supply = false })
    assert_true(ug and ug.ok == true, "upgrade_area enqueue failed: " .. helpers.table_to_json(ug or {}))
    t.stage = "v14_upgrade_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 120, "v14_dump_reject_filtered_wait timed out")
end

local function step_v14_upgrade_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed",
      "upgrade_area must complete cleanly: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local ada_ent = find_bot_entity(surface, "ada")
    assert_eq(surface.count_entities_filtered({ name = "steel-furnace", position = { x = -151, y = -55 }, radius = 10, force = "player" }), 2, "expected 2 steel-furnaces")
    assert_eq(surface.count_entities_filtered({ name = "fast-transport-belt", position = { x = -151, y = -55 }, radius = 10, force = "player" }), 2, "expected 2 fast-transport-belts")
    local iron_chests = surface.find_entities_filtered({ name = "iron-chest", position = { x = -148.5, y = -56.5 }, radius = 1, force = "player" })
    assert_eq(#iron_chests, 1, "expected wooden-chest upgraded to iron-chest")
    assert_eq(iron_chests[1].get_item_count("copper-plate"), 7, "chest contents must be preserved after fast_replace upgrade")
    assert_eq(ada_ent.get_item_count("stone-furnace"), 2, "old stone-furnaces returned to bot")
    assert_eq(ada_ent.get_item_count("transport-belt"), 2, "old transport-belts returned to bot")
    assert_eq(ada_ent.get_item_count("wooden-chest"), 1, "old wooden-chest returned to bot")

    -- Patrol landmarks + wall repair + turret ammo refill + auto-respawn & corpse recovery
    clear_test_rect(surface, -142, -62, -120, -40)
    local spawn_rex = call_ai("spawn", {
      name = "Rex",
      role = "defender",
      mode = "autonomous",
      position = { x = -138, y = -52 },
      respawn_delay_ticks = 20,
    })
    assert_true(spawn_rex and spawn_rex.ok == true, "spawn Rex failed")
    local rex_ent = find_bot_entity(surface, "rex")
    assert_true(rex_ent.color ~= nil and rex_ent.color.r > 0.9 and rex_ent.color.g < 0.35,
      "defender Rex must have red role color on spawn")

    rex_ent.insert({ name = "light-armor", count = 1 })
    rex_ent.insert({ name = "submachine-gun", count = 1 })
    rex_ent.insert({ name = "piercing-rounds-magazine", count = 20 })
    rex_ent.insert({ name = "repair-pack", count = 2 })
    rex_ent.insert({ name = "iron-plate", count = 15 })
    call_ai("equip_gear", { bot_id = "rex" })
    rex_ent.insert({ name = "firearm-magazine", count = 10 })

    local wall = surface.create_entity({ name = "stone-wall", position = { x = -132.5, y = -50.5 }, force = "player" })
    assert_true(wall and wall.valid, "failed to create patrol stone-wall")
    wall.health = 100
    t.v14_wall_unit = wall.unit_number

    local pt = surface.create_entity({ name = "gun-turret", position = { x = -134, y = -52 }, force = "player" })
    assert_true(pt and pt.valid, "failed to create patrol gun-turret")
    t.v14_pturret_unit = pt.unit_number

    assert_true(call_ai("set_landmark", { bot_id = "rex", landmark_name = "patrol_a", x = -133, y = -51, kind = "defense" }).ok == true, "set patrol_a failed")
    assert_true(call_ai("set_landmark", { bot_id = "rex", landmark_name = "patrol_b", x = -126, y = -51, kind = "defense" }).ok == true, "set patrol_b failed")

    local pat = call_ai("patrol_landmarks", {
      bot_id = "rex",
      landmarks = { "patrol_a", "patrol_b" },
      loops = 1,
      dwell_ticks = 12,
      radius = 10,
      ammo_per_turret = 5,
    })
    assert_true(pat and pat.ok == true, "patrol_landmarks dispatch failed: " .. helpers.table_to_json(pat or {}))
    t.stage = "v14_patrol_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 300, "v14_upgrade_wait timed out")
end

local function step_v14_patrol_wait(t)
  local st = call_ai("get_state", { bot_id = "rex" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed",
      "patrol_landmarks must complete 1 loop: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local wall = find_entity_by_unit(surface, "stone-wall", t.v14_wall_unit)
    local pt = find_entity_by_unit(surface, "gun-turret", t.v14_pturret_unit)
    assert_true(wall and wall.health == wall.max_health, "patrol must repair damaged wall")
    local pt_inv = pt.get_inventory(defines.inventory.turret_ammo)
    assert_true(pt_inv and pt_inv.get_item_count() >= 5, "patrol must load >=5 ammo into turret")

    -- Save a "base" landmark nearby so respawn tests base-landmark respawn & swift recovery walk
    assert_true(call_ai("set_landmark", { bot_id = "rex", landmark_name = "base", x = -142, y = -52, kind = "general" }).ok == true, "set base landmark failed")

    -- Kill Rex to verify corpse preservation, auto-respawn, and automatic recover_corpse
    local rex_ent = find_bot_entity(surface, "rex")
    rex_ent.die()

    local dead_st = call_ai("get_state", { bot_id = "rex" })
    assert_true(dead_st.pending_respawn == true, "dead Rex must enter pending_respawn")
    assert_true(dead_st.has_corpse == true, "dead Rex must have valid character-corpse")
    local corpses = surface.count_entities_filtered({ name = "character-corpse", position = dead_st.corpse_position, radius = 2 })
    assert_true(corpses >= 1, "character-corpse entity must exist on surface")

    t.stage = "v14_respawn_recover_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 400, "v14_patrol_wait timed out")
end

local function step_v14_respawn_recover_wait(t)
  local st = call_ai("get_state", { bot_id = "rex" })
  if st.valid == true and st.pending_respawn == false and st.has_corpse == false and st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.type == "recover_corpse" and st.last_task_result.status == "completed",
      "Rex must auto-execute and complete recover_corpse: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local rex_ent = find_bot_entity(surface, "rex")
    assert_true(rex_ent.color ~= nil and rex_ent.color.r > 0.9 and rex_ent.color.g < 0.35,
      "respawned Rex must keep red role color")
    assert_eq(rex_ent.get_item_count("iron-plate"), 15, "recovered 15 iron-plate from corpse")
    assert_true(st.combat and st.combat.armor == "light-armor" and st.combat.weapon == "submachine-gun" and st.combat.ammo_count >= 10,
      "recovered armor, gun, and remaining ammo must be re-equipped: " .. helpers.table_to_json(st.combat or {}))

    assert_true(call_ai("delete_landmark", { landmark_name = "patrol_a" }).ok == true, "delete_landmark patrol_a failed")
    assert_true(call_ai("delete_landmark", { landmark_name = "patrol_b" }).ok == true, "delete_landmark patrol_b failed")
    assert_true(call_ai("delete_landmark", { landmark_name = "base" }).ok == true, "delete_landmark base failed")
    assert_true(call_ai("despawn", { bot_id = "rex" }).ok == true, "final despawn rex failed")
    assert_true(call_ai("stop", { bot_id = "ada" }).ok == true, "reset stop ada before v15 failed")
    assert_true(call_ai("set_mode", { bot_id = "ada", mode = "autonomous" }).ok == true, "re-enable ada for v15 failed")

    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.get_main_inventory().clear()

    surface.request_to_generate_chunks({ x = -150, y = -100 }, 3)
    surface.force_generate_chunk_requests()
    local enemies = surface.find_entities_filtered({
      area = { { -210, -160 }, { -90, -55 } },
      force = "enemy",
    })
    for _, enemy in ipairs(enemies) do
      if enemy.valid then
        enemy.destroy()
      end
    end
    clear_test_rect(surface, -184, -138, -110, -70)
    game.forces["player"].chart(surface, { { -192, -144 }, { -96, -64 } })

    t.stage = "v15_chart_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 600, "v14_respawn_recover_wait timed out: " .. helpers.table_to_json(st or {}))
end

local function find_landmark_entry(lm_name)
  local res = call_ai("list_landmarks", {})
  assert_true(res and res.ok == true, "list_landmarks failed")
  local target = string.lower(lm_name)
  for _, entry in ipairs(res.landmarks or {}) do
    if string.lower(tostring(entry.id or "")) == target or string.lower(tostring(entry.name or "")) == target then
      return entry
    end
  end
  return nil
end

local function step_v15_chart_wait(t)
  local surface = game.surfaces["nauvis"]
  local force = game.forces["player"]
  local chunks = {
    { x = -6, y = -4 }, { x = -5, y = -4 }, { x = -4, y = -4 },
    { x = -6, y = -3 }, { x = -5, y = -3 }, { x = -4, y = -3 },
  }
  local all_charted = true
  for _, ch in ipairs(chunks) do
    if not force.is_chunk_charted(surface, ch) then
      all_charted = false
      break
    end
  end

  if all_charted then
    -- Stage 23a: Native Factorio player map tags auto-synced to landmarks
    local t1 = force.add_chart_tag(surface, { position = { x = -160, y = -84 }, text = "west_iron_ore" })
    local t2 = force.add_chart_tag(surface, { position = { x = -148, y = -84 }, text = "def: south_wall" })
    local t3 = force.add_chart_tag(surface, { position = { x = -144, y = -84 }, text = "[LM] ignored_internal" })
    local t4 = force.add_chart_tag(surface, { position = { x = -142, y = -84 }, text = "Ada: ignored_status" })
    assert_true(t1 and t1.valid and t2 and t2.valid, "failed to create player chart tags")

    local lm1 = find_landmark_entry("west_iron_ore")
    assert_true(lm1 ~= nil and lm1.kind == "mine", "player chart tag west_iron_ore must auto-sync as mine landmark")
    local lm2 = find_landmark_entry("south_wall")
    assert_true(lm2 ~= nil and lm2.kind == "defense", "player chart tag 'def: south_wall' must auto-sync as defense landmark")
    assert_true(find_landmark_entry("[LM] ignored_internal") == nil, "internal [LM] chart tag must be ignored")
    assert_true(find_landmark_entry("Ada: ignored_status") == nil, "internal bot status tag must be ignored")

    t1.text = "west_iron_ore_2"
    t2.destroy()
    if t3 and t3.valid then t3.destroy() end
    if t4 and t4.valid then t4.destroy() end

    assert_true(find_landmark_entry("west_iron_ore") == nil, "old west_iron_ore landmark must be removed after rename")
    local lm1_renamed = find_landmark_entry("west_iron_ore_2")
    assert_true(lm1_renamed ~= nil and lm1_renamed.kind == "mine", "renamed chart tag west_iron_ore_2 must exist")
    assert_true(find_landmark_entry("south_wall") == nil, "destroyed chart tag south_wall must be removed from landmarks")

    -- Stage 23b: Early burner mining outpost using map-tag landmark anchor
    for ox = -162, -157 do
      for oy = -86, -83 do
        surface.create_entity({ name = "iron-ore", position = { x = ox + 0.5, y = oy + 0.5 }, amount = 2000 })
      end
    end
    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.teleport({ -165, -84 })
    ada_ent.get_main_inventory().clear()
    ada_ent.insert({ name = "burner-mining-drill", count = 4 })
    ada_ent.insert({ name = "stone-furnace", count = 4 })
    ada_ent.insert({ name = "burner-inserter", count = 4 })
    ada_ent.insert({ name = "wooden-chest", count = 6 })

    local out_b = call_ai("build_outpost", {
      bot_id = "ada",
      tier = "burner",
      size = "small",
      include_smelting = true,
      include_chests = true,
      anchor = "west_iron_ore_2",
      landmark_name = "outpost_burner",
      auto_supply = false,
    })
    assert_true(out_b and out_b.ok == true, "burner build_outpost dispatch failed: " .. helpers.table_to_json(out_b or {}))
    assert_true(out_b.tiers and out_b.tiers.drill == "burner-mining-drill" and out_b.tiers.furnace == "stone-furnace",
      "burner outpost must resolve burner tiers: " .. helpers.table_to_json(out_b.tiers or {}))

    t.v15_tag1_num = t1.tag_number
    t.stage = "v15_burner_outpost_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 200, "v15_chart_wait timed out waiting for chunk charting")
end

local function step_v15_burner_outpost_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed",
      "burner outpost build must complete: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local center = { x = -160, y = -84 }
    assert_true(surface.count_entities_filtered({ name = "burner-mining-drill", position = center, radius = 18, force = "player" }) >= 2,
      "expected >= 2 burner-mining-drills at burner outpost")
    assert_true(surface.count_entities_filtered({ name = "stone-furnace", position = center, radius = 18, force = "player" }) >= 2,
      "expected >= 2 stone-furnaces at burner outpost")
    assert_true(surface.count_entities_filtered({ name = "wooden-chest", position = center, radius = 18, force = "player" }) >= 2,
      "expected >= 2 wooden-chests at burner outpost")
    local lm_b = find_landmark_entry("outpost_burner")
    assert_true(lm_b ~= nil and lm_b.kind == "mine", "burner outpost must auto-save mine landmark")

    -- Stage 23c: Auto-tier late-game electric mining outpost with water obstacle + defense
    local force = game.forces["player"]
    for _, tech_name in ipairs({
      "fast-inserter",
      "electric-energy-distribution-1",
      "advanced-material-processing-2",
      "logistics-2",
      "steel-processing",
      "stone-wall",
      "gun-turret",
    }) do
      if force.technologies[tech_name] then
        force.technologies[tech_name].researched = true
      end
    end

    local sp = surface.create_entity({ name = "solar-panel", position = { x = -120, y = -124 }, force = "player" })
    assert_true(sp and sp.valid, "failed to place solar-panel for grid power check")

    for ox = -156, -152 do
      for oy = -114, -110 do
        surface.create_entity({ name = "iron-ore", position = { x = ox + 0.5, y = oy + 0.5 }, amount = 2000 })
      end
    end
    local water_tiles = {}
    for wx = -160, -144 do
      for wy = -108, -104 do
        water_tiles[#water_tiles + 1] = { name = "water", position = { x = wx, y = wy } }
      end
    end
    surface.set_tiles(water_tiles)

    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.teleport({ -162, -112 })
    ada_ent.get_main_inventory().clear()
    ada_ent.insert({ name = "electric-mining-drill", count = 6 })
    ada_ent.insert({ name = "electric-furnace", count = 6 })
    ada_ent.insert({ name = "fast-transport-belt", count = 60 })
    ada_ent.insert({ name = "fast-inserter", count = 20 })
    ada_ent.insert({ name = "medium-electric-pole", count = 20 })
    ada_ent.insert({ name = "steel-chest", count = 6 })
    ada_ent.insert({ name = "gun-turret", count = 4 })
    ada_ent.insert({ name = "stone-wall", count = 24 })
    ada_ent.get_main_inventory().insert({ name = "piercing-rounds-magazine", count = 40 })

    local out_a = call_ai("build_outpost", {
      bot_id = "ada",
      size = "small",
      include_smelting = true,
      include_chests = true,
      include_defense = true,
      turret_count = 2,
      x = -154,
      y = -112,
      landmark_name = "outpost_auto_def",
      auto_supply = false,
    })
    assert_true(out_a and out_a.ok == true, "auto build_outpost dispatch failed: " .. helpers.table_to_json(out_a or {}))
    assert_true(out_a.tiers and out_a.tiers.drill == "electric-mining-drill"
      and out_a.tiers.furnace == "electric-furnace"
      and out_a.tiers.belt == "fast-transport-belt"
      and out_a.tiers.inserter == "fast-inserter"
      and out_a.tiers.chest == "steel-chest"
      and out_a.tiers.pole == "medium-electric-pole",
      "auto build_outpost must pick unlocked high tiers: " .. helpers.table_to_json(out_a.tiers or {}))

    t.stage = "v15_auto_outpost_wait"
    t.stage_start_tick = game.tick
    return
  end
  assert_true(game.tick - t.stage_start_tick < 450, "v15_burner_outpost_wait timed out: " .. helpers.table_to_json(st or {}))
end

local function step_v15_auto_outpost_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil and st.last_task_result and st.last_task_result.type == "fortify_area" then
    assert_true(st.last_task_result.status == "completed",
      "post-outpost fortify_area must complete: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local center = { x = -154, y = -112 }
    assert_true(surface.count_entities_filtered({ name = "electric-mining-drill", position = center, radius = 28, force = "player" }) >= 2,
      "expected >= 2 electric-mining-drills at auto outpost")
    assert_true(surface.count_entities_filtered({ name = "electric-furnace", position = center, radius = 28, force = "player" }) >= 2,
      "expected >= 2 electric-furnaces at auto outpost")
    assert_true(surface.count_entities_filtered({ name = "fast-transport-belt", position = center, radius = 28, force = "player" }) >= 6,
      "expected >= 6 fast-transport-belts at auto outpost")
    assert_true(surface.count_entities_filtered({ name = "steel-chest", position = center, radius = 28, force = "player" }) >= 1,
      "expected >= 1 steel-chest at auto outpost")
    local turrets = surface.find_entities_filtered({ name = "gun-turret", position = center, radius = 28, force = "player" })
    assert_true(#turrets >= 2, "expected >= 2 gun-turrets at defended auto outpost")
    local loaded = 0
    local turret_info = {}
    for _, tur in ipairs(turrets) do
      local tinv = tur.get_inventory(defines.inventory.turret_ammo)
      local cnt = (tinv and tinv.valid) and tinv.get_item_count() or 0
      turret_info[#turret_info + 1] = { pos = tur.position, ammo = cnt }
      if cnt >= 10 then
        loaded = loaded + 1
      end
    end
    assert_true(loaded >= 2, "expected >= 2 loaded gun-turrets at auto outpost: " .. helpers.table_to_json({
      fortify = st.last_task_result,
      bot_pos = st.position,
      inv = st.inventory,
      turrets = turret_info,
    }))
    assert_true(surface.count_entities_filtered({ name = "stone-wall", position = center, radius = 28, force = "player" }) >= 4,
      "expected >= 4 stone-walls at defended auto outpost")
    local lm_def = find_landmark_entry("outpost_auto_def")
    assert_true(lm_def ~= nil and lm_def.kind == "defense", "defended outpost must auto-save defense landmark")

    -- Stage 23d: smelting_column with tier="auto" and output_chest=true
    local ada_ent = find_bot_entity(surface, "ada")
    ada_ent.teleport({ -130, -86 })
    ada_ent.get_main_inventory().clear()
    ada_ent.insert({ name = "electric-furnace", count = 4 })
    ada_ent.insert({ name = "fast-inserter", count = 12 })
    ada_ent.insert({ name = "fast-transport-belt", count = 30 })
    ada_ent.insert({ name = "medium-electric-pole", count = 10 })
    ada_ent.insert({ name = "steel-chest", count = 2 })

    local sm_res = call_ai("build_module", {
      bot_id = "ada",
      module_type = "smelting_column",
      count = 2,
      tier = "auto",
      output_chest = true,
      x = -126,
      y = -88,
      auto_supply = false,
    })
    assert_true(sm_res and sm_res.ok == true, "smelting_column auto + output_chest dispatch failed: " .. helpers.table_to_json(sm_res or {}))

    t.stage = "v15_smelting_chest_wait"
    t.stage_start_tick = game.tick
    return
  elseif st.active_task == nil and st.last_task_result and st.last_task_result.type == "build_module" and st.last_task_result.status ~= "completed" then
    error("auto build_outpost failed before fortify_area: " .. helpers.table_to_json(st.last_task_result))
  end
  assert_true(game.tick - t.stage_start_tick < 900, "v15_auto_outpost_wait timed out: " .. helpers.table_to_json(st or {}))
end

local function step_v15_smelting_chest_wait(t)
  local st = call_ai("get_state", { bot_id = "ada" })
  if st.active_task == nil then
    assert_true(st.last_task_result and st.last_task_result.status == "completed",
      "smelting_column auto + output_chest must complete: " .. helpers.table_to_json(st.last_task_result or {}))
    local surface = game.surfaces["nauvis"]
    local center = { x = -126, y = -88 }
    assert_eq(surface.count_entities_filtered({ name = "electric-furnace", position = center, radius = 18, force = "player" }), 2,
      "expected 2 electric-furnaces in auto smelting_column")
    assert_true(surface.count_entities_filtered({ name = "steel-chest", position = center, radius = 18, force = "player" }) >= 1,
      "expected >= 1 steel-chest from output_chest=true")
    assert_true(surface.count_entities_filtered({ name = "fast-transport-belt", position = center, radius = 18, force = "player" }) >= 6,
      "expected >= 6 fast-transport-belts in auto smelting_column")

    assert_true(call_ai("delete_landmark", { landmark_name = "outpost_burner" }).ok == true, "cleanup outpost_burner failed")
    assert_true(call_ai("delete_landmark", { landmark_name = "outpost_auto_def" }).ok == true, "cleanup outpost_auto_def failed")
    local force = game.forces["player"]
    for _, tag in ipairs(force.find_chart_tags(surface)) do
      if tag and tag.valid and tag.tag_number == t.v15_tag1_num then
        tag.destroy()
      end
    end
    assert_true(call_ai("stop", { bot_id = "ada" }).ok == true, "final stop ada failed")

    t.stage = "done"
    log("[AI_COMPANION_TEST] ALL_TESTS_PASSED")
    script.finish_test(true)
    return
  end
  assert_true(game.tick - t.stage_start_tick < 500, "v15_smelting_chest_wait timed out: " .. helpers.table_to_json(st or {}))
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
  v11_visuals_and_despawn = step_v11_visuals_and_despawn,
  v12_belts_wait = step_v12_belts_wait,
  v12_power_wait = step_v12_power_wait,
  v12_pipes_wait = step_v12_pipes_wait,
  v12_labs_wait = step_v12_labs_wait,
  v12_repair_wait = step_v12_repair_wait,
  v12_fortify_wait = step_v12_fortify_wait,
  v14_ping_move_wait = step_v14_ping_move_wait,
  v14_dump_wait = step_v14_dump_wait,
  v14_dump_reject_filtered_wait = step_v14_dump_reject_filtered_wait,
  v14_upgrade_wait = step_v14_upgrade_wait,
  v14_patrol_wait = step_v14_patrol_wait,
  v14_respawn_recover_wait = step_v14_respawn_recover_wait,
  v15_chart_wait = step_v15_chart_wait,
  v15_burner_outpost_wait = step_v15_burner_outpost_wait,
  v15_auto_outpost_wait = step_v15_auto_outpost_wait,
  v15_smelting_chest_wait = step_v15_smelting_chest_wait,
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

  if event.tick >= 15500 then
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
