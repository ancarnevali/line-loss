-- The solve: every REFRESH ticks, each network's flows and line losses.
--
--   1. Loads: each pole's machine load: the machines of each type in its
--      supply area, each weighing its type's live draw on the network
--      (consumption of the type / machines of it found); an even spread over
--      the poles with a supply area when no machine was found.
--   2. Injections: transformer outputs supply what they deliver (+); transformer
--      inputs draw their throughput plus their inefficiency (-) (core loss is
--      fixed and stays out of the flows); generators supply what each type made
--      on the network (statistics), spread over the poles picking up that type
--      by rated output; accumulators charging draw, by rated input. Loads are
--      scaled to the supply.
--   3. Potentials: G V = P with the network's Cholesky factor (topology.lua):
--      a forward and a backward substitution, exact; the residual |G V - P| / |P|
--      is kept as a check. Networks too big for a factor: conjugate gradient on
--      their loops, the peeled trees solved exactly.
--   4. Flows (V_a - V_b) / cost, and each wire's I²R loss: a share
--      per_tile x cost x (FLOOR + (1 - FLOOR) x flow / P_ref) of its power.
--   5. Who pays: forward along the flows, the loss per unit of power reaching
--      each node; backward, each wire's loss charged to the power on it, up to
--      the sources in proportion. Transformers pay through their "Line loss"
--      consumer (transformers.lua), generators through theirs
--      (generation-loss.lua). Each transformer input gets the loss on the power
--      reaching it and where that power came from (panels, hover).
--
-- The job (topology stages when the wires changed, then these stages) runs
-- WORK units a tick, all state in storage. Multiplayer: every order that
-- decides a result is sorted; the profiler is display-only and kept outside
-- storage.

local REFRESH = 300
local QUICK_GAP = 60         -- quick re-solve after an overloaded pole died: at most this often
local START = 13              -- tick in the period a refresh starts
local FLOOR = 0.1             -- share of the plain per-tile loss a wire has at any load
local REBUILD_EVERY = 3600    -- also rebuilt on wire changes
local GEN_REBUILD = 1200      -- generators built or removed: rebuilt at most this often
local WORK = 2000             -- units per tick
local CG_MAX = 300
local CG_TOL = 1e-6
local LINE_LOSS_MAX = 0.95    -- the line keeps at least 5% of the power
-- Layout of the saved topology and job: a save made by an older build may hold
-- them in another shape (mid-refresh, too), so they are dropped and rebuilt
local FORMAT = 6     -- 5 (0.4.4): machines shared between poles (topo.mcov); 6 (0.4.9): gen_cap

local function kstate()
  storage.kirchhoff = storage.kirchhoff or {V = {}}
  return storage.kirchhoff
end

local lib = topology_lib
local node, wire_key = lib.node, lib.wire_key

solve_stages = {}

local function result(s, unit)
  local r = s.results[unit]
  if not r then r = {burn = 0}; s.results[unit] = r end
  return r
end

local function add_wire(wire_loads, a, b, w, lost, key)
  if w <= 0 then return end
  key = key or wire_key(a, b)
  local e = wire_loads[key]
  if e then
    e.w, e.f, e.lost = e.w + w, e.f + w, e.lost + lost
  else
    wire_loads[key] = {a = a, b = b, w = w, f = w, lost = lost}
  end
end

-- Machine loads -----------------------------------------------------------------
-- Each pole carries the machines in its supply area (counted at the topology
-- rebuild). A machine type's live weight is its consumption on the network
-- shared by how many of it are working now (map setting "Weight machines by
-- their working status", on by default: each machine's status read every
-- refresh; idle ones weigh their drain, the working ones the rest), or by how
-- many of it were found (setting off, or none of the type working).

---@param pole_out LuaEntity
---@return string[]?  consumer prototype names on the network
function line_loss_consumer_names(pole_out)
  local names = {}
  for name in pairs(get_network_loads(pole_out, game.tick).by_name) do
    -- accumulators charging are loads of their own (solve.lua)
    local proto = prototypes.entity[name]
    if proto and proto.type ~= "accumulator" then names[#names + 1] = name end
  end
  table.sort(names)
  return #names > 0 and names or nil
end

-- Statuses that draw full power; no status (lamps, ...) counts as working
local WORKING
local function status_of(m) return m.status end
local function working(m)
  if not WORKING then
    WORKING = {}
    for _, key in ipairs({"working", "low_power"}) do
      local v = defines.entity_status and defines.entity_status[key]
      if v then WORKING[v] = true end
    end
  end
  if not m.valid then return false end
  local ok, status = pcall(status_of, m)
  return not ok or status == nil or WORKING[status] == true
end

-- A machine's drain (W): what it draws while idle
local drain_cache = {}
local function drain_of(name)
  local v = drain_cache[name]
  if v then return v end
  v = 0
  local proto = prototypes.entity[name]
  local ok, d = pcall(function() return proto.electric_energy_source_prototype.drain end)
  if ok and type(d) == "number" then v = d * 60 end   -- J/tick -> W
  drain_cache[name] = v
  return v
end

-- Loads ------------------------------------------------------------------------

-- A network's load per pole: weights per machine type (even share if none)
local function network_load_info(s, topo, id, pole, tick)
  local info = s.comp_info[id]
  if info then return info end
  local comp = topo.comps[id]
  local loads = get_network_loads(pole, tick)
  local machines = math.max(0, loads.machines - (loads.charge or 0))
  info = {even = comp.supply > 0 and machines / comp.supply or 0}
  if comp.types and next(comp.types) then   -- (a topology from 0.3.0 has none)
    local weights, by_work, any = {}, {}, false
    local wtypes = s.wtypes and s.wtypes[id] or {}
    for name, count in pairs(comp.types) do
      local w = loads.by_name[name]
      local proto = prototypes.entity[name]
      if w and w > 0 and count > 0 and not (proto and proto.type == "accumulator") then
        local busy = wtypes[name] or 0
        if busy > 0 then
          -- idle machines draw their drain; the working ones share the rest
          local drain = drain_of(name)
          local idle = math.max(0, count - busy)
          weights[name] = math.max(drain, (w - idle * drain) / busy)
          by_work[name] = drain
        else
          weights[name] = w / count
        end
        any = true
      end
    end
    if any then info.weights, info.by_work = weights, by_work end
  end
  s.comp_info[id] = info
  return info
end

-- Status weighting: each pole's working machines by type, and per network
function solve_stages.status(job, budget)
  local s = job.s
  local topo = kstate().topo
  if not s then
    s = {poles = {}, i = 1, load = {}, comp_info = {}, wire_loads = {}, results = {}, pole_src = {}}
    for unit, c in pairs(topo.cls) do
      if c == "P" then s.poles[#s.poles + 1] = unit end
    end
    table.sort(s.poles)
    job.s = s
  end
  local mlist = topo.mlist
  if not (mlist and storage.settings.machine_status) then return 0, "loads" end
  s.work, s.wtypes = s.work or {}, s.wtypes or {}
  local used = 0
  while s.i <= #s.poles and used < budget do
    local unit = s.poles[s.i]
    s.i = s.i + 1
    used = used + 1
    local list, id = mlist[unit], topo.comp_of[unit]
    if list and id then
      local counts, totals = nil, s.wtypes[id] or {}
      s.wtypes[id] = totals
      for _, m in ipairs(list) do
        used = used + 2
        if working(m) then
          local name, share = m.name, 1 / (topo.mcov and topo.mcov[m.unit_number] or 1)
          counts = counts or {}
          counts[name] = (counts[name] or 0) + share
          totals[name] = (totals[name] or 0) + share
        end
      end
      s.work[unit] = counts
    end
  end
  if s.i > #s.poles then s.i = 1 return used, "loads" end
  return used
end

function solve_stages.loads(job, budget)
  local s = job.s
  local topo = kstate().topo
  if not s then return 0, "status" end
  local used = 0
  local work = s.work or {}
  while s.i <= #s.poles and used < budget do
    local unit = s.poles[s.i]
    s.i = s.i + 1
    used = used + 2
    local nd = node(unit)
    local id = topo.comp_of[unit]
    if id and nd and (nd.reach or 0) > 0 and nd.e and nd.e.valid then
      local info = network_load_info(s, topo, id, nd.e, job.start)
      local w = info.even
      if info.weights then
        w = 0
        local busy = work[unit] or {}
        for _, item in ipairs(topo.mcount and topo.mcount[unit] or {}) do
          local name = item[1]
          local x = info.weights[name]
          if x then
            local drain = info.by_work[name]
            if drain then
              local b = busy[name] or 0
              w = w + x * b + drain * math.max(0, item[2] - b)
            else
              w = w + x * item[2]
            end
          end
        end
      end
      if w > 0 then s.load[unit] = w end
    end
  end
  if s.i > #s.poles then s.poles, s.comp_info, s.work, s.wtypes = nil, nil, nil, nil return used, "inject" end
  return used
end

function solve_stages.inject(job)
  local s, topo = job.s, kstate().topo
  local transformers, net_of = storage.transformers, topo.net_of
  local inj_src, inj_load, src_of = {}, {}, {}
  for unit, info in pairs(topo.terminal) do
    local parts = net_of[unit] and transformers[info.unit]
    if parts then
      if info.out then
        inj_src[unit] = parts.p_deliv or 0
        src_of[unit] = info.unit
      else
        inj_load[unit] = (parts.p_out or 0) + (parts.ineff_burn or 0)
      end
    end
  end
  for unit, w in pairs(s.load) do
    if net_of[unit] then inj_load[unit] = (inj_load[unit] or 0) + w end
  end
  -- generators and accumulators, per electric network
  local gen_at, groups, ids = topo.gen_at, {}, {}
  for _, g in ipairs(topo.gen_units) do
    local id = net_of[g] and topo.comp_of[g]
    local nd = node(g)
    if id and nd and nd.e and nd.e.valid then
      local grp = groups[id]
      if not grp then
        grp = {pole = nd.e, list = {}, rated = {}, rated_in = 0}
        groups[id] = grp
        ids[#ids + 1] = id
      end
      grp.list[#grp.list + 1] = g
      local ga = gen_at[g]
      for _, item in ipairs(ga.cap_list) do grp.rated[item[1]] = (grp.rated[item[1]] or 0) + item[2] end
      grp.rated_in = grp.rated_in + (ga.ai or 0)
    end
  end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local grp = groups[id]
    local loads = get_network_loads(grp.pole, job.start)
    local made, charge = loads.gen_by_name or {}, loads.charge or 0
    for _, g in ipairs(grp.list) do
      local ga = gen_at[g]
      local w = 0
      for _, item in ipairs(ga.cap_list) do
        local name, rated = item[1], item[2]
        local total = grp.rated[name]
        if (made[name] or 0) > 0 and total > 0 then w = w + made[name] * rated / total end
      end
      if w > 0 then
        inj_src[g] = (inj_src[g] or 0) + w
        src_of[g] = "g" .. g
      end
      if charge > 0 and (ga.ai or 0) > 0 and grp.rated_in > 0 then
        inj_load[g] = (inj_load[g] or 0) + charge * ga.ai / grp.rated_in
      end
    end
  end
  s.inj_src, s.inj_load, s.src_of, s.load = inj_src, inj_load, src_of, nil
  s.net = 0
  return 10 + #topo.gen_units, "next_net"
end

function solve_stages.next_net(job)
  local s, topo = job.s, kstate().topo
  while true do
    s.net = s.net + 1
    local net = topo.nets[s.net]
    if not net then return 1, "hand" end
    local supply, demand = 0, 0
    for _, u in ipairs(net.nodes) do
      supply = supply + (s.inj_src[u] or 0)
      demand = demand + (s.inj_load[u] or 0)
    end
    if supply > 0 and demand > 0 then
      s.scale = supply / demand
      if #net.nodes >= 2 then return #net.nodes, net.chol and "chol_init" or "cg_init" end
      s.k, s.in_edges, s.out_edges = 1, {}, {}
      return 1, "flows"
    end
  end
end

-- true for a real number (not NaN, not ±inf)
function is_finite(v) return v == v and v ~= math.huge and v ~= -math.huge end

local function apply(net, v, out)   -- (net: a network's core)
  local n, ea, eb, eg = #net.nodes, net.ea, net.eb, net.eg
  for i = 1, n do out[i] = 0 end
  for k = 1, #ea do
    local i, j = ea[k], eb[k]
    local d = eg[k] * (v[i] - v[j])
    out[i] = out[i] + d
    out[j] = out[j] - d
  end
end

-- G^-1 · rhs with a net's stored factor (grounded at node 1), a budget at a time:
-- forward then backward substitution. cs = {y = rhs (by node index), p, back};
-- returns used, done (y then holds the solution, y[1] = 0). Used by the solve, the
-- marginal loss and the split.
local function z_column(net, cs, budget)
  local c = net.chol
  local ord, dk, ptr, li, lv = c.ord, c.dk, c.ptr, c.li, c.lv
  local y, used = cs.y, 0
  cs.p = cs.p or 1
  if not cs.back then
    local p = cs.p
    while p <= #ord and used < budget do
      local k = ord[p]
      local yk = y[k]
      local q1, q2 = ptr[p], ptr[p + 1] - 1
      if yk ~= 0 then for q = q1, q2 do local j = li[q]; y[j] = y[j] - lv[q] * yk end end
      y[k] = yk / dk[p]
      used = used + 2 + q2 - q1
      p = p + 1
    end
    cs.p = p
    if p > #ord then cs.back, cs.p = true, #ord end
  end
  if cs.back then
    local p = cs.p
    while p >= 1 and used < budget do
      local k = ord[p]
      local v = y[k]
      local q1, q2 = ptr[p], ptr[p + 1] - 1
      for q = q1, q2 do v = v - lv[q] * y[li[q]] end
      y[k] = v
      used = used + 2 + q2 - q1
      p = p - 1
    end
    cs.p = p
    if p < 1 then y[1] = 0 return used, true end
  end
  return used, false
end

-- Sparse Cholesky solve: forward substitution (with the pivots), backward
-- substitution; then the residual |G V - P| / |P| as a check
function solve_stages.chol_init(job)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local y, b = {}, {}
  for i, u in ipairs(net.nodes) do
    local v = (s.inj_src[u] or 0) - (s.inj_load[u] or 0) * s.scale
    y[i], b[i] = v, v
  end
  s.ch = {y = y, b = b}
  return #net.nodes, "chol"
end

-- One record per solved network (0.4.9): what its potentials (st.V) were computed
-- from. Written by the solve only, next to V, so a reader gets numbers from one solve
-- and never rebuilds the solve's conventions (load scaling). draw = the load put on
-- each transformer input pin; built = the topology the net id belongs to.
local function record_solved(job, st, net)
  local s, terminal = job.s, st.topo.terminal
  local draw = {}
  for _, u in ipairs(net.nodes) do
    local info = terminal[u]
    if info and not info.out then draw[u] = (s.inj_load[u] or 0) * s.scale end
  end
  st.solved = st.solved or {}
  st.solved[s.net] = {tick = job.start, built = st.built, scale = s.scale, draw = draw}
end

function solve_stages.chol(job, budget)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local ch = s.ch
  local used, done = z_column(net, ch, budget)
  if not done then return used end
  -- done: potentials (the ground at 0), and the residual
  local y, li = ch.y, net.chol.li
  local V, nodes = st.V, net.nodes
  for i, u in ipairs(nodes) do V[u] = y[i] end
  record_solved(job, st, net)
  local Ax = {}
  apply(net, y, Ax)
  local rr, bb = 0, 0
  for i = 2, #nodes do
    local r = ch.b[i] - Ax[i]
    rr, bb = rr + r * r, bb + ch.b[i] * ch.b[i]
  end
  s.netstats = s.netstats or {}
  s.netstats[#s.netstats + 1] = {net = s.net, unit = nodes[1], nodes = #nodes, method = "chol", entries = #li,
    residual = bb > 0 and math.sqrt(rr / bb) or 0, converged = true}
  s.ch = nil
  s.k, s.in_edges, s.out_edges = 1, {}, {}
  return used + #net.ea + 2 * #nodes, "flows"
end

-- PCG on the grounded Laplacian of the core (its first node at 0); the
-- peeled tree parts add their subtrees' injections to the node they hang from
function solve_stages.cg_init(job)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local nodes, V, core, peel = net.nodes, st.V, net.core, net.peel
  local full = {}
  for i = 1, #nodes do
    local u = nodes[i]
    full[i] = (s.inj_src[u] or 0) - (s.inj_load[u] or 0) * s.scale
  end
  local pi, pj = peel.i, peel.j
  for k = 1, #pi do full[pj[k]] = full[pj[k]] + full[pi[k]] end
  s.sub = full                        -- (peeled nodes: their subtree's injection)
  local cn, diag = core.nodes, core.diag
  local n = #cn
  local x, b, Ax, r, z, p = {}, {}, {}, {}, {}, {}
  for c = 1, n do
    x[c] = V[nodes[cn[c]]] or 0
    b[c] = full[cn[c]]
  end
  local x1 = x[1]
  for c = 1, n do x[c] = x[c] - x1 end
  apply(core, x, Ax)
  local rz, rr, bb = 0, 0, 0
  r[1], z[1], p[1] = 0, 0, 0
  for i = 2, n do
    local ri = b[i] - Ax[i]
    r[i], z[i] = ri, diag[i] * ri
    p[i] = z[i]
    rz, rr, bb = rz + ri * z[i], rr + ri * ri, bb + b[i] * b[i]
  end
  s.cg = {x = x, r = r, z = z, p = p, rz = rz, rr = rr, tol = CG_TOL * CG_TOL * bb, it = 0}
  return #nodes + #pi + #core.ea + n, "cg"
end

function solve_stages.cg(job, budget)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local core = net.core
  local cg, n, diag = s.cg, #core.nodes, core.diag
  local x, r, z, p = cg.x, cg.r, cg.z, cg.p
  local cost = #core.ea + 2 * n
  local used, Ap = 0, {}
  while cg.rr > cg.tol and cg.it < CG_MAX and used < budget do
    cg.it = cg.it + 1
    used = used + cost
    apply(core, p, Ap)
    local pAp = 0
    for i = 2, n do pAp = pAp + p[i] * Ap[i] end
    if pAp <= 0 then cg.it = CG_MAX break end
    local alpha = cg.rz / pAp
    local rz_new, rr = 0, 0
    for i = 2, n do
      x[i] = x[i] + alpha * p[i]
      local ri = r[i] - alpha * Ap[i]
      r[i] = ri
      local zi = diag[i] * ri
      z[i] = zi
      rz_new, rr = rz_new + ri * zi, rr + ri * ri
    end
    local beta = rz_new / cg.rz
    for i = 2, n do p[i] = z[i] + beta * p[i] end
    cg.rz, cg.rr = rz_new, rr
  end
  if cg.rr <= cg.tol or cg.it >= CG_MAX then
    local V, nodes, cn = st.V, net.nodes, core.nodes
    for c = 1, n do V[nodes[cn[c]]] = x[c] end
    -- peeled nodes, from the core outwards: their subtree's injection flows
    -- over the wire to the node they hang from
    local peel, sub = net.peel, s.sub
    local pi, pj, pg = peel.i, peel.j, peel.g
    for k = #pi, 1, -1 do
      V[nodes[pi[k]]] = V[nodes[pj[k]]] + sub[pi[k]] / pg[k]
    end
    record_solved(job, st, net)
    used = used + #pi
    s.sub = nil
    s.netstats = s.netstats or {}
    s.netstats[#s.netstats + 1] = {net = s.net, unit = nodes[1], nodes = #nodes, method = "cg", iterations = cg.it,
      core = n, residual = cg.tol > 0 and math.sqrt(cg.rr / (cg.tol / (CG_TOL * CG_TOL))) or 0,
      converged = cg.rr <= cg.tol}
    st.iterations = cg.it
    s.cg = nil
    s.k, s.in_edges, s.out_edges = 1, {}, {}
    return used, "flows"
  end
  return used
end

-- Flows and wire losses
function solve_stages.flows(job, budget)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local V, edges, in_edges, wire_loads = st.V, net.edges, s.in_edges, s.wire_loads
  local per_tile = storage.settings.per_tile / 100
  local used = 0
  while s.k <= #edges and used < budget do
    local e = edges[s.k]
    s.k = s.k + 1
    local f = ((V[e.a] or 0) - (V[e.b] or 0)) / e.cost
    local from, to = e.a, e.b
    if f < 0 then from, to, f = e.b, e.a, -f end
    used = used + 3 * #e.wires
    if f > 0 then
      local lost = 0
      for _, w in ipairs(e.wires) do
        local cost, wl = w[3], 0
        if cost > 0 then
          local ref = w[4]
          wl = f * math.min(ref and per_tile * cost * (FLOOR + (1 - FLOOR) * f / ref) or per_tile * cost, LINE_LOSS_MAX)
        end
        add_wire(wire_loads, w[1], w[2], f, wl, w[5])
        lost = lost + wl
      end
      local list = in_edges[to]
      if not list then list = {}; in_edges[to] = list end
      list[#list + 1] = {from, f, lost, s.k - 1}
      list = s.out_edges[from]
      if not list then list = {}; s.out_edges[from] = list end
      list[#list + 1] = to
    end
  end
  if s.k > #edges then return used, "order" end
  return used
end

-- Nodes in flow order (flows run from higher to lower V: no cycles), by
-- repeatedly taking a node all of whose inflows are placed
function solve_stages.order(job, budget)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  if not s.order then
    s.order, s.indeg, s.ready = {}, {}, {}
    for _, u in ipairs(net.nodes) do
      local ins = s.in_edges[u]
      local d = ins and #ins or 0
      s.indeg[u] = d
      if d == 0 then s.ready[#s.ready + 1] = u end
    end
    return #net.nodes
  end
  local order, indeg, ready, used = s.order, s.indeg, s.ready, 0
  while #ready > 0 and used < budget do
    local u = ready[#ready]
    ready[#ready] = nil
    order[#order + 1] = u
    local outs = s.out_edges[u]
    used = used + 1 + (outs and #outs or 0)
    if outs then
      for k = 1, #outs do
        local v = outs[k]
        indeg[v] = indeg[v] - 1
        if indeg[v] == 0 then ready[#ready + 1] = v end
      end
    end
  end
  if #ready == 0 then
    s.pos = {}
    for k, u in ipairs(order) do s.pos[u] = k end
    s.indeg, s.ready, s.out_edges = nil, nil, nil
    s.k, s.rate, s.arriving = 1, {}, {}
    return used, "forward"
  end
  return used
end


-- Forward (decreasing V): loss per unit of power arriving at each node, and
-- the source supplying most of it (networks view)
function solve_stages.forward(job, budget)
  local s, topo = job.s, kstate().topo
  local order, rate, arriving, in_edges = s.order, s.rate, s.arriving, s.in_edges
  local used = 0
  while s.k <= #order and used < budget do
    local u = order[s.k]
    s.k = s.k + 1
    local own = s.inj_src[u] or 0
    local arr = own
    local ins = in_edges[u]
    if ins then for k = 1, #ins do arr = arr + ins[k][2] end end
    local r = 0
    if arr > 0 and ins then
      for k = 1, #ins do
        local item = ins[k]
        r = r + item[2] / arr * ((rate[item[1]] or 0) + item[3] / item[2])
      end
    end
    rate[u], arriving[u] = r, arr
    used = used + 1 + (ins and #ins or 0)
    do
      local best, best_w = nil, 0
      if own > 0 then best, best_w = (type(s.src_of[u]) == "string" and s.src_of[u] or u), own end
      if ins then
        for k = 1, #ins do
          local item = ins[k]
          local d = s.pole_src[item[1]]
          if d and item[2] > best_w then best, best_w = d, item[2] end
        end
      end
      if best then s.pole_src[u] = best end
    end
    local info = topo.terminal[u]
    if info and not info.out then
      result(s, info.unit).up = r
    end
  end
  if s.k > #order then
    do
      -- poles inside merged chains: the source of the chain's upstream end
      local V = kstate().V
      for _, e in ipairs(topo.nets[s.net].edges) do
        if #e.wires > 1 then
          local up = (V[e.a] or 0) >= (V[e.b] or 0) and e.a or e.b
          local src = s.pole_src[up]
          if src then
            for _, w in ipairs(e.wires) do
              if not s.pole_src[w[1]] then s.pole_src[w[1]] = src end
              if not s.pole_src[w[2]] then s.pole_src[w[2]] = src end
            end
          end
        end
      end
    end
    s.k, s.charge = #order, {}
    return used, "backward"
  end
  return used
end

-- Backward (increasing V): each wire's loss is paid by what flows on it,
-- that is by the mix of power arriving at its upstream node; a node passes
-- what it has to pay on to its own injection and its inflows, in proportion
-- (a source pays for the wires its power travels, and nothing for power that
-- only meets it at a node). A node's charge is also the loss on every wire
-- beyond it, so the same pass puts it into the load of the wires feeding it:
-- load = flow + losses beyond the sending end (own loss included)
function solve_stages.backward(job, budget)
  local s = job.s
  local order, arriving, in_edges, charge = s.order, s.arriving, s.in_edges, s.charge
  local edges, wire_loads = kstate().topo.nets[s.net].edges, s.wire_loads
  local used = 0
  while s.k >= 1 and used < budget do
    local u = order[s.k]
    s.k = s.k - 1
    local c = charge[u] or 0
    local arr = arriving[u]
    local ins = in_edges[u]
    used = used + 1 + (ins and #ins or 0)
    if c > 0 and arr > 0 then
      local own = s.inj_src[u] or 0
      local key = s.src_of[u]
      if own > 0 and type(key) == "number" then
        local res = result(s, key)
        res.burn = res.burn + c * own / arr
      elseif own > 0 and type(key) == "string" then
        -- paid at the generators (generation-loss.lua)
        s.gen_loss = s.gen_loss or {}
        s.gen_loss[key] = (s.gen_loss[key] or 0) + c * own / arr
      end
    end
    if ins and arr > 0 then
      for k = 1, #ins do
        local item = ins[k]
        -- the wire's own loss, plus its share of what this node pays
        local extra = item[3] + c * item[2] / arr
        charge[item[1]] = (charge[item[1]] or 0) + extra
        -- every wire of a merged chain gets the chain's sending-end load
        local e = item[4] and edges[item[4]]
        if e and extra > 0 then
          for _, w in ipairs(e.wires) do
            local entry = wire_loads[w[5]]
            if entry then entry.w = entry.w + extra end
          end
        end
      end
    end
  end
  if s.k < 1 then
    s.charge = nil
    -- inputs to trace: those on this network
    local topo, list = kstate().topo, {}
    for _, u in ipairs(topo.nets[s.net].nodes) do
      local info = topo.terminal[u]
      if info and not info.out then list[#list + 1] = {unit = info.unit, node = u} end
    end
    s.share_list, s.si = list, 1
    -- marginal loss map: only while someone looks at it, on factored networks
    if kstate().topo.nets[s.net].chol and line_loss_mlf_wanted and line_loss_mlf_wanted() then
      return used, "mlf_init"
    end
    return used, "shares"
  end
  return used
end

-- Marginal loss (Line losses view, "Marginal loss" tick): the extra power the
-- network loses per extra W drawn at each pole, the source mix making it up.
-- Adjoint of the solve: rhs = dLoss/dV (per wire loss'(|f|) sign(f) / R at
-- its two ends), lambda = G^-1 rhs with the stored factor (G is symmetric),
-- so lambda_i = dLoss/dP_i; drawing at i: MLF_i = lambda_ref - lambda_i, with
-- lambda_ref the sources' mix (weighted by their injection, as attribution).
function solve_stages.mlf_init(job)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local V, nodes = st.V, net.nodes
  local per_tile = storage.settings.per_tile / 100
  local idx, y = {}, {}
  for i, u in ipairs(nodes) do idx[u], y[i] = i, 0 end
  for _, e in ipairs(net.edges) do
    local f = ((V[e.a] or 0) - (V[e.b] or 0)) / e.cost
    local af = math.abs(f)
    if af > 0 then
      local d = 0     -- d(loss)/d(flow) of the edge's wires
      for _, w in ipairs(e.wires) do
        local cost = w[3]
        if cost > 0 then
          local ref = w[4]
          local k = ref and per_tile * cost * (FLOOR + (1 - FLOOR) * af / ref) or per_tile * cost
          if k >= LINE_LOSS_MAX then d = d + LINE_LOSS_MAX
          else d = d + (ref and per_tile * cost * (FLOOR + 2 * (1 - FLOOR) * af / ref) or per_tile * cost) end
        end
      end
      local g = d * (f > 0 and 1 or -1) / e.cost
      local ia, ib = idx[e.a], idx[e.b]
      if ia then y[ia] = y[ia] + g end
      if ib then y[ib] = y[ib] - g end
    end
  end
  s.ml = {y = y}
  return #nodes + #net.edges, "mlf"
end

function solve_stages.mlf(job, budget)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local ml = s.ml
  local used, done = z_column(net, ml, budget)
  if not done then return used end
  -- lambda per node (the ground at 0), the sources' mix, then every pole
  local y, nodes = ml.y, net.nodes
  local lam, wsum, lsum = {}, 0, 0
  for i, u in ipairs(nodes) do
    lam[u] = y[i]
    local src = s.inj_src[u] or 0
    if src > 0 then wsum, lsum = wsum + src, lsum + src * y[i] end
  end
  local ref = wsum > 0 and lsum / wsum or 0
  s.mlf = s.mlf or {}
  local out = s.mlf
  for u, l in pairs(lam) do out[u] = ref - l end
  -- poles inside merged chains: along the chain, by wire cost
  for _, e in ipairs(net.edges) do
    if #e.wires > 1 then
      local next_of = {}
      for _, w in ipairs(e.wires) do
        next_of[w[1]] = next_of[w[1]] or {}
        next_of[w[2]] = next_of[w[2]] or {}
        table.insert(next_of[w[1]], {w[2], w[3]})
        table.insert(next_of[w[2]], {w[1], w[3]})
      end
      local la, lb = lam[e.a] or 0, lam[e.b] or 0
      local total = 0
      for _, w in ipairs(e.wires) do total = total + w[3] end
      local prev, cur, run = nil, e.a, 0
      for _ = 1, #e.wires do
        local step
        for _, nb in ipairs(next_of[cur] or {}) do
          if nb[1] ~= prev then step = nb break end
        end
        if not step or step[1] == e.b then break end
        run = run + step[2]
        prev, cur = cur, step[1]
        local t = total > 0 and run / total or 0.5
        out[cur] = ref - (la + (lb - la) * t)
      end
    end
  end
  s.ml = nil
  used = used + #nodes
  return used, "shares"
end

-- Where each transformer input's power comes from: its share walked back up
-- the flows
function solve_stages.shares(job, budget)
  local s = job.s
  local order, pos, arriving, in_edges = s.order, s.pos, s.arriving, s.in_edges
  local used = 0
  while used < budget do
    local item = s.share_list[s.si]
    if not item then
      s.order, s.pos, s.rate, s.arriving, s.in_edges, s.share_list = nil, nil, nil, nil, nil, nil
      if kstate().topo.nets[s.net].chol then return used, "split_init" end
      return used, "next_net"
    end
    if not item.charge then
      item.charge, item.shares, item.p, item.live = {[item.node] = 1}, {}, pos[item.node], 1
      item.gen_src = {}                -- generator poles feeding it: pole unit -> share
      result(s, item.unit).up = s.rate[item.node] or 0
    end
    local charge, shares = item.charge, item.shares
    while item.live > 0 and item.p >= 1 and used < budget do
      local u = order[item.p]
      item.p = item.p - 1
      used = used + 1
      local c = charge[u]
      if c then
        charge[u] = nil
        item.live = item.live - 1
        local arr = arriving[u]
        if arr > 0 then
          local own = s.inj_src[u] or 0
          if own > 0 then
            local key = s.src_of[u] or "gen"
            if type(key) == "string" then
              if key ~= "gen" then
                local g = tonumber(string.sub(key, 2))
                item.gen_src[g] = (item.gen_src[g] or 0) + c * own / arr
              end
              key = "gen"
            end
            shares[key] = (shares[key] or 0) + c * own / arr
          end
          local ins = in_edges[u]
          if ins then
            used = used + #ins
            for k = 1, #ins do
              local from = ins[k][1]
              if not charge[from] then
                charge[from] = 0
                item.live = item.live + 1
              end
              charge[from] = charge[from] + c * ins[k][2] / arr
            end
          end
        end
      end
    end
    if item.live <= 0 or item.p < 1 then
      local res = result(s, item.unit)
      res.shares = shares
      if next(item.gen_src) then res.gen_src = item.gen_src end
      s.si = s.si + 1
    end
  end
  return used
end


-- Physical split between Line loss transformers (0.4.0). Each is a source with
-- the same internal voltage E behind a small resistance R_INT; the other
-- sources (PO transformers, generators) keep their measured injection. With
-- Z = G^-1 restricted to the Line loss transformers' nodes (one solve per
-- transformer with the stored factor, cached for the topology) and V0 the
-- potentials without them: (Z + R_INT I) x - E 1 = -V0, sum x = their measured
-- total. A negative share (it would run backwards) is set to 0 and solved again.
-- Internal (winding) resistance, in wire cost units (1 = a tile of big pole wire),
-- from a 1% load loss at rated load whatever the setting (so a more punishing load
-- loss doesn't flatten the split): a transformer losing k of S at rated load loses
-- k·P/S, a wire of cost R loses p_tile·R·0.9·P/P_ref with P_ref = S/4, so
-- R_INT = k / (3.6·p_tile) (≈ 11 at 0.025% per tile), for a transformer rated like
-- the big pole; × sqrt(P_big / S) for one rated S (as poles' r: bigger units are
-- electrically shorter and take more of the split; 0.4.6)
local R_INT_K = 1   -- %
function line_loss_r_int()
  local s = storage.settings
  local k, p_tile = R_INT_K, s.per_tile or 0.025
  if not (p_tile > 0) then return 1 end
  return math.min(math.max(k / (3.6 * p_tile), 0.01), 1000)
end
local SPLIT_HEADROOM = 0.2

-- Input side of the split (0.4.7): when every transformer of the group takes its power
-- from one input network G with a stored factor, the wires there count too. Its
-- impedance at the transformer inputs, with G's slack spread over its sources by
-- rated power w (Σw = 1): Z'_ij = Z_ij - zw_i - zw_j + w·zw, zw = Z·w. Built once per
-- topology (cached in the output net as ll_zg); returns used, done.
-- Input potentials at the transformer pins with the group's own draws taken out
-- (the draws as the input net's solve had them, from its record): V + Z'_G·draw.
-- Global for the tests.
---@return number[]
function line_loss_input_free_potentials(zg, grec, V)
  local gnodes = kstate().topo.nets[zg.g].nodes
  local k, d, free = #zg.ii, {}, {}
  for cc = 1, k do d[cc] = grec.draw[gnodes[zg.ii[cc]]] or 0 end
  for r = 1, k do
    local v = V[gnodes[zg.ii[r]]] or 0
    for cc = 1, k do v = v + zg.Z[r][cc] * d[cc] end
    free[r] = v
  end
  return free
end

local function input_side(net, list, budget)
  local st = kstate()
  local topo = st.topo
  local zg = net.ll_zg
  if zg and zg.done then return 0, true end
  if line_loss_test_no_input_side then return 0, true end   -- (tests only)
  if not zg then
    zg = {done = true}
    net.ll_zg = zg
    local g
    local ins = {}
    for r, item in ipairs(list) do
      local parts = storage.transformers[item.unit]
      local pin = parts and parts.pole_in and parts.pole_in.valid and parts.pole_in.unit_number
      local gr = pin and topo.net_of[pin]
      if not gr or (g and gr ~= g) then return 1, true end      -- no input net, or several: as before
      g, ins[r] = gr, pin
    end
    local gnet = topo.nets[g]
    if not gnet or gnet == net or not gnet.chol then return 1, true end
    local idx = {}
    for i, u in ipairs(gnet.nodes) do idx[u] = i end
    local w, wsum = {}, 0
    for i, u in ipairs(gnet.nodes) do
      local ga = topo.gen_at[u]
      local cap = ga and ((ga.w or 0) + (ga.s or 0) + (ga.l or 0) + (ga.a or 0)) or 0
      local info = topo.terminal[u]
      if info and info.out then
        local parts = storage.transformers[info.unit]
        cap = cap + (parts and parts.rating or 0)
      end
      if cap > 0 then w[i], wsum = cap, wsum + cap end
    end
    if wsum <= 0 then return 1, true end
    local ii = {}
    for r, u in ipairs(ins) do
      ii[r] = idx[u]
      if not ii[r] then return 1, true end
    end
    for i, v in pairs(w) do w[i] = v / wsum end
    zg.done, zg.g, zg.ii, zg.w, zg.c, zg.cols = false, g, ii, w, 1, {}
  end
  local gnet = topo.nets[zg.g]
  local n = #gnet.nodes
  local used = 0
  while zg.c <= #zg.ii + 1 and used < budget do
    if not zg.cs then
      local y = {}
      for i = 1, n do y[i] = 0 end
      if zg.c <= #zg.ii then y[zg.ii[zg.c]] = 1 else for i, v in pairs(zg.w) do y[i] = v end end
      zg.cs = {y = y}
    end
    local u, done = z_column(gnet, zg.cs, budget - used)
    used = used + u
    if done then
      local y = zg.cs.y
      if zg.c <= #zg.ii then
        local col = {}
        for r = 1, #zg.ii do col[r] = y[zg.ii[r]] end
        zg.cols[zg.c] = col
      else
        local zw, wzw = {}, 0
        for r = 1, #zg.ii do zw[r] = y[zg.ii[r]] end
        for i, v in pairs(zg.w) do wzw = wzw + v * y[i] end
        local k = #zg.ii
        local Z = {}
        for a = 1, k do
          Z[a] = {}
          for b = 1, k do Z[a][b] = zg.cols[b][a] - zw[a] - zw[b] + wzw end
        end
        zg.Z, zg.cols, zg.w = Z, nil, nil
      end
      zg.c, zg.cs = zg.c + 1, nil
    end
  end
  if zg.c > #zg.ii + 1 then zg.done = true return used, true end
  return used, false
end

function solve_stages.split_init(job)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local list, mixed = {}, false
  for i, u in ipairs(net.nodes) do
    local info = st.topo.terminal[u]
    if info and info.out then
      local parts = storage.transformers[info.unit]
      if parts and parts.ll then list[#list + 1] = {i = i, u = u, unit = info.unit}
      elseif parts then mixed = true end
    end
  end
  if #list < 2 then return 1, "next_net" end
  s.sp = {list = list, mixed = mixed, c = 1}
  if net.ll_z and #net.ll_z == #list then s.sp.c = #list + 1 end   -- cached for this topology
  net.ll_z = net.ll_z and #net.ll_z == #list and net.ll_z or {}
  return #list, "split"
end

function solve_stages.split(job, budget)
  local s, st = job.s, kstate()
  local net = st.topo.nets[s.net]
  local sp = s.sp
  local list, Z = sp.list, net.ll_z
  local used = 0
  while sp.c <= #list and used < budget do
    local col = list[sp.c]
    if col.i == 1 then                        -- the ground: Z column is 0
      Z[sp.c] = {}
      for r = 1, #list do Z[sp.c][r] = 0 end
      sp.c, sp.cs = sp.c + 1, nil
    else
      if not sp.cs then
        local y = {}
        for i = 1, #net.nodes do y[i] = 0 end
        y[col.i] = 1
        sp.cs = {y = y}
      end
      local u, done = z_column(net, sp.cs, budget - used)
      used = used + u
      if done then
        local y = sp.cs.y
        Z[sp.c] = {}
        for r = 1, #list do Z[sp.c][r] = y[list[r].i] end
        sp.c, sp.cs = sp.c + 1, nil
      end
    end
  end
  if sp.c <= #list then return used end
  if not sp.g_done then
    local u, done = input_side(net, list, math.max(budget - used, 1))
    used = used + u
    if not done then return used end
    sp.g_done = true
  end
  local zg = net.ll_zg and net.ll_zg.Z and #net.ll_zg.Z == #list and net.ll_zg
  -- the input net's potentials need its solve record (same topology); else output side only
  local grec = zg and (kstate().solved or {})[zg.g]
  if not (grec and grec.built == kstate().built) then zg = nil end
  -- the small system, with negative shares dropped
  local k, V = #list, st.V
  local xm, total = {}, 0
  for r = 1, k do xm[r] = s.inj_src[list[r].u] or 0; total = total + xm[r] end
  local v0 = {}
  for r = 1, k do
    local v = V[list[r].u] or 0
    for cc = 1, k do v = v - Z[cc][r] * xm[cc] end
    v0[r] = v
  end
  if zg then
    -- input potentials without the transformers' draws: (Z_L + R + Z'_G) x - E = -(v0_L - v0_G)
    local free = line_loss_input_free_potentials(zg, grec, V)
    for r = 1, k do v0[r] = v0[r] - free[r] end
  end
  local r_int, ref = {}, ll_tier_reference and ll_tier_reference() or 300e6
  do
    local base = line_loss_r_int()
    for r = 1, k do
      local parts = storage.transformers[list[r].unit]
      local S = parts and parts.rating
      r_int[r] = (S and S > 0) and base * math.sqrt(ref / S) or base
    end
  end
  local active = {}
  for r = 1, k do active[r] = true end
  local x = {}
  for _ = 1, k do
    local idx = {}
    for r = 1, k do if active[r] then idx[#idx + 1] = r end end
    local n = #idx
    if n == 0 then break end
    -- rows: (Z + R) x - E = -v0 for each active; sum x = total
    local A = {}
    for a = 1, n do
      A[a] = {}
      for b = 1, n do
        A[a][b] = Z[idx[b]][idx[a]] + (a == b and r_int[idx[a]] or 0) + (zg and zg.Z[idx[a]][idx[b]] or 0)
      end
      A[a][n + 1], A[a][n + 2] = -1, -v0[idx[a]]
    end
    A[n + 1] = {}
    for b = 1, n do A[n + 1][b] = 1 end
    A[n + 1][n + 1], A[n + 1][n + 2] = 0, total
    for col = 1, n + 1 do               -- Gaussian elimination, partial pivoting
      local piv = col
      for r = col + 1, n + 1 do if math.abs(A[r][col]) > math.abs(A[piv][col]) then piv = r end end
      A[col], A[piv] = A[piv], A[col]
      local d = A[col][col]
      if math.abs(d) < 1e-12 then d = 1e-12 end
      for r = col + 1, n + 1 do
        local f = A[r][col] / d
        if f ~= 0 then for q = col, n + 2 do A[r][q] = A[r][q] - f * A[col][q] end end
      end
    end
    local sol = {}
    for r = n + 1, 1, -1 do
      local v = A[r][n + 2]
      for q = r + 1, n + 1 do v = v - A[r][q] * sol[q] end
      local d = A[r][r]
      sol[r] = v / ((math.abs(d) < 1e-12) and 1e-12 or d)
    end
    local worst, wv = nil, 0
    for a = 1, n do x[idx[a]] = sol[a]; if sol[a] < wv then worst, wv = idx[a], sol[a] end end
    if not worst then break end
    active[worst], x[worst] = false, 0
  end
  -- A non-finite result (a near-singular system or bad input) must never reach the
  -- engine: keep the split the engine has now (measured outputs) and log the system
  -- once per save for a report
  local ok = true
  for r = 1, k do if not is_finite(x[r] or 0) then ok = false end end
  if not ok then
    for r = 1, k do x[r] = xm[r] end
    if not storage.ll_split_logged then
      storage.ll_split_logged = true
      log("Line loss: split gave a non-finite result, kept the measured split. " .. serpent.line(
        {k = k, xm = xm, v0 = v0, r_int = r_int, input_side = zg ~= nil, Z = Z, ZG = zg and zg.Z}))
    end
  end
  s.ll_split = s.ll_split or {}
  for r = 1, k do
    s.ll_split[list[r].unit] = {share = total > 0 and math.max(x[r] or 0, 0) / total or 1 / k,
      headroom = sp.mixed and 0 or SPLIT_HEADROOM}
  end
  s.sp = nil
  return used + k * k, "next_net"
end

-- Hand over: each transformer's line loss on its downstream network and on
-- the wires to its input; flows for the views; generators' losses
function solve_stages.hand(job)
  local s, st = job.s, kstate()
  local tick = job.now
  -- Line loss transformers: the split as caps on their buffers. The ratio of the
  -- buffers sets the engine's split; their sum the room for demand to grow
  local ll_total = {}
  for unit in pairs(s.ll_split or {}) do
    local parts = storage.transformers[unit]
    local net = parts and parts.out_net
    if net then ll_total[net] = (ll_total[net] or 0) + (parts.p_in or 0) end
  end
  for unit, parts in pairs(storage.transformers) do
    if parts.ll then
      local sp = s.ll_split and s.ll_split[unit]
      local total = sp and parts.out_net and ll_total[parts.out_net]
      local cap = total and math.max(sp.share * total / 60 * (1 + sp.headroom), 1000)
      if cap and is_finite(cap) then     -- (a non-finite cap never reaches the engine: uncapped instead)
        parts.ll_cap, parts.ll_buf, parts.ll_share = cap, cap, sp.share
        local iin, iout = parts.interface_in, parts.interface_out
        if iin and iin.valid and iout and iout.valid then iin.electric_buffer_size, iout.electric_buffer_size = cap, cap end
      else
        parts.ll_cap, parts.ll_share = nil, nil
      end
    end
  end
  for unit, parts in pairs(storage.transformers) do
    local res = s.results[unit]
    local delivered = parts.p_deliv or 0
    if res and res.burn > 0 and delivered > 0 then
      local ratio = res.burn / delivered
      parts.kirch_line_loss = ratio / (1 + ratio)
    else
      parts.kirch_line_loss = res and 0 or nil
    end
    parts.kirch_up_loss = nil
    parts.kirch_shares = res and res.shares or nil
    parts.kirch_feed = nil                             -- (until 0.4.7: never read)
    parts.kirch_gen_src = res and res.gen_src or nil
    if res and res.up then
      parts.kirch_up_loss = res.up / (1 + res.up)
    end
    parts.kirch_tick = tick
  end
  st.wire_loads, st.tick = s.wire_loads, tick
  -- for the Simulation panel
  st.stats = {start = job.start, ticks = tick - job.start + 1, nets = s.netstats or {}}
  st.pole_src = s.pole_src or {}
  st.mlf, st.mlf_tick = s.mlf, s.mlf and tick or nil  -- marginal loss per pole (W lost per W drawn)
  st.gen_loss = s.gen_loss or {}    -- generator source ("g" .. pole unit) -> route loss (W)
  job.s = nil
  return 10, nil
end

-- Script time of the refresh in progress and of the last one (Simulation
-- panel; profilers are display-only, kept out of storage)
local profiler, last_profiler
local function new_profiler()
  local ok, p = pcall(function() return helpers.create_profiler(true) end)
  return ok and p or nil
end
function kirchhoff_last_profiler() return last_profiler end

-- Measured only while a connected player has the Simulation panel's script
-- time setting on (display-only: what is solved does not depend on it)
local function want_profiler()
  for _, player in pairs(game.connected_players) do
    local s = player.mod_settings["line-loss-sim-script-time"]
    if s and s.value then return true end
  end
  return false
end

---@param tick GameTick
function kirchhoff_update(tick)
  local settings_ = storage.settings
  if not settings_.enabled then
    if storage.kirchhoff then storage.kirchhoff = nil end
    return
  end
  local st = kstate()
  if st.format ~= FORMAT then
    st.job, st.topo, st.stats, st.format = nil, nil, nil, FORMAT
  end
  -- transformers still being converted: the topology refers to parts already gone
  -- (no solve, no pole destroyed on it); the refresh after the batch rebuilds it
  if storage.ll_convert and #storage.ll_convert > 0 then
    st.job = nil
    return
  end
  local job = st.job
  if not job then
    -- a refresh every REFRESH ticks; sooner after an overloaded pole died
    -- (line-loading.lua), once the wire graph has settled, at most every
    -- QUICK_GAP ticks
    local quick = storage.kirchhoff_quick and tick - (st.last_start or -QUICK_GAP) >= QUICK_GAP
      and not storage.flood and #(storage.flood_queue or {}) == 0 and not next(storage.flood_seeds or {})
    if tick % REFRESH ~= START and not quick then return end
    storage.kirchhoff_quick = nil
    st.last_start = tick
    -- generators built or removed (a bot laying a solar field): at most one rebuild
    -- every GEN_REBUILD ticks for them
    local gens = storage.ll_gens_changed and tick - (st.built or 0) >= GEN_REBUILD
    local stale = not st.topo or st.rev ~= storage.wire_graph_rev or gens or tick - (st.built or 0) >= REBUILD_EVERY
    if stale then storage.ll_gens_changed = nil end
    job = {start = tick, rev = storage.wire_graph_rev, stage = stale and "start" or "status"}
    st.job = job
    profiler = want_profiler() and new_profiler() or nil
    if not profiler then last_profiler = nil end
  end
  job.now = tick
  if profiler then profiler.restart() end
  local budget = line_loss_test_work or WORK     -- (tests only)
  while budget > 0 do
    local stage = job.stage
    local used, nxt = (topology_stages[stage] or solve_stages[stage])(job, budget)
    budget = budget - math.max(used or 1, 1)
    if stage == "hand" then
      st.job = nil
      if profiler then profiler.stop() end
      last_profiler, profiler = profiler, nil
      if line_loss_after_solve then line_loss_after_solve() end
      return
    end
    if nxt then job.stage = nxt end
  end
  if profiler then profiler.stop() end
end

-- Fresh Kirchhoff values for a transformer, or nil
function kirchhoff_values(parts)
  if not storage.settings.enabled then return nil end
  local t = parts.kirch_tick
  if not t or game.tick - t > 2 * REFRESH + 60 then return nil end
  return parts
end

-- Power on every wire from the last solve (line loading views, overload)
function kirchhoff_wire_loads()
  local st = storage.kirchhoff
  if not st or not st.wire_loads or game.tick - (st.tick or 0) > 2 * REFRESH + 60 then return nil end
  return st.wire_loads
end

-- The source supplying most of a pole's power (networks view): its
-- transformer's unit, or for generators the unit of the pole picking them up
-- and "gen"; nil before the first solve or for an idle pole
---@return UnitNumber?, string?
function kirchhoff_pole_source(unit)
  local st = storage.kirchhoff
  local src = st and st.pole_src and st.pole_src[unit]
  if src == nil then return nil end
  if type(src) == "string" then return tonumber(string.sub(src, 2)), "gen" end
  local info = st.topo and st.topo.terminal[src]
  return info and info.unit or nil
end


-- Readouts (panels, hover) --------------------------------------------------------

-- Fraction of energy that survives the line, for a transformer
---@param transformer_parts TransformerData
---@return number
function get_line_factor(transformer_parts)
  if not storage.settings.enabled then return 1 end
  local k = kirchhoff_values(transformer_parts)
  local loss = k and k.kirch_line_loss or 0
  -- NaN fails every comparison, so test for it explicitly
  if loss ~= loss or loss < 0 then return 1 end
  if loss > LINE_LOSS_MAX then loss = LINE_LOSS_MAX end
  return 1 - loss
end


-- Line loss on the wires to a transformer's input, from the last solve
---@param unit_number UnitNumber
---@return number?  nil until the first solve
function get_upstream_line_loss(unit_number)
  if not storage.settings.enabled then return nil end
  local parts = storage.transformers[unit_number]
  local k = parts and kirchhoff_values(parts)
  return k and k.kirch_up_loss
end

-- Total upstream loss: of the power generated for a transformer, the share
-- lost before it reaches the transformer's input, over every segment (the
-- wires between two transformers, or between the generators and a
-- transformer) and every transformer on the way, its own losses excluded.
-- Split by kind: line loss, inefficiency, core loss. Each feeder counts for
-- its share of the power arriving (solve.lua). Memoised per tick; derived
-- from storage only, so every client computes the same values.
local cumulative_cache, cumulative_cache_tick = {}, -1

-- Share of a transformer's draw that it passes on (its output), and how its
-- own loss splits between inefficiency and core loss. An idle transformer
-- passes everything on (no load, no copper loss; no core loss counted).
local function transfer(parts)
  local draw, out = parts.p_draw or 0, parts.p_out or 0
  local ineff, core = parts.ineff_burn or 0, parts.no_load_burn or 0
  if draw > 0 and out > 0 and out <= draw then
    local lost = draw - out
    local split = ineff + core > 0 and ineff / (ineff + core) or 1
    return out / draw, lost / draw * split, lost / draw * (1 - split)
  end
  return 1, 0, 0                 -- idle: copper loss ~ load², nothing passed
end


-- {surviving, line, ineff, core} at a transformer's input, as shares of the
-- power generated for it (they add up to 1): each source of its power (the
-- shares from the solve) counts for its part; a feeding transformer adds its
-- own losses and those before it. `path` stops loops.
---@return number, number, number, number
local function upstream_shares(unit, path, depth)
  local parts = storage.transformers[unit]
  if path[unit] or depth > 32 or not parts then return 1, 0, 0, 0 end
  local k = kirchhoff_values(parts)
  local loss = k and k.kirch_up_loss or 0
  local shares = k and k.kirch_shares
  if not shares or next(shares) == nil then return 1 - loss, loss, 0, 0 end
  local sources = {}
  for source in pairs(shares) do sources[#sources + 1] = source end
  table.sort(sources, function(a, b) return tostring(a) < tostring(b) end)
  path[unit] = true
  local t, total = {0, 0, 0, 0}, 0
  for _, source in ipairs(sources) do
    local w = shares[source]
    local surv, line, ineff, core = 1, 0, 0, 0
    if source ~= "gen" and storage.transformers[source] then
      surv, line, ineff, core = upstream_shares(source, path, depth + 1)
      local e, e_ineff, e_core = transfer(storage.transformers[source])
      ineff, core, surv = ineff + surv * e_ineff, core + surv * e_core, surv * e
    end
    -- the wires from that source to here
    line, surv = line + surv * loss, surv * (1 - loss)
    t[1], t[2], t[3], t[4] = t[1] + w * surv, t[2] + w * line, t[3] + w * ineff, t[4] + w * core
    total = total + w
  end
  path[unit] = nil
  if total <= 0 then return 1 - loss, loss, 0, 0 end
  for x = 1, 4 do t[x] = t[x] / total end
  if not (t[1] == t[1] and t[1] >= 0 and t[1] <= 1) then return 1, 0, 0, 0 end
  return t[1], t[2], t[3], t[4]
end

---@param unit_number UnitNumber
---@return number? total, number? line, number? inefficiency, number? core
---  shares of the power generated for this transformer, lost before its
---  input; nil when line losses are off or the transformer is unknown
function get_cumulative_upstream_loss(unit_number)
  if not storage.settings.enabled then return nil end
  if not storage.transformers[unit_number] then return nil end
  local tick = game.tick
  if cumulative_cache_tick ~= tick then
    cumulative_cache, cumulative_cache_tick = {}, tick
  end
  local entry = cumulative_cache[unit_number]
  if not entry then
    local surv, line, ineff, core = upstream_shares(unit_number, {}, 0)
    entry = {1 - surv, line, ineff, core}
    cumulative_cache[unit_number] = entry
  end
  return entry[1], entry[2], entry[3], entry[4]
end

-- What powers a transformer, for its panel: transformers or generators, and
-- how many (from the last solve)
---@param unit_number UnitNumber
---@return "transformers"|"generators"|nil kind, integer count
function get_feeder_summary(unit_number)
  local parts = storage.transformers[unit_number]
  local k = parts and kirchhoff_values(parts)
  if not k then return nil, 0 end
  local n = 0
  for source, share in pairs(k.kirch_shares or {}) do
    if source ~= "gen" and storage.transformers[source] and share > 0.001 then n = n + 1 end
  end
  if n > 0 then return "transformers", n end
  local gen_at = storage.kirchhoff and storage.kirchhoff.topo and storage.kirchhoff.topo.gen_at or {}
  for pole in pairs(k.kirch_gen_src or {}) do
    for _, c in pairs((gen_at[pole] or {}).count or {}) do n = n + c end
  end
  if n > 0 then return "generators", n end
  return nil, 0
end

-- Marginal loss per pole unit (W lost per W drawn) and the tick it was solved
---@return table<integer, number>?, integer?
function kirchhoff_mlf()
  local st = storage.kirchhoff
  return st and st.mlf, st and st.mlf_tick
end
