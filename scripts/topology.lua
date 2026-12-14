-- Topology: from the wire graph (wire-graph.lua) to the solver's networks,
-- rebuilt when the wire graph changes (and every REBUILD_EVERY ticks). Every
-- network is solved the same way (solve.lua): there are no network kinds.
--
--   * Nodes: every pole, and each transformer's hidden input and output poles
--     (terminals). Poles that power nothing (no supply area) with exactly two
--     wires are merged into the wire they sit on.
--   * Edges: wires, conductance 1 / cost (wire-graph.lua: length x mean
--     resistance, mixed-wire multiplier). Each wire keeps its I²R reference:
--     REF_SHARE x the rating of the weaker of its two poles.
--   * Generators: the generators, lightning attractors and accumulators each
--     pole picks up (the first pole to find one), and the machines of each
--     type in its supply area (a machine in several poles' supply areas, on
--     their network, counts 1/n at each of them, 0.4.4).
--   * Each network's grounded Laplacian is factored (sparse Cholesky, minimum
--     degree), so a refresh is two substitutions. A network whose factor would
--     pass FILL_MAX entries per node keeps an iterative solve instead: its
--     tree parts peeled off, conjugate gradient on the rest.
--
-- Runs as stages of the solver's job (solve.lua), WORK units a tick; a stage
-- returns the units it used and the next stage. Multiplayer: every list is
-- sorted before it decides an order, ties broken by unit number or index.

local REF_SHARE = 0.25        -- I²R reference: this share of the wire's rating
local MIN_COST = 0.01
local FILL_MAX = 40           -- factor entries per node: above, the network is solved iteratively

-- Heap of {key, ...}
local function push(h, item)
  local i = #h + 1
  h[i] = item
  while i > 1 do
    local p = math.floor(i / 2)
    if h[p][1] <= item[1] then break end
    h[i], h[p] = h[p], item
    i = p
  end
end
local function pop(h)
  local top, last = h[1], h[#h]
  h[#h] = nil
  local n = #h
  if n > 0 then
    local i = 1
    h[1] = last
    while true do
      local l, r, m = 2 * i, 2 * i + 1, i
      if l <= n and h[l][1] < h[m][1] then m = l end
      if r <= n and h[r][1] < h[m][1] then m = r end
      if m == i then break end
      h[i], h[m] = h[m], h[i]
      i = m
    end
  end
  return top
end

local function node(unit) return storage.wire_graph and storage.wire_graph[unit] end

local function wire_key(a, b)
  if a < b then return a .. ":" .. b end
  return b .. ":" .. a
end

topology_stages = {}
local topo_stages = topology_stages
topology_lib = {push = push, pop = pop, node = node, wire_key = wire_key}

-- Snapshot of the cached poles (sorted) and the transformer terminals
function topo_stages.start(job)
  local t = {units = {}, cls = {}, terminal = {}, edges = {}, gen_at = {}, gen_seen = {}, rating = {},
    mcount = {}, mlist = {}, mcov = {}, mnames = {}, i = 1}
  for unit in pairs(storage.wire_graph or {}) do t.units[#t.units + 1] = unit end
  table.sort(t.units)
  for unit, parts in pairs(storage.transformers) do
    if parts.pole_out and parts.pole_out.valid then t.terminal[parts.pole_out.unit_number] = {unit = unit, out = true} end
    if parts.pole_in and parts.pole_in.valid then t.terminal[parts.pole_in.unit_number] = {unit = unit, out = false} end
  end
  job.t = t
  return math.floor(#t.units / 4) + 1, "classify"
end

-- Node classes: "P" a pole, "H" a transformer terminal; other hidden poles
-- (Power Overload's, on the transformer's hidden surface) are left out
function topo_stages.classify(job, budget)
  local t = job.t
  local units, cls = t.units, t.cls
  local i, stop = t.i, math.min(#t.units, t.i + budget - 1)
  for x = i, stop do
    local unit = units[x]
    local nd = node(unit)
    if nd then
      if nd.h then
        if t.terminal[unit] then cls[unit] = "H" end
      else
        cls[unit] = "P"
      end
    end
  end
  t.i = stop + 1
  if t.i > #units then t.i = 1 return stop - i + 1, "gens" end
  return stop - i + 1
end

-- Machine prototypes drawing power on a pole's electric network, cached per
-- network for this rebuild
local function machine_names(t, pole)
  local net = pole.electric_network_id
  if not net then return nil end
  local names = t.mnames[net]
  if names == nil then
    names = line_loss_consumer_names(pole) or false
    t.mnames[net] = names
  end
  return names or nil
end

-- Generators each pole picks up (each counted once, for the first pole that
-- finds it): rated output, solar panels apart (scaled by daylight), lightning
-- attractors and accumulators apart (scaled by what they actually move); and
-- the machines of each type in its supply area
function topo_stages.gens(job, budget)
  local t = job.t
  local units, cls, n, used = t.units, t.cls, #t.units, 0
  while t.i <= n and used < budget do
    local unit = units[t.i]
    t.i = t.i + 1
    local nd = node(unit)
    used = used + 1
    if cls[unit] == "P" and nd and (nd.reach or 0) > 0 and nd.e and nd.e.valid then
      used = used + 39         -- an area search: at most about 50 a tick
      local w, sol, lightning, surface, name, top, count, cap, gen_cap = 0, 0, 0, nil, nil, -1, {}, {}, {}
      local lightning_names = {}
      local acc_out, acc_in, acc_names, top_acc = 0, 0, {}, nil
      for _, g in pairs(line_loss_search.generators_near(nd.e, nd.reach)) do
        local id = g.unit_number
        if id and not t.gen_seen[id] then
          t.gen_seen[id] = true
          local rated, is_acc = 0, g.type == "accumulator"
          if is_acc then
            local out, inp = line_loss_search.accumulator_rates(g)
            rated, acc_out, acc_in = out, acc_out + out, acc_in + inp
            acc_names[g.name] = true
            top_acc = top_acc or g.name      -- map icon only when no generator
          else
            rated = line_loss_search.rated_output(g)
            if g.type == "solar-panel" then
              sol = sol + rated
            elseif g.type == "lightning-attractor" then
              lightning = lightning + rated
              lightning_names[g.name] = true
            else
              w = w + rated
            end
          end
          surface = g.surface.index
          if not is_acc and rated > top then name, top = g.name, rated end   -- its biggest generator (map icon)
          count[g.name] = (count[g.name] or 0) + 1           -- generators by type (Feeders panel)
          cap[g.name] = (cap[g.name] or 0) + rated           -- rated output by type, accumulators too (the solve)
          if not is_acc then gen_cap[g.name] = (gen_cap[g.name] or 0) + rated end   -- generation capacity (panels)
        end
      end
      if w + sol + lightning + acc_out + acc_in > 0 then
        -- rated output by type, as a list sorted by name (sums in a fixed order)
        local cap_list = {}
        for gname, rated in pairs(cap) do cap_list[#cap_list + 1] = {gname, rated} end
        table.sort(cap_list, function(x, y) return x[1] < y[1] end)
        t.gen_at[unit] = {w = w, s = sol, l = lightning, ln = lightning > 0 and lightning_names or nil,
          a = acc_out, ai = acc_in, an = (acc_out + acc_in) > 0 and acc_names or nil,
          surface = surface, name = name or top_acc, count = count, gen_cap = gen_cap, cap_list = cap_list}
      end
      do
        local names = machine_names(t, nd.e)
        if names then
          used = used + 39
          local p, r = nd.e.position, nd.reach
          local machines
          local net = nd.e.electric_network_id
          for _, m in pairs(nd.e.surface.find_entities_filtered{area = {{p.x - r, p.y - r}, {p.x + r, p.y + r}}, name = names}) do
            local id = m.unit_number
            -- on this pole's network: counted at every pole covering it, 1/n each (below)
            if id and m.electric_network_id == net then
              t.mcov[id] = (t.mcov[id] or 0) + 1
              machines = machines or {}
              machines[#machines + 1] = m   -- (status weighting reads them each refresh)
            end
          end
          t.mlist[unit] = machines
        end
      end
    end
  end
  if t.i > n then
    -- machines by type at each pole, each machine 1/n of the n poles covering it,
    -- as a list sorted by name (sums in a fixed order)
    for _, u in ipairs(units) do
      local machines = t.mlist[u]
      if machines then
        local counts = {}
        for _, m in ipairs(machines) do
          if m.valid then   -- destroyed since its pole's search (the stage runs over several ticks)
            counts[m.name] = (counts[m.name] or 0) + 1 / (t.mcov[m.unit_number] or 1)
          end
        end
        local list = {}
        for mname, k in pairs(counts) do list[#list + 1] = {mname, k} end
        table.sort(list, function(x, y) return x[1] < y[1] end)
        t.mcount[u] = list
      end
    end
    t.i, t.gen_seen, t.mnames, t.comp_of, t.comps = 1, nil, nil, {}, {}
    return used, "networks"
  end
  return used
end

-- Electric networks (wires never cross a transformer: its input and output
-- are separate hidden poles): comps[id] = {n = poles, supply = poles with a
-- supply area, types = machines by type, h = transformer terminals}
function topo_stages.networks(job, budget)
  local t = job.t
  local units, cls, comp_of, used = t.units, t.cls, t.comp_of, 0
  while used < budget do
    local fill = t.fill
    if fill then
      local stack, c = fill.stack, t.comps[fill.id]
      while #stack > 0 and used < budget do
        local u = stack[#stack]
        stack[#stack] = nil
        local nd = node(u)
        if cls[u] == "H" then c.h = (c.h or 0) + 1 end
        if cls[u] == "P" then
          c.n = c.n + 1
          if nd and (nd.reach or 0) > 0 then c.supply = c.supply + 1 end
          for _, item in ipairs(t.mcount[u] or {}) do c.types[item[1]] = (c.types[item[1]] or 0) + item[2] end
        end
        local adj = nd and nd.adj or {}
        used = used + math.floor(#adj / 3) + 1
        for x = 1, #adj, 3 do
          local v = adj[x]
          if cls[v] and not comp_of[v] and not (cls[u] == "H" and cls[v] == "H") then
            comp_of[v] = fill.id
            stack[#stack + 1] = v
          end
        end
      end
      if #stack == 0 then t.fill = nil end
    else
      if t.i > #units then t.i = 1 return used + #t.comps, "edges" end
      local unit = units[t.i]
      t.i = t.i + 1
      used = used + 1
      if cls[unit] and not comp_of[unit] then
        local id = #t.comps + 1
        t.comps[id] = {n = 0, supply = 0, types = {}}
        comp_of[unit] = id
        t.fill = {id = id, stack = {unit}}
      end
    end
  end
  return used
end

-- Every wire between two nodes (two terminals are never wired to each other)
function topo_stages.edges(job, budget)
  local t = job.t
  local units, cls, n, used = t.units, t.cls, #t.units, 0
  while t.i <= n and used < budget do
    local unit = units[t.i]
    t.i = t.i + 1
    local c = cls[unit]
    if c then
      -- (a pole removed while the rebuild runs has no node any more)
      local nd = node(unit)
      local adj = nd and nd.adj or {}
      used = used + math.floor(#adj / 3) + 1
      for x = 1, #adj, 3 do
        local other = adj[x]
        local oc = cls[other]
        if unit < other and oc and not (c == "H" and oc == "H") then
          t.edges[#t.edges + 1] = {a = unit, b = other, cost = math.max(adj[x + 2], MIN_COST),
            wires = {{unit, other, adj[x + 2]}}}
        end
      end
    else
      used = used + 1
    end
  end
  if t.i > n then t.i = 1 return used, "merge_scan" end
  return used
end

-- Merge idle chains: poles that power nothing (no supply area) with exactly
-- two neighbours
function topo_stages.merge_scan(job, budget)
  local t = job.t
  if not t.incident then
    t.incident, t.i = {}, 1
  end
  local edges, incident, used = t.edges, t.incident, 0
  while t.i <= #edges and used < budget do
    local e = edges[t.i]
    local list = incident[e.a]
    if not list then list = {}; incident[e.a] = list end
    list[#list + 1] = t.i
    list = incident[e.b]
    if not list then list = {}; incident[e.b] = list end
    list[#list + 1] = t.i
    t.i = t.i + 1
    used = used + 1
  end
  if t.i > #edges then
    t.candidates, t.removed, t.i = {}, {}, 1
    for unit, list in pairs(incident) do
      if #list == 2 and t.cls[unit] == "P" and not t.gen_at[unit] then t.candidates[#t.candidates + 1] = unit end
    end
    table.sort(t.candidates)
    return used + #edges, "merge"
  end
  return used
end

function topo_stages.merge(job, budget)
  local t = job.t
  local edges, incident, removed, used = t.edges, t.incident, t.removed, 0
  while t.i <= #t.candidates and used < budget do
    local unit = t.candidates[t.i]
    t.i = t.i + 1
    used = used + 2
    local nd = node(unit)
    local inc = incident[unit]
    if nd and (nd.reach or 0) <= 0 and inc and #inc == 2 then
      local i1, i2 = inc[1], inc[2]
      local e1, e2 = edges[i1], edges[i2]
      if i1 ~= i2 and not removed[i1] and not removed[i2] then
        local a = e1.a == unit and e1.b or e1.a
        local b = e2.a == unit and e2.b or e2.a
        if a ~= b then
          local wires = {}
          for _, w in ipairs(e1.wires) do wires[#wires + 1] = w end
          for _, w in ipairs(e2.wires) do wires[#wires + 1] = w end
          removed[i1], removed[i2] = true, true
          edges[#edges + 1] = {a = a, b = b, cost = e1.cost + e2.cost, wires = wires}
          local ni = #edges
          for _, end_unit in ipairs({a, b}) do
            local list = incident[end_unit]
            for k = #list, 1, -1 do
              if list[k] == i1 or list[k] == i2 then table.remove(list, k) end
            end
            list[#list + 1] = ni
          end
          incident[unit] = nil
          used = used + #wires
        end
      end
    end
  end
  if t.i > #t.candidates then
    t.incident, t.candidates, t.kept, t.i = nil, nil, {}, 1
    return used, "ratings"
  end
  return used
end

-- I²R reference per wire: REF_SHARE x its rating (false: no rating, plain loss)
local function pole_rating_of(t, unit)
  local r = t.rating[unit]
  if r == nil then
    r = false
    local nd = node(unit)
    local e = nd and nd.e
    if e and e.valid and not nd.h then r = line_loss_pole_rating(e) or false end
    t.rating[unit] = r
  end
  return r
end

-- Kept edges, their wires' ratings and keys, adjacency
function topo_stages.ratings(job, budget)
  local t = job.t
  local edges, kept, used = t.edges, t.kept, 0
  t.adjacency = t.adjacency or {}
  local adjacency = t.adjacency
  while t.i <= #edges and used < budget do
    local e = edges[t.i]
    t.i = t.i + 1
    used = used + 1
    if not t.removed[t.i - 1] then
      kept[#kept + 1] = e
      local k = #kept
      for _, u in ipairs({e.a, e.b}) do
        local list = adjacency[u]
        if not list then list = {}; adjacency[u] = list end
        list[#list + 1] = k
      end
      for _, w in ipairs(e.wires) do
        local ra, rb = pole_rating_of(t, w[1]), pole_rating_of(t, w[2])
        local rating = (ra and rb) and math.min(ra, rb) or ra or rb
        w[4] = rating and rating * REF_SHARE or false
        w[5] = wire_key(w[1], w[2])
        used = used + 4
      end
    end
  end
  if t.i > #edges then
    t.edges, t.removed, t.rating = nil, nil, nil
    t.starts, t.nets, t.net_of, t.i = {}, {}, {}, 1
    for unit in pairs(adjacency) do t.starts[#t.starts + 1] = unit end
    table.sort(t.starts)
    return used + #t.starts, "nets"
  end
  return used
end

-- Connected networks (resumable flood fill), then each one's solver arrays
function topo_stages.nets(job, budget)
  local t = job.t
  local adjacency, kept, net_of, used = t.adjacency, t.kept, t.net_of, 0
  while used < budget do
    local fill = t.fill
    if fill then
      local stack, list = fill.stack, fill.list
      while #stack > 0 and used < budget do
        local u = stack[#stack]
        stack[#stack] = nil
        list[#list + 1] = u
        local adj = adjacency[u]
        used = used + #adj + 1
        for _, i in ipairs(adj) do
          local e = kept[i]
          local v = e.a == u and e.b or e.a
          if not net_of[v] then
            net_of[v] = fill.id
            stack[#stack + 1] = v
          end
        end
      end
      if #stack == 0 then
        t.nets[fill.id] = {nodes = list}
        t.fill = nil
      end
    else
      if t.i > #t.starts then
        t.starts, t.i, t.k = nil, 1, nil
        return used, "net_arrays"
      end
      local start = t.starts[t.i]
      t.i = t.i + 1
      used = used + 1
      if not net_of[start] then
        local id = #t.nets + 1
        net_of[start] = id
        t.fill = {id = id, stack = {start}, list = {}}
      end
    end
  end
  return used
end

-- Tree parts peeled off: a node with one wire left is folded into its
-- neighbour, repeatedly. Its subtree's injection flows over that wire, so only
-- the core (the loops) needs the iterative solve, and the peeled nodes'
-- potentials follow from it. A tree peels down to one node.
local function build_core(net)
  local n, ea, eb, eg = #net.nodes, net.ea, net.eb, net.eg
  local adj, deg = {}, {}
  for i = 1, n do adj[i], deg[i] = {}, 0 end
  for k = 1, #ea do
    local a, b = ea[k], eb[k]
    adj[a][#adj[a] + 1] = k
    adj[b][#adj[b] + 1] = k
    deg[a], deg[b] = deg[a] + 1, deg[b] + 1
  end
  local removed, queue, left = {}, {}, n
  for i = 1, n do if deg[i] == 1 then queue[#queue + 1] = i end end
  local pi, pj, pg = {}, {}, {}
  local head = 1
  while head <= #queue and left > 1 do
    local i = queue[head]
    head = head + 1
    if not removed[i] and deg[i] == 1 then
      for _, k in ipairs(adj[i]) do
        local j = ea[k] == i and eb[k] or ea[k]
        if not removed[j] then
          pi[#pi + 1], pj[#pj + 1], pg[#pg + 1] = i, j, eg[k]
          removed[i], left = true, left - 1
          deg[j] = deg[j] - 1
          if deg[j] == 1 then queue[#queue + 1] = j end
          break
        end
      end
    end
  end
  local cidx, cnodes = {}, {}
  for i = 1, n do
    if not removed[i] then cnodes[#cnodes + 1] = i; cidx[i] = #cnodes end
  end
  local cea, ceb, ceg, cdiag = {}, {}, {}, {}
  for c = 1, #cnodes do cdiag[c] = 0 end
  for k = 1, #ea do
    local a, b = cidx[ea[k]], cidx[eb[k]]
    if a and b then
      local m = #cea + 1
      cea[m], ceb[m], ceg[m] = a, b, eg[k]
      cdiag[a], cdiag[b] = cdiag[a] + eg[k], cdiag[b] + eg[k]
    end
  end
  for c = 1, #cnodes do cdiag[c] = cdiag[c] > 0 and 1 / cdiag[c] or 0 end
  net.core = {nodes = cnodes, ea = cea, eb = ceb, eg = ceg, diag = cdiag}
  net.peel = {i = pi, j = pj, g = pg}
  return 2 * n + 2 * #ea
end

function topo_stages.net_arrays(job, budget)
  local t = job.t
  local used = 0
  while used < budget do
    local net = t.nets[t.i]
    if not net then t.fi = 1 return used, "factor" end
    if not t.k then
      net.idx, net.edges, net.ea, net.eb, net.eg, net.diag = {}, {}, {}, {}, {}, {}
      for k, u in ipairs(net.nodes) do net.idx[u], net.diag[k] = k, 0 end
      t.k = 1
      used = used + #net.nodes
    end
    local nodes, idx, diag = net.nodes, net.idx, net.diag
    while t.k <= #nodes and used < budget do
      local u = nodes[t.k]
      t.k = t.k + 1
      local adj = t.adjacency[u]
      used = used + #adj + 1
      for _, i in ipairs(adj) do
        local e = t.kept[i]
        if e.a == u then
          local k = #net.edges + 1
          local a, b, g = idx[e.a], idx[e.b], 1 / e.cost
          net.edges[k], net.ea[k], net.eb[k], net.eg[k] = e, a, b, g
          diag[a], diag[b] = diag[a] + g, diag[b] + g
        end
      end
    end
    if t.k > #nodes then
      net.idx, net.diag = nil, nil
      used = used + build_core(net)
      t.i, t.k = t.i + 1, nil
    end
  end
  return used
end

-- Sparse Cholesky (LDLᵀ) of each network's grounded Laplacian (its first node
-- at 0), minimum degree first (ties: lower index), resumable. Eliminating a
-- node with one wire left (a tree part) adds nothing; eliminating one with
-- more wires links its neighbours (fill). The factor depends only on the
-- wires, so each refresh is then a forward and a backward substitution, exact.
-- A network whose factor would pass FILL_MAX entries per node keeps the
-- iterative solve (peeled trees + conjugate gradient).
-- net.chol = {ord = {node index, ...}, dk = {pivot}, ptr, li, lv}: the
-- multipliers of ord[p] are li[q], lv[q] for q = ptr[p] .. ptr[p + 1] - 1
function topo_stages.factor(job, budget)
  local t = job.t
  local used = 0
  while used < budget do
    local f = t.fact
    if not f then
      local net = t.nets[t.fi]
      if not net then t.fi = nil return used, "install" end
      local n = #net.nodes
      if n < 2 then
        t.fi = t.fi + 1
        used = used + 1
      else
        local adj, diag, deg = {}, {}, {}
        for i = 1, n do adj[i], diag[i], deg[i] = {}, 0, 0 end
        local ea, eb, eg = net.ea, net.eb, net.eg
        for k = 1, #ea do
          local a, b, g = ea[k], eb[k], eg[k]
          if a ~= b then
            if not adj[a][b] then deg[a], deg[b] = deg[a] + 1, deg[b] + 1 end
            adj[a][b] = (adj[a][b] or 0) - g
            adj[b][a] = (adj[b][a] or 0) - g
            diag[a], diag[b] = diag[a] + g, diag[b] + g
          end
        end
        -- the ground (node 1) is not in the system
        for j in pairs(adj[1]) do adj[j][1] = nil; deg[j] = deg[j] - 1 end
        adj[1] = {}
        local heap, m = {}, n + 1
        for i = 2, n do push(heap, {deg[i] * m + i, i}) end
        f = {net = net, n = n, adj = adj, diag = diag, deg = deg, heap = heap, done = {[1] = true},
          ord = {}, dk = {}, ptr = {1}, li = {}, lv = {}}
        t.fact = f
        used = used + 2 * n + #ea
      end
    else
      local adj, diag, deg, heap, done, m = f.adj, f.diag, f.deg, f.heap, f.done, f.n + 1
      local ord, dk, ptr, li, lv = f.ord, f.dk, f.ptr, f.li, f.lv
      while #heap > 0 and used < budget do
        local item = pop(heap)
        local k = item[2]
        if not done[k] and item[1] == deg[k] * m + k then
          done[k] = true
          local d = diag[k]
          local nb = {}
          for j in pairs(adj[k]) do nb[#nb + 1] = j end
          table.sort(nb)                                 -- (same order on every machine)
          if d <= 0 then f.fail = true break end
          local p = #ord + 1
          ord[p], dk[p] = k, d
          local row = adj[k]
          for x = 1, #nb do
            local j = nb[x]
            li[#li + 1], lv[#lv + 1] = j, row[j] / d
          end
          ptr[p + 1] = #li + 1
          -- Schur complement: a_ij -= a_ik a_kj / d_k
          for x = 1, #nb do
            local i = nb[x]
            local aik = row[i]
            local ai = adj[i]
            ai[k] = nil
            deg[i] = deg[i] - 1
            diag[i] = diag[i] - aik * aik / d
            for y = x + 1, #nb do
              local j = nb[y]
              local v = aik * row[j] / d
              local aj = adj[j]
              if not ai[j] then deg[i], deg[j] = deg[i] + 1, deg[j] + 1 end
              ai[j] = (ai[j] or 0) - v
              aj[i] = (aj[i] or 0) - v
            end
          end
          adj[k] = nil
          for x = 1, #nb do local i = nb[x]; push(heap, {deg[i] * m + i, i}) end
          used = used + 1 + #nb * (#nb + 1) / 2
          if #li > (line_loss_test_fill_max or FILL_MAX) * f.n then f.fail = true break end
        else
          used = used + 1
        end
      end
      if f.fail or #heap == 0 then
        local net = f.net
        if f.fail then
          net.chol = nil                                 -- keeps the iterative solve
        else
          net.chol = {ord = ord, dk = dk, ptr = ptr, li = li, lv = lv}
          net.core, net.peel = nil, nil                  -- (not needed)
        end
        t.fact = nil
        t.fi = t.fi + 1
      end
    end
  end
  return used
end

function topo_stages.install(job)
  local t = job.t
  -- poles simulated, per surface (Total power loss panel)
  local poles = {}
  for unit, c in pairs(t.cls) do
    if c == "P" then
      local nd = node(unit)
      local e = nd and nd.e
      if e and e.valid then
        local si = e.surface.index
        poles[si] = (poles[si] or 0) + 1
      end
    end
  end
  local gen_units = {}
  for unit in pairs(t.gen_at) do gen_units[#gen_units + 1] = unit end
  table.sort(gen_units)
  local topo = {nets = t.nets, net_of = t.net_of, gen_at = t.gen_at, gen_units = gen_units, terminal = t.terminal,
    cls = t.cls, comp_of = t.comp_of, comps = t.comps, mcount = t.mcount, mlist = t.mlist, mcov = t.mcov, poles = poles}
  local st = storage.kirchhoff
  st.topo, st.rev, st.built = topo, job.rev, job.start
  st.topo_ticks = (job.now or job.start) - job.start + 1
  job.t = nil
  return 1, "status"
end
