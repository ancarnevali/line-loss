-- Surface summary panel, shown with the losses view: everything generated on
-- the player's surface, what reaches machines, and every loss, over the last
-- 5 s of the game's own electric statistics. Each hidden consumer sits on the
-- network whose loss it stands for, so summing the networks counts every loss
-- once:
--   "Line loss" on a network: that network's wires (charged at the output of
--     the transformer feeding it, or at the input of a generator-fed one);
--   "Transformer losses" on a network: the transformers feeding it.
-- Split: line loss by network type (generator-fed inputs apart), transformer
-- losses into inefficiency and core loss in the ratio of the values set.
-- Capacity: rated output of the generators the topology found on the surface
-- (solar panels at full daylight), by type in the tooltip. Peak: the highest
-- 5 s generation over the last hour, sampled every second whether or not a
-- panel is open (one maximum per 2 minutes, with its breakdown by type); only
-- the generators' output is read for it, on a list of networks rebuilt every
-- 10 s.
-- Satisfaction: what our hidden consumers actually drew over what was set on
-- them; they are ordinary consumers, so they get what the machines get.

-- A second panel shows the distribution network of the pole hovered last
-- (Line losses view): power in (from transformers, from generators), power out
-- (machines, downstream networks), its losses, its most loaded wire against the
-- weaker pole on it, and the transformers feeding it. Lines under 1% of the
-- power in are left out.

local PANEL = "line-loss-summary"
local NET_PANEL = "line-loss-network-summary"
local SIM_PANEL = "line-loss-simulation"
local MIN_SHARE = 0.01
local PEAK_EVERY = 60             -- ticks between peak samples (1 s)
local NETWORKS_EVERY = 600        -- ticks between rebuilds of the networks list (10 s)
local PEAK_BUCKET = 7200          -- ticks per kept maximum (2 minutes)
local PEAK_BUCKETS = 30           -- kept maxima: one hour
local TOOLTIP_ROWS = 10


-- One pole for each network on a surface with a transformer side or generators
---@param surface LuaSurface
local function network_poles(surface)
  local poles = {}
  local function add(pole)
    if pole and pole.valid and pole.surface == surface then
      local net = pole.electric_network_id
      if net and not poles[net] then poles[net] = pole end
    end
  end
  for _, parts in pairs(storage.transformers or {}) do
    local e = parts.transformer
    if e and e.valid and e.surface == surface then
      add(parts.pole_in)
      add(parts.pole_out)
    end
  end
  local topo = storage.kirchhoff and storage.kirchhoff.topo
  local graph = storage.wire_graph or {}
  for unit in pairs(topo and topo.gen_at or {}) do
    local node = graph[unit]
    add(node and node.e)
  end
  local list = {}
  for _, pole in pairs(poles) do list[#list + 1] = pole end
  return list
end

---@param surface LuaSurface
---@param tick GameTick
local function summarise(surface, tick)
  local poles = {}      -- network id -> a pole of it
  local ineff_set, core_set, transformers, set = 0, 0, 0, 0
  local function add(pole)
    if pole and pole.valid and pole.surface == surface then
      local net = pole.electric_network_id
      if net and not poles[net] then poles[net] = pole end
    end
  end
  for _, parts in pairs(storage.transformers or {}) do
    local e = parts.transformer
    if e and e.valid and e.surface == surface then
      transformers = transformers + 1
      add(parts.pole_in)
      add(parts.pole_out)
      ineff_set = ineff_set + (parts.ineff_burn or 0)
      core_set = core_set + (parts.no_load_burn or 0)
      set = set + (parts.line_burn or 0) + (parts.ineff_burn or 0) + (parts.no_load_burn or 0)
    end
  end
  -- networks with generators and no transformer
  local topo = storage.kirchhoff and storage.kirchhoff.topo
  local graph = storage.wire_graph or {}
  local capacity, by_type, counts = 0, {}, {}
  for unit, at in pairs(topo and topo.gen_at or {}) do
    local node = graph[unit]
    add(node and node.e)
    if at.surface == surface.index then
      for name, w in pairs(at.cap or {}) do
        by_type[name] = (by_type[name] or 0) + w
        counts[name] = (counts[name] or 0) + (at.count[name] or 0)
        capacity = capacity + w
      end
    end
  end

  local s = {generated = 0, gen_by_name = {}, delivered = 0, line = 0, transformer_losses = 0, networks = 0,
    transformers = transformers}
  for _, pole in pairs(poles) do
    local loads = get_network_loads(pole, tick)
    s.generated = s.generated + (loads.generated or 0)
    for name, w in pairs(loads.gen_by_name or {}) do s.gen_by_name[name] = (s.gen_by_name[name] or 0) + w end
    s.delivered = s.delivered + loads.machines
    s.networks = s.networks + 1
    s.line = s.line + loads.line
    s.transformer_losses = s.transformer_losses + loads.ineff
  end
  set = set + generation_loss_set(surface)   -- line loss drawn at the generators
  local split = ineff_set + core_set > 0 and ineff_set / (ineff_set + core_set) or 1
  s.ineff = s.transformer_losses * split
  s.core = s.transformer_losses - s.ineff
  s.lost = s.line + s.transformer_losses
  -- capacity by generator type, biggest first
  s.capacity = capacity
  s.poles = topo and topo.poles and topo.poles[surface.index] or 0
  s.producers = {}
  for name, w in pairs(by_type) do s.producers[#s.producers + 1] = {name = name, w = w, count = counts[name]} end
  table.sort(s.producers, function(a, b) return a.w > b.w end)
  -- satisfaction: drawn over set, the set values averaged like the statistics
  storage.summary_set = storage.summary_set or {}
  local sets = storage.summary_set[surface.index] or {}
  storage.summary_set[surface.index] = sets
  table.insert(sets, set)
  while #sets > 5 do table.remove(sets, 1) end
  local avg = 0
  for _, v in ipairs(sets) do avg = avg + v end
  avg = avg / #sets
  if avg > 0 then
    local drawn = s.line + s.transformer_losses
    s.satisfaction = math.min(1, drawn / avg)
  end
  return s
end

local function power(w) return ratings.format_power(w) end
local function share(w, generated)
  if generated <= 0 then return {"line-loss-summary.power", power(w)} end
  return {"line-loss-summary.power-share", power(w), string.format("%.1f", w / generated * 100)}
end

-- A tooltip listing power by type, biggest first: {{name, W, count?}, ...}
local function breakdown(list)
  table.sort(list, function(a, b) return a[2] > b[2] end)
  local out = {""}
  for i, entry in ipairs(list) do
    if i > TOOLTIP_ROWS then break end
    local proto = prototypes.entity[entry[1]]
    local name = proto and proto.localised_name or entry[1]
    local line = entry[3] and {"line-loss-summary.breakdown-count", "[img=entity/" .. entry[1] .. "]", name, entry[3], power(entry[2])}
      or {"line-loss-summary.breakdown", "[img=entity/" .. entry[1] .. "]", name, power(entry[2])}
    out[#out + 1] = {"", i > 1 and "\n" or "", line}
  end
  if #out == 1 then return nil end
  return out
end

local function by_type(map)
  local list = {}
  for name, w in pairs(map or {}) do
    if w > 0 then list[#list + 1] = {name, w} end
  end
  return list
end

-- Peak generation per surface, sampled every PEAK_EVERY ticks (from on_tick)
---@param tick GameTick
function loss_summary_on_tick(tick)
  if tick % 60 == 0 then
    local indices = {}
    for _, player in pairs(game.connected_players) do indices[#indices + 1] = player.index end
    update_loss_summary(indices, tick)
  end
  if tick % PEAK_EVERY ~= 0 then return end
  storage.summary_peak = nil      -- the 10-minute peak of 0.2.4 builds
  local seen = {}
  for _, player in pairs(game.connected_players) do
    local surface = player.surface
    if surface and not seen[surface.index] then
      seen[surface.index] = true
      -- one pole per network with generators or a transformer side, rebuilt every 10 s
      storage.summary_nets = storage.summary_nets or {}
      local list = storage.summary_nets[surface.index]
      if not list or tick - list.tick >= NETWORKS_EVERY then
        list = {tick = tick, poles = network_poles(surface)}
        storage.summary_nets[surface.index] = list
      end
      local s = {generated = 0, gen_by_name = {}}
      local counted = {}
      for _, pole in pairs(list.poles) do
        local net = pole.valid and pole.electric_network_id
        if net and not counted[net] then
          counted[net] = true
          local w, by = get_network_generation(pole)
          s.generated = s.generated + w
          for name, v in pairs(by) do s.gen_by_name[name] = (s.gen_by_name[name] or 0) + v end
        end
      end
      storage.summary_peak2 = storage.summary_peak2 or {}
      local peak = storage.summary_peak2[surface.index] or {}
      storage.summary_peak2[surface.index] = peak
      local bucket = math.floor(tick / PEAK_BUCKET)
      local slot = bucket % PEAK_BUCKETS
      if not peak[slot] or peak[slot].m ~= bucket then peak[slot] = {m = bucket, w = 0} end
      if s.generated > peak[slot].w then
        peak[slot].w = s.generated
        peak[slot].by = s.gen_by_name
      end
    end
  end
end

---@param surface LuaSurface
---@param tick GameTick
local function peak_of(surface, tick)
  local peak = (storage.summary_peak2 or {})[surface.index] or {}
  local bucket = math.floor(tick / PEAK_BUCKET)
  local best
  for _, entry in pairs(peak) do
    if bucket - entry.m < PEAK_BUCKETS and (not best or entry.w > best.w) then best = entry end
  end
  return best
end

local gui_sync = require("__line-loss__/scripts/gui-sync")

---@param player LuaPlayer
function destroy_loss_summary(player)
  for _, name in pairs({PANEL, NET_PANEL}) do
    local frame = player.gui.screen[name]
    if frame then frame.destroy() end
  end
end

---@param player LuaPlayer
---@param name string?
local function panel(player, name)
  name = name or PANEL
  local frame = player.gui.screen[name]
  if frame then return frame end
  frame = player.gui.screen.add{type = "frame", name = name, direction = "vertical"}
  frame.visible = not ll_overview_open(player)     -- (hidden behind an open electricity overview)
  local titlebar = frame.add{type = "flow", direction = "horizontal"}
  titlebar.drag_target = frame
  titlebar.add{type = "label", name = "title", caption = "", style = "frame_title", ignored_by_interaction = true}
  local handle = titlebar.add{type = "empty-widget", style = "draggable_space_header", ignored_by_interaction = true}
  handle.style.horizontally_stretchable = true
  handle.style.height = 24
  handle.style.minimal_width = 24
  frame.add{type = "flow", name = "content", direction = "vertical"}
  local key = name == PANEL and player.index or ((name == SIM_PANEL and "sim" or "net") .. player.index)
  local saved = storage.summary_location and storage.summary_location[key]
  local y = name == PANEL and 0.3 or name == SIM_PANEL and 0.15 or 0.62
  frame.location = saved or {x = 0, y = math.floor(player.display_resolution.height * y)}
  return frame
end

---@param element LuaGuiElement
---@param player_index uint
function loss_summary_on_moved(element, player_index)
  if element.name == PANEL or element.name == NET_PANEL or element.name == SIM_PANEL then
    storage.summary_location = storage.summary_location or {}
    local key = element.name == PANEL and player_index
      or ((element.name == SIM_PANEL and "sim" or "net") .. player_index)
    storage.summary_location[key] = element.location
  end
end

---@param player LuaPlayer
---@param s table
local function fill(player, s)
  local frame = panel(player)
  local surface = player.surface
  local planet = surface.planet
  local name = surface.localised_name or (planet and planet.prototype.localised_name) or surface.name
  frame.children[1].title.caption = {"line-loss-summary.title", name}
  local items = {}
  local function label(caption, tooltip, style)
    items[#items + 1] = {type = "label", caption = caption, tooltip = tooltip, font = style}
  end
  if s.generated <= 0 and s.lost <= 0 then
    label({"line-loss-summary.nothing"})
    gui_sync.sync(frame.content, items)
    return
  end
  local g = s.generated
  local cap_list = {}
  for _, p in ipairs(s.producers) do cap_list[#cap_list + 1] = {p.name, p.w, p.count or 0} end
  local function with(head, list)
    local b = breakdown(list)
    return b and {"", head, "\n\n", b} or head
  end
  label({"line-loss-summary.capacity", power(s.capacity)}, with({"line-loss-summary.capacity-tooltip"}, cap_list))
  label({"line-loss-summary.generated", power(g)}, with({"line-loss-summary.generated-tooltip"}, by_type(s.gen_by_name)))
  local peak = peak_of(player.surface, game.tick)
  if peak then
    label({"line-loss-summary.peak", power(peak.w)}, with({"line-loss-summary.peak-tooltip"}, by_type(peak.by)))
  end
  if s.satisfaction then
    label({"line-loss-summary.satisfaction", string.format("%.0f", s.satisfaction * 100)})
  end
  label({"line-loss-summary.delivered", share(s.delivered, g)}, {"line-loss-summary.share-tooltip"})
  label({"line-loss-summary.lost", share(s.lost, g)}, {"line-loss-summary.share-tooltip"}, "default-bold")
  label({"line-loss-summary.line", share(s.line, g)})
  label({"line-loss-summary.ineff", share(s.ineff, g)})
  label({"line-loss-summary.core", share(s.core, g)})
  label({"line-loss-summary.counts", s.networks, s.transformers, s.poles})
  gui_sync.sync(frame.content, items)
end

-- Most loaded wire of a network against the weaker pole on it, worked out once
-- per refresh of the wire loads
local function peak_wire(comp)
  local st = storage.kirchhoff
  local loads = kirchhoff_wire_loads()
  if not (st and st.topo and loads) then return nil end
  storage.summary_peak_wire = storage.summary_peak_wire or {}
  local cache = storage.summary_peak_wire
  if cache.tick ~= st.tick then
    storage.summary_peak_wire = {tick = st.tick}
    cache = storage.summary_peak_wire
  end
  if cache[comp] ~= nil then return cache[comp] or nil end
  local comp_of, best = st.topo.comp_of, nil
  for _, wire in pairs(loads) do
    if comp_of[wire.a] == comp and (wire.w or 0) > 0 then
      local rating = line_loss_wire_rating(wire.a, wire.b)
      if rating and rating > 0 then
        local share = wire.w / rating
        if not best or share > best.share then best = {share = share, a = wire.a, b = wire.b} end
      end
    end
  end
  cache[comp] = best or false
  return best
end

---@param content LuaGuiElement
---@param player LuaPlayer
---@param tick GameTick
local function network_section(player, tick)
  local frame = panel(player, NET_PANEL)
  frame.children[1].title.caption = {"line-loss-summary.net-title"}  -- (the panel is per player)
  local items = {}
  -- "Highlight network on map" (line-loading.lua draws it; stored per view)
  items[1] = {type = "checkbox", name = "line-loss-opt-highlight", caption = {"line-loss-feeders.highlight"},
    tooltip = {"line-loss-feeders.highlight-tooltip"}, state = toolkit_tick(player.index, "highlight")}
  local unit = (storage.summary_pick or {})[player.index]
  local node = unit and (storage.wire_graph or {})[unit]
  local pole = node and node.e
  if not (pole and pole.valid and pole.surface == player.surface) then
    items[2] = {type = "label", caption = {"line-loss-summary.pick"}}
    gui_sync.sync(frame.content, items)
    return
  end
  local function goto_button(x, y)
    return {type = "button", caption = {"line-loss-grid.show"}, style = "mini_button_aligned_to_text_vertically",
      tags = {line_loss_goto = true, x = x, y = y, surface = pole.surface.name, ends = {{x, y}}}}
  end
  local function flow(children)
    items[#items + 1] = {type = "flow", direction = "horizontal", vertical_align = "center", children = children}
  end
  local function row_of(caption, tooltip, style)
    flow({{type = "label", caption = caption, tooltip = tooltip, font = style}})
  end
  local loads = get_network_loads(pole, tick)
  local net = pole.electric_network_id
  local out_total = loads.machines + loads.transformers
  local lost = loads.line + loads.ineff
  local power_in = out_total + lost
  local from_gens = math.min(loads.generated or 0, power_in)
  local from_transformers = power_in - from_gens
  local function pct(w) return power_in > 0 and string.format("%.1f", w / power_in * 100) or "0.0" end
  local function big(w) return power_in > 0 and w >= MIN_SHARE * power_in end
  -- feeders and the split of their losses
  local feeders, ineff_set, core_set = {}, 0, 0
  local by_key, n_transformers = {}, 0                 -- transformers with the same name share a row
  for _, parts in pairs(storage.transformers or {}) do
    local pout, e = parts.pole_out, parts.transformer
    if pout and pout.valid and pout.electric_network_id == net and e and e.valid then
      -- same name and same icon ("Show as") share a row
      local key = ((parts.name and parts.name ~= "") and ("n:" .. parts.name) or ("p:" .. e.name))
        .. "|" .. (parts.ll and parts.show_as or "")
      local f = by_key[key]
      if not f then
        f = {entity = e, w = 0, n = 0, icon = parts.ll and parts.show_as and ll_show_as_icon(parts.show_as) or nil}   -- "Show as": that source's icon
        by_key[key] = f
        feeders[#feeders + 1] = f
      end
      f.w = f.w + (parts.p_in or 0)   -- all it puts into this network (its losses included), like a generator's output
      f.n = f.n + 1
      n_transformers = n_transformers + 1
      ineff_set = ineff_set + (parts.ineff_burn or 0)
      core_set = core_set + (parts.no_load_burn or 0)
    end
  end
  -- generators feeding it, by type, each shown at a pole picking one up
  local gen_at = storage.kirchhoff and storage.kirchhoff.topo and storage.kirchhoff.topo.gen_at or {}
  local graph = storage.wire_graph or {}
  local at = {}
  for u, ga in pairs(gen_at) do
    local nd = graph[u]
    if nd and nd.e and nd.e.valid and nd.e.electric_network_id == net then
      for name, c in pairs(ga.count or {}) do
        if not at[name] or u < at[name].unit then at[name] = {unit = u, entity = nd.e, n = at[name] and at[name].n or 0} end
        at[name].n = at[name].n + c
      end
    end
  end
  for name, w in pairs(loads.gen_by_name or {}) do
    local proto = prototypes.entity[name]
    if proto and w > 0 then
      feeders[#feeders + 1] = {entity = at[name] and at[name].entity, w = w, caption = proto.localised_name, icon = name,
        n = at[name] and at[name].n or 1}
    end
  end
  table.sort(feeders, function(a, b) return a.w > b.w end)
  -- feeder shares: of what the feeders give together, so they sum to 100%
  local feed_total = 0
  for _, f in ipairs(feeders) do feed_total = feed_total + f.w end
  local function share(w) return feed_total > 0 and string.format("%.1f", w / feed_total * 100) or "0.0" end
  local p = pole.position
  local titlebar = frame.children[1]
  local show = titlebar.show or titlebar.add{type = "button", name = "show", caption = {"line-loss-grid.show"},
    style = "mini_button_aligned_to_text_vertically"}
  show.tags = {line_loss_goto = true, x = p.x, y = p.y, surface = pole.surface.name, ends = {{p.x, p.y}}}
  -- generators on this network (cached topology): rated output by type
  local topo = storage.kirchhoff and storage.kirchhoff.topo
  local comp = topo and topo.comp_of[unit]
  local capacity, cap, counts = 0, {}, {}
  if comp then
    for u, ga in pairs(topo.gen_at) do
      if topo.comp_of[u] == comp then
        for name, w in pairs(ga.cap or {}) do
          cap[name] = (cap[name] or 0) + w
          counts[name] = (counts[name] or 0) + (ga.count[name] or 0)
          capacity = capacity + w
        end
      end
    end
  end
  local function with(head, list)
    local b = breakdown(list)
    return b and {"", head, "\n\n", b} or head
  end
  if capacity > 0 then
    local cap_list = {}
    for name, w in pairs(cap) do cap_list[#cap_list + 1] = {name, w, counts[name]} end
    row_of({"line-loss-summary.capacity", power(capacity)}, with({"line-loss-summary.net-capacity-tooltip"}, cap_list))
  end
  row_of({"line-loss-summary.power-in", power(power_in)})
  if big(from_transformers) then
    row_of({"line-loss-summary.from-transformers", power(from_transformers), n_transformers})
  end
  if big(from_gens) then
    row_of({"line-loss-summary.from-generators", power(from_gens)},
      with({"line-loss-summary.net-generated-tooltip"}, by_type(loads.gen_by_name)))
  end
  row_of({"line-loss-summary.power-out", power(out_total)})
  if big(loads.machines) then row_of({"line-loss-summary.machines", power(loads.machines)}) end
  if big(loads.transformers) then row_of({"line-loss-summary.downstream", power(loads.transformers)}) end
  row_of({"line-loss-summary.net-lost", power(lost), pct(lost)}, nil, "default-bold")
  -- always both, whatever their values
  row_of({"line-loss-summary.net-line", power(loads.line), pct(loads.line)})
  local split = ineff_set + core_set > 0 and ineff_set / (ineff_set + core_set) or 1
  local ineff = loads.ineff * split
  row_of({"line-loss-summary.net-transformer", power(loads.ineff), pct(loads.ineff)},
    {"line-loss-summary.net-transformer-tooltip", power(ineff), pct(ineff), power(loads.ineff - ineff),
      pct(loads.ineff - ineff)})
  local wire = comp and peak_wire(comp)
  if wire then
    local row = {{type = "label", caption = {"line-loss-summary.peak-wire"}},
      {type = "label", caption = string.format("%.0f%%", wire.share * 100),
        tooltip = {"line-loss-summary.peak-wire-tooltip"}}}
    local ga, gb = (storage.wire_graph or {})[wire.a], (storage.wire_graph or {})[wire.b]
    local ea, eb = ga and ga.e, gb and gb.e
    if ea and ea.valid and eb and eb.valid then
      row[3] = goto_button((ea.position.x + eb.position.x) / 2, (ea.position.y + eb.position.y) / 2)
    end
    flow(row)
  end
  local listed = false
  for _, f in ipairs(feeders) do
    if big(f.w) then
      if not listed then
        items[#items + 1] = {type = "label", caption = {"line-loss-summary.fed-by"}}
        listed = true
      end
      local row = {}
      if f.entity and f.entity.valid then row[1] = goto_button(f.entity.position.x, f.entity.position.y) end
      local icon = f.icon or (f.entity and f.entity.valid and f.entity.name)
      row[#row + 1] = {type = "label", caption = {"", icon and ("[img=entity/" .. icon .. "] ") or "",
        {"line-loss-summary.feeder", (f.n or 1) > 1 and {"line-loss-feeders.generators", f.caption or transformer_label(f.entity), f.n}
          or (f.caption or transformer_label(f.entity)), share(f.w)}}}
      flow(row)
    end
  end
  gui_sync.sync(frame.content, items)
end

-- Simulation panel: how the last refresh and topology rebuild went (model,
-- timing, script time, the biggest network and the solver's checks)
local RESIDUAL_WARN = 1e-6
---@param player LuaPlayer
---@param tick GameTick
local function simulation_section(player, tick)
  local frame = panel(player, SIM_PANEL)
  frame.children[1].title.caption = {"line-loss-sim.title"}
  local items = {}
  local RED = {1, 0.3, 0.3}
  local function label(caption, tooltip, bad)
    local spec = {type = "label", caption = caption, tooltip = tooltip, font_color = bad and RED or nil}
    items[#items + 1] = spec
    return spec
  end
  local st = storage.kirchhoff
  local stats = st and st.stats
  if not stats then
    label({"line-loss-sim.waiting"})
    gui_sync.sync(frame.content, items)
    return
  end
  label({"line-loss-sim.refresh", math.floor((tick - stats.start) / 60), stats.ticks}, {"line-loss-sim.refresh-tooltip"},
    stats.ticks > 300)
  local opt = player.mod_settings["line-loss-sim-script-time"]
  local prof = opt and opt.value and kirchhoff_last_profiler and kirchhoff_last_profiler()
  if prof then
    -- a profiler can't go through add{}; assigned afterwards, where the game
    -- formats it, and left out if this version refuses it there too
    local spec = label("", {"line-loss-sim.script-time-tooltip"})
    spec.after = function(l)
      if not pcall(function() l.caption = {"line-loss-sim.script-time", prof} end) then l.visible = false end
    end
  end
  if st.built then
    label({"line-loss-sim.topology", math.floor((tick - st.built) / 60), st.topo_ticks or 0})
  end
  -- networks solved, the biggest, the worst checks
  local worst, bad, fallback, nodes = 0, 0, 0, 0
  local list = {}
  for _, ns in ipairs(stats.nets) do
    nodes = nodes + ns.nodes
    if ns.residual > worst then worst = ns.residual end
    if not ns.converged then bad = bad + 1 end
    if ns.method == "cg" and ns.nodes > 1 then fallback = fallback + 1 end
    list[#list + 1] = ns
  end
  label({"line-loss-sim.networks", #stats.nets, nodes})
  -- the three biggest, each with a Show button (line-loading.lua)
  table.sort(list, function(a, b)
    if a.nodes ~= b.nodes then return a.nodes > b.nodes end
    return a.net < b.net
  end)
  local topo = st.topo
  local shown = (storage.sim_show or {})[player.index]
  if #list > 0 then
    items[#items + 1] = {type = "label", caption = {"line-loss-sim.biggest-title"}, style = "caption_label",
      tooltip = {"line-loss-sim.biggest-tooltip"}}
  end
  for k = 1, math.min(3, #list) do
    local ns = list[k]
    local comp = topo and ns.unit and topo.comp_of[ns.unit]
    local c = comp and topo.comps[comp]
    local poles, terminals = c and c.n or 0, c and c.h or 0
    local row = {}
    if comp then
      row[1] = {type = "button", style = "mini_button_aligned_to_text_vertically",
        caption = shown == ns.unit and {"line-loss-sim.hide"} or {"line-loss-grid.show"},
        tooltip = {"line-loss-sim.show-tooltip"}, tags = {line_loss_sim_show = ns.unit}}
    end
    row[#row + 1] = {type = "label", caption = {"line-loss-sim.top", k, ns.nodes, poles},
      tooltip = {"line-loss-sim.nodes-tooltip", ns.nodes, poles, math.max(0, poles + terminals - ns.nodes), terminals},
      font_color = not ns.converged and RED or nil}
    items[#items + 1] = {type = "flow", direction = "horizontal", vertical_align = "center", children = row}
  end
  label({"line-loss-sim.residual", string.format("%.1e", worst)}, {"line-loss-sim.residual-tooltip"}, worst > RESIDUAL_WARN)
  label({"line-loss-sim.fallback", fallback, bad}, {"line-loss-sim.fallback-tooltip"}, bad > 0)
  gui_sync.sync(frame.content, items)
end

-- Called by the grid diagram's update (every 60 ticks, viewers only)
---@param player_indices uint[]
---@param tick GameTick
function update_loss_summary(player_indices, tick)
  local by_surface = {}
  for _, index in pairs(player_indices) do
    local player = game.get_player(index)
    if player and player.connected then
      local options_open = player.gui.screen["line-loss-feeders"] ~= nil
      if options_open and toolkit_tick(index, "total") then
        local surface = player.surface
        local s = by_surface[surface.index]
        if not s then
          s = summarise(surface, tick)
          by_surface[surface.index] = s
        end
        fill(player, s)
      elseif player.gui.screen[PANEL] then
        player.gui.screen[PANEL].destroy()
      end
      if options_open and toolkit_tick(index, "network") then
        network_section(player, tick)
      elseif player.gui.screen[NET_PANEL] then
        player.gui.screen[NET_PANEL].destroy()
      end
      if options_open and toolkit_tick(index, "sim") then
        simulation_section(player, tick)
      elseif player.gui.screen[SIM_PANEL] then
        player.gui.screen[SIM_PANEL].destroy()
      end
    end
  end
end

