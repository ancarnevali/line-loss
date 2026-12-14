-- Migrations: everything saves from released versions need, in one place. Run on
-- every configuration change (after the transformer scan, before the wire graph is
-- built); each step is safe to run again, or guarded by a storage flag.
--
--   before 0.2.2  "Transformer losses" consumer moved from the input to the output
--   before 0.2.5  input "Line loss" consumer of generator-fed transformers removed
--   before 0.3.0  old search / ownership / feeder state cleared
--   0.1.2, 0.2.0  legend window and old map views removed
--   0.4.1         Power Overload's transformers: recipes locked, built ones converted
--                 into Line loss transformers (a few per tick), recipe passed on
--   0.4.6         transformer tiers: existing Line
--                 loss transformers are the Small tier (same prototype, nothing to
--                 convert), Medium/Big recipes for researched techs
--   0.4.13        tier ratings 50/300/1000 -> 5.5/100/800 MW and the size factor:
--                 every configuration change re-rates Line loss transformers; once,
--                 those past the handover are upgraded in place, for free, with a notice;
--                 the loss settings became minimum loss and loss at rated load (new
--                 names: custom values of the old no-load / load loss go back to default)
-- Elsewhere, by design: the solve's FORMAT stamp (solve.lua) rebuilds its cached
-- topology when its layout changes; per-player colour scales ignore old values.

-- 0.4.6: transformer tiers. Recipes of tiers whose technology is already researched.
-- Its one-off notice (Small transformers above their rating) gave way to the 0.4.13
-- one below, which covers saves from before 0.4.6 too.
local function migrate_tiers()
  local wanted = {}
  for _, t in ipairs(LL_TIERS.list) do wanted[t.name] = true end
  for _, force in pairs(game.forces) do
    for _, tech in pairs(force.technologies) do
      if tech.researched then
        for _, effect in pairs(tech.prototype.effects or {}) do
          if effect.type == "unlock-recipe" and wanted[effect.recipe] and force.recipes[effect.recipe] then
            force.recipes[effect.recipe].enabled = true
          end
        end
      end
    end
  end
  -- ratings (tiers, scale, quality) are re-read on the next sampling pass
  for _, parts in pairs(storage.transformers or {}) do
    if parts.ll then parts.rating, parts.loss_factor = nil, nil end
  end
end

-- 0.4.13: new tier ratings (5.5 / 100 / 800 MW, with the size factor). Once per save,
-- every Line loss transformer whose last measured output a bigger, researched tier
-- would carry with less loss is upgraded to that tier, for free, in place: same spot,
-- quality, switch state, circuit conditions and wires, hidden parts, name, colour and
-- hover options. Never downgraded (a lightly loaded or spare transformer stays).
-- Self-contained on purpose: later changes elsewhere must not alter what it does.
local CONTROL_KEYS = {"circuit_enable_disable", "circuit_condition", "connect_to_logistic_network", "logistic_condition"}
local function read_control(e)
  local ok, cb = pcall(function() return e.get_control_behavior() end)
  if not (ok and cb) then return nil end
  local saved = {}
  for _, key in ipairs(CONTROL_KEYS) do
    local ok_k, v = pcall(function() return cb[key] end)
    if ok_k then saved[key] = v end
  end
  return saved
end
local function write_control(e, saved)
  if not saved then return end
  local ok, cb = pcall(function() return e.get_or_create_control_behavior() end)
  if not (ok and cb) then return end
  for _, key in ipairs(CONTROL_KEYS) do
    if saved[key] ~= nil then pcall(function() cb[key] = saved[key] end) end
  end
end

-- The tier (index) at or above the current one losing least at p W, among those the
-- force has researched
local function best_tier(e, p, c, k)
  local current = LL_TIERS.by_name[e.name].index
  local best, best_loss
  for i = current, #LL_TIERS.list do
    local name = LL_TIERS.list[i].name
    local recipe = e.force.recipes[name]
    if i == current or (recipe and recipe.enabled) then
      local S = ll_tier_rating({name = name, quality = e.quality})
      -- (the size factor's scale multiplies every tier alike: it never changes the pick)
      local loss = LL_TIERS.size_factor(S) * ((p > 1000 and c * S or 0) + k * p * p / S)
      if not best_loss or loss < best_loss then best, best_loss = i, loss end
    end
  end
  return best
end

local KEEP = {"name", "color", "hover_up", "hover_down", "hover_rating"}
local function retier(unit, parts, name)
  local e = parts.transformer
  local surface, position, force, quality = e.surface, e.position, e.force, e.quality
  local on, control = e.power_switch_state, read_control(e)
  local id = defines.wire_connector_id
  local body = {}                                    -- the player's circuit wires on the body
  for _, w in pairs({id.circuit_red, id.circuit_green}) do
    local conn = e.get_wire_connector(w, false)
    for _, link in pairs(conn and conn.connections or {}) do
      if link.origin ~= defines.wire_origin.script and link.target.owner.valid then
        body[#body + 1] = {w = w, target = link.target}
      end
    end
  end
  local keep = {}
  for _, key in ipairs(KEEP) do keep[key] = parts[key] end
  e.destroy()
  local new = surface.create_entity{name = name, position = position, force = force, quality = quality, raise_built = true}
  if not new then return nil end
  register_transformer(new)                          -- (no-op if the built event did it)
  unregister_transformer(unit)                       -- the new one inherits the hidden parts
  new.power_switch_state = on
  write_control(new, control)
  for _, item in ipairs(body) do
    if item.target.valid then new.get_wire_connector(item.w, true).connect_to(item.target, false) end
  end
  local np = storage.transformers[new.unit_number]
  if np then for _, key in ipairs(KEEP) do np[key] = keep[key] end end
  return new
end

local function migrate_tier_ratings()
  if storage.ll_tiers_0413_noticed then return end
  storage.ll_tiers_0413_noticed = true
  local s = storage.settings or {}
  local c, k = s.no_load or 0.005, s.copper or 0.02
  local todo = {}
  for unit, parts in pairs(storage.transformers or {}) do
    local e = parts.transformer
    if parts.ll and e and e.valid and LL_TIERS.by_name[e.name] then
      local i = best_tier(e, parts.p_out or 0, c, k)
      if i ~= LL_TIERS.by_name[e.name].index then todo[#todo + 1] = {unit, parts, LL_TIERS.list[i].name} end
    end
  end
  table.sort(todo, function(a, b) return a[1] < b[1] end)   -- same order on every client
  local done, links = 0, {}
  for _, item in ipairs(todo) do
    local new = retier(item[1], item[2], item[3])
    if new then
      done = done + 1
      if #links < 10 then
        links[#links + 1] = string.format("[gps=%s,%s,%s]", new.position.x, new.position.y, new.surface.name)
      end
    end
  end
  if done > 0 then
    local function r(i) return ratings.format_power(ll_tier_rating({name = LL_TIERS.list[i].name})) end
    local more = done > #links and string.format(" (+%d)", done - #links) or ""
    game.print({"line-loss.tiers-notice-0413", r(1), r(2), r(3), done, table.concat(links, " ") .. more})
  end
end

-- Before 0.4.1 Power Overload's transformers were craftable: their recipes are
-- locked, and whoever had them gets the Line loss transformer (Small)
local function migrate_po_recipes()
  for _, force in pairs(game.forces) do
    local po, ll = force.recipes["po-transformer"], force.recipes["line-loss-transformer"]
    if po and po.enabled and ll then ll.enabled = true end
    for _, name in pairs({"po-transformer", "po-transformer-high", "po-transformer-low"}) do
      local recipe = force.recipes[name]
      if recipe then recipe.enabled = false end
    end
  end
end

-- Leftover hidden entities and fields on tracked transformers
local function migrate_transformer_parts()
  for _, parts in pairs(storage.transformers or {}) do
    -- before 0.2.2: the "Transformer losses" consumer was at the input (re-created at
    -- the output by the next refresh)
    local e, pos = parts.ineff_eei, parts.position_out
    if e and e.valid and pos and (e.position.x ~= pos.x or e.position.y ~= pos.y) then
      e.destroy()
      parts.ineff_eei = nil
    end
    -- before 0.2.5: input "Line loss" consumer of generator-fed transformers (the
    -- generators pay for their wires since)
    if parts.line_in_eei then
      if parts.line_in_eei.valid then parts.line_in_eei.destroy() end
      parts.line_in_eei = nil
    end
    parts.gen_burn = nil                         -- before 0.3.0
  end
end

-- Old windows, views and state
local function migrate_legacy_state()
  -- 0.2.0: line-loss map, "power lost per pole" view and feed paths
  legacy_views_clear()
  -- 0.1.2: legend window
  for _, player in pairs(game.players) do
    local legend = player.gui.screen["line-loss-map-legend"]
    if legend then legend.destroy() end
  end
  storage.legend_location = nil
  -- before 0.3.0: transformer searches, pole ownership, feeders, networks no
  -- transformer fed
  storage.line_loss_queue, storage.line_loss_dirty, storage.line_loss_dirty_list = nil, nil, nil
  storage.line_loss_dirty_head, storage.line_loss_pending_networks, storage.line_loss_input_poles = nil, nil, nil
  storage.line_loss_feeders, storage.line_loss_job, storage.pole_dist, storage.source_reach = nil, nil, nil, nil
  storage.gen_dist, storage.gen_reach = nil, nil
  storage.net_seeds, storage.net_queue, storage.pole_net, storage.net_poles = nil, nil, nil, nil
end

function run_migrations()
  migrate_legacy_state()
  migrate_transformer_parts()
  migrate_po_recipes()
  ll_queue_all_conversions()                     -- 0.4.1: PO transformers -> Small (a few per tick)
  storage.summary_peak = nil                     -- the 10-minute peak of 0.2.4 builds
  migrate_tiers()
  migrate_tier_ratings()
end
