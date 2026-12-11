-- Migrations: what saves from released versions need, run on configuration change
-- (after the transformer scan, before the wire graph is built)

function run_migrations()
  -- 0.4.1: Power Overload's transformers become Line loss transformers (a few per tick)
  ll_queue_all_conversions()
  -- Line-loss map, "power lost per pole" view and feed paths (replaced in 0.2.0)
  legacy_views_clear()
  -- Legend window from 0.1.2 (removed)
  for _, player in pairs(game.players) do
    local legend = player.gui.screen["line-loss-map-legend"]
    if legend then legend.destroy() end
  end
  storage.legend_location = nil
  -- Power Overload's transformers are hidden (data-final-fixes): lock their recipes
  -- in saves that had unlocked them
  -- 0.4.1: Power Overload's transformer too; who had it gets the Line loss transformer
  for _, force in pairs(game.forces) do
    local po, ll = force.recipes["po-transformer"], force.recipes["line-loss-transformer"]
    if po and po.enabled and ll then ll.enabled = true end
    for _, name in pairs({"po-transformer", "po-transformer-high", "po-transformer-low"}) do
      local recipe = force.recipes[name]
      if recipe then recipe.enabled = false end
    end
  end
  for _, parts in pairs(storage.transformers or {}) do
    -- before 0.2.2: the "Transformer losses" consumer was at the input (re-created at
    -- the output by the next refresh)
    local e, pos = parts.ineff_eei, parts.position_out
    if e and e.valid and pos and (e.position.x ~= pos.x or e.position.y ~= pos.y) then
      e.destroy()
      parts.ineff_eei = nil
    end
    parts.gen_burn = nil                         -- before 0.3.0
  end
  -- before 0.3.0: transformer searches, pole ownership, feeders, networks no
  -- transformer fed
  storage.line_loss_queue, storage.line_loss_dirty, storage.line_loss_dirty_list = nil, nil, nil
  storage.line_loss_dirty_head, storage.line_loss_pending_networks, storage.line_loss_input_poles = nil, nil, nil
  storage.line_loss_feeders, storage.line_loss_job, storage.pole_dist, storage.source_reach = nil, nil, nil, nil
  storage.gen_dist, storage.gen_reach = nil, nil
  storage.net_seeds, storage.net_queue, storage.pole_net, storage.net_poles = nil, nil, nil, nil
end
