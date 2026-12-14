-- Tracks Power Overload's transformers, measures the power each one moves,
-- and charges the losses through hidden consumers next to each transformer:
--   at the output (downstream network):
--     "Line loss"          delivered * L / (1 - L), L = downstream line loss
--     "Transformer losses" load loss k * p_out² / rating, plus the no-load
--                          loss (a share of the rating, while passing power)
-- Power Overload's interfaces carry the power on the wires plus the
-- transformer losses, so the upstream network pays for all of them. Losses on
-- the wires from generators are paid at the generators (generation-loss.lua).
--
-- Power Overload keeps its transformer data private, so this mod finds the
-- transformer's hidden parts itself:
--   * hidden input / output poles on the transformer's surface, 0.6 tiles
--     left / right of the transformer;
--   * hidden interfaces on the "<surface>-transformer" surface at the same
--     positions, joined to those networks.
-- Our consumers go on that hidden surface too, at the same positions, so they
-- join the same networks without being visible or in the way.
--
-- Power per transformer: measured every tick at its input interface (Line loss
-- transformers: what ll_transfer moves), averaged over MEASURE_INTERVAL ticks.
-- The network statistics, split by buffer size, are only the fallback when the
-- input was starved or not connected.

---@class LineLossTransformer
---@field transformer LuaEntity
---@field unit UnitNumber
---@field force LuaForce
---@field position_in MapPosition
---@field position_out MapPosition
---@field pole_in LuaEntity?   Power Overload's hidden input pole
---@field pole_out LuaEntity?  Power Overload's hidden output pole
---@field interface_out LuaEntity?  Power Overload's hidden output interface
---@field interface_in LuaEntity?  Power Overload's hidden input interface (0.3.7: measured per tick)
---@field meas_sum number?  energy moved since the last measurement (J), from the input interface
---@field meas_n integer?  ticks summed in meas_sum
---@field line_eei LuaEntity?   "Line loss" consumer (downstream network)
---@field ineff_eei LuaEntity?  "Transformer losses" consumer (downstream network)
---@field line_in_eei LuaEntity?  (until 0.2.4) "Line loss" consumer on a generator-fed input; removed on load
---@field kirch_line_loss number?  downstream line loss (solve.lua)
---@field kirch_up_loss number?  line loss on the power reaching its input (solve.lua)
---@field p_out number   power given to the downstream network, including the line loss (W)
---@field p_deliv number power that reaches consumers after the line loss (W)
---@field p_in number    power Power Overload's input interface takes (W)
---@field p_draw number  total power drawn from the upstream network: p_out + inefficiency + core loss (W)
---@field line_burn number
---@field ineff_burn number
---@field rating number?  rated power (W): Line loss transformers their tier's (0.4.6), others the weaker side's strongest pole
---@field loss_factor number?  size factor on both transformer losses (0.4.13): Line loss transformers only, nil = 1
---@field no_load_burn number  constant loss while switched on (W)

TRANSFORMER_NAMES = {
  ["po-transformer"] = true,
  ["po-transformer-high"] = true,
  ["po-transformer-low"] = true,
  ["line-loss-transformer"] = true,
  ["line-loss-power-transformer"] = true,
  ["line-loss-grid-transformer"] = true,
}
TRANSFORMER_NAME_LIST = {"po-transformer", "po-transformer-high", "po-transformer-low", "line-loss-transformer",
  "line-loss-power-transformer", "line-loss-grid-transformer"}
LL_TRANSFORMER = "line-loss-transformer"     -- the small tier (Distribution transformer)
LL_TIERS = require("__line-loss__/scripts/tiers")
-- Line loss transformers, every tier
LL_NAMES = {}
for _, t in ipairs(LL_TIERS.list) do LL_NAMES[t.name] = true end

LINE_EEI = "line-loss-line-consumer"
INEFF_EEI = "line-loss-ineff-consumer"
PO_INPUT_INTERFACE = "po-transformer-interface-hidden-in"
LL_INPUT_INTERFACE = "line-loss-transformer-interface-hidden-in"
LL_OUTPUT_INTERFACE = "line-loss-transformer-interface-hidden-out"
local INPUT_INTERFACES = {PO_INPUT_INTERFACE, LL_INPUT_INTERFACE}
local OUTPUT_INTERFACES = {
  LL_OUTPUT_INTERFACE,
  "po-transformer-interface-hidden-out",
  "po-transformer-interface-hidden-out-high",
  "po-transformer-interface-hidden-out-low",
}
-- PO's or ours, "Show as" copies included
local OUTPUT_SET = {}
for _, name in pairs(OUTPUT_INTERFACES) do OUTPUT_SET[name] = true end
function is_output_interface(name)
  return OUTPUT_SET[name] or string.sub(name, 1, #LL_OUTPUT_INTERFACE) == LL_OUTPUT_INTERFACE
end

local INPUT_SET = {[PO_INPUT_INTERFACE] = true, [LL_INPUT_INTERFACE] = true}
function is_input_interface(name)
  return INPUT_SET[name] or false
end

-- Power Overload's own transformers, which Line loss converts into its own (0.4.1)
PO_CONVERTIBLE = {["po-transformer"] = true, ["po-transformer-high"] = true, ["po-transformer-low"] = true}

-- Transformers other mods register with Power Overload (2.4: PowerOverload.register_transformer),
-- read from PO's mod-data: tracked like PO's own (measured, losses, Fed by), not converted;
-- their interfaces (PO generates "po-transformer-interface-hidden-out-<name>") are not generators
do
  local ok, mod_data = pcall(function() return prototypes.mod_data["power-overload-transformers"] end)
  local types = ok and mod_data and mod_data.data or {}
  local names = {}
  for name in pairs(types) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local t = types[name]
    if not TRANSFORMER_NAMES[name] then
      TRANSFORMER_NAMES[name] = true
      TRANSFORMER_NAME_LIST[#TRANSFORMER_NAME_LIST + 1] = name
    end
    if type(t) == "table" then
      if t.interface_out and not OUTPUT_SET[t.interface_out] then
        OUTPUT_SET[t.interface_out] = true
        OUTPUT_INTERFACES[#OUTPUT_INTERFACES + 1] = t.interface_out
      end
      if t.interface_in and not INPUT_SET[t.interface_in] then
        INPUT_SET[t.interface_in] = true
        INPUT_INTERFACES[#INPUT_INTERFACES + 1] = t.interface_in
      end
    end
  end
end

-- "Show as" (electricity overview): {names = {source prototype, ...}} sorted, built once per load
local show_as_list
function ll_show_as_sources()
  if not show_as_list then
    show_as_list = {}
    local prefix = LL_OUTPUT_INTERFACE .. "-as-"
    for name in pairs(prototypes.get_entity_filtered{{filter = "type", type = "electric-energy-interface"}}) do
      if string.sub(name, 1, #prefix) == prefix then show_as_list[#show_as_list + 1] = string.sub(name, #prefix + 1) end
    end
    table.sort(show_as_list)
  end
  return show_as_list
end

-- the icon (an entity prototype) of a "Show as" source: its output interface, which
-- carries the source's icon (also for combined entries such as solar + accumulator)
function ll_show_as_icon(source)
  local name = LL_OUTPUT_INTERFACE .. "-as-" .. source
  return prototypes.entity[name] and name or source
end

local function ll_output_name(parts)
  local as = parts.show_as and (LL_OUTPUT_INTERFACE .. "-as-" .. parts.show_as)
  if as and prototypes.entity[as] then return as end
  parts.show_as = nil
  return LL_OUTPUT_INTERFACE
end

function ll_set_show_as(unit, source)
  local parts = storage.transformers and storage.transformers[unit]
  if not (parts and parts.ll) then return end
  parts.show_as = source
  ll_build_parts(parts)
end

local HIDDEN_POLE_IN = "po-hidden-electric-pole-in"
local HIDDEN_POLE_OUT = "po-hidden-electric-pole-out"

MEASURE_INTERVAL = 60

-- Rated power ---------------------------------------------------------------------
-- A transformer is rated by the weaker of its two sides: on each side, the
-- highest-rated pole wired to its hidden pole (quality included); the rating
-- is the smaller of the two. It can never usefully carry more, since the
-- weaker side's poles would overload first.

local rating_lookup, rating_tight
---@param pole LuaEntity
---@return number?
local function pole_rating(pole)
  local tight = storage.settings and storage.settings.tight or false
  if not rating_lookup or rating_tight ~= tight then
    rating_lookup = ratings.make_rating_lookup(shared, settings.startup, script.active_mods, tight)
    rating_tight = tight
  end
  local w = rating_lookup(pole.name)
  if not w then return nil end
  local quality = pole.quality
  return w * (quality and quality.default_multiplier or 1)
end

-- (also used by the line loading view)
function line_loss_pole_rating(pole)
  return pole_rating(pole)
end

-- Pole ratings for transformers: never tight (0.4.6)
local plain_lookup
local function plain_rating(pole)
  if not plain_lookup then plain_lookup = ratings.make_rating_lookup(shared, settings.startup, script.active_mods, false) end
  local w = plain_lookup(pole.name)
  if not w then return nil end
  local quality = pole.quality
  return w * (quality and quality.default_multiplier or 1)
end

-- (tips: a pole's rating with tight ratings off, whatever the setting)
function line_loss_pole_rating_plain(pole)
  return plain_rating(pole)
end

-- A Line loss transformer's own rating: its tier's, times quality (and the big
-- pole's scale in Krastorio 2 / Pyanodon)
local tier_scale
function ll_tier_rating(entity)
  tier_scale = tier_scale or LL_TIERS.scale(shared, script.active_mods)
  local quality = entity.quality
  return LL_TIERS.rating(entity.name, tier_scale, quality and quality.default_multiplier or 1)
end
function ll_tier_reference()
  tier_scale = tier_scale or LL_TIERS.scale(shared, script.active_mods)
  return LL_TIERS.reference(tier_scale)
end

---@param hidden_pole LuaEntity?
---@return number?, string?  highest rating among the real poles wired to it, and that pole's name
local function side_rating(hidden_pole)
  if not (hidden_pole and hidden_pole.valid) then return nil end
  local connector = hidden_pole.get_wire_connector(defines.wire_connector_id.pole_copper, false)
  if not connector then return nil end
  local best, best_name
  for _, connection in pairs(connector.connections) do
    local other = connection.target.owner
    if other.valid and other.type == "electric-pole" and string.sub(other.name, 1, 10) ~= "po-hidden-" then
      local w = plain_rating(other)
      if w and (not best or w > best) then best, best_name = w, other.name end
    end
  end
  return best, best_name
end

---@param parts LineLossTransformer
local function update_rating(parts)
  local e = parts.transformer
  if parts.ll and e and e.valid then
    parts.rating_in, parts.rating_out = nil, nil
    parts.rating = ll_tier_rating(e)
    parts.loss_factor = LL_TIERS.size_factor(parts.rating, tier_scale)
    return
  end
  parts.loss_factor = nil
  local r_in, name_in = side_rating(parts.pole_in)
  local r_out, name_out = side_rating(parts.pole_out)
  -- for the panel's core-loss tooltip
  parts.rating_in = r_in and {w = r_in, name = name_in} or nil
  parts.rating_out = r_out and {w = r_out, name = name_out} or nil
  if r_in and r_out then
    parts.rating = math.min(r_in, r_out)
  else
    parts.rating = r_in or r_out  -- one side not wired yet
  end
end
local SMOOTHING = 0.4      -- weight of the newest sample in the running average
local REFRESH_INTERVAL = 600  -- re-find Power Overload's hidden parts this often

-- Network loads ----------------------------------------------------------------

local quality_names
local function get_quality_names()
  if not quality_names then
    quality_names = {}
    for name in pairs(prototypes.quality) do quality_names[name] = true end
  end
  return quality_names
end

---@param statistics LuaFlowStatistics
---@param category "input"|"output"
---@param name string
---@param quality string
local function flow(statistics, category, name, quality)
  return 60 * statistics.get_flow_count{
    name = {name = name, quality = quality},
    category = category,
    precision_index = defines.flow_precision_index.five_seconds,
    sample_index = 1,
    count = false,
  }
end

-- Splits a network's consumption into machines, our two loss consumers and
-- Power Overload's transformer inputs. Same sampling as Power Overload's own
-- pole readout. Cached per network for a short while.
---@class NetworkLoads
---@field machines number  everything else: machines, accumulators charging, ...
---@field line number
---@field ineff number
---@field transformers number
---@field charge number  accumulators charging (also in machines)

local LOADS_TTL = 20

-- prototype name -> true for accumulators (prototypes never change in a run)
local accumulator_names = {}
local function is_accumulator(name)
  local v = accumulator_names[name]
  if v == nil then
    local proto = prototypes.entity[name]
    v = proto ~= nil and proto.type == "accumulator"
    accumulator_names[name] = v
  end
  return v
end
-- network id -> {tick, loads}. Kept in storage: a reading is reused for
-- LOADS_TTL ticks, so a player joining a multiplayer game must receive the
-- same readings the others hold instead of taking fresh ones.
local function loads_cache_table()
  local cache = storage.loads_cache
  if not cache then
    cache = {}
    storage.loads_cache = cache
  end
  return cache
end

-- Generation only (the peak tracker): what the network's producers other than
-- transformer outputs made over the last 5 s, by name (the shared reading below)
---@param pole LuaEntity
---@return number, table<string, number>
function get_network_generation(pole)
  local loads = get_network_loads(pole, game.tick)
  return loads.generated, loads.gen_by_name
end

---@param pole LuaEntity
---@param tick GameTick
---@return NetworkLoads
function get_network_loads(pole, tick)
  local network_id = pole.electric_network_id
  if not network_id then return {machines = 0, line = 0, ineff = 0, transformers = 0, charge = 0, generated = 0, by_name = {}, gen_by_name = {}} end
  local loads_cache = loads_cache_table()
  local entry = loads_cache[network_id]
  if entry and tick - entry.tick < LOADS_TTL and tick >= entry.tick then return entry.loads end

  local loads = {machines = 0, line = 0, ineff = 0, transformers = 0, charge = 0, generated = 0, by_name = {}, gen_by_name = {}}
  local statistics = pole.electric_network_statistics
  local qualities = get_quality_names()
  local function add(name, quality)
    local value = flow(statistics, "input", name, quality)
    if name == LINE_EEI then
      loads.line = loads.line + value
    elseif name == INEFF_EEI then
      loads.ineff = loads.ineff + value
    elseif is_input_interface(name) then
      loads.transformers = loads.transformers + value
    else
      loads.machines = loads.machines + value
      loads.by_name[name] = (loads.by_name[name] or 0) + value
      if is_accumulator(name) then loads.charge = loads.charge + value end
    end
  end
  -- input_quality_counts lists only the (quality, prototype) pairs that exist.
  -- Its orientation is detected rather than assumed, as Power Overload does.
  for outer, inner in pairs(statistics.input_quality_counts or {}) do
    if type(inner) == "table" then
      if qualities[outer] then
        for name in pairs(inner) do add(name, outer) end
      else
        for quality in pairs(inner) do
          if qualities[quality] then add(outer, quality) end
        end
      end
    end
  end
  -- Power produced on the network other than by transformer outputs:
  -- generators (and accumulators discharging)
  local function produced(name, quality)
    if not is_output_interface(name) then
      local value = flow(statistics, "output", name, quality)
      loads.generated = loads.generated + value
      loads.gen_by_name[name] = (loads.gen_by_name[name] or 0) + value
    end
  end
  for outer, inner in pairs(statistics.output_quality_counts or {}) do
    if type(inner) == "table" then
      if qualities[outer] then
        for name in pairs(inner) do produced(name, outer) end
      else
        for quality in pairs(inner) do
          if qualities[quality] then produced(outer, quality) end
        end
      end
    end
  end
  loads_cache[network_id] = {tick = tick, loads = loads}
  return loads
end

function purge_loads_cache(tick)
  local loads_cache = loads_cache_table()
  for network_id, entry in pairs(loads_cache) do
    if tick - entry.tick > 600 or tick < entry.tick then loads_cache[network_id] = nil end
  end
end

-- Tracking ----------------------------------------------------------------------

---@param entity LuaEntity
function register_transformer(entity)
  if not (entity and entity.valid and TRANSFORMER_NAMES[entity.name]) then return end
  local unit = entity.unit_number
  if storage.transformers[unit] then return end
  local position = entity.position
  storage.transformers[unit] = {
    transformer = entity,
    unit = unit,
    force = entity.force,
    position_in = {x = position.x - 0.6, y = position.y},
    position_out = {x = position.x + 0.6, y = position.y},
    p_out = 0, p_deliv = 0, p_in = 0, p_draw = 0, line_burn = 0, ineff_burn = 0,
    ll = LL_NAMES[entity.name] or nil,
  }
  script.register_on_object_destroyed(entity)
  if LL_NAMES[entity.name] then
    -- a name like Power Overload's: from the game's backer names (train stops, radars...)
    local names = game.backer_names or {}
    storage.transformers[unit].name = #names > 0 and names[math.random(#names)] or nil
    entity.power_switch_state = true           -- built switched on, like Power Overload's
    ll_build_parts(storage.transformers[unit])
  else
    if PO_CONVERTIBLE[entity.name] then ll_queue_conversion(unit) end   -- PO's: replaced by ours (0.4.1)
  end
end

-- What to call a transformer in lists: its name (Line loss transformers), else
-- its prototype name (PO keeps its transformers' names to itself)
---@param entity LuaEntity
function transformer_label(entity)
  local parts = entity and entity.valid and storage.transformers[entity.unit_number]
  if parts and parts.name and parts.name ~= "" then return parts.name end
  return entity.localised_name
end

-- Rename from the transformer panel (Line loss transformers only)
function transformer_rename(unit, text)
  local parts = storage.transformers[unit]
  if parts and parts.ll then parts.name = text end
end

---@param unit UnitNumber
function unregister_transformer(unit)
  local parts = storage.transformers[unit]
  if not parts then return end
  if parts.ll then
    -- upgraded to another tier in place: the new one took over the hidden parts
    local heir
    for u, other in pairs(storage.transformers) do
      if u ~= unit and other.ll and other.transformer and other.transformer.valid and other.position_in
          and parts.position_in and math.abs(other.position_in.x - parts.position_in.x) < 0.1
          and math.abs(other.position_in.y - parts.position_in.y) < 0.1 then heir = other break end
    end
    if heir then
      if parts.signals and parts.signals.valid and parts.signals ~= heir.signals then parts.signals.destroy() end
      for _, key in pairs({"line_eei", "ineff_eei", "line_in_eei"}) do
        if parts[key] == heir[key] then parts[key] = nil end
      end
    else
      ll_destroy_parts(parts)
    end
  end
  for _, key in pairs({"line_eei", "ineff_eei", "line_in_eei"}) do
    local entity = parts[key]
    if entity and entity.valid then entity.destroy() end
  end
  storage.transformers[unit] = nil
  -- its terminals are gone: rebuild the topology
  storage.wire_graph_rev = (storage.wire_graph_rev or 0) + 1
end

function scan_transformers()
  storage.transformers = storage.transformers or {}
  for _, surface in pairs(game.surfaces) do
    for _, entity in pairs(surface.find_entities_filtered{name = TRANSFORMER_NAME_LIST}) do
      register_transformer(entity)
    end
  end
  -- Consumers left without a transformer (e.g. after a failed removal)
  local known = {}
  for _, parts in pairs(storage.transformers) do
    if parts.line_eei and parts.line_eei.valid then known[parts.line_eei.unit_number or 0] = true end
    if parts.ineff_eei and parts.ineff_eei.valid then known[parts.ineff_eei.unit_number or 0] = true end
    if parts.line_in_eei and parts.line_in_eei.valid then known[parts.line_in_eei.unit_number or 0] = true end
  end
  for _, entry in pairs(storage.generation_loss or {}) do      -- at the generators
    if entry.entity and entry.entity.valid then known[entry.entity.unit_number or 0] = true end
  end
  for _, surface in pairs(game.surfaces) do
    for _, entity in pairs(surface.find_entities_filtered{name = {LINE_EEI, INEFF_EEI}}) do
      if not known[entity.unit_number or 0] then entity.destroy() end
    end
  end
end

---@param surface LuaSurface
---@param name string|string[]
---@param position MapPosition
local function find_at(surface, name, position)
  return surface.find_entities_filtered{name = name, position = position, radius = 0.1, limit = 1}[1]
end

---@param parts LineLossTransformer
---@param key string
---@param name string
---@param surface LuaSurface
---@param position MapPosition
local function ensure_consumer(parts, key, name, surface, position)
  local entity = parts[key]
  if entity and entity.valid then return entity end
  entity = find_at(surface, name, position)  -- e.g. left over from an earlier save
  if not entity then
    entity = surface.create_entity{name = name, position = position, force = parts.force}
  end
  if entity then
    entity.power_usage = 0
    entity.electric_buffer_size = 1000
  end
  parts[key] = entity
  return entity
end

-- Finds Power Overload's hidden parts and creates our consumers next to them.
-- Power Overload creates its interfaces a tick after the transformer is built
-- and may recreate them, so this is retried until everything is found.
---@param parts LineLossTransformer
local LL_PART_KEYS = {"pole_in", "pole_out", "pole_in_alt", "pole_out_alt", "interface_in", "interface_out"}
local function refresh_parts(parts)
  local entity = parts.transformer
  local surface = entity.surface
  if parts.ll then
    -- ours: recreate anything missing (only then: rebuilding walks every transformer)
    for _, key in ipairs(LL_PART_KEYS) do
      local p = parts[key]
      if not (p and p.valid) then ll_build_parts(parts) break end
    end
  end
  if not (parts.pole_in and parts.pole_in.valid) then
    parts.pole_in = find_at(surface, HIDDEN_POLE_IN, parts.position_in)
    if parts.pole_in then
      wire_graph_mark(parts.pole_in)
      storage.wire_graph_rev = (storage.wire_graph_rev or 0) + 1   -- a new terminal
    end
  end
  if not (parts.pole_out and parts.pole_out.valid) then
    parts.pole_out = find_at(surface, HIDDEN_POLE_OUT, parts.position_out)
    if parts.pole_out then
      wire_graph_mark(parts.pole_out)
      storage.wire_graph_rev = (storage.wire_graph_rev or 0) + 1   -- a new terminal
    end
  end
  if parts.pole_in and parts.pole_in.valid then parts.pin_unit = parts.pole_in.unit_number end
  if parts.pole_out and parts.pole_out.valid then parts.pout_unit = parts.pole_out.unit_number end
  local hidden_surface = game.get_surface(surface.name .. "-transformer")
  if not hidden_surface then return end
  if not (parts.interface_out and parts.interface_out.valid) then
    parts.interface_out = find_at(hidden_surface, OUTPUT_INTERFACES, parts.position_out)
  end
  if not (parts.interface_in and parts.interface_in.valid) then
    parts.interface_in = find_at(hidden_surface, INPUT_INTERFACES, parts.position_in)
  end
  ensure_consumer(parts, "line_eei", LINE_EEI, hidden_surface, parts.position_out)
  ensure_consumer(parts, "ineff_eei", INEFF_EEI, hidden_surface, parts.position_out)
end


local function complete(parts)
  return parts.pole_in and parts.pole_in.valid and parts.pole_out and parts.pole_out.valid
    and parts.interface_out and parts.interface_out.valid
    and parts.line_eei and parts.line_eei.valid and parts.ineff_eei and parts.ineff_eei.valid
end

---@param entity LuaEntity?
---@param watts number
local function set_burn(entity, watts)
  if not (entity and entity.valid) then return end
  if not (watts == watts and watts > 0 and watts < math.huge) then watts = 0 end
  local per_tick = watts / 60
  -- Room for a few ticks so the consumer is never limited by its own buffer
  local buffer = per_tick * 4
  if buffer < 1000 then buffer = 1000 end
  entity.electric_buffer_size = buffer
  entity.power_usage = per_tick
end
line_loss_set_burn = set_burn   -- (also used by generation-loss.lua)

-- Efficiency settings -----------------------------------------------------------

-- Copper (I²R) loss of a transformer passing p watts: k at its rating S, growing
-- with the square of the load (light load nearly free, overload much more; two
-- in parallel at half load lose half of one at full load). No rating known: k·p.
function ll_copper_loss(p, rating, k)
  if not (p and p > 0 and k and k > 0) then return 0 end
  if not (rating and rating > 0) then return k * p end
  return k * p * p / rating
end

---@return boolean active, number k
local function ineff_settings()
  local s = storage.settings
  -- Only when Power Overload itself transfers losslessly, otherwise the
  -- loss would be charged twice
  local k = s.copper or 0
  return s.po_efficiency >= 0.9999 and k > 0, k
end

function check_po_efficiency_warning()
  local po_efficiency = storage.settings.po_efficiency
  if po_efficiency >= 0.9999 then
    storage.po_efficiency_warned = nil
    return
  end
  if storage.po_efficiency_warned or #game.connected_players == 0 then return end
  game.print({"line-loss.po-efficiency-warning", string.format("%g", po_efficiency * 100)})
  storage.po_efficiency_warned = true
end

-- Measurement and losses --------------------------------------------------------

---@param tick GameTick
function update_transformers(tick)
  local transformers = storage.transformers
  -- Every tick, after Power Overload's own on_tick (Line loss depends on it, so
  -- runs later): PO has just moved energy from the input interface (refilled to
  -- full by the engine) to the output, so the input's shortfall is what this
  -- transformer passed this tick. Summed per transformer: its real power, where
  -- the network statistics only give the total of all outputs on a network.
  for _, parts in pairs(transformers) do
    local iin = parts.interface_in
    local e = not parts.ll and iin and iin.valid and iin.energy
    if parts.ll then
      ll_transfer(parts)
    elseif e then
      -- Disconnected input: the engine never refills it, so nothing moves.
      -- Empty input: the upstream network is short and the shortfall isn't what
      -- moved; that second falls back to the statistics split.
      local connected = not iin.is_connected_to_electric_network or iin.is_connected_to_electric_network()
      if not connected then
        parts.meas_n = (parts.meas_n or 0) + 1
      elseif e <= 0 then
        parts.meas_starved = true
      else
        local moved = iin.electric_buffer_size - e
        if moved > 0 then parts.meas_sum = (parts.meas_sum or 0) + moved end
        parts.meas_n = (parts.meas_n or 0) + 1
      end
    end
  end
  if tick % MEASURE_INTERVAL ~= 0 then return end
  local refresh = tick % REFRESH_INTERVAL == 0
  check_po_efficiency_warning()

  -- Group working transformers by downstream network and interface prototype
  local groups = {}  -- network id -> {pole, by_name = {name -> {total, list}}}
  for unit, parts in pairs(transformers) do
    local entity = parts.transformer
    if not (entity and entity.valid) then
      unregister_transformer(unit)
    else
      if refresh or not complete(parts) then refresh_parts(parts) end
      if refresh or parts.rating == nil then update_rating(parts) end
      parts.sampled = false
      -- A changed network id means its network merged or split: flood it again
      local pole_out, pole_in = parts.pole_out, parts.pole_in
      local out_net = pole_out and pole_out.valid and pole_out.electric_network_id or nil
      if out_net ~= parts.out_net then
        parts.out_net = out_net
        wire_graph_mark(pole_out)
        update_rating(parts)  -- rewired
      end
      local in_net = pole_in and pole_in.valid and pole_in.electric_network_id or nil
      if in_net ~= parts.in_net then
        parts.in_net = in_net
        wire_graph_mark(pole_in)
      end
      local interface = parts.interface_out
      if entity.power_switch_state and interface and interface.valid and pole_out and pole_out.valid then
        local network_id = pole_out.electric_network_id
        if network_id then
          local group = groups[network_id]
          if not group then
            group = {pole = pole_out, by_name = {}}
            groups[network_id] = group
          end
          local name = interface.name
          local list = group.by_name[name]
          if not list then
            list = {total = 0}
            group.by_name[name] = list
          end
          local buffer = interface.electric_buffer_size or 0
          list[#list + 1] = {parts = parts, buffer = buffer}
          list.total = list.total + buffer
        end
      end
    end
  end

  -- Each network's statistics, split by buffer size
  for _, group in pairs(groups) do
    local statistics = group.pole.electric_network_statistics
    for name, list in pairs(group.by_name) do
      local produced = flow(statistics, "output", name, "normal")
      for _, item in ipairs(list) do
        local share = list.total > 0 and item.buffer / list.total or 1 / #list
        local sample = produced * share                    -- fallback: split by buffer size
        local pp = item.parts
        if pp.meas_n and pp.meas_n > 0 and not pp.meas_starved then
          sample = (pp.meas_sum or 0) / pp.meas_n * 60      -- measured: J per tick -> W
        end
        pp.meas_sum, pp.meas_n, pp.meas_starved = 0, 0, nil
        if not (sample == sample and sample >= 0 and sample < math.huge) then sample = 0 end
        local parts = item.parts
        -- The sample includes what our consumers at the output drew (the
        -- losses set last time), so smooth the useful part only: the loss is then
        -- recomputed from it exactly, instead of feeding back on itself
        -- (which would settle slowly at high losses)
        local useful = sample - parts.line_burn - (parts.ineff_burn or 0) - (parts.no_load_burn or 0)
        if useful < 0 then useful = 0 end
        parts.p_deliv = parts.p_deliv + SMOOTHING * (useful - parts.p_deliv)
        parts.sampled = true
      end
    end
  end

  local settings_ = storage.settings
  local ineff_active, copper = ineff_settings()
  local po_efficiency = settings_.po_efficiency > 0 and settings_.po_efficiency or 1
  for _, parts in pairs(transformers) do
    if not parts.sampled then
      parts.meas_sum, parts.meas_n, parts.meas_starved = 0, 0, nil
      -- Switched off or not complete yet: decay towards 0
      parts.p_deliv = parts.p_deliv * (1 - SMOOTHING)
      if parts.p_deliv < 1 then parts.p_deliv = 0 end
    end
    -- delivered = (1 - loss) * output, so line_burn = delivered * loss / (1 - loss)
    local loss = 1 - get_line_factor(parts)
    parts.line_burn = parts.p_deliv * loss / (1 - loss)
    parts.p_out = parts.p_deliv + parts.line_burn
    local factor = parts.loss_factor or 1
    parts.ineff_burn = ineff_active and ll_copper_loss(parts.p_out, parts.rating, copper) * factor or 0
    -- Core loss: constant while the transformer is passing power (switched on and
    -- delivering more than 1 kW, our own consumers excluded); an output-only
    -- connection used to draw it from the downstream network
    local entity = parts.transformer
    local on = entity and entity.valid and entity.power_switch_state and parts.p_deliv > 1000
    parts.no_load_burn = on and (parts.rating or 0) * settings_.no_load * factor or 0
    -- Both at the output: Power Overload's interfaces carry them
    parts.p_in = (parts.p_out + parts.ineff_burn + parts.no_load_burn) / po_efficiency
    parts.p_draw = parts.p_in
    set_burn(parts.line_eei, parts.line_burn)
    set_burn(parts.ineff_eei, parts.ineff_burn + parts.no_load_burn)
    if parts.ll then ll_circuit(parts) end
  end

  if refresh then purge_loads_cache(tick) end
end


-- Line loss transformer (0.4.0) -------------------------------------------------
-- Same entity and hidden parts as Power Overload's (PO's prototypes, created by
-- Line loss): two hidden poles on the surface, two alt poles and two interfaces
-- on "<surface>-transformer". Line loss moves the energy itself every tick, so
-- it knows each transformer's power exactly and sets its throughput: in a
-- network with several transformers the solve gives each its physical share
-- (solve.lua, "split"), applied as a cap on its buffer.

local LL_GROW, LL_SHRINK, LL_MIN = 1.01, 0.99, 1000   -- like PO's adaptive buffer (J per tick)
local LL_GROW_CAPPED, LL_SHRINK_CAPPED = 1.05, 0.95  -- capped (physical split): demand jumps between refreshes

-- Re-wire a new hidden pole like the one a removed transformer had at the same
-- spot (an upgraded PO transformer: PO destroys its hidden poles and their wires)
local function restore_wires(pole, old_unit)
  local node = old_unit and storage.wire_graph and storage.wire_graph[old_unit]
  local adj = node and node.adj
  if not adj then return end
  local connector = pole.get_wire_connector(defines.wire_connector_id.pole_copper, true)
  for k = 2, #adj, 3 do
    local other = adj[k]
    if other and other.valid and other.surface == pole.surface then
      connector.connect_to(other.get_wire_connector(defines.wire_connector_id.pole_copper, true), false)
    end
  end
end

local function same_spot(a, b) return math.abs(a.x - b.x) < 0.1 and math.abs(a.y - b.y) < 0.1 end

---@param parts table
function ll_build_parts(parts)
  local entity = parts.transformer
  if not (entity and entity.valid) then return end
  local surface, force = entity.surface, entity.force
  local alt = game.get_surface(surface.name .. "-transformer")
  if not alt then return end                      -- PO creates it with the surface
  local copper = defines.wire_connector_id.pole_copper
  -- a removed transformer at the same spot (upgrade): its hidden poles' wires
  local old
  for unit, other in pairs(storage.transformers) do
    if other ~= parts and not (other.transformer and other.transformer.valid)
        and other.position_in and same_spot(other.position_in, parts.position_in) then old = other break end
  end
  local function pole(key, name, position, old_unit)
    local p = parts[key]
    if p and p.valid then return p end
    -- one already there (kept from before), else a blueprint ghost of it (carries its wires)
    p = surface.find_entities_filtered{name = name, position = position, radius = 0.3, limit = 1}[1]
    if not p then
      local ghost = surface.find_entities_filtered{ghost_name = name, position = position, radius = 0.3, limit = 1}[1]
      if ghost and ghost.revive then local _, revived = ghost.revive(); p = revived end
    end
    if not (p and p.valid) then
      p = surface.create_entity{name = name, position = position, force = force}
      if p then
        -- created poles auto-connect to everything in reach: start with no wires
        p.get_wire_connector(defines.wire_connector_id.pole_copper, true).disconnect_all()
        if old_unit then restore_wires(p, old_unit) end
      end
    end
    parts[key] = p
    return p
  end
  local pin = pole("pole_in", "po-hidden-electric-pole-in", parts.position_in, old and old.pin_unit)
  local pout = pole("pole_out", "po-hidden-electric-pole-out", parts.position_out, old and old.pout_unit)
  -- an interface of another name ("Show as" changed) is swapped, keeping its buffer and energy
  local function alt_part(key, name, position)
    local p = parts[key]
    if p and p.valid and p.name == name then return p end
    local old = p and p.valid and p
    p = alt.find_entities_filtered{name = name, position = position, radius = 0.3, limit = 1}[1]
      or alt.create_entity{name = name, position = position, force = force}
    if old and old.valid and p then
      p.electric_buffer_size = old.electric_buffer_size
      p.energy = old.energy
      old.destroy()
    end
    parts[key] = p
    return p
  end
  local ain = alt_part("pole_in_alt", "po-hidden-electric-pole-alt", parts.position_in)
  local aout = alt_part("pole_out_alt", "po-hidden-electric-pole-alt", parts.position_out)
  alt_part("interface_in", LL_INPUT_INTERFACE, parts.position_in)
  alt_part("interface_out", ll_output_name(parts), parts.position_out)
  if pin and ain then ain.get_wire_connector(copper, true).connect_to(pin.get_wire_connector(copper, true), false, defines.wire_origin.script) end
  if pout and aout then aout.get_wire_connector(copper, true).connect_to(pout.get_wire_connector(copper, true), false, defines.wire_origin.script) end
  if pin and pout then pin.get_wire_connector(copper, true).disconnect_from(pout.get_wire_connector(copper, true)) end
  if pin then parts.pin_unit = pin.unit_number end
  if pout then parts.pout_unit = pout.unit_number end
  entity.power_switch_state = entity.power_switch_state ~= false
end

function ll_destroy_parts(parts)
  local surface = parts.pole_in and parts.pole_in.valid and parts.pole_in.surface
    or parts.pole_out and parts.pole_out.valid and parts.pole_out.surface
  for _, key in pairs({"pole_in", "pole_out", "pole_in_alt", "pole_out_alt", "interface_in", "interface_out", "signals"}) do
    local p = parts[key]
    if p and p.valid then p.destroy() end
    parts[key] = nil
  end
  -- any other hidden pole left at its spots (a pasted duplicate) goes too
  if surface then
    for _, spot in pairs({{"po-hidden-electric-pole-in", parts.position_in}, {"po-hidden-electric-pole-out", parts.position_out}}) do
      for _, e in pairs(surface.find_entities_filtered{name = spot[1], position = spot[2], radius = 0.3}) do e.destroy() end
    end
  end
end

-- One tick: from the input interface (filled by the upstream network) to the
-- output (drawn by the downstream network), within the buffer size. The buffer
-- size is the transformer's cap when the split sets one (grown together with
-- the others' when they are all drained, so the shares hold), else adaptive.
function ll_transfer(parts)
  local iin, iout, entity = parts.interface_in, parts.interface_out, parts.transformer
  if not (iin and iin.valid and iout and iout.valid and entity and entity.valid) then return end
  parts.meas_n = (parts.meas_n or 0) + 1
  if not entity.power_switch_state then return end
  local buf = parts.ll_buf or LL_MIN
  local e_in, e_out = iin.energy, iout.energy
  local drained = e_out <= 0 and e_in >= buf * 0.999
  local cap = parts.ll_cap
  if drained then
    -- short: grow (capped ones together, ×1.05 per tick, so their ratios hold)
    buf = cap and buf * LL_GROW_CAPPED or buf * LL_GROW + 1666.667
    -- drained on consecutive ticks: demand jumped well above the buffer (e.g. a rocket
    -- silo's doors), so at least twice what the output delivered last tick (Power
    -- Overload 2.4's rule; capped ones all double together, so the ratios still hold)
    if parts.ll_sat and buf < 2 * parts.ll_sat then buf = 2 * parts.ll_sat end
  elseif cap then
    -- demand back down: back to the cap while over 10% of the buffer goes unused (the
    -- cap's own headroom leaves more than that unused, so it comes all the way back; a
    -- 10% margin is twice the growth step, so it can't chatter)
    if buf > cap and e_out / buf > 0.1 then buf = math.max(buf * LL_SHRINK_CAPPED, cap) end
  elseif e_out / buf > 0.01 then
    buf = math.max(buf * LL_SHRINK, LL_MIN)
  end
  if parts.ll_cap and buf < parts.ll_cap then buf = parts.ll_cap end
  if buf ~= parts.ll_buf then
    parts.ll_buf = buf
    iin.electric_buffer_size, iout.electric_buffer_size = buf, buf
  end
  local move = math.min(buf - e_out, e_in)
  if move > 0 then
    iin.energy, iout.energy = e_in - move, e_out + move
    parts.meas_sum = (parts.meas_sum or 0) + move
  end
  parts.ll_sat = drained and e_out + math.max(move, 0) or nil   -- what the output holds for the next tick
end

-- A Line loss transformer's hidden pole built by a player, robot or paste
-- (blueprints carry them, so their wires survive copy-paste). If the transformer
-- there already has one, the new pole's wires move onto it and the new one goes
-- (else it stayed behind, invisible and impossible to remove); if not, it is
-- adopted. Returns true when the pole was removed.
local HIDDEN_KEY = {["po-hidden-electric-pole-in"] = {"pole_in", "position_in", "pin_unit"},
                    ["po-hidden-electric-pole-out"] = {"pole_out", "position_out", "pout_unit"}}
function ll_adopt_hidden_pole(pole)
  local key = HIDDEN_KEY[pole.name]
  if not key then return false end
  local field, pos_field, unit_field = key[1], key[2], key[3]
  local position = pole.position
  for _, parts in pairs(storage.transformers or {}) do
    local spot = parts[pos_field]
    if parts.ll and spot and parts.transformer and parts.transformer.valid
        and parts.transformer.surface == pole.surface and same_spot(spot, position) then
      local own = parts[field]
      if own and own.valid and own ~= pole then
        local copper = defines.wire_connector_id.pole_copper
        local from, to = pole.get_wire_connector(copper, true), own.get_wire_connector(copper, true)
        for _, c in pairs(from.connections) do
          local other = c.target and c.target.owner
          if other and other.valid and other ~= own and other.surface == own.surface then
            to.connect_to(other.get_wire_connector(copper, true), false)
          end
        end
        pole.destroy()
        return true
      end
      parts[field], parts[unit_field] = pole, pole.unit_number
      ll_build_parts(parts)                -- links it to its hidden-surface pole
      return false
    end
  end
  return false
end


-- Line loss transformer: circuit (0.4.0) ------------------------------------------
-- Circuit wires belong on the body (its switch condition, and the readings), copper
-- ones on the hidden poles: wires the player put on the wrong part are moved, once a
-- second. While the body has circuit wires, a hidden constant combinator wired to it
-- outputs P = power delivered (kW), L = loading (% of rating), S = share of the
-- parallel split (%), W = losses (kW). Nothing runs without circuit wires but the check.

local LL_SIGNALS = LL_TRANSFORMER .. "-signals"
LL_READINGS = {"signal-P", "signal-L", "signal-S", "signal-W"}

-- the signal for reading i: chosen in the panel (false: none), else the default
function ll_reading_signal(parts, i)
  local chosen = parts.circuit_signals and parts.circuit_signals[i]
  if chosen == false then return nil end
  return chosen or {type = "virtual", name = LL_READINGS[i]}
end

-- move a connector's player-made wires to another connector
local function move_wires(from, to, skip)
  if not (from and to) or from.connection_count == 0 then return end
  for _, c in pairs(from.connections) do
    local target = c.target
    if c.origin ~= defines.wire_origin.script and target and target.owner ~= skip then
      from.disconnect_from(target, c.origin)
      to.connect_to(target, false)
    end
  end
end

-- is the body wired to a circuit network (our combinator aside)?
function ll_on_circuit(parts)
  local body = parts.transformer
  if not (body and body.valid) then return false end
  local id = defines.wire_connector_id
  local own = parts.signals and parts.signals.valid and 1 or 0
  for _, w in pairs({id.circuit_red, id.circuit_green}) do
    local c = body.get_wire_connector(w, false)
    if c and c.connection_count > own then return true end
  end
  return false
end

function ll_circuit(parts)
  local body, pin, pout = parts.transformer, parts.pole_in, parts.pole_out
  if not (body and body.valid) then return end
  local id = defines.wire_connector_id
  if pin and pin.valid and pout and pout.valid then
    move_wires(body.get_wire_connector(id.power_switch_left_copper, false), pin.get_wire_connector(id.pole_copper, true), pout)
    move_wires(body.get_wire_connector(id.power_switch_right_copper, false), pout.get_wire_connector(id.pole_copper, true), pin)
    for _, pole in pairs({pin, pout}) do
      for _, w in pairs({id.circuit_red, id.circuit_green}) do
        local from = pole.get_wire_connector(w, false)
        if from and from.connection_count > 0 then move_wires(from, body.get_wire_connector(w, true), body) end
      end
    end
  end
  -- readings, while the body is on a circuit network of the player's
  local own = parts.signals and parts.signals.valid and 1 or 0
  if not ll_on_circuit(parts) then
    if own == 1 then parts.signals.destroy(); parts.signals = nil end
    return
  end
  local cc = parts.signals
  if not (cc and cc.valid) then
    cc = body.surface.create_entity{name = LL_SIGNALS, position = body.position, force = body.force}
    if not cc then return end
    for _, w in pairs({id.circuit_red, id.circuit_green}) do
      cc.get_wire_connector(w, true).connect_to(body.get_wire_connector(w, true), false, defines.wire_origin.script)
    end
    parts.signals = cc
  end
  local section = cc.get_or_create_control_behavior()
  section = section.get_section(1) or section.add_section()
  local rating = parts.rating or 0
  local values = {
    parts.p_deliv / 1000,
    rating > 0 and (parts.p_out or 0) / rating * 100 or 0,
    parts.p_deliv > 1000 and (parts.ll_share or 1) * 100 or 0,
    ((parts.line_burn or 0) + (parts.ineff_burn or 0) + (parts.no_load_burn or 0)) / 1000,
  }
  for i = 1, #LL_READINGS do
    local id = ll_reading_signal(parts, i)
    if id then
      local v = math.floor(values[i] + 0.5)
      if v > 2147483647 then v = 2147483647 end
      section.set_slot(i, {value = {type = id.type or "item", name = id.name, quality = id.quality or "normal"}, min = v})
    else
      section.clear_slot(i)
    end
  end
end


-- Power Overload's transformers converted into Line loss transformers (0.4.1) ----------
-- Queued on load (migrations) and whenever one is built (e.g. from an old blueprint);
-- a few per tick. Same spot, force, quality, switch state and conditions; its colour on the map
-- kept; the hidden poles' wires moved onto the new ones (circuit wires onto the body).

local CONVERT_PER_TICK = 5

function ll_queue_conversion(unit)
  if storage.ll_convert_off then return end      -- reverted by command (/ll-revert-transformers)
  storage.ll_convert = storage.ll_convert or {}
  local q = storage.ll_convert
  for _, u in ipairs(q) do if u == unit then return end end
  q[#q + 1] = unit
end

function ll_queue_all_conversions()
  local units = {}
  for unit, parts in pairs(storage.transformers or {}) do
    if not parts.ll and parts.transformer and parts.transformer.valid and PO_CONVERTIBLE[parts.transformer.name] then
      units[#units + 1] = unit
    end
  end
  table.sort(units)
  for _, unit in ipairs(units) do ll_queue_conversion(unit) end
end

-- The switch's enable and logistic conditions (power switch control behaviour),
-- carried across conversion and revert (else a load-shedding switch stops reacting)
local CONTROL_KEYS = {"circuit_enable_disable", "circuit_condition", "connect_to_logistic_network", "logistic_condition"}
local function read_control(e)
  local ok, cb = pcall(function() return e.get_control_behavior() end)
  if not (ok and cb) then return nil end
  local saved = {}
  for _, k in ipairs(CONTROL_KEYS) do
    local ok_k, v = pcall(function() return cb[k] end)
    if ok_k then saved[k] = v end
  end
  return saved
end
local function write_control(e, saved)
  if not saved then return end
  local ok, cb = pcall(function() return e.get_or_create_control_behavior() end)
  if not (ok and cb) then return end
  for _, k in ipairs(CONTROL_KEYS) do
    if saved[k] ~= nil then pcall(function() cb[k] = saved[k] end) end
  end
end

local function convert(unit)
  local parts = storage.transformers[unit]
  if not parts or parts.ll then return end
  local e = parts.transformer
  if not (e and e.valid and PO_CONVERTIBLE[e.name]) then return end
  local surface, position, force, quality = e.surface, e.position, e.force, e.quality
  local on = e.power_switch_state
  local c = transformer_colour and transformer_colour(unit)
  local id = defines.wire_connector_id
  -- PO's hidden poles, if not found yet (converted right after being built)
  if not (parts.pole_in and parts.pole_in.valid) then parts.pole_in = find_at(surface, HIDDEN_POLE_IN, parts.position_in) end
  if not (parts.pole_out and parts.pole_out.valid) then parts.pole_out = find_at(surface, HIDDEN_POLE_OUT, parts.position_out) end
  -- the player's wires on PO's hidden poles
  local wires = {}
  for _, key in pairs({"pole_in", "pole_out"}) do
    local p = parts[key]
    local list = {}
    if p and p.valid then
      for _, w in pairs({id.pole_copper, id.circuit_red, id.circuit_green}) do
        local conn = p.get_wire_connector(w, false)
        for _, k in pairs(conn and conn.connections or {}) do
          local owner = k.target and k.target.owner
          if k.origin ~= defines.wire_origin.script and owner and owner.valid and owner.surface == surface
              and owner ~= parts.pole_in and owner ~= parts.pole_out then
            list[#list + 1] = {w = w, target = k.target}
          end
        end
      end
    end
    wires[key] = list
  end
  -- the player's circuit wires on the body (the switch condition reads them)
  local body = {}
  for _, w in pairs({id.circuit_red, id.circuit_green}) do
    local conn = e.get_wire_connector(w, false)
    for _, k in pairs(conn and conn.connections or {}) do
      local owner = k.target and k.target.owner
      if k.origin ~= defines.wire_origin.script and owner and owner.valid and owner.surface == surface
          and owner ~= parts.pole_in and owner ~= parts.pole_out then
        body[#body + 1] = {w = w, target = k.target}
      end
    end
  end
  local control = read_control(e)
  -- PO's parts go first (for its -high / -low it cleans up only at the end of the
  -- tick, and ours are built at the same spots)
  for _, key in pairs({"pole_in", "pole_out", "interface_in", "interface_out"}) do
    local p = parts[key]
    if p and p.valid then p.destroy() end
  end
  local alt = game.get_surface(surface.name .. "-transformer")
  for _, spot in pairs({parts.position_in, parts.position_out}) do
    for _, s in pairs({surface, alt}) do
      if s and spot then
        for _, p in pairs(s.find_entities_filtered{position = spot, radius = 0.3}) do
          if string.sub(p.name, 1, 3) == "po-" and p ~= e then p.destroy() end
        end
      end
    end
  end
  e.destroy{raise_destroy = true}
  local new = surface.create_entity{name = LL_TRANSFORMER, position = position, force = force, quality = quality,
    raise_built = true}
  if not new then return end
  register_transformer(new)                    -- (no-op if the built event did it)
  local np = storage.transformers[new.unit_number]
  new.power_switch_state = on
  if not np then return end
  write_control(new, control)
  for _, item in ipairs(body) do
    if item.target.valid then new.get_wire_connector(item.w, true).connect_to(item.target, false) end
  end
  if c then np.color = {r = c.r, g = c.g, b = c.b} end
  for key, list in pairs(wires) do
    local p = np[key]
    if p and p.valid then
      for _, item in ipairs(list) do
        local target = item.target
        if target.valid then
          local from = item.w == id.pole_copper and p.get_wire_connector(id.pole_copper, true)
            or new.get_wire_connector(item.w, true)
          from.connect_to(target, false)
        end
      end
    end
  end
end

function ll_convert_tick()
  local q = storage.ll_convert
  if q and #q > 0 and prototypes.item and prototypes.item[LL_TRANSFORMER] then
    for _ = 1, math.min(CONVERT_PER_TICK, #q) do convert(table.remove(q, 1)) end
    storage.ll_graph_fresh = false
  end
  -- the hidden poles were swapped without events: once the batch is done, the wire
  -- graph (and with it topology, solve and map views) is rebuilt from scratch (also
  -- once in saves converted by b159/b160, which didn't)
  if not storage.ll_graph_fresh and not (q and #q > 0) and init_wire_graph then
    storage.ll_graph_fresh = true
    init_wire_graph()
  end
end


-- Back to Power Overload's transformers (/ll-revert-transformers), the mirror of the
-- conversion: e.g. before removing Line loss from a save. Same spot, force, quality,
-- switch state, circuit and logistic conditions, and wires (circuit wires stay on the body); names,
-- colours, "Show as" and circuit signals are lost. Automatic conversion stays off
-- until /ll-convert-transformers.

local function revert(unit)
  local parts = storage.transformers[unit]
  if not (parts and parts.ll) then return false end
  local e = parts.transformer
  if not (e and e.valid) then return false end
  local surface, position, force, quality = e.surface, e.position, e.force, e.quality
  local on = e.power_switch_state
  local id = defines.wire_connector_id
  local wires = {pole_in = {}, pole_out = {}}
  local function collect(entity, connector_id, into, as)
    local conn = entity and entity.valid and entity.get_wire_connector(connector_id, false)
    for _, k in pairs(conn and conn.connections or {}) do
      local owner = k.target and k.target.owner
      if k.origin ~= defines.wire_origin.script and owner and owner.valid and owner.surface == surface
          and owner ~= parts.pole_in and owner ~= parts.pole_out and owner ~= e then
        into[#into + 1] = {w = as, target = k.target}
      end
    end
  end
  collect(parts.pole_in, id.pole_copper, wires.pole_in, id.pole_copper)
  collect(parts.pole_out, id.pole_copper, wires.pole_out, id.pole_copper)
  local body = {}
  for _, w in pairs({id.circuit_red, id.circuit_green}) do collect(e, w, body, w) end
  local control = read_control(e)
  ll_destroy_parts(parts)
  e.destroy{raise_destroy = true}
  local new = surface.create_entity{name = "po-transformer", position = position, force = force, quality = quality,
    raise_built = true}                         -- Power Overload builds its parts on this event
  if not new then return false end
  new.power_switch_state = on
  write_control(new, control)
  for _, item in ipairs(body) do
    if item.target.valid then new.get_wire_connector(item.w, true).connect_to(item.target, false) end
  end
  register_transformer(new)
  for key, list in pairs(wires) do
    local name = key == "pole_in" and "po-hidden-electric-pole-in" or "po-hidden-electric-pole-out"
    local spot = key == "pole_in" and parts.position_in or parts.position_out
    local pole = surface.find_entities_filtered{name = name, position = spot, radius = 0.3, limit = 1}[1]
    if pole then
      for _, item in ipairs(list) do
        if item.target.valid then pole.get_wire_connector(item.w, true).connect_to(item.target, false) end
      end
    end
  end
  return true
end

function ll_revert_all()
  storage.ll_convert_off = true
  storage.ll_convert = {}
  local units = {}
  for unit, parts in pairs(storage.transformers or {}) do if parts.ll then units[#units + 1] = unit end end
  table.sort(units)
  local n = 0
  for _, unit in ipairs(units) do if revert(unit) then n = n + 1 end end
  if init_wire_graph then init_wire_graph() end
  return n
end

function ll_convert_all()
  storage.ll_convert_off = nil
  ll_queue_all_conversions()
  return #(storage.ll_convert or {})
end
