-- Line loading: map views of the power each wire carries, from the flows
-- solved in solve.lua.
--
-- Three views, one shortcut each (a player sees one at a time):
--   power:  width and colour by the power on the wire, relative to the busiest
--   rated:  width and colour by the power as a share of the wire's rating
--           (the Line loading view with "Show as % of rating" ticked)
--           (the weaker of its two poles): green, yellow at 60%, red at 80%
--   Line loading's colour scale (contrast; yellow and red limits) is set per
--   player in the toolkit (colour-scale.lua); a player off the defaults gets
--   their own drawing ("scale:<player>")
--   losses: width and colour by the power lost on the wire, relative to the
--           wire losing most on its surface; diamonds and the power panel from
--           grid-diagram.lua
-- Feeders panel (any view): an arrow above the tracked transformer and an icon
-- at each of its sources
-- as the last refresh assigned it (flows on transmission, nearest sources on
-- distribution), labelled at each source with its share and the line loss. Power
-- Overload's map colouring is hidden while a view is on. Mixed wires (a
-- transmission pole straight to a distribution pole) are dashed. Idle wires are thin
-- and grey. A pole's local load is the most power on any of its wires.
-- Redrawn every REFRESH_INTERVAL ticks; only wires whose drawing changed are
-- touched; new drawings DRAWS_PER_TICK a tick.
--
-- Pole overload by local load: with Power Overload's own check set to
-- "Nothing", poles are checked against their local load at Power Overload's
-- rhythm (fuses 10x as often), with the same consequences, and the pole hover
-- shows the local load in place of Power Overload's network figure (hidden).

local ratings = require("__line-loss__/scripts/ratings")

local MODES = {
  power = "line-loss-toggle-line-loading",
  losses = "line-loss-toggle-losses",
  networks = "line-loss-toggle-networks",
}
-- Networks view, drawn like Power Overload's network colouring (lines width 8,
-- a dot on every pole): each pole in the colour of the source supplying most
-- of its power: a transformer in Power Overload's default colour for it (its
-- palette by unit number), generators in the palette colour of the pole
-- picking them up.
-- drawings: one per shortcut, plus the toolkit's alternatives ("rated" for the
-- Line loading view, "share" for the Line losses view)
local DRAWINGS = {"power", "rated", "losses", "share", "networks", "netgen", "sources"}
-- A transformer's colour: PO's palette, picked by unit number like PO does;
-- a Line loss transformer's own choice (transformer panel) when set
function transformer_colour(unit)
  local palette = shared and shared.network_color_palette
  if not palette or #palette == 0 then return nil end
  local parts = storage.transformers and storage.transformers[unit]
  local own = parts and parts.ll and parts.color
  if own then return {r = own.r, g = own.g, b = own.b} end
  local entry = palette[(unit % #palette) + 1]
  return {r = entry.r, g = entry.g, b = entry.b}
end
local NETWORK_WIDTH = 8
local REFRESH_INTERVAL = 300
local HOVER_INTERVAL = 10
local MIN_W = 1000          -- below 1 kW a wire counts as idle
local DRAWS_PER_TICK = 400  -- so switching a view on does not stall a tick
local STEPS = colour_scale.STEPS   -- drawing steps (5% of the busiest wire, or of the rating)

local IDLE = {r = 0.55, g = 0.55, b = 0.55, a = 0.6}

-- Colour and width of a drawing step
local function colour_key(c)
  return string.format("%.3f,%.3f,%.3f", c.r or c[1], c.g or c[2], c.b or c[3])
end

-- Focus drawings: Power loss in network's highlight (steps 1/0) and the
-- Simulation panel's Show (3/2) alike: the network white, every other wire black
local FOCUS_LOOK = {
  [0] = {{r = 0, g = 0, b = 0, a = 1}, 3}, [1] = {{r = 1, g = 1, b = 1, a = 1}, 6},
  [2] = {{r = 0, g = 0, b = 0, a = 1}, 3}, [3] = {{r = 1, g = 1, b = 1, a = 1}, 6},
}
local function is_focus(mode) return string.sub(mode, 1, 6) == "focus:" end
local function is_scale(mode) return string.sub(mode, 1, 6) == "scale:" end

-- p: a player's colour scale (scale drawings), else the defaults
-- outage preview: idle grey, green < 50% of rating, yellow 50-90%, red 90-100%, purple overloaded, black cut off
local OUTAGE_LOOK = {
  [0] = {IDLE, 2},
  {{r = 0.2, g = 0.85, b = 0.2, a = 0.9}, 3},
  {{r = 0.95, g = 0.85, b = 0.1, a = 0.9}, 3},
  {{r = 0.95, g = 0.15, b = 0.1, a = 0.9}, 4},
  {{r = 0.7, g = 0.2, b = 0.95, a = 0.9}, 5},
  {{r = 0, g = 0, b = 0, a = 1}, 3},
}

local function look(mode, step, p)
  if is_focus(mode) then
    local l = FOCUS_LOOK[step] or FOCUS_LOOK[0]
    return l[1], l[2]
  end
  if mode == "networks" or mode == "netgen" or mode == "sources" then
    if type(step) ~= "string" then return IDLE, 2 end
    local r, g, b = step:match("^([%d.]+),([%d.]+),([%d.]+)$")
    return {r = tonumber(r), g = tonumber(g), b = tonumber(b), a = 0.9}, NETWORK_WIDTH
  end
  if mode == "outage" then return OUTAGE_LOOK[step][1], OUTAGE_LOOK[step][2] end
  if step == 0 then return IDLE, 2 end
  if mode == "rated" then return colour_scale.rated_look(step, p) end
  if mode == "share" then return colour_scale.share_look(step, p) end
  -- green (little) to red (the busiest wire, or the one losing most)
  return colour_scale.relative_look(step)
end

local function state()
  local st = storage.line_loading
  if not st or not st.modes then
    st = {modes = {}, pole_load = {}, hover = {}}
    storage.line_loading = st
  end
  for _, mode in ipairs(DRAWINGS) do st.modes[mode] = st.modes[mode] or {wires = {}} end
  st.highlight = st.highlight or {}
  return st
end

-- Line Loss Toolkit: what each player ticked, remembered per view, and where
-- the panel was left. storage.toolkit[player index] = {location = ...,
-- [view] = {total = bool, network = bool, sim = bool, feeders = bool, rated = bool, share = bool}}
local function toolkit_of(index)
  storage.toolkit = storage.toolkit or {}
  local t = storage.toolkit[index]
  if not t then
    t = {}
    storage.toolkit[index] = t
    -- ticks saved by 0.2.3 and earlier builds apply to every view
    local old = {total = ((storage.summary_opts or {}).total or {})[index],
      network = ((storage.summary_opts or {}).network or {})[index], feeders = (storage.feeders_on or {})[index]}
    for mode in pairs(MODES) do
      t[mode] = {total = old.total, network = old.network, feeders = old.feeders}
    end
  end
  return t
end

---@param player LuaPlayer
local function active_view(player)
  for mode, shortcut in pairs(MODES) do
    if player.is_shortcut_toggled(shortcut) then return mode end
  end
  return nil
end

-- Whether a player has `key` ticked in the toolkit for the view they have on
---@param index uint
---@param key "total"|"network"|"sim"|"feeders"|"rated"|"share"
function toolkit_tick(index, key)
  local player = game.get_player(index)
  local mode = player and active_view(player)
  if not mode then return false end
  local t = toolkit_of(index)
  return (t[mode] or {})[key] == true
end

local function toolkit_set(index, key, on)
  local player = game.get_player(index)
  local mode = player and active_view(player)
  if not mode then return end
  local t = toolkit_of(index)
  t[mode] = t[mode] or {}
  t[mode][key] = on or nil
end

-- The network a player focuses on, from the cached topology, and the step its
-- wires get (the others one less): a network shown from the Simulation panel,
-- else, with "Highlight network on map" ticked, the pole picked for Power loss
-- in network. A view must be on (the toolkit ticks are per view).
local function focus_of(index)
  local topo = storage.kirchhoff and storage.kirchhoff.topo
  if not topo then return nil end
  if toolkit_tick(index, "sim") then
    local unit = (storage.sim_show or {})[index]
    local comp = unit and topo.comp_of[unit]
    if comp then return comp, 3 end
  end
  if toolkit_tick(index, "network") and toolkit_tick(index, "highlight") then
    local unit = (storage.summary_pick or {})[index]
    local comp = unit and topo.comp_of[unit]
    if comp then return comp, 1 end
  end
  return nil
end

-- A player's own Line loading / Line losses drawing: "power", "rated",
-- "losses" or "share" when that view is on, no focus drawing, and their colour
-- scale for it is off the defaults
local function scale_of(index)
  local player = game.get_player(index)
  if not (player and player.connected) then return nil end
  local base
  if player.is_shortcut_toggled(MODES.power) then
    base = toolkit_tick(index, "rated") and "rated" or "power"
  elseif player.is_shortcut_toggled(MODES.losses) then
    base = toolkit_tick(index, "share") and "share" or "losses"
  else
    return nil
  end
  if focus_of(index) then return nil end
  if (base == "losses" or base == "share") and outage_shown(index) then return "outage" end
  if colour_scale.is_default(index, base) then return nil end
  return base
end

local function viewers(mode)
  local list = {}
  if is_scale(mode) then
    local index = tonumber(string.sub(mode, 7))
    if scale_of(index) then list[1] = index end
    return list
  end
  if is_focus(mode) then
    local index = tonumber(string.sub(mode, 7))
    local player = game.get_player(index)
    if player and player.connected and focus_of(index) then list[1] = index end
    return list
  end
  for _, player in pairs(game.connected_players) do
    if focus_of(player.index) or ((mode == "power" or mode == "rated" or mode == "losses" or mode == "share")
        and scale_of(player.index)) then
      -- (sees the focus drawing, or their own Line loading / Line losses drawing, instead)
    elseif mode == "losses" or mode == "share" then
      -- the Line losses view shows the "share" drawing with its toolkit box ticked
      if player.is_shortcut_toggled(MODES.losses)
          and toolkit_tick(player.index, "share") == (mode == "share") then
        list[#list + 1] = player.index
      end
    elseif mode == "networks" or mode == "netgen" or mode == "sources" then
      -- the Networks view: "sources" with that box ticked, else "netgen" with the
      -- generation networks box ticked, else "networks"
      if player.is_shortcut_toggled(MODES.networks) then
        local i = player.index
        local wanted = toolkit_tick(i, "sources") and "sources" or toolkit_tick(i, "netgen") and "netgen" or "networks"
        if wanted == mode then list[#list + 1] = i end
      end
    elseif mode == "power" or mode == "rated" then
      -- the Line loading view shows the "rated" drawing with its toolkit box ticked
      if player.is_shortcut_toggled(MODES.power)
          and toolkit_tick(player.index, "rated") == (mode == "rated") then
        list[#list + 1] = player.index
      end
    elseif player.is_shortcut_toggled(MODES[mode]) then
      list[#list + 1] = player.index
    end
  end
  return list
end

-- Players with any view on
local function any_viewers()
  local list, seen = {}, {}
  for _, mode in ipairs(DRAWINGS) do
    for _, index in ipairs(viewers(mode)) do
      if not seen[index] then seen[index] = true; list[#list + 1] = index end
    end
  end
  table.sort(list)
  return list
end

-- Power Overload's map colouring (its chart-mode lines and circles), hidden
-- for players with a view on by narrowing each object's player list, and given
-- back when nobody has one on. Its texts are left alone. Objects already
-- handled for the current set of players are skipped after reading their id.
local function apply_po_overlay()
  local st = storage.po_overlay or {hidden = {}, handled = {}}
  storage.po_overlay = st
  local hiders, others = {}, {}
  for _, player in pairs(game.connected_players) do
    local on = false
    for _, shortcut in pairs(MODES) do
      if player.is_shortcut_toggled(shortcut) then on = true end
    end
    if on then hiders[#hiders + 1] = player.index else others[#others + 1] = player.index end
  end
  local key = table.concat(hiders, ",") .. "|" .. table.concat(others, ",")
  if #hiders == 0 and next(st.hidden) == nil then
    st.key = key
    return
  end
  if st.key ~= key then
    st.key, st.handled = key, {}
  end
  local ok, objects = pcall(rendering.get_all_objects, "PowerOverload")
  if not ok or not objects then return end
  local function report(err)
    if not st.reported then
      st.reported = true
      game.print({"", "[Line loss] Power Overload's map colours could not be hidden: ", tostring(err)})
    end
  end
  local handled = st.handled
  for _, object in pairs(objects) do
    local id = object.id
    if not handled[id] then
      handled[id] = true
      if object.valid and object.render_mode == "chart" and (object.type == "line" or object.type == "circle") then
        if #hiders == 0 then
          if st.hidden[id] then
            local done, err = pcall(function()
              object.visible = true
              object.players = {}
            end)
            if not done then report(err) end
          end
        else
          local done, err = pcall(function()
            if #others == 0 then
              object.visible = false
            else
              object.visible = true
              object.players = others
            end
          end)
          if done then st.hidden[id] = true else report(err) end
        end
      end
    end
  end
  if #hiders == 0 then st.hidden, st.handled = {}, {} end
end

local function wire_key(a, b)
  if a < b then return a .. ":" .. b end
  return b .. ":" .. a
end

local function entity_of(unit)
  local node = storage.wire_graph and storage.wire_graph[unit]
  local e = node and node.e
  return e and e.valid and e or nil
end

-- Power on every wire (W) and power lost on it, from the last solve
local function compute()
  return kirchhoff_wire_loads() or {}
end

-- Every wire between poles the searches have met, for the idle drawing
local function all_wires()
  local wires = {}
  for unit, node in pairs(storage.wire_graph or {}) do
    local adj = node.adj
    for x = 1, #adj, 3 do
      local other = adj[x]
      if unit < other and storage.wire_graph[other] then
        wires[wire_key(unit, other)] = {a = unit, b = other}
      end
    end
  end
  return wires
end

-- Every wire to draw: all wires, and those through hidden poles (a
-- transformer's own output or input) that carry power
local function wanted_wires(loads)
  local wanted = all_wires()
  for key, entry in pairs(loads) do
    wanted[key] = wanted[key] or {a = entry.a, b = entry.b}
  end
  return wanted
end

-- A wire's rating: the weaker of its two poles (a transformer's hidden pole
-- has none and does not count)
local function wire_rating(a, b)
  local ea, eb = entity_of(a), entity_of(b)
  local ra = ea and string.sub(ea.name, 1, 10) ~= "po-hidden-" and line_loss_pole_rating(ea)
  local rb = eb and string.sub(eb.name, 1, 10) ~= "po-hidden-" and line_loss_pole_rating(eb)
  if ra and rb then return math.min(ra, rb) end
  return ra or rb or nil
end

-- (also used by the Total power loss panel)
line_loss_wire_rating = wire_rating

local function clear_mode(view)
  for _, set in pairs({view.wires, view.dots or {}, view.labels or {}}) do
    for _, item in pairs(set) do
      if item.obj and item.obj.valid then item.obj.destroy() end
    end
  end
  view.wires, view.dots, view.labels, view.queue, view.queue_pos = {}, nil, nil, nil, nil
end

-- Wires drawn over each other: wires on the same straight line whose spans overlap
-- (poles in a line wired both to the next pole and further on). Per wire key, the
-- list of keys of its overlap group (2 or more wires); none for wires on their own.
-- From the wire graph's geometry; kept in storage (st.overlap) and rebuilt when the
-- wire graph changes, so every peer reorders the same way.
function line_loss_overlap_groups(st, wires_of, position_of)
  local rev = storage.wire_graph_rev or 0
  local cached = st.overlap
  if cached and cached.rev == rev then return cached.groups end
  local lines = {}
  for key, wire in pairs(wires_of()) do
    local pa, pb = position_of(wire.a), position_of(wire.b)
    if pa and pb then
      local dx, dy = pb.x - pa.x, pb.y - pa.y
      local len = math.sqrt(dx * dx + dy * dy)
      if len > 0.1 then
        if dx < -1e-9 or (math.abs(dx) <= 1e-9 and dy < 0) then dx, dy = -dx, -dy end
        local ux, uy = dx / len, dy / len
        local line = string.format("%.3f,%.3f,%.1f", ux, uy, pa.x * uy - pa.y * ux)
        local t1, t2 = pa.x * ux + pa.y * uy, pb.x * ux + pb.y * uy
        if t1 > t2 then t1, t2 = t2, t1 end
        local list = lines[line]
        if not list then list = {}; lines[line] = list end
        list[#list + 1] = {key = key, t1 = t1, t2 = t2}
      end
    end
  end
  local groups = {}
  for _, list in pairs(lines) do
    if #list > 1 then
      table.sort(list, function(x, y) if x.t1 ~= y.t1 then return x.t1 < y.t1 end return x.key < y.key end)
      local group, reach = {list[1].key}, list[1].t2
      local function close()
        if #group > 1 then for _, k in ipairs(group) do groups[k] = group end end
      end
      for i = 2, #list do
        local w = list[i]
        if w.t1 < reach - 0.5 then           -- overlaps the group by more than half a tile
          group[#group + 1] = w.key
          if w.t2 > reach then reach = w.t2 end
        else
          close()
          group, reach = {w.key}, w.t2
        end
      end
      close()
    end
  end
  st.overlap = {rev = rev, groups = groups}
  return groups
end

local function draw_mode(mode, view, players, loads, wanted, vmax, tick)
  local players_key = table.concat(players, ",")
  local seen, queue = {}, {}
  local networks = mode == "networks" or mode == "netgen" or mode == "sources"
  local by_network = mode == "networks" or mode == "netgen"   -- (else by supplying source)
  local pole_step = networks and {} or nil
  local focus, focus_step
  if is_focus(mode) then focus, focus_step = focus_of(players[1]) end
  -- a player's own Line loading drawing: its base drawing and colour scale
  local base, p = mode, nil
  if is_scale(mode) then
    base = scale_of(players[1]) or "power"
    if base ~= "outage" then p = colour_scale.params(players[1], base) end
  end
  view.base, view.params = base, p
  local look_key = p and (base .. colour_scale.key(players[1], base)) or (base == "outage" and base or nil)
  local recolour = view.look_key ~= look_key
  view.look_key = look_key
  local topo = storage.kirchhoff and storage.kirchhoff.topo
  local comp_of = topo and topo.comp_of or {}
  view.focus = focus and (focus .. ":" .. focus_step) or nil
  -- networks view: the colour of a pole. "sources" (toolkit tick): the source supplying
  -- most of it; else one colour per network, like Power Overload: the colour of the
  -- transformer feeding it, the lowest unit number when several do
  local net_colour
  if by_network and topo then
    local lowest = {}
    for u, info in pairs(topo.terminal or {}) do
      local c = info.out and comp_of[u]
      if c and (not lowest[c] or info.unit < lowest[c]) then lowest[c] = info.unit end
    end
    net_colour = {}
    for c, unit in pairs(lowest) do net_colour[c] = transformer_colour(unit) end
  end
  local function source_colour(unit)
    local source = kirchhoff_pole_source(unit)
    return source and transformer_colour(source) or nil
  end
  local function pole_colour(unit)
    if net_colour then
      local c = comp_of[unit]
      if not c then return nil end
      -- a network fed by generators only: drawn with the generation networks tick, in the
      -- colour of the first pole's source for all of it
      if net_colour[c] == nil then net_colour[c] = mode == "netgen" and source_colour(unit) or false end
      return net_colour[c] or nil
    end
    return source_colour(unit)
  end
  -- steps ranked by severity (not the networks or focus drawings): where wires lie
  -- over each other, the worse one is drawn on top
  local ranked, touched = not (networks or focus), {}
  for key, wire in pairs(wanted) do
    local entry = loads[key]
    local w = entry and entry.w or 0
    local step = 0
    if focus then
      step = (comp_of[wire.a] or comp_of[wire.b]) == focus and focus_step or focus_step - 1
    elseif base == "outage" then
      if entry and entry.cut then step = 5
      elseif w >= MIN_W then
        local rating = wire_rating(wire.a, wire.b)
        local r = rating and rating > 0 and w / rating or 0
        step = r > 1 and 4 or r >= 0.9 and 3 or r >= 0.5 and 2 or 1
      end
    elseif networks then
      local ca, cb = pole_colour(wire.a), pole_colour(wire.b)
      local ka, kb = ca and colour_key(ca), cb and colour_key(cb)
      if ka then pole_step[wire.a] = ka end
      if kb then pole_step[wire.b] = kb end
      step = ka or kb or 0
    elseif w >= MIN_W then
      if base == "power" then
        step = colour_scale.power_step(w, vmax, p)
      elseif base == "losses" then
        local lost, lost_max = entry.lost or 0, entry.lost_max or 0
        if lost > 0 and lost_max > 0 then step = colour_scale.power_step(lost, lost_max, p) end
      elseif base == "share" then
        -- share of the wire's power lost on it, relative to the highest share on the surface
        -- share of the wire's power lost on it, against the player's yellow / red limits
        local share = (entry.lost or 0) / (entry.f or w)
        if share > 0 then step = colour_scale.share_step(share) end
      else
        local rating = wire_rating(wire.a, wire.b)
        if rating and rating > 0 then
          step = math.max(1, math.min(STEPS + 4, math.floor(STEPS * w / rating + 0.5)))
        end
      end
    end
    if not (by_network and step == 0) then       -- (by network: only the networks drawn)
      local old = view.wires[key]
      if old and old.obj and old.obj.valid then
        if old.step ~= step or recolour then
          old.obj.color, old.obj.width = look(base, step, p)
          old.step = step
          if ranked then touched[key] = true end
        end
        if view.players_key ~= players_key then old.obj.players = players end
      else
        queue[#queue + 1] = {key = key, a = wire.a, b = wire.b, step = step}
        if ranked then touched[key] = true end
      end
      seen[key] = true
    end
  end
  for key, wire in pairs(view.wires) do
    if not seen[key] then
      if wire.obj and wire.obj.valid then wire.obj.destroy() end
      view.wires[key] = nil
    end
  end
  if networks then
    -- a dot on every pole (not the transformers' hidden poles), like Power Overload
    view.dots = view.dots or {}
    local seen_dots = {}
    local graph = storage.wire_graph or {}
    for unit, step in pairs(pole_step) do
      local node = graph[unit]
      if not (node and node.h) then
        seen_dots[unit] = true
        local old = view.dots[unit]
        if old and old.obj and old.obj.valid then
          if old.step ~= step then
            local colour = look(mode, step)
            colour.a = 0.8
            old.obj.color, old.step = colour, step
          end
          if view.players_key ~= players_key then old.obj.players = players end
        else
          queue[#queue + 1] = {dot = unit, step = step}
        end
      end
    end
    for unit, dot in pairs(view.dots) do
      if not seen_dots[unit] then
        if dot.obj and dot.obj.valid then dot.obj.destroy() end
        view.dots[unit] = nil
      end
    end
  end
  if ranked and next(touched) then
    -- overlap groups with a new or changed wire: brought to the front in rising
    -- step order (after the new wires are drawn: the end of the queue)
    local groups = line_loss_overlap_groups(state(), all_wires, function(unit)
      local e = entity_of(unit)
      return e and e.position
    end)
    local done = {}
    for key in pairs(touched) do
      local group = groups[key]
      if group and not done[group] then
        done[group] = true
        queue[#queue + 1] = {front = group}
      end
    end
  end
  view.queue, view.queue_pos, view.players_key = queue, 1, players_key
end

local function draw_queued(mode, view, budget)
  local queue, pos = view.queue, view.queue_pos or 1
  if not queue then return end
  local players
  while budget > 0 and pos <= #queue do
    local item = queue[pos]
    pos = pos + 1
    if item.front then
      local list = {}
      for _, key in ipairs(item.front) do
        local wire = view.wires[key]
        if wire and wire.obj and wire.obj.valid then list[#list + 1] = {key = key, wire = wire} end
      end
      table.sort(list, function(x, y)
        local sx, sy = tonumber(x.wire.step) or 0, tonumber(y.wire.step) or 0
        if sx ~= sy then return sx < sy end
        return x.key < y.key
      end)
      for _, it in ipairs(list) do pcall(function() it.wire.obj.bring_to_front() end) end
      budget = budget - #list
    elseif item.dot then
      local e = entity_of(item.dot)
      view.dots = view.dots or {}
      if e and e.valid and not view.dots[item.dot] then
        players = players or viewers(mode)
        if #players == 0 then break end
        local colour = look(mode, item.step)
        colour.a = 0.8
        view.dots[item.dot] = {step = item.step, obj = rendering.draw_circle{
          color = colour, radius = 0.8, filled = true, target = e, surface = e.surface,
          players = players, render_mode = "chart",
        }}
        budget = budget - 1
      end
    elseif not view.wires[item.key] then
      local a, b = entity_of(item.a), entity_of(item.b)
      -- (a transformer's hidden poles are also wired to its parts on Power
      -- Overload's own surface)
      if a and b and a.surface == b.surface then
        players = players or viewers(mode)
        if #players == 0 then break end
        local colour, width = look(view.base or mode, item.step, view.params)
        -- mixed wires (transmission pole straight to a distribution pole) dashed
        local dash, gap
        if (storage.settings.mixed or 1) > 1 and line_loss_mixed_wire(a, b) then dash, gap = 1.5, 1 end
        local obj = rendering.draw_line{
          color = colour, width = width, from = a, to = b, surface = a.surface,
          players = players, render_mode = "chart", dash_length = dash, gap_length = gap,
        }
        view.wires[item.key] = {obj = obj, step = item.step}
        budget = budget - 1
      end
    end
  end
  if pos > #queue then
    view.queue, view.queue_pos = nil, nil
  else
    view.queue_pos = pos
  end
end

-- Power Overload's own overload check is off
local function po_check_off()
  local setting = settings.global["power-overload-on-pole-overload"]
  return setting and setting.value == "nothing"
end

-- Poles overload on their local load (hover, checks): line losses on and
-- Power Overload's check off
local function local_overload()
  return storage.settings and storage.settings.enabled and po_check_off()
end

-- Poles to check for overload: every pole the searches have met
local function build_check_lists(st)
  local poles, fuses = {}, {}
  for unit, node in pairs(storage.wire_graph or {}) do
    if not node.h then
      if string.sub(node.n, -5) == "-fuse" then fuses[#fuses + 1] = unit else poles[#poles + 1] = unit end
    end
  end
  table.sort(poles)
  table.sort(fuses)
  st.check = {pole = poles, fuse = fuses}
end

-- Warnings: an alert with a map pin on the poles at WARN_SHARE of their rating
-- or more (the overload check acts above 100%), refreshed with the loads;
-- the busiest MAX_WARNINGS only
local WARN_SHARE = 0.9
local MAX_WARNINGS = 10
local WARN_ICON = {type = "virtual", name = "line-loss-overload-warning"}
local function overload_warnings(st)
  local found = {}
  local graph = storage.wire_graph or {}
  for unit, w in pairs(st.pole_load or {}) do
    local node = graph[unit]
    local pole = node and not node.h and node.e
    if pole and pole.valid then
      local rating = line_loss_pole_rating(pole)
      if rating and rating > 0 and w >= WARN_SHARE * rating then
        found[#found + 1] = {pole = pole, share = w / rating}
      end
    end
  end
  table.sort(found, function(a, b) return a.share > b.share end)
  for _, player in pairs(game.connected_players) do
    player.remove_alert{type = defines.alert_type.custom, icon = WARN_ICON}
    for i = 1, math.min(#found, MAX_WARNINGS) do
      local f = found[i]
      if f.pole.force == player.force then
        player.add_custom_alert(f.pole, WARN_ICON,
          {"line-loss-alert.overload", f.pole.localised_name, string.format("%.0f", f.share * 100)}, true)
      end
    end
  end
end

local function redraw(tick)
  local st = state()
  local any = false
  local players = {}
  for _, mode in ipairs(DRAWINGS) do
    players[mode] = viewers(mode)
    if #players[mode] > 0 then any = true else clear_mode(st.modes[mode]) end
  end
  -- focus drawings, one per player focusing on a network
  local focus_modes = {}
  for _, player in pairs(game.connected_players) do
    if focus_of(player.index) then
      local mode = "focus:" .. player.index
      focus_modes[#focus_modes + 1] = mode
      st.modes[mode] = st.modes[mode] or {wires = {}}
      players[mode] = {player.index}
      any = true
    end
  end
  -- a player's own Line loading drawing (colour scale off the defaults)
  for _, player in pairs(game.connected_players) do
    if scale_of(player.index) then
      local mode = "scale:" .. player.index
      focus_modes[#focus_modes + 1] = mode
      st.modes[mode] = st.modes[mode] or {wires = {}}
      players[mode] = {player.index}
      any = true
    end
  end
  for mode, view in pairs(st.modes) do
    if (is_focus(mode) or is_scale(mode)) and not players[mode] then
      clear_mode(view)
      st.modes[mode] = nil
    end
  end
  if not any and not local_overload() then
    st.pole_load, st.check = {}, nil
    return
  end
  local loads = compute()
  local vmax, pole_load = 0, {}
  for _, entry in pairs(loads) do
    if entry.w > vmax then vmax = entry.w end
    if entry.w > (pole_load[entry.a] or 0) then pole_load[entry.a] = entry.w end
    if entry.w > (pole_load[entry.b] or 0) then pole_load[entry.b] = entry.w end
  end
  st.pole_load = pole_load
  if local_overload() then
    -- (built at the solve's hand-off already, unless the solve is older)
    local ktick = storage.kirchhoff and storage.kirchhoff.tick
    if not st.check or st.check_tick ~= ktick then
      build_check_lists(st)
      st.check_tick = ktick
    end
    overload_warnings(st)
  end
  if not any then return end
  -- Losses view: relative to the wire losing most on the same surface
  local graph = storage.wire_graph or {}
  local function surface_of(unit)
    local node = graph[unit]
    if not node then return 0 end
    if not node.si then
      local e = node.e
      node.si = e and e.valid and e.surface.index or 0
    end
    return node.si
  end
  local surface_max, share_max = {}, {}
  for _, entry in pairs(loads) do
    local si = surface_of(entry.a)
    entry.si = si
    if (entry.lost or 0) > (surface_max[si] or 0) then surface_max[si] = entry.lost end
    if entry.w >= MIN_W then
      local share = (entry.lost or 0) / (entry.f or entry.w)
      if share > (share_max[si] or 0) then share_max[si] = share end
    end
  end
  for _, entry in pairs(loads) do
    entry.lost_max = surface_max[entry.si] or 0
    entry.share_max = share_max[entry.si] or 0
  end
  local wanted = wanted_wires(loads)
  for _, mode in ipairs(DRAWINGS) do
    if #players[mode] > 0 then draw_mode(mode, st.modes[mode], players[mode], loads, wanted, vmax, tick) end
  end
  for _, mode in ipairs(focus_modes) do
    local l = loads
    if is_scale(mode) then l = outage_loads(tonumber(string.sub(mode, 7)), loads) end
    draw_mode(mode, st.modes[mode], players[mode], l, l ~= loads and wanted_wires(l) or wanted, vmax, tick)
  end
end

-- A player picked a pole of another network, or ticked or unticked the box:
-- switch drawings now (picking within the same network changes nothing)
local function refocus(index)
  local st = state()
  local view = st.modes["focus:" .. index]
  local comp, step = focus_of(index)
  local focus = comp and (comp .. ":" .. step) or nil
  if view then
    if view.focus == focus then return end
  elseif not focus then
    return
  end
  redraw(game.tick)
  for m, v in pairs(st.modes) do
    if v.queue then draw_queued(m, v, DRAWS_PER_TICK) end
  end
end

-- With overload by local load, the hovered pole shows its local load against its
-- rating, where Power Overload shows the network's load (hidden, below)
local COLOURS = {ok = {0, 1, 0}, near = {1, 1, 0}, over = {1, 0, 0}}

local function update_hover(st)
  local active = local_overload()
  for _, player in pairs(game.connected_players) do
    local index = player.index
    local pole = active and player.selected
    local shown = st.hover[index]
    local rating = pole and pole.valid and pole.type == "electric-pole" and line_loss_pole_rating(pole)
    if not rating then
      if shown then
        if shown.obj and shown.obj.valid then shown.obj.destroy() end
        st.hover[index] = nil
      end
    else
      local w = st.pole_load[pole.unit_number] or 0
      local ratio = w / rating
      local colour = ratio > 1 and COLOURS.over or ratio > 0.8 and COLOURS.near or COLOURS.ok
      local text = ratings.format_power(w) .. " / " .. ratings.format_power(rating)
      if shown and shown.obj and shown.obj.valid and shown.unit == pole.unit_number then
        if shown.text ~= text then
          shown.obj.text, shown.obj.color, shown.text = text, colour, text
        end
      else
        if shown and shown.obj and shown.obj.valid then shown.obj.destroy() end
        st.hover[index] = {
          obj = rendering.draw_text{
            text = text, surface = pole.surface,
            target = {entity = pole, offset = {x = 0, y = 0.7}},
            color = colour, scale = 1.5 * player.display_scale, alignment = "center",
            scale_with_zoom = true, players = {player},
          },
          unit = pole.unit_number, text = text,
        }
        st.hover_changed = true
      end
    end
  end
end

-- Power Overload's pole hover texts (its network figure) hidden while poles
-- load is on. Each object is looked at once.
local function hide_po_hover(st)
  local ok, objects = pcall(rendering.get_all_objects, "PowerOverload")
  if not ok or not objects then return end
  local seen = st.po_seen or {}
  local n = 0
  for _, object in pairs(objects) do
    local id = object.id
    n = n + 1
    if not seen[id] then
      seen[id] = true
      if object.valid and object.type == "text" and object.render_mode == "game" then
        local target = object.target
        local entity = target and target.entity
        if entity and entity.valid and entity.type == "electric-pole" then object.visible = false end
      end
    end
  end
  -- forget objects that are gone once the table is much bigger than the live set
  local size = 0
  for _ in pairs(seen) do size = size + 1 end
  if size > 2 * n + 100 then
    local live = {}
    for _, object in pairs(objects) do live[object.id] = seen[object.id] end
    seen = live
  end
  st.po_seen = seen
end

-- Overload: Power Overload's rhythm and consequences, on local load
local DELAY = {destroy = 300, damage = 60, fire = 600}

local function alert(pole, w)
  local force = pole.force
  if not force then return end
  for _, player in pairs(force.players) do player.add_alert(pole, defines.alert_type.entity_destroyed) end
  local log_setting = settings.global["power-overload-log-to-chat"]
  if not log_setting or log_setting.value then
    force.print({"overload-alert.alert", pole.name, math.ceil(w / 1000000)})
  end
end

-- Destroy: every pole and fuse over its rating dies right after each solve
-- (fuses first), and a pole dying asks for a quick re-solve (solve.lua), so a
-- cascade moves at the speed of rebuild + solve instead of one step per refresh
local function destroy_overloaded(st)
  for _, kind in ipairs({"fuse", "pole"}) do
    local list = st.check and st.check[kind] or {}
    local keep = {}
    for _, unit in ipairs(list) do
      local node = storage.wire_graph and storage.wire_graph[unit]
      local pole = node and node.e
      if pole and pole.valid then
        local rating = line_loss_pole_rating(pole)
        local w = st.pole_load[unit] or 0
        if rating and w > rating * 1.01 then
          alert(pole, w)
          storage.kirchhoff_quick = true
          pole.die()
        else
          keep[#keep + 1] = unit
        end
      end
    end
    if st.check then st.check[kind] = keep end
  end
end

-- (solve.lua, at each hand-off) fresh pole loads; destroy mode checks at once
function line_loss_after_solve()
  if not local_overload() then return end
  local st = state()
  local pole_load = {}
  for _, entry in pairs(kirchhoff_wire_loads() or {}) do
    if entry.w > (pole_load[entry.a] or 0) then pole_load[entry.a] = entry.w end
    if entry.w > (pole_load[entry.b] or 0) then pole_load[entry.b] = entry.w end
  end
  st.pole_load = pole_load
  build_check_lists(st)
  st.check_tick = storage.kirchhoff and storage.kirchhoff.tick
  -- (inside a tip's simulation, only the scenes about overloads destroy poles)
  local tips = storage.ll_tips
  if tips and (not tips.overload or (tips.arm_t and tips.t < tips.arm_t)) then return end
  if (storage.settings.pole_overload or "destroy") == "destroy" then destroy_overloaded(st) end
end

local function check_overload(st, kind, delay)
  local list = st.check and st.check[kind]
  if not list or #list == 0 then return end
  local mode = storage.settings.pole_overload or "destroy"
  if mode == "destroy" then return end   -- (after each solve, destroy_overloaded)
  if kind == "fuse" then delay = delay / 10 end
  for _ = 1, math.floor(#list / delay) + 1 do
    if #list == 0 then return end
    local i = math.random(#list)
    local unit = list[i]
    local node = storage.wire_graph[unit]
    local pole = node and node.e
    if not (pole and pole.valid) then
      list[i] = list[#list]
      list[#list] = nil
    else
      local rating = line_loss_pole_rating(pole)
      local w = st.pole_load[unit] or 0
      if rating and w > rating * 1.01 then
        if mode == "fire" and kind ~= "fuse" then
          if (w / rating + 0.01) * math.random() > 1 then
            pole.surface.create_entity{name = "fire-flame", position = pole.position}
          end
        else
          local damage = (w / rating - 0.95) * 10
          if damage > pole.health then alert(pole, w) end
          pole.damage(damage, "neutral")
        end
      end
    end
  end
end

local FEEDER_REFRESH = 300
local FEEDERS_PANEL = "line-loss-feeders"
local MAX_GEN_MARKERS = 200

local function clear_highlight(st, index)
  local shown = st.highlight[index]
  if not shown then return end
  for _, obj in pairs(shown.objs) do
    if obj.valid then obj.destroy() end
  end
  st.highlight[index] = nil
end

-- A map marker: an icon as rich text, the same size on screen at any zoom
local function marker(objs, player, entity, text, vertical, orientation)
  if not (entity and entity.valid) then return end
  objs[#objs + 1] = rendering.draw_text{
    text = text, surface = entity.surface, target = entity, color = {r = 1, g = 1, b = 1},
    scale = 1.5, scale_with_zoom = true, use_rich_text = true, orientation = orientation or 0,
    alignment = "center", vertical_alignment = vertical or "middle",
    players = {player}, render_mode = "chart",
  }
end

-- The Feeders panel: shown while a map view is on
local function feeders_panel(player)
  local frame = player.gui.screen[FEEDERS_PANEL]
  if frame then return frame end
  frame = player.gui.screen.add{type = "frame", name = FEEDERS_PANEL, direction = "vertical"}
  frame.visible = not ll_overview_open(player)     -- (hidden behind an open electricity overview)
  local titlebar = frame.add{type = "flow", direction = "horizontal"}
  titlebar.drag_target = frame
  titlebar.add{type = "label", caption = {"line-loss-feeders.title"}, style = "frame_title", ignored_by_interaction = true}
  local handle = titlebar.add{type = "empty-widget", style = "draggable_space_header", ignored_by_interaction = true}
  handle.style.horizontally_stretchable = true
  handle.style.height = 24
  handle.style.minimal_width = 24
  local index = player.index
  local surface = player.surface
  local planet = surface.planet
  frame.add{type = "checkbox", name = "line-loss-opt-total", tags = {surface = surface.index, view = active_view(player)},
    caption = {"line-loss-feeders.total", surface.localised_name or (planet and planet.prototype.localised_name) or surface.name},
    state = toolkit_tick(index, "total")}
  frame.add{type = "checkbox", name = "line-loss-opt-network", caption = {"line-loss-feeders.network"},
    tooltip = {"line-loss-feeders.network-tooltip"}, state = toolkit_tick(index, "network")}
  frame.add{type = "checkbox", name = "line-loss-opt-sim", caption = {"line-loss-feeders.sim"},
    tooltip = {"line-loss-feeders.sim-tooltip"}, state = toolkit_tick(index, "sim")}
  frame.add{type = "checkbox", name = "line-loss-feeders-toggle", caption = {"line-loss-feeders.show"},
    state = toolkit_tick(index, "feeders")}
  -- options of the view on, under that view's own heading (new view options go
  -- under the heading of their view)
  local view = active_view(player)
  local has_map_options = view == "power" or view == "losses" or view == "networks"
  frame.add{type = "label", name = "map-options", caption = {"line-loss-feeders.map-options-" .. (view or "power")},
    style = "caption_label", visible = has_map_options}
  frame.add{type = "checkbox", name = "line-loss-netgen", caption = {"line-loss-feeders.netgen"},
    state = toolkit_tick(index, "netgen"), visible = view == "networks"}
  frame.add{type = "checkbox", name = "line-loss-sources", caption = {"line-loss-feeders.sources"},
    tooltip = {"line-loss-feeders.sources-tooltip"}, state = toolkit_tick(index, "sources"), visible = view == "networks"}
  frame.add{type = "checkbox", name = "line-loss-rated", caption = {"line-loss-feeders.rated"},
    tooltip = {"line-loss-feeders.rated-tooltip"}, state = toolkit_tick(index, "rated"), visible = view == "power"}
  frame.add{type = "checkbox", name = "line-loss-share", caption = {"line-loss-feeders.share"},
    state = toolkit_tick(index, "share"), visible = view == "losses"}
  frame.add{type = "checkbox", name = "line-loss-mlf", caption = {"line-loss-mlf.option"},
    tooltip = {"line-loss-mlf.option-tooltip"}, state = toolkit_tick(index, "mlf"), visible = view == "losses"}
  frame.add{type = "checkbox", name = "line-loss-n1", caption = {"line-loss-n1.option"},
    tooltip = {"line-loss-n1.option-tooltip"}, state = toolkit_tick(index, "n1"), visible = view == "losses"}
  frame.add{type = "label", name = "line-loss-n1-summary", caption = "", visible = false}.style.single_line = false
  colour_scale.add_options(frame, index, view, toolkit_tick(index, "rated"), toolkit_tick(index, "share"))
  frame.add{type = "flow", name = "list", direction = "vertical"}
  frame.location = toolkit_of(index).location or {x = 0, y = math.floor(player.display_resolution.height * 0.1)}
  return frame
end

local gui_sync = require("__line-loss__/scripts/gui-sync")

-- The icon of an entity: a Line loss transformer's "Show as" source, else its own
local function icon_of(entity)
  local parts = entity.valid and entity.unit_number and storage.transformers and storage.transformers[entity.unit_number]
  return parts and parts.ll and parts.show_as and ll_show_as_icon(parts.show_as) or entity.name
end

-- One row spec: a Show button (map there) and the icon with its caption
local function feeder_row(icon, caption, entity)
  local row = {}
  if entity and entity.valid then
    local p = entity.position
    row[1] = {type = "button", caption = {"line-loss-grid.show"}, style = "mini_button_aligned_to_text_vertically",
      tags = {line_loss_goto = true, x = p.x, y = p.y, surface = entity.surface.name, ends = {{p.x, p.y}}}}
  end
  row[#row + 1] = {type = "label", caption = {"", "[img=entity/" .. icon .. "] ", caption}}
  return {type = "flow", direction = "horizontal", vertical_align = "center", children = row}
end

-- The list: the tracked transformer, then what feeds it (refreshed in place,
-- so updating it doesn't stop a drag of the panel)
local function feeders_list(player, tracked, feeders)
  local frame = player.gui.screen[FEEDERS_PANEL]
  if not (frame and frame.list) then return end
  local items = {}
  if not (tracked and tracked.valid) then
    if toolkit_tick(player.index, "feeders") then items[1] = {type = "label", caption = {"line-loss-feeders.pick"}} end
  else
    items[1] = feeder_row(icon_of(tracked), transformer_label(tracked), tracked)
    items[2] = {type = "label", caption = {"line-loss-feeders.fed-by"}, style = "caption_label"}
    -- transformers with the same name and icon share a row ("Transformer × 4 (30%)"), like generators
    local rows, by_key = {}, {}
    for _, f in ipairs(feeders or {}) do
      if f.entity and f.entity.valid then
        local p = storage.transformers[f.entity.unit_number]
        local key = ((p and p.name and p.name ~= "") and ("n:" .. p.name) or ("p:" .. f.entity.name))
          .. "|" .. icon_of(f.entity)            -- same name and same icon share a row
        local r = by_key[key]
        if not r then r = {entity = f.entity, share = 0, n = 0}; by_key[key] = r; rows[#rows + 1] = r end
        r.share, r.n = r.share + f.share, r.n + 1
      else
        rows[#rows + 1] = f
      end
    end
    for _, f in ipairs(rows) do
      if f.entity and f.n then
        local label = f.n > 1 and {"line-loss-feeders.generators", transformer_label(f.entity), f.n} or transformer_label(f.entity)
        items[#items + 1] = feeder_row(icon_of(f.entity), {"line-loss-feeders.transformer", label,
          string.format("%.0f", 100 * f.share)}, f.entity)
      else
        items[#items + 1] = feeder_row(f.name, {"line-loss-feeders.generators", prototypes.entity[f.name] and
          prototypes.entity[f.name].localised_name or f.name, f.count}, f.at)
      end
    end
  end
  gui_sync.sync(frame.list, items)
end

-- Generator poles on a network, found once per network data rebuild
local function generator_poles(st, net, topo)
  st.gen_cache = st.gen_cache or {}
  local cached = st.gen_cache[net]
  if cached and cached.topo == topo then return cached.poles end
  local poles = {}
  for pole, g in pairs(topo and topo.gen_at or {}) do
    local e = entity_of(pole)
    if e and e.valid and e.electric_network_id == net then poles[#poles + 1] = {e = e, g = g} end
  end
  st.gen_cache[net] = {topo = topo, poles = poles}
  return poles
end

-- Icons on the poles picking up the generators of a network, listed by type
local function mark_generators(st, player, objs, feeders, net, topo)
  local by_name, n = {}, 0
  for _, gp in ipairs(generator_poles(st, net, topo)) do
    local g = gp.g
    local name = g.name or (g.w == 0 and g.s > 0 and "solar-panel" or "steam-engine")
    if not prototypes.entity[name] then name = "steam-engine" end
    if n < MAX_GEN_MARKERS then
      marker(objs, player, gp.e, "[img=entity/" .. name .. "]")
      n = n + 1
    end
    for gname, c in pairs(g.count or {[name] = 1}) do
      local entry = by_name[gname]
      if not entry then entry = {name = gname, count = 0, best = 0}; by_name[gname] = entry end
      entry.count = entry.count + c
      if c > entry.best then entry.best, entry.at = c, gp.e end
    end
  end
  local gens = {}
  for _, entry in pairs(by_name) do gens[#gens + 1] = entry end
  table.sort(gens, function(a, b) return a.count > b.count end)
  for _, entry in ipairs(gens) do feeders[#feeders + 1] = entry end
end

-- A pole hovered (or the one kept): its network's feeders, each
-- transformer with its share of what they send in, and its generators
local function highlight_pole(st, player, pole, tick)
  local index = player.index
  local shown = st.highlight[index]
  if shown and shown.pole == pole.unit_number and tick - shown.tick < FEEDER_REFRESH then return end
  clear_highlight(st, index)
  local objs, feeders = {}, {}
  marker(objs, player, pole, "[img=utility/indication_arrow]", "top", 0.5)
  local net = pole.electric_network_id
  local setting = player.mod_settings["line-loss-feeders-neglect-low"]
  local neglect = not setting or setting.value ~= false
  local total = 0
  local found = {}
  for _, parts in pairs(storage.transformers) do
    local pout, e = parts.pole_out, parts.transformer
    if pout and pout.valid and pout.electric_network_id == net and e and e.valid then
      found[#found + 1] = {entity = e, w = parts.p_in or 0}   -- all it puts into this network
      total = total + (parts.p_in or 0)
    end
  end
  for _, f in ipairs(found) do
    local share = total > 0 and f.w / total or 0
    if share > 0.001 or not neglect then
      marker(objs, player, f.entity, "[img=entity/" .. icon_of(f.entity) .. "]")
      feeders[#feeders + 1] = {entity = f.entity, share = share}
    end
  end
  table.sort(feeders, function(a, b) return a.share > b.share end)
  local topo = (storage.kirchhoff or {}).topo
  if net and topo then mark_generators(st, player, objs, feeders, net, topo) end
  st.highlight[index] = {pole = pole.unit_number, tick = tick, objs = objs}
  -- the list is only for transformers (their own feeders); a pole's network
  -- feeders are in the Power loss in network panel
  feeders_list(player, nil)
end

-- Feeders: with the panel's box ticked, the transformer hovered or opened
-- (kept when nothing is) gets an arrow above it, and each of its sources an
-- icon: feeding transformers, and the poles picking up the generators on its
-- upstream network (the game spreads production over all of them)
local function update_highlight(st, player, tick)
  local index = player.index
  local on = false
  for _, shortcut in pairs(MODES) do
    if player.is_shortcut_toggled(shortcut) then on = true end
  end
  if not on then
    clear_highlight(st, index)
    local frame = player.gui.screen[FEEDERS_PANEL]
    if frame then frame.destroy() end
    return
  end
  -- Power loss in network panel: the pole hovered last
  if toolkit_tick(index, "network") then
    local e = player.selected
    if e and e.valid and e.type == "electric-pole" and string.sub(e.name, 1, 10) ~= "po-hidden-" then
      storage.summary_pick = storage.summary_pick or {}
      storage.summary_pick[index] = e.unit_number
    end
  end
  refocus(index)
  local panel = feeders_panel(player)
  local total_box = panel["line-loss-opt-total"]
  if not total_box or total_box.tags.surface ~= player.surface.index or total_box.tags.view ~= active_view(player)
      or panel["line-loss-opt-highlight"]        -- (0.3.0 had the highlight box here)
      or not panel["line-loss-scale"] then       -- (before 0.3.4: no colour scale)
    -- a panel left open by an older version, or the player changed surface or view
    panel.destroy()
    feeders_panel(player)
  end
  local shown = st.highlight[index]
  if not toolkit_tick(index, "feeders") then
    clear_highlight(st, index)
    feeders_list(player, nil)
    return
  end
  local transformer = hovered_transformer(player)
  if not transformer then
    local opened = player.opened
    if opened and player.opened_gui_type == defines.gui_type.entity and opened.valid
        and TRANSFORMER_NAMES[opened.name] then
      transformer = opened
    end
  end
  if not transformer then
    -- a pole hovered (distribution or transmission), or the one kept when nothing is
    local e = player.selected
    local pole
    if e and e.valid and e.type == "electric-pole" and string.sub(e.name, 1, 10) ~= "po-hidden-"
        and (storage.wire_graph or {})[e.unit_number] then
      pole = e
    elseif shown and shown.pole then
      pole = entity_of(shown.pole)
    end
    if pole and pole.valid then
      highlight_pole(st, player, pole, tick)
      return
    end
  end
  local unit = transformer and transformer.unit_number
  if not unit and shown and storage.transformers[shown.unit or -1] then unit = shown.unit end
  local parts = unit and storage.transformers[unit]
  if not parts then
    clear_highlight(st, index)
    feeders_list(player, nil)
    return
  end
  if shown and shown.unit == unit and tick - shown.tick < FEEDER_REFRESH then return end
  clear_highlight(st, index)
  local objs, feeders = {}, {}
  -- the arrow turned upside down; top-aligned so that, turned, it sits above
  marker(objs, player, parts.transformer, "[img=utility/indication_arrow]", "top", 0.5)
  local pin = parts.pole_in
  local net = pin and pin.valid and pin.electric_network_id
  -- by default feeders sending a negligible share are left out; unticked, every
  -- transformer feeding the input's network is listed, 0% ones included
  local setting = player.mod_settings["line-loss-feeders-neglect-low"]
  local neglect = not setting or setting.value ~= false
  local listed = {}
  for source, share in pairs(parts.kirch_shares or {}) do
    local feeder = source ~= "gen" and storage.transformers[source]
    local e = feeder and feeder.transformer
    if e and e.valid and (share > 0.001 or not neglect) then
      marker(objs, player, e, "[img=entity/" .. icon_of(e) .. "]")
      feeders[#feeders + 1] = {entity = e, share = share}
      listed[source] = true
    end
  end
  if not neglect and net then
    for source, other in pairs(storage.transformers) do
      local pout, e = other.pole_out, other.transformer
      if source ~= unit and not listed[source] and pout and pout.valid and pout.electric_network_id == net
          and e and e.valid then
        marker(objs, player, e, "[img=entity/" .. icon_of(e) .. "]")
        feeders[#feeders + 1] = {entity = e, share = 0}
      end
    end
  end
  table.sort(feeders, function(a, b) return a.share > b.share end)
  local topo = (storage.kirchhoff or {}).topo
  if net and topo and next(parts.kirch_gen_src or {}) then mark_generators(st, player, objs, feeders, net, topo) end
  st.highlight[index] = {unit = unit, tick = tick, objs = objs}
  feeders_list(player, parts.transformer, feeders)
end

-- The toolkit was dragged: it opens there next time
---@param element LuaGuiElement
---@param player_index uint
function toolkit_on_moved(element, player_index)
  if element.name == FEEDERS_PANEL then toolkit_of(player_index).location = element.location end
end

-- The panel's box
---@param event EventData.on_gui_checked_state_changed
function feeders_on_checked(event)
  local element = event.element
  if not (element and element.valid) then return end
  local PANEL_BOXES = {["line-loss-opt-total"] = "total", ["line-loss-opt-network"] = "network",
    ["line-loss-opt-highlight"] = "highlight", ["line-loss-opt-sim"] = "sim"}
  if PANEL_BOXES[element.name] then
    local key = PANEL_BOXES[element.name]
    toolkit_set(event.player_index, key, element.state)
    update_loss_summary({event.player_index}, game.tick)
    if key ~= "total" then refocus(event.player_index) end
    return
  end
  if element.name == "line-loss-mlf" then
    toolkit_set(event.player_index, "mlf", element.state)
    return
  end
  if element.name == "line-loss-sources" or element.name == "line-loss-netgen" then
    toolkit_set(event.player_index, element.name == "line-loss-sources" and "sources" or "netgen", element.state)
    redraw(game.tick)
    return
  end
  if element.name == "line-loss-n1" then
    toolkit_set(event.player_index, "n1", element.state)
    outage_reset(event.player_index)
    return
  end
  local VIEW_BOXES = {["line-loss-rated"] = "rated", ["line-loss-share"] = "share"}
  if VIEW_BOXES[element.name] then
    toolkit_set(event.player_index, VIEW_BOXES[element.name], element.state)
    if element.parent then
      local rated = element.name == "line-loss-rated"
      colour_scale.add_options(element.parent, event.player_index, rated and "power" or "losses",
        rated and element.state, not rated and element.state)
    end
    local st = state()
    redraw(game.tick)
    for m, view in pairs(st.modes) do
      if view.queue then draw_queued(m, view, DRAWS_PER_TICK) end
    end
    return
  end
  if element.name ~= "line-loss-feeders-toggle" then return end
  toolkit_set(event.player_index, "feeders", element.state)
  local player = game.get_player(event.player_index)
  local st = state()
  clear_highlight(st, event.player_index)
  if player then update_highlight(st, player, game.tick) end
end

---@param player LuaPlayer
---@param mode "power"|"rated"|"losses"
local function toggle(player, mode)
  local on = not player.is_shortcut_toggled(MODES[mode])
  player.set_shortcut_toggled(MODES[mode], on)
  if on then
    -- one view at a time
    for other, shortcut in pairs(MODES) do
      if other ~= mode and player.is_shortcut_toggled(shortcut) then player.set_shortcut_toggled(shortcut, false) end
    end
  end
  local st = state()
  redraw(game.tick)
  for m, view in pairs(st.modes) do
    if view.queue then draw_queued(m, view, DRAWS_PER_TICK) end
  end
  update_hover(st)
  update_highlight(st, player, game.tick)
  apply_po_overlay()
  if mode == "losses" then update_grid_diagram(game.tick, true) end
end

-- Simulation panel: Show a network (red, every other wire blue) and send the
-- camera over it; pressed again, back to the normal view
---@param element LuaGuiElement
---@param player LuaPlayer
function line_loading_on_click(element, player)
  if player and colour_scale.on_click(element, player.index, active_view(player),
    toolkit_tick(player.index, "rated"), toolkit_tick(player.index, "share")) then return end
  local tags = element.tags
  local unit = tags and tags.line_loss_sim_show
  if not (unit and player) then return end
  local index = player.index
  storage.sim_show = storage.sim_show or {}
  if storage.sim_show[index] == unit then
    storage.sim_show[index] = nil
  else
    storage.sim_show[index] = unit
    local topo = storage.kirchhoff and storage.kirchhoff.topo
    local comp = topo and topo.comp_of[unit]
    if comp then
      -- its poles' bounding box; the camera over the pole nearest its centre
      local poles = {}
      local x0, y0, x1, y1, sx, sy = math.huge, math.huge, -math.huge, -math.huge, 0, 0
      for u, c in pairs(topo.comp_of) do
        if c == comp and topo.cls[u] == "P" then
          local e = entity_of(u)
          if e then
            local p = e.position
            poles[#poles + 1] = e
            sx, sy = sx + p.x, sy + p.y
            if p.x < x0 then x0 = p.x end
            if p.x > x1 then x1 = p.x end
            if p.y < y0 then y0 = p.y end
            if p.y > y1 then y1 = p.y end
          end
        end
      end
      if #poles > 0 then
        local cx, cy = sx / #poles, sy / #poles
        local best, bd = poles[1], math.huge
        for _, e in ipairs(poles) do
          local d = (e.position.x - cx) ^ 2 + (e.position.y - cy) ^ 2
          if d < bd then best, bd = e, d end
        end
        local extent = math.max(x1 - x0, y1 - y0, 32) * 1.2
        local res = player.display_resolution
        local zoom = math.max(0.02, math.min(1, math.min(res.width, res.height) / (32 * (player.display_scale or 1) * extent)))
        local ok = pcall(function()
          player.set_controller{type = defines.controllers.remote, position = best.position, surface = best.surface}
        end)
        if ok then
          pcall(function() player.zoom = zoom end)
        else
          player.print({"line-loss-grid.route-at", string.format("[gps=%d,%d,%s]", best.position.x, best.position.y, best.surface.name)})
        end
      end
    end
  end
  refocus(index)
  update_loss_summary({index}, game.tick)
end

function toggle_line_loading(player) toggle(player, "power") end
function toggle_line_losses(player) toggle(player, "losses") end
function toggle_line_networks(player) toggle(player, "networks") end

---@param tick GameTick
function update_line_loading(tick)
  if not storage.settings.enabled then return end
  local active = local_overload()
  local st = state()
  if tick % REFRESH_INTERVAL == 37 or colour_scale.take_pending(tick) then redraw(tick) end
  marginal_loss_tick(tick)
  outage_tick(tick)
  for mode, view in pairs(st.modes) do
    if view.queue then draw_queued(mode, view, DRAWS_PER_TICK) end
  end
  -- Power Overload redraws its pole text when the hovered pole changes, in its
  -- own on_tick, which runs before ours: hidden in the same tick, no flash
  if active then
    local sel = st.po_selected or {}
    st.po_selected = sel
    local changed = false
    for _, player in pairs(game.connected_players) do
      local e = player.selected
      local unit = e and e.valid and e.type == "electric-pole" and e.unit_number or nil
      if sel[player.index] ~= unit then
        sel[player.index] = unit
        if unit then changed = true end
      end
    end
    if changed then hide_po_hover(st) end
  end
  if tick % HOVER_INTERVAL == 0 then
    update_hover(st)
    for _, player in pairs(game.connected_players) do update_highlight(st, player, tick) end
    for index in pairs(st.highlight) do
      local player = game.get_player(index)
      if not (player and player.connected) then clear_highlight(st, index) end
    end
  end
  -- new Power Overload drawings (after a network change) hidden within 1 s
  if tick % 60 == 0 and (#any_viewers() > 0 or next((storage.po_overlay or {}).hidden or {})) then
    apply_po_overlay()
  end
  if active then
    -- Power Overload's hover: hidden when a pole is hovered, and once more a
    -- little later in case it was drawn after
    if st.hover_changed then
      st.hover_changed, st.rescan = nil, tick + 30
      hide_po_hover(st)
    elseif st.rescan and tick >= st.rescan then
      st.rescan = nil
      hide_po_hover(st)
    end
    local delay = DELAY[storage.settings.pole_overload] or 300
    check_overload(st, "pole", delay)
    check_overload(st, "fuse", delay)
    st.warned = nil
  elseif not st.warned then
    -- once per save, again after the setting was changed back
    st.warned = true
    game.print({"line-loss-loading.po-setting"})
  end
end

function line_loading_clear_all()
  if not storage.line_loading then
    apply_po_overlay()  -- (gives back what an older view hid)
    return
  end
  local st = state()
  for _, view in pairs(st.modes) do clear_mode(view) end
  marginal_loss_clear()
  st.modes.types = nil              -- (the "Network types" drawing, until 0.2.5)
  for index, shown in pairs(st.hover) do
    if shown.obj and shown.obj.valid then shown.obj.destroy() end
    st.hover[index] = nil
  end
  for index in pairs(st.highlight) do clear_highlight(st, index) end
  for _, player in pairs(game.players) do
    for _, shortcut in pairs(MODES) do
      if player.is_shortcut_toggled(shortcut) then player.set_shortcut_toggled(shortcut, false) end
    end
  end
  apply_po_overlay()
end

local function destroy_object(id)
  local object = id and rendering.get_object_by_id(id)
  if object and object.valid then object.destroy() end
end

-- Drawings of the line-loss map, the "power lost per pole" view and feed
-- paths (all replaced by the line loading views in 0.2.0)
function legacy_views_clear()
  if storage.loss_map then
    for _, dot in pairs(storage.loss_map.dots or {}) do destroy_object(dot.id) end
    storage.loss_map = nil
  end
  if storage.heatmap then
    for _, entry in pairs(storage.heatmap.poles or {}) do
      if entry.obj and entry.obj.valid then entry.obj.destroy_object() else destroy_object(entry.id) end
    end
    storage.heatmap = nil
  end
  local fp = storage.feed_paths
  if fp then
    for _, shown in pairs(fp.shown or {}) do
      for _, id in pairs(shown.ids or {}) do destroy_object(id) end
    end
    -- Power Overload drawings it hid are given back by the overlay
    storage.po_overlay = storage.po_overlay or {hidden = fp.po_hidden or {}, handled = {}}
    storage.feed_paths = nil
  end
end


-- Outage preview (N-1), Line loading view option -----------------------------------
-- The pole a player hovers is taken out: its network is solved again without it
-- (conjugate gradient on the conductance graph, warm-started from the current
-- potentials, spread over ticks), and the player's drawing shows every wire's
-- loading after the loss in % of rating. Parts left without a source go grey
-- (unserved); the remaining sources take up their part's load in proportion.
-- Nothing runs while nobody has the option on. State in storage.outage (lazy).

local OUTAGE_BUDGET = 40000          -- edge visits per tick
local OUTAGE_TOL = 1e-6

local function outage_state()
  storage.outage = storage.outage or {}
  return storage.outage
end

function outage_reset(index)
  local o = outage_state()
  o[index] = nil
  redraw(game.tick)
end

function outage_shown(index)
  local o = storage.outage and storage.outage[index]
  return o and o.done and toolkit_tick(index, "n1") or false
end

-- loads with the outage applied to the player's network (nil: unchanged)
function outage_loads(index, loads)
  local o = storage.outage and storage.outage[index]
  if not (o and o.done and o.w) then return loads end
  local out = {}
  for key, e in pairs(loads) do
    local w = o.w[key]
    if w then out[key] = {a = e.a, b = e.b, w = w, f = w, lost = 0, cut = o.c[key]} else out[key] = e end
  end
  return out
end

local function wire_key(a, b) return a < b and (a .. ":" .. b) or (b .. ":" .. a) end

-- which network holds a pole, as a node or inside a merged chain (cached per topology)
local function locate(topo, unit)
  if not topo.ll_where then
    local where = {}
    for ni, net in pairs(topo.nets) do
      for _, u in ipairs(net.nodes) do where[u] = {net = ni, node = u} end
      for ei, e in ipairs(net.edges) do
        for _, w in ipairs(e.wires) do
          for _, pu in ipairs({w[1], w[2]}) do
            if not where[pu] then where[pu] = {net = ni, edge = ei} end
          end
        end
      end
    end
    topo.ll_where = where
  end
  return topo.ll_where[unit]
end

-- one network without a node / edge, and with some injections zeroed (dead transformer outputs):
-- its conductance graph, parts, rescaled sources and the warm start for CG
local function outage_net(topo, V, ni, gone_node, gone_edge, zero)
  local net = topo.nets[ni]
  local idx, nodes = {}, {}
  for _, u in ipairs(net.nodes) do
    if u ~= gone_node then nodes[#nodes + 1] = u; idx[u] = #nodes end
  end
  local P, adj, cut_edges = {}, {}, {}
  for i = 1, #nodes do P[i], adj[i] = 0, {} end
  local own = 0
  for ei, e in ipairs(net.edges) do
    local g = 1 / e.cost
    local ia, ib = idx[e.a], idx[e.b]
    local flow = g * ((V[e.a] or 0) - (V[e.b] or 0))
    if ia then P[ia] = P[ia] + flow end
    if ib then P[ib] = P[ib] - flow end
    if e.a == gone_node then own = own + flow end
    if e.b == gone_node then own = own - flow end
    if ia and ib and ei ~= gone_edge then
      local la, lb = adj[ia], adj[ib]
      la[#la + 1], la[#la + 2] = ib, g
      lb[#lb + 1], lb[#lb + 2] = ia, g
    else
      cut_edges[ei] = true
    end
  end
  for u in pairs(zero) do if idx[u] then P[idx[u]] = 0 end end
  local comp, parts = {}, {}
  for i = 1, #nodes do
    if not comp[i] then
      local id = #parts + 1
      local list, src, load, q = {i}, 0, 0, 1
      comp[i] = id
      while q <= #list do
        local a = list[q]; q = q + 1
        local l = adj[a]
        for k = 1, #l, 2 do local b = l[k]; if not comp[b] then comp[b] = id; list[#list + 1] = b end end
      end
      for _, a in ipairs(list) do if P[a] > 0 then src = src + P[a] else load = load - P[a] end end
      parts[id] = {list = list, src = src, load = load}
    end
  end
  local sub = {net = ni, nodes = nodes, idx = idx, P = P, adj = adj, comp = comp, parts = parts,
    cut_edges = cut_edges, unserved = own < 0 and -own or 0, cut = 0, dead = {}, part = 1}
  if gone_node then
    local info = topo.terminal[gone_node]
    if info and not info.out then sub.dead[#sub.dead + 1] = info.unit end
  end
  for _, part in ipairs(parts) do
    if part.src <= 0 then
      sub.cut = sub.cut + 1
      local fed_on = 0                     -- loads fed on by transformers: counted downstream
      for _, a in ipairs(part.list) do
        local info = topo.terminal[nodes[a]]
        if info and not info.out then sub.dead[#sub.dead + 1] = info.unit; fed_on = fed_on - math.min(P[a], 0) end
      end
      sub.unserved = sub.unserved + part.load - fed_on
    else
      local k = part.load / part.src
      for _, a in ipairs(part.list) do if P[a] > 0 then P[a] = P[a] * k end end
    end
  end
  local x, diag = {}, {}
  for i = 1, #nodes do
    x[i] = V[nodes[i]] or 0
    local d = 0
    local l = adj[i]
    for k = 2, #l, 2 do d = d + l[k] end
    diag[i] = d > 0 and d or 1
  end
  sub.x, sub.diag = x, diag
  return sub
end

-- the hovered pole's network, then every network a transformer it leaves without input feeds
local function outage_start(index, pole)
  local st = storage.kirchhoff
  local topo = st and st.topo
  local o = outage_state()
  local job = {pole = pole.unit_number, name = pole.localised_name}
  o[index] = job
  local at = topo and locate(topo, pole.unit_number)
  if not (at and topo.nets[at.net] and st.V) then job.done, job.na = true, true return end
  if not topo.ll_out then                  -- transformer unit -> its output pole
    local out = {}
    for u, info in pairs(topo.terminal) do if info.out then out[info.unit] = u end end
    topo.ll_out = out
  end
  local subs, by_net, zero, queue = {}, {}, {}, {}
  local first = outage_net(topo, st.V, at.net, at.node, at.edge, {})
  subs[1], by_net[at.net] = first, 1
  queue[1] = first
  local q = 1
  while q <= #queue do
    local sub = queue[q]; q = q + 1
    for _, unit in ipairs(sub.dead) do
      local u = topo.ll_out[unit]
      local where = u and locate(topo, u)
      if where and where.node and where.net ~= at.net then
        zero[where.net] = zero[where.net] or {}
        if not zero[where.net][u] then
          zero[where.net][u] = true
          local s = outage_net(topo, st.V, where.net, nil, nil, zero[where.net])
          local i = by_net[where.net] or #subs + 1
          subs[i], by_net[where.net] = s, i
          queue[#queue + 1] = s
        end
      end
    end
  end
  job.subs, job.sub = subs, 1
end

local function outage_cg_net(job, budget)
  local used = 0
  while job.part <= #job.parts and used < budget do
    local part = job.parts[job.part]
    if part.src <= 0 or #part.list < 2 then
      job.part, job.cg = job.part + 1, nil
    else
      local adj, x, P, diag, list = job.adj, job.x, job.P, job.diag, part.list
      local ground = list[1]
      local function Ax(v, a)                    -- (A v)_a with the ground fixed at 0
        local l, sum = adj[a], 0
        for k = 1, #l, 2 do local b = l[k]; if b ~= ground then sum = sum - l[k + 1] * v[b] end end
        return diag[a] * v[a] + sum, #l
      end
      local cg = job.cg
      if not cg then
        local base = x[ground]
        for _, a in ipairs(list) do x[a] = x[a] - base end
        x[ground] = 0
        cg = {r = {}, z = {}, p = {}, it = 0, bnorm = 0}
        for k = 2, #list do
          local a = list[k]
          local ax, n = Ax(x, a)
          used = used + n
          cg.r[a] = P[a] - ax
          cg.z[a] = cg.r[a] / diag[a]
          cg.p[a] = cg.z[a]
          cg.bnorm = cg.bnorm + P[a] * P[a]
        end
        cg.rz = 0
        for k = 2, #list do local a = list[k]; cg.rz = cg.rz + cg.r[a] * cg.z[a] end
        cg.bnorm = math.sqrt(cg.bnorm)
        job.cg = cg
      end
      -- iterations within the budget
      while used < budget do
        local rn = 0
        for k = 2, #list do local a = list[k]; rn = rn + cg.r[a] * cg.r[a] end
        if math.sqrt(rn) <= OUTAGE_TOL * math.max(cg.bnorm, 1) or cg.it > 4 * #list then
          job.part, job.cg = job.part + 1, nil
          break
        end
        local Ap, pAp = {}, 0
        for k = 2, #list do
          local a = list[k]
          local v, n = Ax(cg.p, a)
          Ap[a], used = v, used + n
          pAp = pAp + cg.p[a] * v
        end
        local alpha = pAp ~= 0 and cg.rz / pAp or 0
        local rz2 = 0
        for k = 2, #list do
          local a = list[k]
          x[a] = x[a] + alpha * cg.p[a]
          cg.r[a] = cg.r[a] - alpha * Ap[a]
          cg.z[a] = cg.r[a] / diag[a]
          rz2 = rz2 + cg.r[a] * cg.z[a]
        end
        local beta = cg.rz ~= 0 and rz2 / cg.rz or 0
        for k = 2, #list do local a = list[k]; cg.p[a] = cg.z[a] + beta * cg.p[a] end
        cg.rz, cg.it = rz2, cg.it + 1
      end
    end
  end
  return job.part > #job.parts
end

local function outage_cg(job, budget)
  while job.sub <= #job.subs do
    if not outage_cg_net(job.subs[job.sub], budget) then return false end
    job.sub = job.sub + 1
    if budget < 1e9 and job.sub <= #job.subs then return false end   -- next network next tick
  end
  return true
end

-- flows after the outage, per wire, and the summary line
local function outage_finish(index, job)
  local topo = storage.kirchhoff.topo
  local w, c, worst, unserved, cut = {}, {}, 0, 0, 0
  for _, sub in ipairs(job.subs) do
    unserved, cut = unserved + sub.unserved, cut + sub.cut
    for ei, e in ipairs(topo.nets[sub.net].edges) do
      local ia, ib = sub.idx[e.a], sub.idx[e.b]
      local f, dead = 0, true
      if not sub.cut_edges[ei] and ia and ib then
        if sub.parts[sub.comp[ia]].src > 0 then f, dead = math.abs(sub.x[ia] - sub.x[ib]) / e.cost, false end
      end
      for _, wire in ipairs(e.wires) do
        local key = wire_key(wire[1], wire[2])
        w[key], c[key] = f, dead or nil
        local rating = f > 0 and wire_rating(wire[1], wire[2])
        if rating and rating > 0 and f / rating > worst then worst = f / rating end
      end
    end
  end
  job.w, job.c, job.worst, job.unserved, job.cut = w, c, worst, unserved, cut
  job.subs = nil
  job.done = true
end

local function outage_caption(index)
  local frame = game.get_player(index).gui.screen[FEEDERS_PANEL]
  local label = frame and frame["line-loss-n1-summary"]
  if not label then return end
  local o = storage.outage and storage.outage[index]
  local on = toolkit_tick(index, "n1") and active_view(game.get_player(index)) == "losses"
  label.visible = on and o ~= nil
  if not (on and o) then return end
  if not o.done then label.caption = {"line-loss-n1.computing"}
  elseif o.na then label.caption = {"line-loss-n1.unavailable"}
  else
    label.caption = {"line-loss-n1.summary", o.name, string.format("%.0f", (o.worst or 0) * 100), o.cut or 0,
      ratings.format_power(o.unserved or 0)}
  end
end

function outage_tick(tick)
  local any = false
  for _, player in pairs(game.connected_players) do
    local index = player.index
    if toolkit_tick(index, "n1") and active_view(player) == "losses" then
      any = true
      local o = storage.outage and storage.outage[index]
      local sel = player.selected
      if tick % 10 == 0 and sel and sel.valid and sel.type == "electric-pole" and string.sub(sel.name, 1, 10) ~= "po-hidden-"
          and not (o and o.pole == sel.unit_number) then
        outage_start(index, sel)
        outage_caption(index)
        if storage.outage[index].done then redraw(tick) end
      elseif o and not o.done then
        if outage_cg(o, OUTAGE_BUDGET) then
          outage_finish(index, o)
          outage_caption(index)
          redraw(tick)
        end
      end
    end
  end
  if not any and storage.outage and next(storage.outage) then storage.outage = {} end
end
