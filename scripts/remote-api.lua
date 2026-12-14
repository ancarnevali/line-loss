-- Read-only remote interface "line-loss" (experimental; used by Line loss recorder,
-- first piece of the standalone API). Check api_version() before relying on a field.
-- Nothing here changes the game except set_profiling, which only wraps Line loss's own
-- on_tick handler in a profiler while asked.

local API_VERSION = 1

-- {["a:b"] = {a, b, w, lost}} per wire (pole unit numbers), from the last solve; nil before it
local function wire_loads() return kirchhoff_wire_loads() end

-- a transformer's losses: downstream, upstream (last segment), delivered and drawn power
local function transformer(unit)
  local parts = storage.transformers[unit]
  if not parts then return nil end
  return {down = 1 - get_line_factor(parts), up = get_upstream_line_loss(unit),
    deliv = parts.p_deliv, draw = parts.p_draw}
end

local function net_of(pole)
  return pole and pole.valid and pole.electric_network_id or nil
end

-- Every transformer Line loss tracks, with its live readings (W):
-- {unit, name, quality, ll, surface, x, y, rating, pin, pout (hidden pole units),
--  net_in, net_out (electric network ids), on, p_out, p_draw, load_loss, no_load,
--  line_burn, share}
local function transformers()
  local list = {}
  for unit, parts in pairs(storage.transformers or {}) do
    local e = parts.transformer
    if e and e.valid then
      local pin, pout = parts.pole_in, parts.pole_out
      list[#list + 1] = {
        unit = unit, name = e.name, quality = e.quality and e.quality.name, ll = parts.ll == true,
        surface = e.surface.index, x = e.position.x, y = e.position.y, rating = parts.rating,
        pin = pin and pin.valid and pin.unit_number or nil, pout = pout and pout.valid and pout.unit_number or nil,
        net_in = net_of(pin), net_out = net_of(pout), on = e.type ~= "power-switch" or e.power_switch_state,
        p_out = parts.p_out, p_draw = parts.p_draw, load_loss = parts.ineff_burn,
        no_load = parts.no_load_burn, line_burn = parts.line_burn, share = parts.ll_share,
      }
    end
  end
  table.sort(list, function(a, b) return a.unit < b.unit end)
  return list
end

-- The cached topology the solve runs on; nil before the first build.
-- {built (tick), poles = {{unit, name, quality, surface, x, y, net (solve net id),
--  cls ("P" pole, "H" transformer terminal)}}, wires = {{a, b}} (pole units, a < b),
--  generators = {{pole, gen_cap = {name = W}, count = {name = n}}}}. Poles and wires come
--  from the same wire graph, so they always match; flows: wire_loads() (last solve).
local function topology()
  local st = storage.kirchhoff
  local topo = st and st.topo
  if not topo then return nil end
  local graph = storage.wire_graph or {}
  local poles = {}
  for unit, net in pairs(topo.net_of) do
    local node = graph[unit]
    local e = node and node.e
    if e and e.valid then
      poles[#poles + 1] = {unit = unit, name = e.name, quality = e.quality and e.quality.name,
        surface = e.surface.index, x = e.position.x, y = e.position.y, net = net, cls = topo.cls[unit]}
    end
  end
  table.sort(poles, function(a, b) return a.unit < b.unit end)
  local wires = {}
  for _, p in ipairs(poles) do
    local adj = graph[p.unit].adj or {}
    for x = 1, #adj, 3 do
      local v = adj[x]
      if v > p.unit and topo.net_of[v] then wires[#wires + 1] = {a = p.unit, b = v} end
    end
  end
  table.sort(wires, function(x, y) if x.a ~= y.a then return x.a < y.a end return x.b < y.b end)
  local generators = {}
  for _, unit in ipairs(topo.gen_units or {}) do
    local ga = topo.gen_at[unit]
    generators[#generators + 1] = {pole = unit, gen_cap = ga.gen_cap, count = ga.count}
  end
  return {built = st.built, poles = poles, wires = wires, generators = generators}
end

-- Per solve net: what its electric network drew and made over the last readings (W).
-- {net, network (electric network id), surface (index), generated, gen_by_name, machines, line, ineff}
local function networks()
  local st = storage.kirchhoff
  local topo = st and st.topo
  if not topo then return {} end
  local graph, list = storage.wire_graph or {}, {}
  for id, net in pairs(topo.nets) do
    local pole
    for _, unit in ipairs(net.nodes) do
      local node = graph[unit]
      if node and node.e and node.e.valid then pole = node.e break end
    end
    if pole then
      local loads = get_network_loads(pole, game.tick)
      list[#list + 1] = {net = id, network = pole.electric_network_id, surface = pole.surface.index, generated = loads.generated,
        gen_by_name = loads.gen_by_name, machines = loads.machines, line = loads.line, ineff = loads.ineff}
    end
  end
  table.sort(list, function(a, b) return a.net < b.net end)
  return list
end

-- Time usage --------------------------------------------------------------------------
-- LuaProfilers are not saved and never touch game state: they only measure.
-- Lease: profiling stays on only while someone reads time_usage(); unread for LEASE
-- ticks (e.g. the recorder was removed mid-recording) it switches itself off. The
-- decision uses ticks in storage, so every machine takes it on the same tick.
local LEASE = 600
local acc, tick_p, last, last_tick
local set_profiling

---@param handler fun(event: EventData)
function line_loss_profiled(handler)
  return function(event)
    if not acc then
      if event.tick % 60 ~= 0 then return handler(event) end   -- whole seconds only
      acc, tick_p = helpers.create_profiler(true), helpers.create_profiler(true)
    end
    tick_p.reset()                            -- zero and start (restart() would keep the old time)
    handler(event)
    tick_p.stop()
    acc.add(tick_p)
    if event.tick % 60 == 59 then             -- one full second summed
      last, last_tick = acc, event.tick
      acc = helpers.create_profiler(true)
      if event.tick - (storage.ll_profiling_read or event.tick) > LEASE then set_profiling(false) end
    end
  end
end

-- Profile Line loss's on_tick (true) or not (false); returns the new state
function set_profiling(on)
  storage.ll_profiling = on and true or nil
  storage.ll_profiling_read = on and game.tick or nil
  acc, last, last_tick = nil, nil, nil
  line_loss_register_tick()
  return storage.ll_profiling == true
end

-- The last full second's on_tick time (a LuaProfiler) and the tick it ended; nil while
-- off or before the first second. Reading it renews the lease.
local function time_usage()
  if storage.ll_profiling then storage.ll_profiling_read = game.tick end
  return last, last_tick
end

-- The last finished refresh: {start, ticks (taken), built (topology tick), nets, nodes}
local function refresh()
  local st = storage.kirchhoff
  if not (st and st.stats and st.topo) then return nil end
  local nets, nodes = 0, 0
  for _, net in pairs(st.topo.nets) do nets, nodes = nets + 1, nodes + #net.nodes end
  return {start = st.stats.start, ticks = st.stats.ticks, built = st.built, nets = nets, nodes = nodes}
end

remote.add_interface("line-loss", {
  api_version = function() return API_VERSION end,
  set_profiling = set_profiling,
  time_usage = time_usage,
  refresh = refresh,
  wire_loads = wire_loads,
  transformer = transformer,
  transformers = transformers,
  topology = topology,
  networks = networks,
})
