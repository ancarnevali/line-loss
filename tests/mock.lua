-- Mock Factorio runtime for Line loss tests (lupa). Entities are strict: any
-- access to an invalid entity raises the engine's error, so mid-stage
-- invalidation bugs show up. Unknown entity fields return nil and are logged in
-- MOCK.unknown (checked by the tests).
MOCK = {unknown = {}, handlers = {}, nth = {}, unit = 0, printed = {}}
local M = MOCK

-- defines: any path is a unique string ("defines.events.on_tick")
local function auto(path)
  return setmetatable({}, {__index = function(t, k)
    local v = path .. "." .. tostring(k)
    if k == "entity_status" or k == "events" or k == "wire_connector_id" or k == "wire_origin"
        or k == "gui_type" or k == "controllers" or k == "target_type" or k == "alert_type"
        or k == "relative_gui_type" or k == "relative_gui_position" or k == "flow_precision_index"
        or k == "circuit_condition_comparator" or k == "wire_type" then
      v = auto(v)
    end
    rawset(t, k, v)
    return v
  end})
end
defines = auto("defines")

-- Prototypes --------------------------------------------------------------------
local P = {}
M.proto = P
local function proto(name, type, extra)
  local p = {name = name, type = type, localised_name = name, supply_area_distance = 0, max_wire_distance = 0}
  for k, v in pairs(extra or {}) do p[k] = v end
  p.get_supply_area_distance = function() return p.supply_area_distance end
  p.get_max_wire_distance = function() return p.max_wire_distance end
  if p.max_power_output then p.get_max_power_output = function() return p.max_power_output end end
  P[name] = p
  return p
end
proto("small-electric-pole", "electric-pole", {supply_area_distance = 2.5, max_wire_distance = 7.5})
proto("medium-electric-pole", "electric-pole", {supply_area_distance = 3.5, max_wire_distance = 9})
proto("big-electric-pole", "electric-pole", {supply_area_distance = 2, max_wire_distance = 30})
proto("substation", "electric-pole", {supply_area_distance = 9, max_wire_distance = 18})
proto("po-hidden-electric-pole-in", "electric-pole", {supply_area_distance = 0.5})
proto("po-hidden-electric-pole-out", "electric-pole", {supply_area_distance = 0.5})
proto("po-hidden-electric-pole-alt", "electric-pole", {supply_area_distance = 0.5})
proto("po-transformer", "power-switch")
proto("line-loss-transformer", "power-switch")
proto("line-loss-power-transformer", "power-switch")
proto("line-loss-grid-transformer", "power-switch")
proto("big-electric-pole", "electric-pole", {supply_area_distance = 2, max_wire_distance = 30})
proto("line-loss-compact-substation", "electric-pole", {supply_area_distance = 3.5, max_wire_distance = 18})
proto("steam-engine", "generator", {max_power_output = 900000 / 60})
proto("line-loss-big-transmission-pole", "electric-pole", {supply_area_distance = 0, max_wire_distance = 30})
proto("po-huge-electric-pole", "electric-pole", {supply_area_distance = 0, max_wire_distance = 64})
proto("ll-tips-tap", "electric-pole", {supply_area_distance = 3, max_wire_distance = 64})
proto("ll-tips-source", "electric-energy-interface", {electric_energy_source_prototype = {usage_priority = "secondary-output"}})
proto("ll-tips-solar", "electric-energy-interface", {electric_energy_source_prototype = {usage_priority = "primary-output"}})
proto("ll-tips-load", "electric-energy-interface")
proto("solar-panel", "solar-panel")
proto("accumulator", "accumulator", {electric_energy_source_prototype = {output_flow_limit = 300000 / 60, input_flow_limit = 300000 / 60}})   -- vanilla 300 kW both ways
proto("assembling-machine-2", "assembling-machine")
proto("lab", "lab")
for _, n in pairs({"po-transformer-interface-hidden-in", "po-transformer-interface-hidden-out",
    "line-loss-transformer-interface-hidden-in", "line-loss-transformer-interface-hidden-out"}) do
  proto(n, "electric-energy-interface")
end

prototypes = setmetatable({
  entity = setmetatable({}, {__index = function(_, k) return P[k] or M.extra_proto and M.extra_proto(k) end}),
  item = setmetatable({}, {__index = function(_, k) if P[k] then return {name = k} end end}),
  quality = {normal = {name = "normal", level = 0, default_multiplier = 1}},
  mod_data = {},
  get_entity_filtered = function(filters)
    local out = {}
    for name, p in pairs(P) do
      for _, f in pairs(filters) do if f.filter == "type" and f.type == p.type then out[name] = p end end
    end
    return out
  end,
}, {})

-- Wires ----------------------------------------------------------------------------
local function new_connector(owner, id)
  local c = {owner = owner, wire_connector_id = id, links = {}}
  local api = {}
  c.api = api
  local function other_c(target) return target._c end
  setmetatable(api, {__index = function(_, k)
    if k == "_c" then return c end
    if k == "owner" then return owner end
    if k == "wire_connector_id" then return id end
    if k == "valid" then return owner.valid end
    if k == "connection_count" then local n = 0 for _ in pairs(c.links) do n = n + 1 end return n end
    if k == "connections" then
      local list = {}
      for o, origin in pairs(c.links) do list[#list + 1] = {target = o.api, origin = origin} end
      table.sort(list, function(a, b) return a.target.owner.unit_number < b.target.owner.unit_number end)
      return list
    end
    if k == "real_connections" then return api.connections end
    local f = ({
      connect_to = function(target, _, origin)
        local o = other_c(target)
        if c.links[o] then return false end
        c.links[o] = origin or defines.wire_origin.player
        o.links[c] = origin or defines.wire_origin.player
        M.dirty = true
        return true
      end,
      disconnect_from = function(target)
        local o = other_c(target)
        if not c.links[o] then return false end
        c.links[o], o.links[c] = nil, nil
        M.dirty = true
        return true
      end,
      disconnect_all = function()
        for o in pairs(c.links) do o.links[c] = nil end
        c.links = {}
        M.dirty = true
      end,
      is_connected_to = function(target) return c.links[other_c(target)] ~= nil end,
    })[k]
    if f then return function(a, ...) if a == api then return f(...) end return f(a, ...) end end
    M.unknown["LuaWireConnector." .. k] = true
  end})
  return c
end

-- Entities ---------------------------------------------------------------------------
M.entities = {}      -- unit -> proxy
local getters = {}
local methods = {}

local function make(surface, spec)
  local p = P[spec.name]
  if not p and (spec.name:find("^line%-loss%-") or spec.name:find("^po%-")) then
    p = proto(spec.name, spec.name:find("signals") and "constant-combinator" or "electric-energy-interface")
  end
  if not p then error("mock: no prototype " .. tostring(spec.name)) end
  M.unit = M.unit + 1
  local d = {
    valid = true, name = spec.name, type = p.type, prototype = p, surface = surface,
    position = {x = spec.position.x or spec.position[1], y = spec.position.y or spec.position[2]},
    force = (type(spec.force) == "table" and spec.force) or game.forces[spec.force or "player"], quality = prototypes.quality.normal, unit_number = M.unit,
    connectors = {}, energy = 0, electric_buffer_size = spec.buffer or 0,
    power_switch_state = true, status = defines.entity_status.working,
    localised_name = spec.name, electric_output_flow_limit = 0, electric_input_flow_limit = 0,
    power_production = 0, power_usage = 0,
  }
  local proxy = {}
  d.proxy = proxy
  setmetatable(proxy, {
    __index = function(_, k)
      if k == "valid" then return d.valid end
      if k == "_d" then return d end
      if not d.valid then error("LuaEntity API call when LuaEntity was invalid.") end
      if k == "object_name" then return "LuaEntity" end
      local g = getters[k]
      if g then return g(d) end
      local m = methods[k]
      if m then return function(a, ...) if a == proxy then return m(d, ...) end return m(d, a, ...) end end
      local v = d[k]
      if v == nil and k ~= "unit_number" then M.unknown["LuaEntity." .. k] = true end
      return v
    end,
    __newindex = function(_, k, v)
      if not d.valid then error("LuaEntity API call when LuaEntity was invalid.") end
      d[k] = v
      if k == "power_switch_state" then M.dirty = true end
    end,
    __eq = function(a, b) return rawequal(a, b) end,
  })
  M.entities[d.unit_number] = proxy
  surface._d.list[#surface._d.list + 1] = proxy
  M.dirty = true
  return proxy
end
M.make = make

getters.electric_network_id = function(d)
  if M.dirty then M.networks() end
  return d.net
end
getters.electric_network_statistics = function(d) return M.stats(d) end
getters.surface_index = function(d) return d.surface.index end
getters.ghost_name = function() return nil end
getters.is_connected_to_electric_network = function(d) if M.dirty then M.networks() end return d.net ~= nil end

function methods.get_wire_connector(d, id, create)
  local c = d.connectors[id]
  if not c and create then c = new_connector(d.proxy, id); d.connectors[id] = c end
  return c and c.api
end
function methods.get_wire_connectors(d, create)
  local out = {}
  for id, c in pairs(d.connectors) do out[id] = c.api end
  return out
end
function methods.destroy(d, opts)
  if not d.valid then return false end
  if opts and opts.raise_destroy then M.raise(defines.events.script_raised_destroy, {entity = d.proxy}) end
  for _, c in pairs(d.connectors) do c.api.disconnect_all() end
  d.valid = false
  M.entities[d.unit_number] = nil
  local list = d.surface._d.list
  for i = #list, 1, -1 do if rawequal(list[i], d.proxy) then table.remove(list, i) end end
  M.dirty = true
  if d.registered then M.destroyed_queue[#M.destroyed_queue + 1] = d.unit_number end
  return true
end
function methods.get_control_behavior(d) return d.cb end
function methods.get_or_create_control_behavior(d)
  if not d.cb then
    local sections = {}
    d.cb = {
      circuit_enable_disable = false, circuit_condition = nil,
      connect_to_logistic_network = false, logistic_condition = nil,
      get_section = function(i) return sections[i] end,
      add_section = function()
        local s = {slots = {}}
        s.set_slot = function(i, v) s.slots[i] = v end
        s.clear_slot = function(i) s.slots[i] = nil end
        sections[#sections + 1] = s
        return s
      end,
    }
  end
  return d.cb
end
function methods.get_output_flow_limit(d) return d.electric_output_flow_limit end
function methods.get_input_flow_limit(d) return d.electric_input_flow_limit end
function methods.revive(d) return nil end

-- Electric networks: union-find over copper wires (power switches join left and right
-- while on); other entities take the network of a pole whose supply area covers them.
local COPPER = {[defines.wire_connector_id.pole_copper] = true,
  [defines.wire_connector_id.power_switch_left_copper] = true,
  [defines.wire_connector_id.power_switch_right_copper] = true}
function M.networks()
  M.dirty = false
  local parent = {}
  local function find(x) while parent[x] ~= x do parent[x] = parent[parent[x]]; x = parent[x] end return x end
  local function union(a, b) a, b = find(a), find(b); if a ~= b then parent[math.max(a, b)] = math.min(a, b) end end
  local nodes = {}
  for unit, e in pairs(M.entities) do
    local d = e._d
    d.net = nil
    for id, c in pairs(d.connectors) do
      if COPPER[id] then
        local key = unit * 10 + (id == defines.wire_connector_id.power_switch_right_copper and 2 or 1)
        parent[key] = parent[key] or key
        nodes[c] = key
      end
    end
  end
  for c, key in pairs(nodes) do
    for o in pairs(c.links) do if nodes[o] then union(key, nodes[o]) end end
  end
  for unit, e in pairs(M.entities) do
    local d = e._d
    if d.type == "power-switch" and d.power_switch_state then
      local l, r = d.connectors[defines.wire_connector_id.power_switch_left_copper], d.connectors[defines.wire_connector_id.power_switch_right_copper]
      if l and r then union(nodes[l], nodes[r]) end
    end
  end
  -- network ids: poles (incl. hidden) by their copper node
  for unit, e in pairs(M.entities) do
    local d = e._d
    local c = d.connectors[defines.wire_connector_id.pole_copper]
    if d.type == "electric-pole" then
      local key = c and nodes[c] or (unit * 10 + 1)
      parent[key] = parent[key] or key
      d.net = find(key)
    end
  end
  for _, e in pairs(M.entities) do
    local d = e._d
    if d.type ~= "electric-pole" and d.type ~= "power-switch" then
      for _, pe in pairs(d.surface._d.list) do
        local pd = pe._d
        if pd.type == "electric-pole" and pd.valid then
          local r = pd.prototype.supply_area_distance
          if math.abs(pd.position.x - d.position.x) <= r and math.abs(pd.position.y - d.position.y) <= r then
            d.net = pd.net
            break
          end
        end
      end
    end
  end
end

-- Statistics: MOCK.flows[net][name] = {output = W, input = W} (per tick values x60)
M.flows = {}
function M.stats(d)
  local net = getters.electric_network_id(d)
  local f = M.flows[net] or {}
  local inq, outq = {normal = {}}, {normal = {}}
  for name, e in pairs(f) do
    if (e.input or 0) > 0 then inq.normal[name] = 1 end
    if (e.output or 0) > 0 then outq.normal[name] = 1 end
  end
  return {
    get_flow_count = function(t)
      local name = type(t.name) == "table" and t.name.name or t.name
      local e = f[name]
      local v = e and (t.category == "output" and e.output or e.input) or 0
      return v / 60
    end,
    input_quality_counts = inq, output_quality_counts = outq,
  }
end

-- Surfaces ------------------------------------------------------------------------------
local by_index = {}
local surfaces = setmetatable({}, {__index = function(_, k) return by_index[k] end})
local function surface(name)
  local d = {list = {}, name = name}
  local s = {}
  d.index = #by_index + 1
  setmetatable(s, {__index = function(_, k)
    if k == "_d" then return d end
    if k == "name" then return name end
    if k == "index" then return d.index end
    if k == "valid" then return true end
    if k == "localised_name" then return name end
    if k == "planet" then return nil end
    if k == "is_chunk_generated" then return function() return true end end
    if k == "map_gen_settings" then return {width = 64, height = 64} end
    if k == "request_to_generate_chunks" or k == "force_generate_chunk_requests" then return function() end end
    if k == "set_tiles" then return function(t) M.tiles = (M.tiles or 0) + #t end end
    if k == "create_entity" then
      return function(spec)
        if spec == s then error("use .") end
        local e = make(s, spec)
        if spec.raise_built then M.raise(defines.events.script_raised_built, {entity = e}) end
        if M.on_create then M.on_create(e, spec) end
        return e
      end
    end
    if k == "find_entities_filtered" then
      return function(f)
        local out = {}
        local names, types
        if f.name then names = {} for _, n in pairs(type(f.name) == "table" and f.name or {f.name}) do names[n] = true end end
        if f.type then types = {} for _, n in pairs(type(f.type) == "table" and f.type or {f.type}) do types[n] = true end end
        if f.ghost_name then return out end
        for _, e in ipairs(d.list) do
          local ed = e._d
          local ok = ed.valid and (not names or names[ed.name]) and (not types or types[ed.type])
          if ok and f.area then
            local a = f.area
            local lt, rb = a[1] or a.left_top, a[2] or a.right_bottom
            local x1, y1 = lt.x or lt[1], lt.y or lt[2]
            local x2, y2 = rb.x or rb[1], rb.y or rb[2]
            ok = ed.position.x >= x1 and ed.position.x <= x2 and ed.position.y >= y1 and ed.position.y <= y2
          end
          if ok and f.position then
            local px, py = f.position.x or f.position[1], f.position.y or f.position[2]
            local r = f.radius or 0.5
            ok = (ed.position.x - px) ^ 2 + (ed.position.y - py) ^ 2 <= r * r
          end
          if ok then
            out[#out + 1] = e
            if f.limit and #out >= f.limit then break end
          end
        end
        return out
      end
    end
    M.unknown["LuaSurface." .. k] = true
  end})
  surfaces[name] = s
  by_index[d.index] = s
  return s
end
M.surface = surface

-- Script, game, rendering, settings ------------------------------------------------------
M.destroyed_queue = {}
local on_init, on_config
script = {
  active_mods = {base = "2.1.0", PowerOverload = "2.4.1", ["line-loss"] = "0.4.5"},
  on_event = function(id, f)
    if type(id) == "table" then for _, i in pairs(id) do M.handlers[i] = f end else M.handlers[id] = f end
  end,
  on_nth_tick = function(n, f) M.nth[n] = f end,
  on_init = function(f) on_init = f end,
  on_load = function(f) M.on_load = f end,
  on_configuration_changed = function(f) on_config = f end,
  register_on_object_destroyed = function(e) e._d.registered = true; return e.unit_number, e.unit_number, defines.target_type.entity end,
  raise_event = function() end,
}
function M.raise(id, ev)
  local h = M.handlers[id]
  ev.name = id
  ev.tick = game.tick
  if h then h(ev) end
end

storage = {}
local players = {}
game = {
  tick = 0,
  surfaces = surfaces,
  players = players,
  connected_players = {},
  forces = {player = {name = "player", recipes = {}, technologies = {}}},
  backer_names = {"Alice", "Bob"},
  get_surface = function(k) return surfaces[k] or by_index[k] end,
  get_player = function(i) return players[i] end,
  get_entity_by_unit_number = function(u) return M.entities[u] end,
  simulation = {},
  print = function(m) M.printed[#M.printed + 1] = m end,
}
helpers = {
  -- LuaProfiler with the engine's semantics on a fake clock (M.clock, 1 per tick):
  -- reset() zeroes and starts, restart() starts again without zeroing, stop() stops,
  -- add(other) adds a stopped profiler's time. p.ms() reads it (tests only).
  create_profiler = function(stopped)
    M.profilers = (M.profilers or 0) + 1
    local p = {adds = 0, total = 0, since = (not stopped) and (M.clock or 0) or nil}
    local function now() return p.total + (p.since and (M.clock or 0) - p.since or 0) end
    p.ms = now
    p.stop = function() p.total, p.since = now(), nil end
    p.reset = function() p.total, p.since = 0, M.clock or 0 end
    p.restart = function() if not p.since then p.since = M.clock or 0 end end
    p.add = function(other) p.adds = p.adds + 1; p.total = p.total + other.ms() end
    return p
  end,
  is_valid_sound_path = function() return false end,
}
local robjs, rid = {}, 0
local function robj(kind, spec)
  rid = rid + 1
  local o = {id = rid, valid = true, kind = kind, spec = spec, visible = true, order = rid}
  o.destroy = function() o.valid = false; robjs[o.id] = nil end
  o.bring_to_front = function() M.rorder = (M.rorder or 1e6) + 1; o.order = M.rorder end
  for k, v in pairs(spec or {}) do if o[k] == nil then o[k] = v end end
  robjs[rid] = o
  return o
end
M.robjs = robjs
rendering = {
  get_object_by_id = function(id) return robjs[id] end,
  get_all_objects = function() local l = {} for _, o in pairs(robjs) do l[#l + 1] = o end return l end,
  clear = function() for k in pairs(robjs) do robjs[k] = nil end end,
}
for _, k in pairs({"draw_line", "draw_text", "draw_circle", "draw_polygon", "draw_sprite", "draw_rectangle"}) do
  rendering[k] = function(spec) return robj(k, spec) end
end
M.remote = {}
remote = {add_interface = function(name, f) M.remote[name] = f end, call = function(i, f, ...) return M.remote[i][f](...) end, interfaces = {}}
commands = {add_command = function(name, _, f) M.commands = M.commands or {}; M.commands[name] = f end}
log = function() end
localised_print = function() end
serpent = {line = function(x) return tostring(x) end, block = function(x) return tostring(x) end}

-- settings: filled by the runner from the settings stage (defaults)
settings = {startup = {}, global = {}, player = {}}
function M.set_global(name, value)
  settings.global[name] = {value = value}
end

-- Players: permissive (GUI calls return further permissive objects)
local function loose(name)
  return setmetatable({}, {__index = function(t, k)
    local v = loose(name .. "." .. k)
    rawset(t, k, v)
    return v
  end, __call = function() return loose(name .. "()") end})
end
function M.player(index)
  local toggled = {}
  local p = loose("player")
  rawset(p, "index", index); rawset(p, "connected", true); rawset(p, "admin", true)
  rawset(p, "valid", true); rawset(p, "name", "p" .. index); rawset(p, "selected", false)
  rawset(p, "toggled", toggled)
  rawset(p, "is_shortcut_toggled", function(name) return toggled[name] == true end)
  rawset(p, "set_shortcut_toggled", function(name, v) toggled[name] = v end)
  rawset(p, "print", function() end)
  rawset(p, "opened", nil)
  players[index] = p
  game.connected_players[#game.connected_players + 1] = p
  return p
end

-- Test helpers -------------------------------------------------------------------------
function M.init() on_init() end
function M.config_changed() on_config({mod_changes = {}}) end
function M.tick(n)
  for _ = 1, n or 1 do
    game.tick = game.tick + 1
    -- engine: hidden EEIs move energy (tests can override)
    if M.engine then M.engine() end
    -- object destroyed events fire next tick
    local q = M.destroyed_queue
    M.destroyed_queue = {}
    for _, u in ipairs(q) do
      M.raise(defines.events.on_object_destroyed, {type = defines.target_type.entity, useful_id = u, registration_number = u})
    end
    M.raise(defines.events.on_tick, {})
    for n2, f in pairs(M.nth) do if game.tick % n2 == 0 then f({tick = game.tick}) end end
  end
end
-- build like a player (fires on_built_entity), wiring a pole to the given poles
function M.build(s, name, x, y, wires)
  local e = make(s, {name = name, position = {x = x, y = y}})
  if M.on_create then M.on_create(e, {name = name}) end
  for _, other in pairs(wires or {}) do
    e.get_wire_connector(defines.wire_connector_id.pole_copper, true)
      .connect_to(other.get_wire_connector(defines.wire_connector_id.pole_copper, true), false)
  end
  M.raise(defines.events.on_built_entity, {entity = e})
  return e
end
function M.mine(e)
  M.raise(defines.events.on_pre_player_mined_item, {entity = e})
  e.destroy()
end
-- remove without any event (like an entity killed by a script, or a check of invalidation)
function M.kill(e) e.destroy() end
