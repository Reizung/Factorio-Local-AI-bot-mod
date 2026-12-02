-- AI Companion mod entry point.
-- Multiplayer-safe: zero mutable file-local state, all state in `storage`,
-- and script.on_load never mutates `storage` or reads `game`.

local state = require("scripts.state")
local bots = require("scripts.bots")
local chat = require("scripts.chat")
local movement = require("scripts.movement")
local tasks = require("scripts.tasks")
local rcon_api = require("scripts.rcon_api")

script.on_init(function()
  state.init()
end)

script.on_configuration_changed(function(_data)
  state.ensure()
end)

script.on_load(function()
  -- Intentionally empty: never touch `game` or mutate `storage` in on_load.
end)

script.on_event(defines.events.on_tick, function(_event)
  state.ensure()
  tasks.on_tick()
end)

script.on_event(defines.events.on_script_path_request_finished, function(event)
  state.ensure()
  movement.on_script_path_request_finished(event)
end)

script.on_event(defines.events.on_console_chat, function(event)
  state.ensure()
  chat.on_console_chat(event)
end)

script.on_event(defines.events.on_player_left_game, function(event)
  state.ensure()
  bots.on_player_left_game(event)
end)

script.on_event(defines.events.on_object_destroyed, function(event)
  state.ensure()
  bots.on_object_destroyed(event)
end)

rcon_api.register_commands()
rcon_api.register_remote_interface()
