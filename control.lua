util = require("util")  -- Power Overload's shared.lua uses the global util
shared = require("__PowerOverload__/shared")
ratings = require("__line-loss__/scripts/ratings")
require("__line-loss__/scripts/transformers")
require("__line-loss__/scripts/wire-graph")
require("__line-loss__/scripts/topology")
require("__line-loss__/scripts/solve")
require("__line-loss__/scripts/grid-diagram")
require("__line-loss__/scripts/loss-summary")
require("__line-loss__/scripts/generation-loss")
require("__line-loss__/scripts/hover")
require("__line-loss__/scripts/colour-scale")
require("__line-loss__/scripts/marginal-loss")
require("__line-loss__/scripts/line-loading")
require("__line-loss__/scripts/transformer-panel")
require("__line-loss__/scripts/migrations")
require("__line-loss__/scripts/tips")
require("__line-loss__/scripts/remote-api")

-- Settings -----------------------------------------------------------------------

local function read_settings()
  local global = settings.global
  local no_load, copper = LL_TIERS.loss_shares(global["line-loss-min-loss"].value / 100,
    global["line-loss-rated-loss"].value / 100)
  local po_efficiency = global["power-overload-transformer-efficiency"]
  storage.settings = {
    enabled = global["line-loss-enabled"].value,
    per_tile = global["line-loss-per-tile"].value,
    copper = copper,                     -- load loss at rated load (from the two settings)
    no_load = no_load,                   -- no-load loss, share of the rating
    mixed = global["line-loss-mixed-wires"].value,
    machine_status = global["line-loss-machine-status"].value,
    pole_overload = global["line-loss-pole-overload"].value,
    tight = global["line-loss-tight-ratings"].value,
    po_efficiency = po_efficiency and po_efficiency.value or 1,
  }
end
line_loss_read_settings = read_settings      -- (tips: settings reset in a simulation)

script.on_event(defines.events.on_runtime_mod_setting_changed, function(event)
  local name = event.setting
  if string.sub(name, 1, 10) == "line-loss-" or name == "power-overload-transformer-efficiency" then
    local old = storage.settings or {}
    read_settings()
    local new = storage.settings
    if not new.enabled then
      reset_hover()
      grid_diagram_clear()
      line_loading_clear_all()
    elseif not old.enabled or new.mixed ~= old.mixed or new.tight ~= old.tight then
      -- Switched back on (nothing was kept up to date while off), or other
      -- wire costs, or other pole ratings: every network flooded again
      init_wire_graph()
      if new.mixed ~= old.mixed then line_loading_clear_all() end   -- redrawn with or without dashes
    end
  end
end)

-- Setup ----------------------------------------------------------------------------

local function setup()
  storage.transformers = storage.transformers or {}
  read_settings()
  reset_hover()
  grid_diagram_clear()
  line_loading_clear_all()
  scan_transformers()
  run_migrations()
  init_wire_graph()   -- after the scan: every transformer's networks are flooded
end

script.on_init(setup)
script.on_configuration_changed(setup)

-- Transformers ---------------------------------------------------------------------

-- Built and removed entities:
--   * transformers are registered when built (removal: on_object_destroyed);
--   * a pole built or removed: its network is flooded again (a removed pole is
--     seen just before removal; its neighbours are marked too, in case the
--     network splits);
--   * a generator, lightning attractor or accumulator built or removed: the
--     topology is rebuilt (machine counts for machine weighting are refreshed
--     with every rebuild, at least once a minute).
-- Not filtered, so that every type is seen; others return straight away.

local function on_entity_changed(event, removed)
  local entity = event.entity or event.destination
  if not (entity and entity.valid) then return end
  if TRANSFORMER_NAMES[entity.name] then
    if not removed then register_transformer(entity) end
  elseif entity.type == "electric-pole" then
    -- a pasted hidden pole of a Line loss transformer: merged into its own
    if not removed and ll_adopt_hidden_pole(entity) then return end
    -- (removed: its neighbours too, in case the network splits)
    -- (a network flooded before is followed even if idle now)
    if removed then wire_graph_mark_neighbours(entity) end
    local known = wire_graph_known(entity)
    wire_graph_pole_changed(entity)
    wire_graph_mark(entity, known)
  elseif entity.type ~= "entity-ghost" and line_loss_search.is_generator(entity) then
    -- generators are sources at the poles picking them up: topology rebuilt (at
    -- most every 20 s for them, solve.lua); a new one may make its network worth
    -- solving
    storage.ll_gens_changed = true
    if not removed then wire_graph_mark_near(entity) end
  end
end
for _, event_id in pairs({
  defines.events.on_built_entity,
  defines.events.on_robot_built_entity,
  defines.events.on_space_platform_built_entity,
  defines.events.script_raised_built,
  defines.events.script_raised_revive,
  defines.events.on_entity_cloned,
}) do
  script.on_event(event_id, function(event) on_entity_changed(event, false) end)
end
for _, event_id in pairs({
  defines.events.on_pre_player_mined_item,
  defines.events.on_robot_pre_mined,
  defines.events.on_space_platform_pre_mined,
  defines.events.on_entity_died,
  defines.events.script_raised_destroy,
}) do
  script.on_event(event_id, function(event) on_entity_changed(event, true) end)
end

-- Fires for every way a transformer can disappear (mined, destroyed, surface
-- deleted, ...)
script.on_event(defines.events.on_object_destroyed, function(event)
  if event.type == defines.target_type.entity and storage.transformers[event.useful_id] then
    unregister_transformer(event.useful_id)
  end
end)

-- Tick -------------------------------------------------------------------------------

local function on_tick(event)
  local tick = event.tick
  update_wire_graph(tick)
  update_transformers(tick)
  ll_convert_tick()
  kirchhoff_update(tick)
  if storage.ll_tips then tips_tick(tick) end
  update_grid_diagram(tick)
  update_hover(tick)
  update_line_loading(tick)
  update_transformer_panels(tick)
  update_generation_losses(tick)
  loss_summary_on_tick(tick)
end

-- Plain, or wrapped in a profiler while a recording asks for time usage
-- (storage.ll_profiling, set through the remote interface). Chosen again on load from
-- the save, so every machine registers the same handler.
function line_loss_register_tick()
  local handler = on_tick
  if storage.ll_profiling then handler = line_loss_profiled(on_tick) end
  script.on_event(defines.events.on_tick, handler)
end
script.on_event(defines.events.on_tick, on_tick)
script.on_load(line_loss_register_tick)

-- Line loss's floating panels: hidden while a pole's electricity overview is open
-- (mods' panels are always drawn above the game's windows)
local FLOATING_PANELS = {"line-loss-feeders", "line-loss-summary", "line-loss-network-summary", "line-loss-simulation"}
function ll_overview_open(player)
  local gui_type = defines.gui_type
  local opened = gui_type and player.opened_gui_type == gui_type.entity and player.opened
  return opened and opened.valid and opened.type == "electric-pole" or false
end
local function floating_panels_visibility(player)
  local show = not ll_overview_open(player)
  for _, name in pairs(FLOATING_PANELS) do
    local frame = player.gui.screen[name]
    if frame and frame.visible ~= show then frame.visible = show end
  end
end

-- Panel next to an opened transformer
script.on_event(defines.events.on_gui_opened, function(event)
  transformer_panel_on_opened(event)
  local player = game.get_player(event.player_index)
  if player then floating_panels_visibility(player) end
end)
script.on_event(defines.events.on_gui_closed, function(event)
  transformer_panel_on_closed(event)
  local player = game.get_player(event.player_index)
  if player then floating_panels_visibility(player) end
end)

-- Map views ------------------------------------------------------------------------

local VIEWS = {
  ["line-loss-toggle-line-loading"] = function(player) toggle_line_loading(player) end,
  ["line-loss-toggle-losses"] = function(player) toggle_line_losses(player) end,
  ["line-loss-toggle-networks"] = function(player) toggle_line_networks(player) end,
}
for name, toggle in pairs(VIEWS) do
  script.on_event(name, function(event) toggle(game.get_player(event.player_index)) end)
end
script.on_event(defines.events.on_lua_shortcut, function(event)
  local toggle = VIEWS[event.prototype_name]
  if toggle then toggle(game.get_player(event.player_index)) end
end)

script.on_event(defines.events.on_gui_location_changed, function(event)
  local element = event.element
  if element and element.valid then
    loss_summary_on_moved(element, event.player_index)
    toolkit_on_moved(element, event.player_index)
  end
end)

-- Worst-routes list: "Show" opens the map at the route
script.on_event(defines.events.on_gui_checked_state_changed, function(event)
  transformer_panel_on_checked(event)
  feeders_on_checked(event)
end)

-- Line Loss Toolkit: colour scale sliders (colour-scale.lua)
script.on_event(defines.events.on_gui_value_changed, function(event)
  local element = event.element
  if element and element.valid and element.tags and element.tags.line_loss_colour then
    -- a Line loss transformer's colour slider (the Networks view picks it up within 5 s)
    local parts = storage.transformers[element.tags.line_loss_colour]
    if parts and parts.ll then
      local c = transformer_colour(element.tags.line_loss_colour) or {r = 1, g = 1, b = 1}
      c[element.tags.channel] = element.slider_value / 255
      parts.color = {r = c.r, g = c.g, b = c.b}
      local row, box = element.parent, element.parent.parent
      if row.channel_value then row.channel_value.caption = tostring(math.floor(element.slider_value + 0.5)) end
      local preview = box.children[1] and box.children[1].preview
      if preview then preview.style.color = {r = c.r, g = c.g, b = c.b} end
    end
    return
  end
  colour_scale.on_value_changed(event)
end)

-- Shift+right / Shift+left click between Line loss transformers: name, colour, "Show as" and circuit signals
script.on_event(defines.events.on_entity_settings_pasted, function(event)
  local src, dst = event.source, event.destination
  if not (src and src.valid and dst and dst.valid) then return end
  local list = storage.transformers or {}
  local a, b = list[src.unit_number], list[dst.unit_number]
  if not (a and b and a.ll and b.ll) then return end
  b.name = a.name
  b.color = a.color and {r = a.color.r, g = a.color.g, b = a.color.b} or nil
  if b.show_as ~= a.show_as then ll_set_show_as(dst.unit_number, a.show_as) end
  -- circuit readings: the signals chosen (the switch condition is the game's own paste)
  if a.circuit_signals then
    b.circuit_signals = {}
    for i, sig in pairs(a.circuit_signals) do
      b.circuit_signals[i] = sig and {type = sig.type, name = sig.name, quality = sig.quality} or false
    end
  else
    b.circuit_signals = nil
  end
  ll_circuit(b)
end)

script.on_event(defines.events.on_gui_selection_state_changed, function(event)
  local element = event.element
  if element and element.valid and element.tags and element.tags.line_loss_show_as then
    local i = element.selected_index
    ll_set_show_as(element.tags.line_loss_show_as, i > 1 and ll_show_as_sources()[i - 1] or nil)
  end
end)

script.on_event(defines.events.on_gui_elem_changed, function(event)
  local element = event.element
  if not (element and element.valid and element.tags and element.tags.line_loss_signal) then return end
  local parts = storage.transformers and storage.transformers[element.tags.line_loss_signal]
  if not parts then return end
  parts.circuit_signals = parts.circuit_signals or {}
  parts.circuit_signals[element.tags.slot] = element.elem_value or false
  ll_circuit(parts)
end)

script.on_event(defines.events.on_gui_text_changed, function(event)
  local element = event.element
  if element and element.valid and element.tags and element.tags.line_loss_rename then
    transformer_rename(element.tags.line_loss_rename, element.text)
  end
end)

script.on_event(defines.events.on_gui_click, function(event)
  local element = event.element
  if element and element.valid then
    local player = game.get_player(event.player_index)
    grid_diagram_on_click(element, player)
    if element.valid then line_loading_on_click(element, player) end
  end
end)


-- Commands --------------------------------------------------------------------------
local function admin_only(command)
  local player = command.player_index and game.get_player(command.player_index)
  if player and not player.admin then player.print({"line-loss-commands.admin-only"}) return false end
  return true
end
commands.add_command("ll-revert-transformers", {"line-loss-commands.revert-help"}, function(command)
  if not admin_only(command) then return end
  game.print({"line-loss-commands.reverted", ll_revert_all()})
end)
commands.add_command("ll-convert-transformers", {"line-loss-commands.convert-help"}, function(command)
  if not admin_only(command) then return end
  game.print({"line-loss-commands.converting", ll_convert_all()})
end)
