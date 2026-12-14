-- The wire graph: every pole of every network worth solving (one with a
-- transformer on it, or producers of its own), with its wires, cached in
-- storage.wire_graph. Each network is flooded from one of its poles when
-- something on it changes: a pole or a generator built or removed, a
-- transformer added, a network merged or split. A slow sweep compares cached
-- poles with the game, for changes no event reports. topology.lua builds the
-- solver networks from this cache.
--
-- Wire cost (resistance-weighted length): the wire's length times the mean
-- resistance of its two poles, r = sqrt(P_big / P_pole), with the pole's
-- quality-adjusted rating (P_big: the normal-quality big pole); a transmission
-- pole wired straight to a distribution pole costs the mixed-wire multiplier
-- on top. Transmission: no supply area at its quality, or rated like a big
-- pole or more (normal quality); a fuse takes its pole's class.
--
-- UPS: a flood visits at most FLOOD_PER_TICK poles per tick; the sweep checks
-- SWEEP_POLES_PER_TICK cached poles per tick while nothing is flooding.
-- Multiplayer: everything that decides what happens is in storage, and every
-- order that matters is sorted.

local FLOOD_PER_TICK = 200       -- poles visited per tick
local SWEEP_POLES_PER_TICK = 20  -- wire-graph check: wire counts (3 reads per pole)
local SWEEP_FULL_PER_TICK = 1    -- wire-graph check: every wire's far end
local HIDDEN_PREFIX = "po-hidden-"

-- Resistance per tile, relative to the big electric pole (= 1), from Power
-- Overload's pole ratings (ratings.lua). Unrated poles count as 1. Derived
-- only from startup settings and the active mods, so every client computes
-- the same values and the cache needs no saving.
local resistance_lookup

-- Per prototype name: {hidden, pole, r} = Power Overload's hidden entity,
-- an electric pole, resistance per tile. Read once per prototype, so a search
-- reads only the name of each pole it meets. Derived from prototypes and
-- startup settings only, like the resistance: no saving needed.
local prototype_info = {}
---@param name string
local function info_of(name)
  local info = prototype_info[name]
  if not info then
    if not resistance_lookup then
      resistance_lookup = ratings.make_resistance_lookup(shared, settings.startup, script.active_mods,
        storage.settings and storage.settings.tight)
    end
    local prototype = prototypes.entity[name]
    local r = resistance_lookup(name)
    info = {
      hidden = string.sub(name, 1, #HIDDEN_PREFIX) == HIDDEN_PREFIX,
      pole = prototype ~= nil and prototype.type == "electric-pole",
      r = r or 1,                      -- normal quality
      rated = r ~= nil,
      -- rated like a big pole or more (substations distribute, whatever their rating)
      big = r ~= nil and r <= 1 + 1e-9 and not string.find(name, "substation", 1, true),
      fuse_of = (ratings.fuse_to_pole or {})[name],
    }
    prototype_info[name] = info
  end
  return info
end

-- Supply area distance of a prototype at a quality, cached
local supply_cache = {}
---@param name string
---@param quality LuaQualityPrototype?
---@param prototype LuaEntityPrototype?  (the entity's, when at hand)
local function supply_of(name, quality, prototype)
  local key = name .. "/" .. (quality and quality.name or "normal")
  local v = supply_cache[key]
  if v then return v end
  prototype = prototype or prototypes.entity[name]
  local ok
  ok, v = pcall(function() return prototype.get_supply_area_distance(quality) end)
  if not (ok and type(v) == "number") then
    ok, v = pcall(function() return prototype.supply_area_distance end)
    if not (ok and type(v) == "number") then v = 2.5 end
  end
  supply_cache[key] = v
  return v
end

-- Power Overload's quality multiplier for ratings (prototypes/poles.lua)
local function quality_multiplier(quality)
  if not quality then return 1 end
  return quality.default_multiplier or (1 + 0.3 * (quality.level or 0))
end

-- Per (prototype, quality): {r, class}. r from the quality-adjusted rating
-- (unrated poles 1); class "transmission"/"distribution" (nil: hidden or not
-- a pole). Derived from prototypes and startup settings only: no saving needed.
local pole_cache = {}
---@param name string
---@param quality LuaQualityPrototype?
---@param prototype LuaEntityPrototype?
local function pole_info(name, quality, prototype)
  local key = name .. "/" .. (quality and quality.name or "normal")
  local pi = pole_cache[key]
  if pi then return pi end
  local info = info_of(name)
  pi = {r = info.rated and info.r / math.sqrt(quality_multiplier(quality)) or info.r}
  if info.pole and not info.hidden then
    local base = info.fuse_of or name     -- a fuse is the same line as its pole
    local base_info = info_of(base)
    pi.class = (base_info.big or supply_of(base, quality, not info.fuse_of and prototype or nil) <= 0)
      and "transmission" or "distribution"
  end
  pole_cache[key] = pi
  return pi
end

-- A wire straight from a transmission pole to a distribution pole (medium,
-- small, substation), not through a transformer: its resistance is multiplied
-- by the "mixed wires" setting
---@param a LuaEntity
---@param b LuaEntity
---@return boolean
function line_loss_mixed_wire(a, b)
  local ca, cb = pole_info(a.name, a.quality, a.prototype).class, pole_info(b.name, b.quality, b.prototype).class
  return ca ~= nil and cb ~= nil and ca ~= cb
end

function reset_line_loss_cache()
  resistance_lookup = nil
  prototype_info, pole_cache, supply_cache = {}, {}, {}
end

local GENERATOR_TYPES
local function generator_types(surface)
  if GENERATOR_TYPES then return GENERATOR_TYPES end
  -- lightning-attractor: Fulgora's lightning rods and collectors
  -- electric-energy-interface: modded generators (e.g. wind turbines), only
  -- those whose energy source is an output (is_producer below)
  local candidates = {"generator", "solar-panel", "burner-generator", "fusion-generator", "lightning-attractor",
    "electric-energy-interface"}
  -- Drop types this game version does not know (the filter would error)
  local wanted = {}
  for _, t in ipairs(candidates) do
    if pcall(surface.find_entities_filtered, {type = t, limit = 1}) then wanted[#wanted + 1] = t end
  end
  GENERATOR_TYPES = wanted
  return GENERATOR_TYPES
end

-- An entity that counts as a generator: any generator type, or an
-- electric-energy-interface whose energy source is an output. Power
-- Overload's transformer interfaces (already transformer terminals) and Line
-- loss's own consumers are not.
local OUTPUT_PRIORITY = {["primary-output"] = true, ["secondary-output"] = true}
local producer_cache = {}
local function is_producer(entity)
  if entity.type ~= "electric-energy-interface" then return true end
  local name = entity.name
  local v = producer_cache[name]
  if v == nil then
    v = false
    if not (string.find(name, "^po%-") or string.find(name, "^line%-loss%-")) then
      local ok, priority = pcall(function() return entity.prototype.electric_energy_source_prototype.usage_priority end)
      v = ok and OUTPUT_PRIORITY[priority] == true
    end
    producer_cache[name] = v
  end
  return v
end

local rated_cache = {}
---@param entity LuaEntity
---@return number  rated output (W)
local function rated_output(entity)
  local quality = entity.quality
  local key = entity.name .. "/" .. (quality and quality.name or "normal")
  local v = rated_cache[key]
  if v then return v end
  local prototype = entity.prototype
  v = 1
  for _, getter in ipairs({"get_max_power_output", "get_max_energy_production"}) do
    local ok, result = pcall(function() return prototype[getter](quality) end)
    if ok and type(result) == "number" and result > 0 then
      v = result * 60   -- joules per tick -> watts
      break
    end
  end
  if v == 1 and (entity.type == "lightning-attractor" or entity.type == "electric-energy-interface") then
    -- what it can send out of its buffer
    local ok, result = pcall(function() return prototype.electric_energy_source_prototype.output_flow_limit end)
    if ok and type(result) == "number" and result > 0 then v = result * 60 end
  end
  rated_cache[key] = v
  return v
end

-- Generators plus accumulators (topology sources; accumulators charge and
-- discharge, see solve.lua)
local SOURCE_TYPES
local function source_types(surface)
  if SOURCE_TYPES then return SOURCE_TYPES end
  local types = {}
  for _, t in ipairs(generator_types(surface)) do types[#types + 1] = t end
  types[#types + 1] = "accumulator"
  SOURCE_TYPES = types
  return SOURCE_TYPES
end

local acc_cache = {}
-- Rated discharge and charge of an accumulator (W)
---@param entity LuaEntity
---@return number, number
local function accumulator_rates(entity)
  local quality = entity.quality
  local key = entity.name .. "/" .. (quality and quality.name or "normal")
  local v = acc_cache[key]
  if v then return v[1], v[2] end
  local out, inp = 0, 0
  local ok_o, o = pcall(function() return entity.electric_output_flow_limit end)
  local ok_i, i = pcall(function() return entity.electric_input_flow_limit end)
  if ok_o and type(o) == "number" then out = o end
  if ok_i and type(i) == "number" then inp = i end
  if out <= 0 or inp <= 0 then
    local source = entity.prototype.electric_energy_source_prototype
    if source then
      if out <= 0 then
        local ok, r = pcall(function() return source.get_output_flow_limit(quality) end)
        if not (ok and type(r) == "number") then ok, r = pcall(function() return source.output_flow_limit end) end
        if ok and type(r) == "number" then out = r end
      end
      if inp <= 0 then
        local ok, r = pcall(function() return source.get_input_flow_limit(quality) end)
        if not (ok and type(r) == "number") then ok, r = pcall(function() return source.input_flow_limit end) end
        if ok and type(r) == "number" then inp = r end
      end
    end
  end
  v = {out * 60, inp * 60}   -- joules per tick -> watts
  acc_cache[key] = v
  return v[1], v[2]
end

-- Supply area distance of a pole (prototype and quality, cached)
---@param pole LuaEntity
---@param name string?  the pole's prototype name, when the caller has it
local function supply_distance(pole, name)
  return supply_of(name or pole.name, pole.quality, pole.prototype)
end

-- Wire graph -------------------------------------------------------------------
-- storage.wire_graph[pole unit] = {e = pole, n = name, h = hidden, reach =
-- supply area distance, adj = {unit, entity, cost, ...} (pole neighbours, wire
-- cost = length x mean resistance), ids = unit numbers of every wire owner, in
-- the game's order}. Built the first time a flood meets the pole, so later
-- passes read one value per pole (valid) instead of its wires. Kept in step
-- by the build/removal events (a pole and its neighbours are dropped) and by
-- the sweep. The sweep compares each pole's number of wires with the game (a
-- wire added or removed changes it at both ends); a slower second pass
-- compares every wire's far end, for swaps that keep the counts.

---@param pole LuaEntity
local function build_node(pole)
  local name = pole.name
  local info = info_of(name)
  local adj, ids = {}, {}
  local node = {e = pole, n = name, h = info.hidden, reach = info.hidden and 0 or supply_distance(pole, name), adj = adj, ids = ids}
  local connector = pole.get_wire_connector(defines.wire_connector_id.pole_copper, false)
  if connector then
    local r1 = pole_info(name, pole.quality, pole.prototype).r
    local p1 = pole.position
    for _, connection in pairs(connector.connections) do
      local other = connection.target.owner
      local other_unit = other.unit_number
      ids[#ids + 1] = other_unit or 0
      local other_info = info_of(other.name)
      if other_info.pole and other_unit then
        local p2 = other.position
        local dx, dy = p2.x - p1.x, p2.y - p1.y
        local n = #adj
        adj[n + 1] = other_unit
        adj[n + 2] = other
        local cost = 0
        -- a wire to another surface (e.g. into a Factorissimo building) has no length:
        -- free (topology floors it at its minimum cost, so the solve stays finite)
        if other.surface == pole.surface then
          cost = math.sqrt(dx * dx + dy * dy) * 0.5 * (r1 + pole_info(other.name, other.quality, other.prototype).r)
          if line_loss_mixed_wire(pole, other) then cost = cost * (storage.settings.mixed or 1) end
        end
        adj[n + 3] = cost
      end
    end
  end
  return node
end

---@param pole LuaEntity  valid
---@param unit_number UnitNumber
local function node_of(pole, unit_number)
  local graph = storage.wire_graph
  local node = graph[unit_number]
  if not node then
    node = build_node(pole)
    graph[unit_number] = node
    storage.wire_graph_rev = (storage.wire_graph_rev or 0) + 1
  end
  return node
end

-- LuaWireConnector.connection_count, when this game version has it
local has_connection_count
local function connection_count(connector)
  if has_connection_count == nil then
    has_connection_count = pcall(function() return connector.connection_count end)
  end
  if has_connection_count then return connector.connection_count end
  return #connector.connections
end

-- Does the cached wire list still match the game? Quick: the number of wires
local function node_matches(node, pole, full)
  local connector = pole.get_wire_connector(defines.wire_connector_id.pole_copper, false)
  local ids = node.ids
  if not connector then return #ids == 0 end
  if not full then return connection_count(connector) == #ids end
  local connections = connector.connections
  if #connections ~= #ids then return false end
  for x = 1, #connections do
    if (connections[x].target.owner.unit_number or 0) ~= ids[x] then return false end
  end
  return true
end

-- A pole was built or is about to be removed: drop it and its neighbours
---@param pole LuaEntity
function wire_graph_pole_changed(pole)
  local graph = storage.wire_graph
  if not graph then return end
  local unit_number = pole.unit_number
  if unit_number then graph[unit_number] = nil end
  storage.wire_graph_rev = (storage.wire_graph_rev or 0) + 1
  local connector = pole.get_wire_connector(defines.wire_connector_id.pole_copper, false)
  if connector then
    for _, connection in pairs(connector.connections) do
      local other_unit = connection.target.owner.unit_number
      if other_unit then graph[other_unit] = nil end
    end
  end
end

-- Drops the cached neighbours in a wire list, so they are rebuilt too
local function drop_neighbours(graph, adj)
  for x = 1, #adj, 3 do graph[adj[x]] = nil end
  storage.wire_graph_rev = (storage.wire_graph_rev or 0) + 1
end

-- Checks up to `budget` cached poles against the game; a pole whose wires
-- changed is rebuilt, its old and new neighbours dropped, and its network
-- flooded again
local function sweep_wire_graph(budget)
  local graph = storage.wire_graph
  local list, pos = storage.wire_sweep_list, storage.wire_sweep_pos or 1
  if not list or pos > #list then
    list = {}
    for unit_number in pairs(graph) do list[#list + 1] = unit_number end
    table.sort(list)
    storage.wire_sweep_list, pos = list, 1
  end
  local n = #list
  -- Full checks walk the same list with their own cursor
  local full_pos = storage.wire_full_pos or 1
  local full_budget = SWEEP_FULL_PER_TICK
  while (budget > 0 and pos <= n) or (full_budget > 0 and n > 0) do
    local full = false
    local unit_number
    if full_budget > 0 and n > 0 then
      if full_pos > n then full_pos = 1 end
      unit_number = list[full_pos]
      full_pos = full_pos + 1
      full_budget = full_budget - 1
      full = true
    else
      unit_number = list[pos]
      pos = pos + 1
    end
    local node = graph[unit_number]
    if node then
      if not full then budget = budget - 1 end
      local pole = node.e
      if not pole.valid then
        -- Gone without an event
        graph[unit_number] = nil
        drop_neighbours(graph, node.adj)
      elseif not node_matches(node, pole, full) then
        local new = build_node(pole)
        drop_neighbours(graph, node.adj)
        drop_neighbours(graph, new.adj)
        graph[unit_number] = new
        wire_graph_mark(pole)
      end
    end
  end
  storage.wire_sweep_pos = pos
  storage.wire_full_pos = full_pos
end

-- Network floods ---------------------------------------------------------------
-- storage.flood_seeds = {[pole unit] = pole}: poles whose network changed,
--   resolved once per tick into networks to flood
-- storage.flood_queue = {{net, pole}, ...}, storage.flood_queued = {[net] = true}
-- storage.flood = the flood in progress: {stack = {pole, ...}, seen = {[unit] = true}}

-- Has the network known producers other than transformer outputs, or
-- accumulators?
local function network_has_producers(pole)
  local statistics = pole.electric_network_statistics
  local function any(counts, test)
    for outer, inner in pairs(counts or {}) do
      if type(inner) == "table" then
        for name in pairs(inner) do
          if test(outer) or test(name) then return true end
        end
      end
    end
    return false
  end
  local function producer(name)
    return type(name) == "string" and not is_output_interface(name) and prototypes.entity[name] ~= nil
  end
  local function accumulator(name)
    local proto = type(name) == "string" and prototypes.entity[name]
    return proto and proto.type == "accumulator" or false
  end
  return any(statistics.output_quality_counts, producer) or any(statistics.input_quality_counts, accumulator)
end

function init_wire_graph()
  storage.wire_graph = {}             -- pole unit -> cached wires (see below)
  storage.wire_sweep_list = nil
  storage.wire_sweep_pos = 1
  storage.wire_full_pos = 1
  storage.flood_seeds, storage.flood_queue, storage.flood_queued, storage.flood = {}, {}, {}, nil
  storage.flood_force = {}
  storage.wire_graph_rev = (storage.wire_graph_rev or 0) + 1
  reset_line_loss_cache()
  -- every transformer's two networks, and every network with producers
  local units = {}
  for unit in pairs(storage.transformers or {}) do units[#units + 1] = unit end
  table.sort(units)
  for _, unit in ipairs(units) do
    local parts = storage.transformers[unit]
    wire_graph_mark(parts.pole_in)
    wire_graph_mark(parts.pole_out)
  end
  -- the surfaces are scanned one per tick (update_wire_graph), so a base on several
  -- planets doesn't do every search in one tick
  local scan = {}
  for _, surface in pairs(game.surfaces) do scan[#scan + 1] = surface.index end
  table.sort(scan)
  storage.wire_graph_scan = scan
end

local function network_id_of(e) return e.electric_network_id end

-- One surface: a pole of each network with generators or accumulators, whether they
-- produced yet or not (an empty accumulator, a lightning rod before any lightning)
local function scan_surface(surface)
  local gen_nets = {}
  local types = {"accumulator"}
  for _, t in ipairs(generator_types(surface)) do types[#types + 1] = t end
  for _, e in pairs(surface.find_entities_filtered{type = types}) do
    if is_producer(e) then
      local ok, net = pcall(network_id_of, e)
      if ok and net then gen_nets[net] = true end
    end
  end
  local seen = {}
  for _, pole in pairs(surface.find_entities_filtered{type = "electric-pole"}) do
    local net = pole.electric_network_id
    if net and not seen[net] then
      seen[net] = true
      if gen_nets[net] then
        wire_graph_mark(pole, true)
      elseif network_has_producers(pole) then
        wire_graph_mark(pole)
      end
    end
  end
end

-- Something changed on a pole's network: flood it (next tick)
---@param pole LuaEntity?
---@param pole LuaEntity
---@param force boolean?  flood it even if nothing produced on it yet
function wire_graph_mark(pole, force)
  if pole and pole.valid and pole.unit_number and storage.flood_seeds then
    storage.flood_seeds[pole.unit_number] = pole
    if force then
      storage.flood_force = storage.flood_force or {}
      storage.flood_force[pole.unit_number] = true
    end
  end
end

-- A pole on a network already in the wire graph (it, or a pole wired to it):
-- that network was flooded before, so changes on it are followed even if
-- nothing produced on it since
function wire_graph_known(pole)
  local graph = storage.wire_graph
  if graph[pole.unit_number] then return true end
  local connector = pole.get_wire_connector(defines.wire_connector_id.pole_copper, false)
  if not connector then return false end
  for _, connection in pairs(connector.connections) do
    local other = connection.target.owner
    if other.unit_number and graph[other.unit_number] then return true end
  end
  return false
end

-- A pole about to be removed: its neighbours, in case its network splits
---@param pole LuaEntity
function wire_graph_mark_neighbours(pole)
  local connector = pole.get_wire_connector(defines.wire_connector_id.pole_copper, false)
  if not connector then return end
  local known = wire_graph_known(pole)
  for _, connection in pairs(connector.connections) do
    local other = connection.target.owner
    if other.type == "electric-pole" then wire_graph_mark(other, known) end
  end
end

-- A generator (or accumulator) was built: a pole of its network, flooded even
-- before it produces anything
---@param entity LuaEntity
function wire_graph_mark_near(entity)
  local ok, net = pcall(function() return entity.electric_network_id end)
  if not ok then net = nil end
  for _, pole in pairs(entity.surface.find_entities_filtered{type = "electric-pole", position = entity.position,
      radius = 16}) do
    local pnet = pole.electric_network_id
    if pnet and (net == nil or pnet == net) then
      -- a network already in the wire graph is followed anyway: no flood
      if not (storage.wire_graph and storage.wire_graph[pole.unit_number]) then wire_graph_mark(pole, true) end
      return
    end
  end
end


-- Networks with a transformer on them, now
local function transformer_networks()
  local nets = {}
  for _, parts in pairs(storage.transformers or {}) do
    for _, pole in pairs({parts.pole_in, parts.pole_out}) do
      local net = pole and pole.valid and pole.electric_network_id
      if net then nets[net] = true end
    end
  end
  return nets
end

-- The poles marked since last tick: their networks, if worth solving
local function resolve_seeds()
  local seeds = storage.flood_seeds
  if not seeds or next(seeds) == nil then return end
  local with_transformer, units = transformer_networks(), {}
  for unit in pairs(seeds) do units[#units + 1] = unit end
  table.sort(units)
  local queue, queued, force = storage.flood_queue, storage.flood_queued, storage.flood_force or {}
  for _, unit in ipairs(units) do
    local pole = seeds[unit]
    local net = pole.valid and pole.electric_network_id
    if net and not queued[net] and (force[unit] or with_transformer[net] or wire_graph_known(pole)
        or network_has_producers(pole)) then
      queued[net] = true
      queue[#queue + 1] = {net, pole}
    end
  end
  storage.flood_seeds, storage.flood_force = {}, {}
end

-- Visits up to `budget` poles of the flood in progress: caches each one and
-- goes on along its wires. Hidden poles (Power Overload's) are visited, but a
-- flood never goes from one hidden pole to another: that would cross a
-- transformer into its hidden surface.
local function step_flood(flood, budget)
  local stack, seen = flood.stack, flood.seen
  local graph = storage.wire_graph
  while #stack > 0 and budget > 0 do
    local pole = stack[#stack]
    stack[#stack] = nil
    budget = budget - 1
    if pole.valid then
      local unit = pole.unit_number
      local node = node_of(pole, unit)
      local adj = node.adj
      for x = 1, #adj, 3 do
        local v, e = adj[x], adj[x + 1]
        if not seen[v] and e.valid then
          local vnode = graph[v]
          local v_hidden = vnode and vnode.h or info_of(e.name).hidden
          if not (node.h and v_hidden) then
            seen[v] = true
            stack[#stack + 1] = e
          end
        end
      end
    end
  end
  return budget
end

---@param tick GameTick
function update_wire_graph(tick)
  if not storage.settings.enabled then return end
  if not storage.flood_queue then init_wire_graph() end
  if not storage.wire_graph then storage.wire_graph = {} end
  local scan = storage.wire_graph_scan
  if scan and #scan > 0 then
    local surface = game.get_surface(table.remove(scan, 1))
    if surface and surface.valid then scan_surface(surface) end
  end
  resolve_seeds()
  local budget = FLOOD_PER_TICK
  while budget > 0 do
    local flood = storage.flood
    if not flood then
      local item = table.remove(storage.flood_queue, 1)
      if not item then break end
      storage.flood_queued[item[1]] = nil
      local pole = item[2]
      if pole.valid then
        flood = {stack = {pole}, seen = {[pole.unit_number] = true}}
        storage.flood = flood
      end
      budget = budget - 1
    else
      budget = step_flood(flood, budget)
      if #flood.stack == 0 then storage.flood = nil end
    end
  end
  if not storage.flood and #storage.flood_queue == 0 then
    sweep_wire_graph(SWEEP_POLES_PER_TICK)
  end
end

-- (control.lua: generators built or removed mark their network; topology.lua:
-- generators per pole)
line_loss_search = {
  is_generator = function(entity)
    local entity_type = entity.type
    for _, t in pairs(source_types(entity.surface)) do
      if t == entity_type then return is_producer(entity) end
    end
    return false
  end,
  -- Generators and accumulators in a pole's supply area (topology.lua:
  -- generator sources)
  generators_near = function(pole, r)
    if r <= 0 then return {} end
    local p = pole.position
    local found = pole.surface.find_entities_filtered{
      area = {{p.x - r, p.y - r}, {p.x + r, p.y + r}},
      type = source_types(pole.surface),
    }
    local list = {}
    for _, g in pairs(found) do
      if is_producer(g) then list[#list + 1] = g end
    end
    return list
  end,
  rated_output = function(entity) return rated_output(entity) end,
  accumulator_rates = function(entity) return accumulator_rates(entity) end,
}
