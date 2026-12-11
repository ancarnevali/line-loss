-- Generation line loss: power that generators send through the wires (to
-- machines, or to a transformer's input) loses on its route like any other.
-- The solve (solve.lua) works out those losses per generator pole; here they
-- are drawn, once a second, by one hidden "Line loss" consumer per
-- electric network (the same prototype as the transformers'), placed under the
-- pole of that network that
-- picks up the generators losing the most. Since 0.2.5; it replaces the input
-- "Line loss" consumer of generator-fed transformers.
--
-- storage.generation_loss = {[network id] = {entity = LuaEntity, unit = pole unit}}

local UPDATE_EVERY = 60

local function destroy(entry)
  if entry and entry.entity and entry.entity.valid then entry.entity.destroy() end
end

---@param tick GameTick
function update_generation_losses(tick)
  if tick % UPDATE_EVERY ~= 0 then return end
  local old = storage.generation_loss or {}
  local new = {}
  local st = storage.kirchhoff
  local losses = st and st.gen_loss or {}
  local enabled = storage.settings == nil or storage.settings.enabled ~= false
  if enabled then
    -- route losses grouped by electric network, and the pole losing the most
    local by_net = {}
    local graph = storage.wire_graph or {}
    for src, w in pairs(losses) do
      local unit = tonumber(string.sub(src, 2))
      local node = unit and graph[unit]
      local pole = node and node.e
      if pole and pole.valid and w > 0 then
        local net = pole.electric_network_id
        if net then
          local g = by_net[net]
          if not g then g = {w = 0, best = 0}; by_net[net] = g end
          g.w = g.w + w
          if w > g.best then g.best, g.pole = w, pole end
        end
      end
    end
    for net, g in pairs(by_net) do
      local entry = old[net]
      local e = entry and entry.entity
      if not (e and e.valid and e.electric_network_id == net) then
        destroy(entry)
        local pos = g.pole.position
        e = g.pole.surface.create_entity{name = LINE_EEI, position = pos, force = g.pole.force,
          create_build_effect_smoke = false}
        entry = e and {entity = e, unit = g.pole.unit_number} or nil
      end
      if entry then
        line_loss_set_burn(entry.entity, g.w)
        entry.w = g.w
        new[net] = entry
        old[net] = nil
      end
    end
  end
  for _, entry in pairs(old) do destroy(entry) end
  storage.generation_loss = new
end

-- What the generation consumers are set to draw on the networks of a surface
---@param surface LuaSurface
function generation_loss_set(surface)
  local total = 0
  for _, entry in pairs(storage.generation_loss or {}) do
    local e = entry.entity
    if e and e.valid and e.surface == surface then total = total + (entry.w or 0) end
  end
  return total
end
