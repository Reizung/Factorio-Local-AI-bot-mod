-- AI Companion mod entry point.
-- Multiplayer-safe: zero mutable file-local state, all state in `storage`,
-- and script.on_load never mutates `storage` or reads `game`.

local state = require("scripts.state")
local bots = require("scripts.bots")
local chat = require("scripts.chat")
local movement = require("scripts.movement")
local tasks = require("scripts.tasks")
local visuals = require("scripts.visuals")
local hud = require("scripts.hud")
local maintenance = require("scripts.maintenance")
local landmarks = require("scripts.landmarks")
local rcon_api = require("scripts.rcon_api")

script.on_init(function()
  state.init()
end)

script.on_configuration_changed(function(_data)
  state.ensure()
  landmarks.sync_map_tags({})
  hud.ensure_all_players()
end)

script.on_load(function()
  -- Intentionally empty: never touch `game` or mutate `storage` in on_load.
end)

script.on_event(defines.events.on_tick, function(_event)
  state.ensure()
  tasks.on_tick()
  local respawned = bots.check_pending_respawns()
  if respawned then
    for _, entry in ipairs(respawned) do
      if entry.has_corpse and entry.bot then
        tasks.enqueue(entry.bot, "recover_corpse", { issued_by = "auto_respawn" })
      end
    end
  end
  visuals.on_tick()
  hud.on_tick()
end)

script.on_event(defines.events.on_player_created, function(event)
  state.ensure()
  hud.on_player_joined(event)
end)

script.on_event(defines.events.on_player_joined_game, function(event)
  state.ensure()
  hud.on_player_joined(event)
end)

script.on_event(defines.events.on_gui_click, function(event)
  state.ensure()
  hud.on_gui_click(event)
end)

script.on_event(defines.events.on_gui_confirmed, function(event)
  state.ensure()
  hud.on_gui_confirmed(event)
end)

script.on_event(defines.events.on_entity_died, function(event)
  state.ensure()
  bots.on_entity_died(event)
  maintenance.on_entity_died(event)
end)

script.on_event(defines.events.on_post_entity_died, function(event)
  state.ensure()
  bots.on_post_entity_died(event)
end)

script.on_event(defines.events.on_player_clicked_gps_tag, function(event)
  state.ensure()
  chat.on_player_clicked_gps_tag(event)
end)

script.on_event(defines.events.on_chart_tag_added, function(event)
  state.ensure()
  landmarks.on_chart_tag_added(event)
end)

script.on_event(defines.events.on_chart_tag_modified, function(event)
  state.ensure()
  landmarks.on_chart_tag_modified(event)
end)

script.on_event(defines.events.on_chart_tag_removed, function(event)
  state.ensure()
  landmarks.on_chart_tag_removed(event)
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
