-- Tips and tricks (0.4.7): the scenes behind the tips' simulations, and the
-- script unlock of tip 5. A simulation runs PowerOverload and Line loss
-- (SimulationDefinition.mods) and calls remote "line-loss-tips" "start" with the
-- tip number; the scene is built here, so the real solver computes every number
-- and the labels read Line loss's own results. storage.ll_tips exists only inside
-- a simulation: in a normal game this file costs one nil check per tick.

local COPPER = defines.wire_connector_id.pole_copper
local SMALL, MED = "small-electric-pole", "medium-electric-pole"
local BIG = "line-loss-big-transmission-pole"
local TAP = "ll-tips-tap"                       -- invisible pole: connects a source or load
local SRC, SOLAR, LOAD = "ll-tips-source", "ll-tips-solar", "ll-tips-load"
local TIER = {small = "line-loss-transformer", medium = "line-loss-power-transformer", big = "line-loss-grid-transformer"}
local TIER_NAME = {small = "Small", medium = "Medium", big = "Big"}
local TIER_S = {}                                -- tier ratings, from tiers.lua
local tiers_ = require("__line-loss__/scripts/tiers")
for tier, name in pairs(TIER) do TIER_S[tier] = tiers_.by_name[name].rating end
local TIER_COLOUR = {small = {0.45, 0.65, 1}, medium = {0.4, 0.9, 0.4}, big = {1, 0.7, 0.3}}
local WHITE, GREY = {1, 1, 1}, {0.75, 0.75, 0.75}
local RED, AMBER, GREEN = {1, 0.3, 0.25}, {1, 0.75, 0.2}, {0.4, 0.95, 0.4}
local MINUS = "−"
local UPDATE = 30

local S, surf          -- scene state (storage.ll_tips) and its surface

-- Formatting ------------------------------------------------------------------------

local function pw(w, d)
  local a = math.abs(w or 0)
  if a >= 1e9 then return string.format("%." .. (d or 2) .. "f GW", w / 1e9) end
  if a >= 1e6 then return string.format("%." .. (d or 2) .. "f MW", w / 1e6) end
  if a >= 1e3 then return string.format("%." .. (d or 1) .. "f kW", w / 1e3) end
  return string.format("%.0f W", w or 0)
end
local function mw0(w) return string.format("%.0f MW", (w or 0) / 1e6) end
local function pct(x, d) return string.format("%." .. (d or 1) .. "f%%", (x or 0) * 100) end
local function share_colour(share)
  if share > 0.05 then return RED elseif share > 0.01 then return AMBER end
  return GREEN
end

-- Building --------------------------------------------------------------------------

local function key(a, b)
  if a < b then return a .. ":" .. b end
  return b .. ":" .. a
end

local function track(e, group)
  S.ents[#S.ents + 1] = e
  if group then
    S.groups[group] = S.groups[group] or {}
    table.insert(S.groups[group], e)
  end
  return e
end

local function E(name, x, y, group)
  local e = surf.create_entity{name = name, position = {x, y}, force = "player", raise_built = true,
    create_build_effect_smoke = false}
  if not e then return nil end
  if e.type == "electric-pole" then e.get_wire_connector(COPPER, true).disconnect_all() end
  return track(e, group)
end

-- wire two poles; the wire is remembered (by unit numbers: they outlive the poles)
local function wire(a, b, set)
  a.get_wire_connector(COPPER, true).connect_to(b.get_wire_connector(COPPER, true), false)
  local w = {a = a.unit_number, b = b.unit_number, pa = a.position, pb = b.position, ea = a, eb = b}
  if set then set[#set + 1] = w end
  return w
end

local function chain(name, points, set, group)
  local poles = {}
  for i, p in ipairs(points) do
    poles[i] = E(name, p[1], p[2], group)
    if i > 1 then wire(poles[i - 1], poles[i], set) end
  end
  return poles
end

-- a source or load next to a pole (or a transformer's hidden pole): an invisible
-- tap at the same spot (no length, so no loss), the interface beside it
local function tap(pole, set, group)
  local p = pole.position
  local t = E(TAP, p.x, p.y, group)
  return t, wire(t, pole, set)
end
-- Sources are refilled by the scene every tick instead of producing on their own, so
-- what the network drew in a tick is exactly the buffer's shortfall (a metered output,
-- whatever the order of script and network within the tick)
local function set_source(e, watts)
  local per_tick = watts / 60
  e.power_production = 0
  e.electric_buffer_size = math.max(per_tick, 1)
  e.energy = per_tick
  S.src = S.src or {}
  local m = S.src[e.unit_number]
  if m then m.size = per_tick else S.src[e.unit_number] = {e = e, size = per_tick, acc = 0, out = 0} end
end
local function set_load(e, watts)
  e.electric_buffer_size = math.max(watts / 30, 1)
  e.power_usage = watts / 60
end
local function source(pole, dx, dy, watts, set, name, group)
  local _, w = tap(pole, set, group)
  local e = E(name or SRC, pole.position.x + dx, pole.position.y + dy, group)
  set_source(e, watts)
  return e, w
end
local function load(pole, dx, dy, watts, set, group)
  local _, w = tap(pole, set, group)
  local e = E(LOAD, pole.position.x + dx, pole.position.y + dy, group)
  set_load(e, watts)
  return e, w
end

-- a Line loss transformer; returns it and its parts (hidden poles pole_in / pole_out)
local function transformer(tier, x, y, group)
  local e = E(TIER[tier], x, y, group)
  if not storage.transformers[e.unit_number] then register_transformer(e) end
  local parts = storage.transformers[e.unit_number]
  if parts and not (parts.pole_in and parts.pole_in.valid) then ll_build_parts(parts) end
  return e, parts
end

-- The common layout (Antonio): a generator, the pole that picks it up, a step-up
-- transformer; the line starts at its output (parts.pole_out)
local PICKUP = "line-loss-compact-substation"   -- has a supply area (big poles have none in Line loss)
local function tier_for(watts)
  if watts > 300e6 then return "big" elseif watts > 50e6 then return "medium" end
  return "small"
end
-- How many compact substations it takes to carry `carry` watts within ~90% of their
-- rating (default ratings; `tight` for the tight one). Each substation gets its own
-- generator or load, so no substation is overloaded.
local function subs_for(carry, tight)
  S.subr = S.subr or {}
  local key = tight and "tight" or "plain"
  if not S.subr[key] then
    local e = surf.create_entity{name = PICKUP, position = {-1000, -1000}}
    S.subr.plain = e and line_loss_pole_rating_plain(e) or 125e6
    S.subr.tight = e and line_loss_pole_rating(e) or 45e6
    if e then e.destroy() end
  end
  return math.max(1, math.ceil(carry / (0.9 * S.subr[key])))
end
-- generation: generators on compact substations (one per substation, as many as the
-- power needs; or one invisible tap), a step-up transformer; the line starts at its
-- output (parts.pole_out). `carry`: the most the plant really delivers (else watts).
-- Returns the parts, the generator (a list when several) and the substation wire.
local function plant(x, y, watts, name, tier, group, hidden_pole, carry, n)
  local _, parts = transformer(tier or tier_for(watts), x, y, group)
  n = n or (hidden_pole and 1 or subs_for(carry or watts))
  local gens, w = {}, nil
  for k = 1, n do
    local yy = y + 3 * (k - 1)
    local pole = type(hidden_pole) == "string" and E(hidden_pole, x - 4, yy, group)
      or hidden_pole and E(TAP, x - 3, yy, group) or E(PICKUP, x - 4, yy, group)
    local wk = wire(pole, parts.pole_in)
    w = w or wk
    gens[k] = E(name or SRC, x - 6.5, yy, group)      -- inside its substation's supply area
    set_source(gens[k], watts / n)
  end
  return parts, n == 1 and gens[1] or gens, w
end
-- a feeder: a step-down transformer, its poles and the loads behind them; the line
-- ends at its input (parts.pole_in)
local function feeder(x, y, watts, tier, group, dir, hidden_pole, carry, n)
  dir = dir or 1
  local _, parts = transformer(tier or tier_for(watts), x, y, group)
  n = n or (hidden_pole and 1 or subs_for(carry or watts))
  local loads, w = {}, nil
  for k = 1, n do
    local yy = y + 3 * (k - 1)
    local pole = hidden_pole and E(TAP, x + 3 * dir, yy, group) or E(PICKUP, x + 4 * dir, yy, group)
    local wk = wire(parts.pole_out, pole)
    w = w or wk
    loads[k] = E(LOAD, x + 6.5 * dir, yy, group)
    set_load(loads[k], watts / n)
  end
  return parts, n == 1 and loads[1] or loads, w
end
-- no transformer: the generator and its pickup pole wired straight to a line pole
local function pickup(line_pole, watts, group)
  local p = line_pole.position
  local pole = E(PICKUP, p.x - 4, p.y, group)
  wire(pole, line_pole)
  local gen = E(SRC, p.x - 6.5, p.y, group)
  set_source(gen, watts)
  return gen
end

local function destroy_group(group)
  for _, e in pairs(S.groups[group] or {}) do
    if e.valid then e.destroy{raise_destroy = true} end
  end
  S.groups[group] = nil
end

-- Labels ------------------------------------------------------------------------------

local function label(id, x, y, o)
  o = o or {}
  local obj = rendering.draw_text{text = o.text or "", surface = surf, target = {x, y}, color = o.color or WHITE,
    scale = S.text * (o.s or 1), alignment = o.align or "center", vertical_alignment = "middle",
    font = o.bold and "default-large-bold" or "default-large"}
  S.labels[id] = obj
  return obj
end
-- n text lines, in tiles, at the scene's text size
local function L(n) return n * S.text * 0.6 end

local function set(id, text, colour)
  local o = S.labels[id]
  if o and o.valid then
    o.text = text
    if colour then o.color = colour end
  end
end

-- Results -----------------------------------------------------------------------------

local function wl(w)
  local loads = kirchhoff_wire_loads()
  return loads and loads[key(w.a, w.b)]
end
local function flow(w) local e = wl(w) return e and e.f or 0 end
local function lost(set_)
  local sum = 0
  for _, w in ipairs(set_ or {}) do
    local e = wl(w)
    if e then sum = sum + (e.lost or 0) end
  end
  return sum
end
local function mid(w) return (w.pa.x + w.pb.x) / 2, (w.pa.y + w.pb.y) / 2 end

-- transformer loss (load + no-load) and its loading
local function tr_stats(parts)
  if not parts then return 0, 0, 0 end
  local out = parts.p_out or 0
  local loss = (parts.ineff_burn or 0) + (parts.no_load_burn or 0)
  local rating = parts.rating or 0
  return loss, out, rating > 0 and out / rating or 0
end

-- generator output from the network statistics (5 s average)
-- a generator's output (watts, averaged over the last update interval)
local function output_of(e)
  if type(e) == "table" then
    local t = 0
    for _, g in ipairs(e) do t = t + output_of(g) end
    return t
  end
  local m = e and e.valid and S.src and S.src[e.unit_number]
  return m and m.out or 0
end

-- Wire paint: a coloured band along each scene wire, by the power it carries
-- (green, yellow, red against the scene's busiest wire); width by power. Kept per wire and
-- recoloured in place.
local function flow_colour(x)
  if x < 0.5 then return {0.3 + 1.4 * x, 0.9, 0.3} end
  return {1, 0.9 - 1.2 * (x - 0.5), 0.3 - 0.4 * (x - 0.5)}
end
local function flow_max()
  local fmax = 1
  for _, w in ipairs(S.paint_wires or {}) do fmax = math.max(fmax, flow(w)) end
  return fmax
end

local function paint()
  S.paint = S.paint or {}
  local fmax = 1
  for _, w in ipairs(S.paint_wires or {}) do fmax = math.max(fmax, flow(w)) end
  for i, w in ipairs(S.paint_wires or {}) do
    local e = wl(w)
    local alive = w.ea.valid and w.eb.valid
    local o = S.paint[i]
    if not (alive and e and e.f > 1) then
      if o and o.valid then o.visible = false end
    else
      local x = e.f / fmax
      local c = flow_colour(x)
      local width = (0.3 + 1.2 * x) * 8         -- pixels at zoom 1: 0.075 to 0.375 tiles
      if not (o and o.valid) then
        o = rendering.draw_line{surface = surf, from = w.pa, to = w.pb, color = c, width = width,
          render_layer = "lower-object"}
        S.paint[i] = o
      end
      o.color, o.width, o.visible = c, width, true
    end
  end
end

-- Scenes ------------------------------------------------------------------------------

local scenes = {}

-- three stacked lines (tips 1, 2, 4): pole, span, spans, source watts per row
local function rows(spec)
  S.rows = {}
  for i, r in ipairs(spec) do
    local y = (i - 2) * (spec.row_gap or 12)
    local pts = {}
    if r.points then
      for _, p in ipairs(r.points) do pts[#pts + 1] = {p[1], y + p[2]} end
    else
      for k = 0, r.spans do pts[#pts + 1] = {k * r.span, y} end
    end
    local set_ = {}
    local poles = chain(r.pole, pts, set_)
    local last = poles[#poles]
    local stack = 0                    -- extra height of stacked substations under the row
    if spec.substations then
      -- no transformers: generator and load at compact substations wired to the ends
      local p1, pn = poles[1].position, last.position
      local n = subs_for(r.watts)
      stack = 3 * (n - 1)
      for k = 1, n do
        local dy = 3 * (k - 1)
        local s1 = E(PICKUP, p1.x - 4, p1.y + dy)
        wire(s1, poles[1], set_)
        set_source(E(SRC, p1.x - 6.5, p1.y + dy), r.watts / n)
        local s2 = E(PICKUP, pn.x + 4, pn.y + dy)
        wire(last, s2, set_)
        set_load(E(LOAD, pn.x + 6.5, pn.y + dy), r.watts * 1.5 / n)
      end
    elseif spec.tapped then
      -- no transformers, poles without a supply area: invisible taps on the end poles
      source(poles[1], -2.5, 0, r.watts, set_)
      load(last, spec.load_dx or 2.5, 0, r.watts * 1.5, set_)
    elseif spec.direct then
      -- no transformers: generator and load in the end poles' supply areas
      set_source(E(SRC, -2.5, y), r.watts)
      set_load(E(LOAD, last.position.x + (spec.load_dx or 2.5), last.position.y), r.watts * 1.5)
    else
      local up = plant(-5, y, r.watts)
      wire(up.pole_out, poles[1], set_)
      local down = feeder(last.position.x + 4, y, r.watts * 1.5, tier_for(r.watts))
      wire(last, down.pole_in, set_)
    end
    for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    S.rows[i] = {set = set_, watts = r.watts}
    local px = last.position.x
    local sink_x = spec.substations and px + 6.5 or (spec.direct or spec.tapped) and px + (spec.load_dx or 2.5)
      or px + 10.5
    local lx = spec.substations and -9 or (spec.direct or spec.tapped) and -5 or -14
    if r.tiles and spec.tiles_at then
      label("d" .. i, spec.tiles_at[1], y + spec.tiles_at[2], {text = {"line-loss-tips.tiles", r.tiles}, color = GREY,
        align = spec.tiles_align or "center"})
    end
    label("l1" .. i, lx, y - L(0.5), {align = "right", text = r.left})
    label("l2" .. i, lx, y + L(0.5), {align = "right", text = mw0(r.watts), color = GREY})
    -- under the sink (so the scene stays narrow and can zoom in)
    label("r1" .. i, sink_x, y + stack + 2 + L(0.5), {bold = true})
    label("r2" .. i, sink_x, y + stack + 2 + L(1.5), {})
  end
end
local function rows_update()
  for i, r in ipairs(S.rows) do
    local l = lost(r.set)
    local share = l / r.watts
    set("r1" .. i, MINUS .. pw(l), share_colour(share))
    set("r2" .. i, {"line-loss-tips.lost-to-wires", pct(share)}, share_colour(share))
  end
end

scenes[1] = {
  camera = {21, 0.5}, zoom = 0.76, no_bands = true,
  build = function()
    rows{
      direct = true, row_gap = 8,
      {pole = SMALL, span = 5, spans = 2, watts = 1e6, left = {"line-loss-tips.tiles", 10}},
      {pole = SMALL, span = 5, spans = 4, watts = 1e6, left = {"line-loss-tips.tiles", 20}},
      {pole = SMALL, span = 5, spans = 8, watts = 1e6, left = {"line-loss-tips.tiles", 40}},
    }
  end,
  update = rows_update,
}

scenes[2] = {
  camera = {22, 1}, zoom = 0.6, no_bands = true,
  build = function()
    rows{
      direct = true, tiles_at = {20, 1.8},
      {pole = SMALL, span = 5, spans = 8, tiles = 40, watts = 8e6, left = {"line-loss-tips.pole-small"}},
      {pole = MED, span = 8, spans = 5, tiles = 40, watts = 8e6, left = {"line-loss-tips.pole-medium"}},
      {pole = "substation", span = 10, spans = 4, tiles = 40, watts = 8e6, left = {"line-loss-tips.pole-substation"}},
    }
  end,
  update = rows_update,
}

-- Tip 4: straight 40-tile lines of big poles, compact substations at both ends
scenes[4] = {
  camera = {19, 0.5}, zoom = 0.62,
  build = function()
    rows{
      substations = true, row_gap = 9, tiles_at = {10, 2},
      {pole = BIG, span = 20, spans = 2, tiles = 40, watts = 50e6, left = ""},
      {pole = BIG, span = 20, spans = 2, tiles = 40, watts = 100e6, left = ""},
      {pole = BIG, span = 20, spans = 2, tiles = 40, watts = 200e6, left = ""},
    }
    for i = 1, 3 do set("l1" .. i, ""); S.labels["l2" .. i].color = WHITE end
  end,
  update = rows_update,
}

-- Tip 3: parallel lines (direct 36, medium 54, long 90 tiles); the direct line's
-- middle pole comes and goes
scenes[3] = {
  camera = {17, -11}, zoom = 0.55,
  build = function()
    local set_ = {}
    S.set = set_
    local b0 = E(BIG, 0, 0)
    local e0 = E(BIG, 36, 0)
    local up = plant(-7, 0, 200e6)
    local wl0 = wire(up.pole_out, b0)     -- links to the plant and feeder: painted, not in the loss
    S.medium = chain(BIG, {{6, -9}, {18, -9}, {30, -9}}, set_)
    S.long = chain(BIG, {{0, -13.5}, {0, -27}, {18, -27}, {36, -27}, {36, -13.5}}, set_)
    wire(b0, S.medium[1], set_); wire(S.medium[3], e0, set_)
    wire(b0, S.long[1], set_); wire(S.long[5], e0, set_)
    S.mw = {S.medium[1].unit_number, S.medium[2].unit_number}
    S.lw = {S.long[2].unit_number, S.long[3].unit_number}
    S.b0, S.e0 = b0, e0
    local down = feeder(40, 0, 300e6, "medium", nil, nil, nil, 200e6)
    local wl1 = wire(e0, down.pole_in)
    for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    S.paint_wires[#S.paint_wires + 1] = wl0
    S.paint_wires[#S.paint_wires + 1] = wl1
    label("gen", -13.5, 5 + L(0.5), {text = "200 MW"})
    label("direct", 18, -L(0.8), {bold = true})
    label("medium", 18, -9 - L(0.8), {bold = true})
    label("long", 18, -27 - L(0.8), {bold = true})
    label("r1", 46.5, 5 + L(0.5), {bold = true})
    label("r2", 46.5, 5 + L(1.5), {})
    S.phase = 0
  end,
  phase = function(n)          -- 0: two lines; 1: direct line complete
    if n == 1 then
      local m = E(BIG, 18, 0, "mid")
      S.dw = {wire(S.b0, m, S.set), wire(m, S.e0, S.set)}
      for _, w in ipairs(S.dw) do S.paint_wires[#S.paint_wires + 1] = w end
    else
      destroy_group("mid")
      S.dw = nil
    end
  end,
  phases = 2, hold = 600,
  update = function()
    local function f(units) return flow{a = units[1], b = units[2]} end
    local fmax = flow_max()
    local function show(id, v) set(id, mw0(v), flow_colour(v / fmax)) end
    show("medium", f(S.mw))
    show("long", f(S.lw))
    if S.dw then show("direct", flow(S.dw[1])) else set("direct", "") end
    local l = lost(S.set)
    set("r1", MINUS .. pw(l), share_colour(l / 200e6))
    set("r2", {"line-loss-tips.lost-to-wires", pct(l / 200e6)}, share_colour(l / 200e6))
  end,
}

-- Tip 5: central against spread generation, 60 tiles of big poles; feeders above
-- the line at both ends, generators below (two steam engines in the middle, or one
-- near each end)
scenes[5] = {
  camera = {31, 0}, zoom = 0.49,
  build = function()
    local function grid(y, gens)
      local set_ = {}
      local poles = chain(BIG, {{0, y}, {6, y}, {30, y}, {54, y}, {60, y}}, set_)
      local pl = feeder(0, y - 6, 150e6, "medium", nil, -1, nil, 100e6)
      local pr = feeder(60, y - 6, 150e6, "medium", nil, nil, nil, 100e6)
      wire(poles[1], pl.pole_in, set_)
      wire(poles[5], pr.pole_in, set_)
      for _, g in ipairs(gens) do
        local p = poles[g.i].position
        local n = subs_for(g.w)
        local up = plant(p.x, y + 6, g.w, nil, "medium", nil, nil, nil, n)
        wire(up.pole_out, poles[g.i], set_)
        for k = 1, n do
          label("g" .. y .. g.i .. k, p.x - 9, y + 6 + 3 * (k - 1), {text = mw0(g.w / n), align = "right"})
        end
      end
      for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
      label("r1" .. y, 66.5, y - 4 + L(0.5), {bold = true})     -- under the right sink
      label("r2" .. y, 66.5, y - 4 + L(1.5), {})
      return set_, poles
    end
    S.top = grid(-11, {{i = 3, w = 200e6, n = 1}})
    local poles
    S.bottom, poles = grid(11, {{i = 2, w = 100e6, n = 1}, {i = 4, w = 100e6, n = 1}})
    S.mid = {a = poles[2].unit_number, b = poles[3].unit_number}
    label("mid", 18, 11 - L(0.8), {})
  end,
  update = function()
    for _, g in ipairs({{S.top, -11}, {S.bottom, 11}}) do
      local l = lost(g[1])
      set("r1" .. g[2], MINUS .. pw(l), share_colour(l / 200e6))
      set("r2" .. g[2], {"line-loss-tips.lost-to-wires", pct(l / 200e6)}, share_colour(l / 200e6))
    end
    local f = flow(S.mid)
    set("mid", mw0(f), flow_colour(f / flow_max()))
  end,
}

-- Tip 6: solar by day, steam takes over at night
scenes[6] = {
  camera = {30, 4}, zoom = 0.47,
  build = function()
    local set_ = {}
    S.set = set_
    local pts = {}
    for k = 0, 4 do pts[#pts + 1] = {k * 15, 0} end
    local poles = chain(BIG, pts, set_)
    local pl = feeder(0, 6, 100e6, "medium", nil, -1)
    local pr = feeder(60, 6, 100e6, "medium")
    wire(poles[1], pl.pole_in, set_)
    wire(poles[5], pr.pole_in, set_)
    local up1, up2
    up1, S.solar = plant(15, 6, 100e6, SOLAR, "medium")
    up2, S.steam = plant(45, 6, 400e6, nil, "medium", nil, nil, 210e6)
    wire(up1.pole_out, poles[2], set_)
    wire(up2.pole_out, poles[4], set_)
    label("solar", 8.5, 8 + L(0.5), {})
    label("steam", 38.5, 11 + L(0.5), {})
    label("ll", -6.5, 8 + L(0.5), {text = {"line-loss-tips.load", "100 MW"}})
    label("lr", 66.5, 8 + L(0.5), {text = {"line-loss-tips.load", "100 MW"}})
    S.spans = {}
    for k = 1, 4 do
      local w = set_[k]
      S.spans[k] = w
      local x, y = mid(w)
      label("s" .. k, x, y - L(0.8), {bold = true})
    end
    for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    label("r1", 30, 6 + L(0.5), {bold = true})
    label("r2", 30, 6 + L(1.5), {})
  end,
  phases = 2, hold = 600,
  phase = function(n) set_source(S.solar, n == 0 and 100e6 or 0) end,
  update = function()
    local fmax = flow_max()
    for k, w in ipairs(S.spans) do
      local f = flow(w)
      set("s" .. k, mw0(f), flow_colour(f / fmax))
    end
    set("solar", {"line-loss-tips.solar", mw0(output_of(S.solar))})
    set("steam", {"line-loss-tips.steam", mw0(output_of(S.steam))})
    local l = lost(S.set)
    set("r1", MINUS .. pw(l), share_colour(l / 200e6))
    set("r2", {"line-loss-tips.lost-to-wires", pct(l / 200e6)}, share_colour(l / 200e6))
  end,
}

-- explosion marks: a red cross where a tracked pole died
local function crosses()
  for _, p in pairs(S.watch or {}) do
    if not p.e.valid and not p.mark then
      p.mark = rendering.draw_text{text = "✕", surface = surf, target = p.pos, color = RED,
        scale = S.text * 2, alignment = "center", vertical_alignment = "middle", font = "default-large-bold"}
    end
  end
end
local function watch(e) S.watch[#S.watch + 1] = {e = e, pos = e.position} end
local function clear_crosses()
  for _, p in pairs(S.watch or {}) do if p.mark and p.mark.valid then p.mark.destroy() end end
  S.watch = {}
end

-- Tip 7: a fork on a medium pole explodes; two transformers don't
scenes[7] = {
  camera = {35, -2}, zoom = 0.37,
  overload = true,
  build = function()
    -- top: rebuilt every loop
    S.top_y, S.bot_y = -13, 13
    -- bottom: two Small transformers, one per branch
    local y = S.bot_y
    local set_ = {}
    S.bset = set_
    local line = chain(BIG, {{0, y}, {20, y}, {40, y}}, set_)
    local up
    up, S.bgen = plant(-5, y, 200e6, nil, nil, nil, nil, 90e6)
    wire(up.pole_out, line[1], set_)
    S.bspans = {set_[1], set_[2]}
    S.btr = {}
    for i, dy in ipairs({-5, 5}) do
      local _, parts = transformer("small", 44, y + dy)
      wire(line[3], parts.pole_in, set_)
      local branch = chain(MED, {{48, y + dy}, {57, y + dy}, {66, y + dy}}, set_)
      wire(parts.pole_out, branch[1], set_)
      load(branch[3], 3, 0, 40e6)
      S.btr[i] = parts
      label("bt" .. i, 44, y + dy - L(0.8), {})
      label("bs" .. i, 72, y + dy, {align = "left", text = {"line-loss-tips.sink", "40 MW"}})
    end
    label("bcap", 20, y - 4 - L(1.2), { text = {"line-loss-tips.two-transformers"}, bold = true})
    label("bverdict", 20, y - 4, {text = {"line-loss-tips.no-explosions"}, color = GREEN})
    label("bgen", -11.5, y + 2 + L(0.5), {})
    label("bf1", 10, y - L(0.6), {bold = true}); label("bf2", 30, y - L(0.6), {bold = true})
    label("tcap", 20, S.top_y - 4 - L(1.2), { text = {"line-loss-tips.fork-medium"}, bold = true})
    label("tverdict", 20, S.top_y - 4, {color = RED})
    label("tgen", -6.5, S.top_y + 2 + L(0.5), {})
    label("tf1", 10, S.top_y - L(0.6), {bold = true}); label("tf2", 30, S.top_y - L(0.6), {bold = true})
    label("fork", 44, S.top_y - 2.5, {bold = true, color = RED})
    for i, dy in ipairs({-9, 9}) do label("ts" .. i, 72, S.top_y + dy, {align = "left"}) end
  end,
  phases = 2, hold = 360,
  phase = function(n)
    if n ~= 0 then return end
    destroy_group("top")
    clear_crosses()
    local y = S.top_y
    local set_ = {}
    S.tset = set_
    local line = chain(BIG, {{0, y}, {20, y}, {40, y}}, set_, "top")
    S.tgen = pickup(line[1], 200e6, "top")
    S.tspans = {set_[1], set_[2]}
    local fork = E(MED, 44, y, "top")
    wire(line[3], fork, set_)
    S.fork = fork
    watch(fork)
    S.sinks = {}
    for i, dy in ipairs({-9, 9}) do
      local branch = chain(MED, {{44, y + dy}, {53, y + dy}, {62, y + dy}}, set_, "top")
      wire(fork, branch[1], set_)
      for _, p in ipairs(branch) do watch(p) end
      S.sinks[i] = load(branch[3], 3, 0, 40e6, nil, "top")
    end
    S.paint_wires = {}
    for _, w in ipairs(S.bset) do S.paint_wires[#S.paint_wires + 1] = w end
    for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    for _, o in pairs(S.paint or {}) do if o.valid then o.destroy() end end
    S.paint = {}
    init_wire_graph()
  end,
  update = function()
    crosses()
    local fmax = flow_max()
    local function show(id, w) local f = flow(w) set(id, mw0(f), flow_colour(f / fmax)) end
    show("tf1", S.tspans[1]); show("tf2", S.tspans[2])
    show("bf1", S.bspans[1]); show("bf2", S.bspans[2])
    set("tgen", mw0(output_of(S.tgen))); set("bgen", mw0(output_of(S.bgen)))
    local dead = not (S.fork and S.fork.valid)
    set("fork", dead and "" or mw0(80e6) .. " > " .. mw0(line_loss_pole_rating(S.fork) or 0))
    for i = 1, 2 do
      set("ts" .. i, dead and {"line-loss-tips.sink-dark", "40 MW"} or {"line-loss-tips.sink", "40 MW"}, dead and RED or WHITE)
      local loss = tr_stats(S.btr[i])
      set("bt" .. i, MINUS .. pw(loss))
    end
    set("tverdict", dead and {"line-loss-tips.fork-explodes"} or "")
  end,
}

-- Tip 8: transformer efficiency by tier, with the loss curves drawn in the world
local LOADS8 = {1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 1500, 1000, 500, 200, 100, 50, 20, 10, 5, 2}
-- chart: x log 0.5 MW..2 GW over [24, 48], y 0..10% over [7, -7]
local CH8 = {x0 = 24, x1 = 48, y0 = 7, y1 = -7, pmin = 0.5e6, span = 4000}
local function X8(p) return CH8.x0 + (CH8.x1 - CH8.x0) * math.log(p / CH8.pmin) / math.log(CH8.span) end
local function Y8(v) return CH8.y0 + (CH8.y1 - CH8.y0) * math.min(v, 0.1) / 0.1 end
-- loss share of a tier passing p W: size factor times (no-load c·S/p + load k·p/S)
local function loss8(tier, p)
  local St = TIER_S[tier]
  return tiers_.size_factor(St) * (S.c * St / p + S.k * p / St)
end
-- handover labels: whole MW, to the nearest 5 MW from 100 MW (123.7 reads 125)
local function mw8(w)
  local m = w / 1e6
  if m >= 100 then m = math.floor(m / 5 + 0.5) * 5 else m = math.floor(m + 0.5) end
  return string.format("%d MW", m)
end
scenes[8] = {
  camera = {21.5, 0}, zoom = 0.75,
  build = function()
    S.nets = {}
    for i, tier in ipairs({"small", "medium", "big"}) do
      local y = (i - 2) * 9
      local parts, _, win = plant(8, y, 2e9, nil, tier, nil, MED, nil, 1)   -- medium poles, no overload here
      local pole = E(MED, 12, y)
      local wout = wire(parts.pole_out, pole)
      local l = E(LOAD, 14.5, y)
      set_load(l, 5e6)
      S.nets[i] = {tier = tier, parts = parts, load = l, win = win, wout = wout}
      label("name" .. i, -1, y, {align = "right", text = TIER_NAME[tier] .. " LLT", bold = true, color = TIER_COLOUR[tier]})
      label("in" .. i, 4, y + 2 + L(0.5), {})          -- under the models
      label("out" .. i, 12, y + 2 + L(0.5), {})
      label("rate" .. i, 8, y + 2 + L(1.5), {color = GREY})
      label("loss" .. i, 17, y, {align = "left", bold = true, color = TIER_COLOUR[tier]})
      label("lossc" .. i, 17, y + L(1), {align = "left", color = GREY, text = {"line-loss-tips.transformer-loss"}})
    end

    local axis = {0.8, 0.8, 0.8}
    rendering.draw_line{surface = surf, from = {CH8.x0, CH8.y0}, to = {CH8.x1, CH8.y0}, color = axis, width = 2}
    rendering.draw_line{surface = surf, from = {CH8.x0, CH8.y0}, to = {CH8.x0, CH8.y1}, color = axis, width = 2}
    for _, v in ipairs({0.02, 0.04, 0.06, 0.08, 0.1}) do
      rendering.draw_line{surface = surf, from = {CH8.x0, Y8(v)}, to = {CH8.x1, Y8(v)}, color = {0.3, 0.3, 0.3}, width = 1}
      rendering.draw_text{text = string.format("%d%%", v * 100), surface = surf, target = {CH8.x0 - 0.5, Y8(v)},
        color = GREY, scale = S.text * 1.3, alignment = "right", vertical_alignment = "middle"}
    end
    for _, p in ipairs({1, 10, 100, 1000}) do
      rendering.draw_text{text = p .. " MW", surface = surf, target = {X8(p * 1e6), CH8.y0 + 1}, color = GREY,
        scale = S.text * 1.3, alignment = "center"}
    end
    rendering.draw_text{text = {"line-loss-tips.chart-x"}, surface = surf, target = {(CH8.x0 + CH8.x1) / 2, CH8.y0 + 3},
      color = GREY, scale = S.text * 1.3, alignment = "center"}
    rendering.draw_text{text = {"line-loss-tips.chart-y"}, surface = surf, target = {CH8.x0, CH8.y1 - 2.2},
      color = GREY, scale = S.text * 1.3, alignment = "left"}
    local s = storage.settings
    S.c, S.k = s.no_load or 0.005, s.copper or 0.02
    for _, tier in ipairs({"small", "medium", "big"}) do
      local prev
      for n = 0, 120 do
        local p = CH8.pmin * CH8.span ^ (n / 120)
        local v = loss8(tier, p)
        local pt = {X8(p), Y8(v)}
        if prev and v < 0.1 then
          rendering.draw_line{surface = surf, from = prev, to = pt, color = TIER_COLOUR[tier], width = 3}
        end
        prev = pt
      end
    end
    if S.c > 0 and S.k > 0 then
      -- each tier's best point: half its rating with the default settings
      for _, tier in ipairs({"small", "medium", "big"}) do
        local p = TIER_S[tier] * math.sqrt(S.c / S.k)
        local v = loss8(tier, p)
        if p > CH8.pmin and p < CH8.pmin * CH8.span then
          rendering.draw_circle{surface = surf, target = {X8(p), Y8(v)}, radius = 0.3, color = TIER_COLOUR[tier], filled = true}
          rendering.draw_text{text = pct(v), surface = surf, target = {X8(p), Y8(v) + 0.5}, color = TIER_COLOUR[tier],
            scale = S.text * 1.3, alignment = "center", font = "default-bold"}
        end
      end
      -- where neighbouring tiers cross: upgrading pays off above it
      for _, pair in ipairs({{"small", "medium"}, {"medium", "big"}}) do
        local p = tiers_.handover(TIER_S[pair[1]], TIER_S[pair[2]], S.c, S.k)
        if p then
          local x, y = X8(p), Y8(loss8(pair[1], p))
          rendering.draw_line{surface = surf, from = {x, y}, to = {x, CH8.y0}, color = GREY, width = 1,
            dash_length = 0.3, gap_length = 0.3}
          rendering.draw_circle{surface = surf, target = {x, y}, radius = 0.3, color = WHITE, filled = true}
          rendering.draw_text{text = mw8(p), surface = surf, target = {x, y - 1.6}, color = WHITE,
            scale = S.text * 1.3, alignment = "center", font = "default-bold"}
        end
      end
    end
  end,
  phases = #LOADS8, hold = 600,
  phase = function(n)
    local p = LOADS8[n + 1] * 1e6
    S.now = p
    for _, net in ipairs(S.nets) do set_load(net.load, p) end
    for _, o in pairs(S.marks or {}) do if o.valid then o.destroy() end end
    S.marks = {
      rendering.draw_line{surface = surf, from = {X8(p), CH8.y0}, to = {X8(p), CH8.y1}, color = WHITE, width = 1,
        dash_length = 0.5, gap_length = 0.5},
      rendering.draw_text{text = {"line-loss-tips.now", mw0(p)}, surface = surf, target = {X8(p) + 0.4, CH8.y0 - 1.6},
        color = WHITE, scale = S.text * 1.3, alignment = "left"},
    }
    for _, tier in ipairs({"small", "medium", "big"}) do
      S.marks[#S.marks + 1] = rendering.draw_circle{surface = surf, target = {X8(p), Y8(loss8(tier, p))}, radius = 0.3,
        color = TIER_COLOUR[tier], filled = true}
    end
  end,
  update = function()
    for i, net in ipairs(S.nets) do
      local loss, out, load_ = tr_stats(net.parts)
      set("in" .. i, mw0(flow(net.win)))
      set("out" .. i, mw0(flow(net.wout)))
      set("rate" .. i, {"line-loss-tips.of-rating", pct(load_, 0)}, load_ > 1 and RED or GREY)
      set("loss" .. i, out > 0 and pct(loss / out) or "")
    end
  end,
}

-- Tip 9: a Small near the load, a Big far away; then side by side
-- Tips 9, 13, 14: two parallel transformers feeding one 200 MW load, static. Tip 9:
-- same rating side by side; tip 13: different ratings side by side; tip 14: same
-- rating, one near the load and one far.
local function parallel_scene(tiers, far)
  return {
    camera = {31, 1}, zoom = 0.47,
    build = function()
      local set_ = {}
      S.set = set_
      S.grid = E(BIG, 0, 0)
      local up = plant(-5, 0, 2e9, nil, "big", nil, nil, 220e6)
      wire(up.pole_out, S.grid, set_)
      S.loadpole = E(BIG, 60, 0)
      if not far then
        S.bus = E(BIG, 50, 0)
        S.wload = wire(S.bus, S.loadpole, set_)
      end
      load(S.loadpole, 3, 0, 200e6)
      label("load", 63, 2 + L(0.5), {text = {"line-loss-tips.load", "200 MW"}})
      label("r1", 63, 2 + L(1.5), {bold = true})
      label("r2", 63, 2 + L(2.5), {})
      label("t1", 0, 0, {}); label("t2", 0, 0, {})
      label("tp1", 0, 0, {bold = true}); label("tp2", 0, 0, {bold = true})
    end,
    phases = 1, hold = 600,
    phase = function(n)
      destroy_group("t9")
      local set_ = {}
      S.tset = set_
      local e1, a, e2, b
      if far then
        -- grid line above with a short feed to each transformer, so only the output
        -- side differs: A next to the load, B ~50 tiles of wire away
        local g = chain(BIG, {{0, -8}, {25, -8}, {50, -8}}, set_, "t9")
        wire(S.grid, g[1], set_)
        e1, a = transformer(tiers[1], 52, 0, "t9")
        e2, b = transformer(tiers[2], 10, 6, "t9")
        wire(g[3], a.pole_in, set_)
        wire(g[1], b.pole_in, set_)
        local mid = E(BIG, 35, 6, "t9")
        wire(a.pole_out, S.loadpole, set_)
        wire(b.pole_out, mid, set_)
        wire(mid, S.loadpole, set_)
      else
        e1, a = transformer(tiers[1], 46, -4, "t9")
        e2, b = transformer(tiers[2], 46, 4, "t9")
        for _, parts in ipairs({a, b}) do
          local f = E(BIG, parts.position_in.x - 4, parts.position_in.y, "t9")
          wire(S.grid, f, set_)
          wire(f, parts.pole_in, set_)
        end
        wire(a.pole_out, S.bus, set_)
        wire(b.pole_out, S.bus, set_)
      end
      S.tr = {a, b}
      S.paint_wires = {}
      for _, w in ipairs(S.set) do S.paint_wires[#S.paint_wires + 1] = w end
      for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
      for _, o in pairs(S.paint or {}) do if o.valid then o.destroy() end end
      S.paint = {}
      for i, e in ipairs({e1, e2}) do         -- first above its transformer, second below
        local p = e.position
        local y1, y2 = p.y - 2.5 - L(1), p.y - 2.5
        if i == 2 then y1, y2 = p.y + 2, p.y + 2 + L(1) end
        local l, lp = S.labels["t" .. i], S.labels["tp" .. i]
        if l and l.valid then l.target = {p.x, y1} end
        if lp and lp.valid then lp.target = {p.x, y2} end
      end
      init_wire_graph()
    end,
    update = function()
      local total_t = 0
      for i, parts in ipairs(S.tr) do
        local loss, out, load_ = tr_stats(parts)
        total_t = total_t + loss
        set("tp" .. i, {"line-loss-tips.drawing", mw0(out)})
        local name = TIER_NAME[tiers[i]] .. (tiers[1] == tiers[2] and (i == 1 and " A" or " B") or "")
        set("t" .. i, {"", name, " ", {"line-loss-tips.of-rating", pct(load_, 0)}}, load_ > 1 and RED or WHITE)
      end
      local lw = lost(S.set) + lost(S.tset)
      set("r1", MINUS .. pw(total_t + lw))
      set("r2", {"line-loss-tips.t-plus-w", pw(total_t), pw(lw)})
    end,
  }
end
scenes[9] = parallel_scene({"medium", "medium"}, false)
scenes[13] = parallel_scene({"small", "big"}, false)
-- Tip 14: two Medium transformers feeding one 100 MW load over paths of the same length:
-- A steps down next to the load (its path is mostly big-pole wire), B at the far end
-- (its path is mostly substation wire). The split follows each whole path's resistance.
scenes[14] = {
  camera = {19, -1}, zoom = 0.62,
  build = function()
    local set_ = {}
    S.set = set_
    local grid = chain(BIG, {{0, -8}, {20, -8}, {40, -8}}, set_)
    local up = plant(-5, -8, 2e9, nil, "big", nil, nil, 110e6)
    wire(up.pole_out, grid[1], set_)
    local subs = chain(PICKUP, {{0, 4}, {10, 4}, {20, 4}, {30, 4}, {40, 4}}, set_)
    local _, b = transformer("medium", 0, -2)
    local _, a = transformer("medium", 40, -2)
    wire(grid[1], b.pole_in, set_); wire(b.pole_out, subs[1], set_)
    wire(grid[3], a.pole_in, set_); wire(a.pole_out, subs[5], set_)
    set_load(E(LOAD, 43.5, 4), 100e6)
    S.tr = {a, b}
    for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    label("t1", 44, -2 - L(0.5), {align = "left"}); label("tp1", 44, -2 + L(0.5), {align = "left", bold = true})
    label("t2", -4, -2 - L(0.5), {align = "right"}); label("tp2", -4, -2 + L(0.5), {align = "right", bold = true})
    label("load", 43.5, 6 + L(0.5), {text = {"line-loss-tips.load", "100 MW"}})
    label("r1", 43.5, 6 + L(1.5), {bold = true})
    label("r2", 43.5, 6 + L(2.5), {})
  end,
  update = function()
    local total_t = 0
    for i, parts in ipairs(S.tr) do
      local loss, out, load_ = tr_stats(parts)
      total_t = total_t + loss
      set("t" .. i, {"", i == 1 and "Medium A " or "Medium B ", {"line-loss-tips.of-rating", pct(load_, 0)}})
      set("tp" .. i, {"line-loss-tips.drawing", mw0(out)})
    end
    local lw = lost(S.set)
    set("r1", MINUS .. pw(total_t + lw))
    set("r2", {"line-loss-tips.t-plus-w", pw(total_t), pw(lw)})
  end,
}

-- Tip 10: switch a spare transformer off at night (circuit condition on A's power)
scenes[10] = {
  camera = {20, 1}, zoom = 0.6,
  build = function()
    local grid = E(BIG, 0, 0)
    local set_ = {}
    local up = plant(-5, 0, 2e9, nil, "big", nil, nil, 270e6)
    wire(up.pole_out, grid, set_)
    local bus = E(BIG, 30, 0)
    S.parts = {}
    for i, dy in ipairs({-5, 5}) do
      local a = E(BIG, 10, dy)
      wire(grid, a, set_)
      local _, parts = transformer("medium", 16, dy)
      wire(a, parts.pole_in, set_)
      wire(parts.pole_out, bus, set_)
      S.parts[i] = parts
      label("t" .. i, 16, dy - 2.5 - L(1), {})
      label("tp" .. i, 16, dy - 2.5, {bold = true})
    end
    local lp = E(BIG, 40, 0)
    S.wbus = wire(bus, lp, set_)
    S.load = load(lp, 3, 0, 260e6)
    for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    -- B switched by a circuit condition on A's power reading (signal P, kW)
    local a, b = S.parts[1].transformer, S.parts[2].transformer
    a.get_wire_connector(defines.wire_connector_id.circuit_red, true)
      .connect_to(b.get_wire_connector(defines.wire_connector_id.circuit_red, true), false)
    local cb = b.get_or_create_control_behavior()
    cb.circuit_enable_disable = true
    cb.circuit_condition = {first_signal = {type = "virtual", name = "signal-P"}, comparator = "≥", constant = 100000}
    label("load", 43, 2 + L(0.5), {})
    label("r1", 43, 2 + L(1.5), {bold = true})
  end,
  phases = 2, hold = 600,
  phase = function(n) S.draw = n == 0 and 260e6 or 40e6 set_load(S.load, S.draw) end,
  update = function()
    local total, out_ = 0, 0
    for i, parts in ipairs(S.parts) do
      local loss, out, load_ = tr_stats(parts)
      total, out_ = total + loss, out_ + out
      local on = parts.transformer.valid and parts.transformer.power_switch_state
      set("t" .. i, {"", i == 1 and "Medium A" or "Medium B", " ", on and {"line-loss-tips.of-rating", pct(load_, 0)}
        or {"line-loss-tips.off"}})
      set("tp" .. i, on and (mw0(out) .. "   " .. MINUS .. pw(loss)) or "", on and share_colour(out > 0 and loss / out or 0) or nil)
    end
    set("load", {"line-loss-tips.load", mw0(S.draw)})
    set("r1", MINUS .. pw(total) .. " (" .. pct(out_ > 0 and total / out_ or 0) .. ")")
  end,
}

-- Tip 11: linear, transformers, fork on a big pole (stacked)
local Y11 = {-16, 0, 16}
local function spans11(set_, y, ids)
  S.spans[#S.spans + 1] = {set_[1], ids[1]}
  S.spans[#S.spans + 1] = {set_[2], ids[2]}
  label(ids[1], 10, y - L(0.6), {bold = true}); label(ids[2], 30, y - L(0.6), {bold = true})
end
scenes[11] = {
  camera = {37, 0}, zoom = 0.42,
  overload = true,
  build = function()
    S.spans, S.fixed = {}, {}
    -- Transformers: built once
    local y = Y11[2]
    local set_ = S.fixed
    local line = chain(BIG, {{0, y}, {20, y}, {40, y}}, set_)
    local up = plant(-5, y, 200e6, nil, nil, nil, nil, 70e6)
    wire(up.pole_out, line[1], set_)
    spans11(set_, y, {"f3", "f4"})
    for _, dy in ipairs({-5, 5}) do
      local _, parts = transformer("small", 44, y + dy)
      wire(line[3], parts.pole_in, set_)
      local br = chain(MED, {{48, y + dy}, {54, y + dy}}, set_)
      wire(parts.pole_out, br[1], set_)
      load(br[2], 3, 0, 32.5e6)
    end
    -- Fork on a big pole: built once
    y = Y11[3]
    local n0 = #set_
    local fl = chain(BIG, {{0, y}, {20, y}, {40, y}}, set_)
    pickup(fl[1], 200e6)
    spans11({set_[n0 + 1], set_[n0 + 2]}, y, {"f5", "f6"})
    for _, dy in ipairs({-5, 5}) do
      local br = chain(MED, {{44, y + dy}, {50, y + dy}, {56, y + dy}}, set_)
      wire(fl[3], br[1], set_)
      load(br[3], 3, 0, 32.5e6)
    end
    local caps = {"linear", "transformers", "fork-big"}
    local ok = {{false, false}, {true, true}, {false, true}}     -- {PO, Line loss}
    local function mark(v) return v and "✓" or "✗", v and GREEN or RED end
    for i, yy in ipairs(Y11) do
      label("c" .. i, 20, yy - 4 - L(1.2), {bold = true, text = {"line-loss-tips." .. caps[i]}})
      local m1, c1 = mark(ok[i][1])
      local m2, c2 = mark(ok[i][2])
      label("po" .. i, 19, yy - 4, {align = "right", text = "PO " .. m1, color = c1})
      label("ll" .. i, 21, yy - 4, {align = "left", text = "Line loss " .. m2, color = c2})
    end
    label("over", 62, Y11[1] - 2.5, {bold = true, color = RED})
  end,
  phases = 2, hold = 600,
  phase = function(n)
    if n ~= 0 then return end
    destroy_group("lin")
    clear_crosses()
    local y = Y11[1]
    local set_ = {}
    local line = chain(BIG, {{0, y}, {20, y}, {40, y}}, set_, "lin")
    pickup(line[1], 200e6, "lin")
    local pts = {}
    for k = 0, 6 do pts[#pts + 1] = {44 + k * 6, y} end
    local med = chain(MED, pts, set_, "lin")
    wire(line[3], med[1], set_)
    for _, p in ipairs(med) do watch(p) end
    load(med[4], 0, 3, 32.5e6, nil, "lin")
    load(med[7], 3, 0, 32.5e6, nil, "lin")
    for i = #S.spans, 1, -1 do if S.spans[i][2] == "f1" or S.spans[i][2] == "f2" then table.remove(S.spans, i) end end
    spans11(set_, y, {"f1", "f2"})
    S.paint_wires = {}
    for _, w in ipairs(S.fixed) do S.paint_wires[#S.paint_wires + 1] = w end
    for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    for _, o in pairs(S.paint or {}) do if o.valid then o.destroy() end end
    S.paint = {}
    init_wire_graph()
  end,
  update = function()
    crosses()
    local fmax = flow_max()
    for _, sp in ipairs(S.spans) do
      local w = sp[1]
      local f = (w.ea.valid and w.eb.valid) and flow(w) or 0
      set(sp[2], mw0(f), flow_colour(f / fmax))
    end
    local any_dead = false
    for _, p in pairs(S.watch) do if not p.e.valid then any_dead = true end end
    local ref = S.watch[1] and S.watch[1].e
    set("over", any_dead and "" or mw0(65e6) .. " > " .. mw0(ref and ref.valid and line_loss_pole_rating(ref) or 0))
  end,
}

-- Tip 12: tight pole ratings
-- Tip 12: two islands carrying 200 MW, each fed by two 100 MW generator networks on
-- compact substations. Tight ratings are a map setting, so the scene runs with them on;
-- the top island is labelled against the default ratings (one big-pole line), the
-- bottom one against the tight ratings (two parallel lines). No explosions.
scenes[12] = {
  camera = {21, 5.5}, zoom = 0.42,
  build = function()
    settings.global["line-loss-tight-ratings"] = {value = true}
    S.lines = {}
    -- one island: n parallel big-pole lines (y list), each fed at its own first pole by
    -- generator networks on compact substations (as many as the rating needs), all
    -- ending at one Medium transformer and a 190 MW load
    local function island(ys, plain, cap_key)
      local set_ = {}
      local per_line = 200e6 / #ys
      local lasts = {}
      for _, y in ipairs(ys) do
        local l = chain(BIG, {{0, y}, {20, y}, {40, y}}, set_)
        local w1, w2 = set_[#set_ - 1], set_[#set_]       -- the middle pole's two wires
        local n = subs_for(per_line, not plain)
        for k = 1, n do
          local yy = y + 3 * (k - 1) - 1.5 * (n - 1)
          wire(E(PICKUP, -4, yy), l[1], set_)
          set_source(E(SRC, -6.5, yy), per_line / n)
        end
        label("g" .. y, -9.5, y, {align = "right", text = n .. " × " .. mw0(per_line / n)})
        lasts[#lasts + 1] = l[3]
        S.lines[#S.lines + 1] = {e = l[2], plain = plain, wires = {w1, w2}}
        label("p" .. #S.lines, 20, y + 1, {bold = true})
      end
      local ym = (ys[1] + ys[#ys]) / 2
      local nl = subs_for(190e6, not plain)
      local d = feeder(44, ym - 1.5 * (nl - 1), 190e6, "medium", nil, nil, nil, nil, nl)
      for _, last in ipairs(lasts) do wire(last, d.pole_in, set_) end
      label(cap_key, 20, ys[1] - 4.5, {bold = true, text = {"line-loss-tips." .. cap_key}})
      label("load" .. cap_key, 50.5, ym + 1.5 * (nl - 1) + 2 + L(0.5), {text = {"line-loss-tips.load", "190 MW"}})
      for _, w in ipairs(set_) do S.paint_wires[#S.paint_wires + 1] = w end
    end
    S.paint_wires = {}
    island({-10}, true, "default-ratings")
    island({6, 14, 22}, false, "tight")
  end,
  update = function()
    for i, t in ipairs(S.lines) do
      if t.e.valid then
        local f = 0
        for _, w in ipairs(t.wires) do if w then f = math.max(f, flow(w)) end end
        local r = (t.plain and line_loss_pole_rating_plain(t.e) or line_loss_pole_rating(t.e)) or 0
        local x = r > 0 and f / r or 0
        set("p" .. i, mw0(f) .. " / " .. mw0(r), x > 1 and RED or flow_colour(x))
      end
    end
  end,
}

-- Driver ------------------------------------------------------------------------------

-- The scene's ground: lab tiles, nothing else. New chunks come as lab tiles; the
-- chunks generated before the scene are cleared and retiled.
local function prepare(cx, cy, zoom, half_w, half_h)
  surf = game.surfaces[1]
  surf.always_day = true
  local x1, y1 = math.floor((cx - half_w) / 32), math.floor((cy - half_h) / 32)
  local x2, y2 = math.floor((cx + half_w) / 32), math.floor((cy + half_h) / 32)
  local old = {}
  for x = x1, x2 do
    for y = y1, y2 do
      if surf.is_chunk_generated{x, y} then old[#old + 1] = {x, y} end
    end
  end
  -- a simulation's map is small: past it nothing is drawn (black, with the last
  -- frame left over); unlimited size, lab tiles for every new chunk
  pcall(function()
    local mgs = surf.map_gen_settings
    mgs.width, mgs.height = 0, 0
    surf.map_gen_settings = mgs
  end)
  surf.generate_with_lab_tiles = true
  for x = x1, x2 do
    for y = y1, y2 do surf.request_to_generate_chunks({x * 32 + 16, y * 32 + 16}, 0) end
  end
  surf.force_generate_chunk_requests()
  for _, c in ipairs(old) do
    local area = {{c[1] * 32, c[2] * 32}, {c[1] * 32 + 32, c[2] * 32 + 32}}
    for _, e in pairs(surf.find_entities_filtered{area = area}) do
      if e.valid and e.type ~= "character" then e.destroy() end
    end
    local tiles = {}
    for x = c[1] * 32, c[1] * 32 + 31 do
      for y = c[2] * 32, c[2] * 32 + 31 do
        tiles[#tiles + 1] = {name = ((x + y) % 2 == 0) and "lab-dark-1" or "lab-dark-2", position = {x, y}}
      end
    end
    surf.set_tiles(tiles)
  end
  if game.simulation then
    game.simulation.camera_position = {cx, cy}
    game.simulation.camera_zoom = zoom
  end
end

local function start(n)
  local scene = scenes[n]
  if not scene then return end
  storage.ll_tips = {n = n, t = 0, ents = {}, groups = {}, labels = {}, watch = {}, paint_wires = {}, phase = -1,
    overload = scene.overload}
  S = storage.ll_tips
  -- the simulation runs with the current map settings (the tips follow them; saves at
  -- old defaults are moved once by migrations.lua)
  if line_loss_read_settings then line_loss_read_settings() end
  S.text = 0.9 / scene.zoom
  S.zoom = scene.zoom
  S.no_bands = scene.no_bands
  local half_w = 0.5 * 30 / scene.zoom + 10
  local half_h = 0.5 * 17 / scene.zoom + 10
  prepare(scene.camera[1], scene.camera[2], scene.zoom, half_w, half_h)
  scene.build()
  init_wire_graph()
end

function tips_tick(tick)
  S = storage.ll_tips
  if not S then return end
  local scene = scenes[S.n]
  surf = game.surfaces[1]
  if scene.phase then
    local hold = scene.hold or 900
    local p = math.floor(S.t / hold) % (scene.phases or 1)
    if p ~= S.phase then
      S.phase = p
      S.arm_t = S.t + 240           -- pole overloads destroy only 4 s into a phase
      scene.phase(p)
      init_wire_graph()
    end
  end
  S.t = S.t + 1
  -- the hidden loads only show in the network statistics once they have drawn power:
  -- one rebuild after 2 s so the topology places them at their poles
  if S.t == 120 then init_wire_graph() end
  if tick % 60 == 0 then storage.kirchhoff_quick = true end   -- a solve every second (small scenes)
  for unit, m in pairs(S.src or {}) do     -- meter and refill the sources
    if m.e.valid then
      m.acc = m.acc + math.max(m.size - m.e.energy, 0)
      m.e.energy = m.size
    else
      S.src[unit] = nil
    end
  end
  if tick % UPDATE == 0 then
    for _, m in pairs(S.src or {}) do m.out, m.acc = m.acc * 60 / UPDATE, 0 end
    scene.update()
    if not S.no_bands and S.paint_wires and #S.paint_wires > 0 then paint() end
  end
end

remote.add_interface("line-loss-tips", {start = start})
