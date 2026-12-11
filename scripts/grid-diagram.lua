-- With the losses view on (line-loading.lua): a diamond on each transformer
-- with power reaching it, on the map, coloured by its total upstream loss
-- (line loss of every wire plus every transformer's losses between the
-- generators and it): green < 10%, yellow < 50%, red above. And the "Show"
-- buttons of the panels: open the map at a place and circle it.

local UPDATE_INTERVAL = 60
local DIAMOND_SIZE = 5  -- tiles from centre to tip
local SHORTCUT = "line-loss-toggle-losses"

local COLOURS = {
  ok = {r = 0.2, g = 0.9, b = 0.2},
  near = {r = 1, g = 0.85, b = 0.1},
  over = {r = 1, g = 0.2, b = 0.2},
  idle = {r = 0.5, g = 0.5, b = 0.5},
}

local function destroy(id)
  if not id then return end
  local object = rendering.get_object_by_id(id)
  if object and object.valid then object.destroy() end
end

-- Removes every drawing this module made, and what older versions kept
function grid_diagram_clear()
  storage.grid_stats, storage.grid_panel_target, storage.grid_panel_location = nil, nil, nil
  for _, player in pairs(game.players) do
    -- the network panel of older versions
    for _, root in pairs({player.gui.screen, player.gui.left}) do
      local panel = root["line-loss-grid-panel"]
      if panel then panel.destroy() end
    end
    destroy_loss_summary(player)
  end
  local state = storage.grid_diagram
  if not state then return end
  for _, route in pairs(state.routes or {}) do
    destroy(route.line)
    destroy(route.label)
  end
  for _, diamond in pairs(state.diamonds or {}) do
    destroy(diamond.id)
  end
  storage.grid_diagram = nil
end

local HIGHLIGHT_TICKS = 600  -- how long the circles of a shown route stay
local HIGHLIGHT_COLOUR = {r = 1, g = 0, b = 0}

-- Red circles around a wire's two poles, for this player only: one drawn in
-- the world, one on the map view. The previous circles go.
local function highlight_route(player, surface, ends)
  storage.route_highlights = storage.route_highlights or {}
  for _, id in pairs(storage.route_highlights[player.index] or {}) do destroy(id) end
  local ids = {}
  for _, p in pairs(ends or {}) do
    local position = {x = p[1], y = p[2]}
    for _, mode in pairs({"game", "chart"}) do
      ids[#ids + 1] = rendering.draw_circle{
        color = HIGHLIGHT_COLOUR,
        radius = mode == "game" and 3 or 6,
        width = mode == "game" and 4 or 6,
        filled = false,
        target = position,
        surface = surface,
        players = {player},
        time_to_live = HIGHLIGHT_TICKS,
        render_mode = mode,
      }.id
    end
  end
  storage.route_highlights[player.index] = ids
end

-- "Show" button: open the map at the wire's midpoint and circle its poles
---@param element LuaGuiElement
---@param player LuaPlayer
function grid_diagram_on_click(element, player)
  local tags = element.tags
  if not (tags and tags.line_loss_goto and player) then return end
  local surface = game.get_surface(tags.surface)
  if not surface then return end
  local position = {x = tags.x, y = tags.y}
  highlight_route(player, surface, tags.ends)
  local ok = pcall(function()
    player.set_controller{type = defines.controllers.remote, position = position, surface = surface}
  end)
  if ok then
    pcall(function() player.zoom = 0.25 end)
  else
    -- Fallback: a clickable map pin in chat
    player.print({"line-loss-grid.route-at", string.format("[gps=%d,%d,%s]", tags.x, tags.y, surface.name)})
  end
end

---@return uint[] players, string key  players with the losses view on, and a key to detect changes
local function viewers()
  local list = {}
  for _, player in pairs(game.connected_players) do
    if player.is_shortcut_toggled(SHORTCUT) then list[#list + 1] = player.index end
  end
  return list, table.concat(list, ",")
end

local function band_for(power, loss)
  if power <= 0 then return "idle" end
  if loss >= 0.5 then return "over" end
  if loss >= 0.1 then return "near" end
  return "ok"
end

---@param tick GameTick
---@param force boolean?  update now regardless of the interval
function update_grid_diagram(tick, force)
  if not force and tick % UPDATE_INTERVAL ~= 0 then return end
  local players, players_key = viewers()
  if #players == 0 or not storage.settings.enabled then
    grid_diagram_clear()
    return
  end
  local state = storage.grid_diagram
  if not state then
    state = {players_key = players_key}
    storage.grid_diagram = state
  end
  local players_changed = state.players_key ~= players_key
  state.players_key = players_key
  state.diamonds = state.diamonds or {}
  local transformers = storage.transformers
  local units = {}
  for unit in pairs(transformers) do units[#units + 1] = unit end
  table.sort(units)
  local shown = {}
  for _, unit in ipairs(units) do
    local parts = transformers[unit]
    local entity = parts.transformer
    if entity and entity.valid and parts.kirch_shares then
      shown[unit] = true
      local loss = get_cumulative_upstream_loss(unit) or 0
      local band = band_for(parts.p_draw or 0, loss)
      local diamond = state.diamonds[unit]
      local object = diamond and rendering.get_object_by_id(diamond.id)
      if band == "idle" then
        if object and object.valid then object.destroy() end
        state.diamonds[unit] = nil
      elseif not (object and object.valid) then
        local s = DIAMOND_SIZE
        object = rendering.draw_polygon{
          color = COLOURS[band],
          vertices = {{x = 0, y = -s}, {x = -s, y = 0}, {x = s, y = 0}, {x = 0, y = s}},
          target = entity,
          surface = entity.surface, players = players,
          render_mode = "chart",
        }
        state.diamonds[unit] = {id = object.id, band = band}
      else
        if diamond.band ~= band then
          object.color = COLOURS[band]
          diamond.band = band
        end
        if players_changed then object.players = players end
      end
    end
  end
  for unit, diamond in pairs(state.diamonds) do
    if not shown[unit] then
      destroy(diamond.id)
      state.diamonds[unit] = nil
    end
  end
end
