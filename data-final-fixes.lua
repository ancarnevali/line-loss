-- "Line resistance" row in every rated pole's tooltip (after all mods have
-- added their poles). Resistance per tile of wire, relative to the big
-- electric pole; fuses show their pole's value. Normal quality.

if not util then util = require("util") end  -- shared.lua uses the global util
local shared = require("__PowerOverload__/shared")
local ratings = require("__line-loss__/scripts/ratings")

-- With the "Tight pole ratings" map setting in mind (0.4.4), the tight rating too:
-- a map setting can't change a tooltip, so it is always shown.
local tight_rating = ratings.make_rating_lookup(shared, settings.startup, mods, true)
local resistance = ratings.make_resistance_lookup(shared, settings.startup, mods)

local function mw(w)
  local v = w / 1e6
  if v >= 1000 then return string.format("%g", v / 1000) .. " GW" end
  return string.format("%g", v) .. " MW"
end

for prototype_name, prototype in pairs(data.raw["electric-pole"]) do
  if prototype_name ~= "po-interface" and string.sub(prototype_name, 1, 10) ~= "po-hidden-" then
    local r = resistance(prototype_name)
    if r then
      prototype.custom_tooltip_fields = prototype.custom_tooltip_fields or {}
      local wt = tight_rating(prototype_name)
      table.insert(prototype.custom_tooltip_fields, {
        name = {"description.line-loss-resistance"},
        value = string.format("%.2g", r) .. "×",
        order = 151,
      })
      if wt then
        table.insert(prototype.custom_tooltip_fields, {
          name = {"description.line-loss-tight-rating"},
          value = mw(wt),
          order = 152,
        })
      end
    end
  end
end

-- Power Overload's high- and low-priority transformers are hidden: their
-- output priority makes them supply first or last, while this mod splits a
-- network's supply among its transformers as if they shared the load. Their
-- recipes are taken out of the technologies and disabled; transformers already
-- built keep working.
local PRIORITY_TRANSFORMERS = {["po-transformer-high"] = true, ["po-transformer-low"] = true}

for _, technology in pairs(data.raw.technology) do
  local effects = technology.effects
  if effects then
    for i = #effects, 1, -1 do
      local effect = effects[i]
      if effect.type == "unlock-recipe" and PRIORITY_TRANSFORMERS[effect.recipe] then
        table.remove(effects, i)
      end
    end
  end
end

for name in pairs(PRIORITY_TRANSFORMERS) do
  local recipe = data.raw.recipe[name]
  if recipe then
    recipe.enabled = false
    recipe.hidden = true
  end
  local item = data.raw.item[name]
  if item then
    item.hidden = true
  end
  local entity = data.raw["electric-pole"][name] or data.raw["power-switch"][name]
  if entity then
    entity.hidden_in_factoriopedia = true
  end
end

-- Transmission poles: every pole (fuses and other mods' poles included) that
-- Power Overload rates at the big electric pole's rating or more carries power
-- only: no supply area. Their names say so. Hidden poles are
-- left alone.
local rating = ratings.make_rating_lookup(shared, settings.startup, mods)
local reference = rating("big-electric-pole")
-- The big electric pole is hidden: recipe, item and entity. Big poles already
-- built keep their supply area; mined, they give a big transmission pole, and
-- the upgrade planner turns them into one. Only the big transmission pole is
-- crafted and used in recipes.
local BIG, BIG_TRANSMISSION = "big-electric-pole", "line-loss-big-transmission-pole"
if data.raw["electric-pole"][BIG_TRANSMISSION] then
  for _, technology in pairs(data.raw.technology) do
    local effects = technology.effects
    if effects then
      for i = #effects, 1, -1 do
        if effects[i].type == "unlock-recipe" and effects[i].recipe == BIG then table.remove(effects, i) end
      end
    end
  end
  if data.raw.recipe[BIG] then data.raw.recipe[BIG].enabled, data.raw.recipe[BIG].hidden = false, true end
  local big = data.raw["electric-pole"][BIG]
  if big then
    big.hidden = true
    big.next_upgrade = BIG_TRANSMISSION
    -- (an entity with next_upgrade may not mine into a hidden item)
    if big.minable then big.minable.result, big.minable.results = BIG_TRANSMISSION, nil end
  end
  if data.raw.item[BIG] then data.raw.item[BIG].hidden = true end
  -- Recipes that take the big electric pole (other mods' poles and fuses, ...)
  -- take the big transmission pole instead
  for name, recipe in pairs(data.raw.recipe) do
    local list = name ~= BIG and recipe.ingredients
    if list then
      local into, from
      for i, ing in ipairs(list) do
        local n = ing.name or ing[1]
        if n == BIG_TRANSMISSION then into = i elseif n == BIG and (ing.type or "item") == "item" then from = i end
      end
      if from then
        local ing = list[from]
        local amount = ing.amount or ing[2] or 1
        if into then
          local other = list[into]
          if other.amount then other.amount = other.amount + amount else other[2] = (other[2] or 1) + amount end
          table.remove(list, from)
        else
          list[from] = {type = "item", name = BIG_TRANSMISSION, amount = amount}
        end
      end
    end
  end
end
if reference then
  -- Transmission poles named "<size> transmission pole/fuse" where Line loss
  -- knows the pole; other mods' poles keep their own name (a localised name
  -- can't be edited). Poles that already have no supply area count too (the
  -- runtime rule), fuses only through their pole's rating.
  local NAMES = {
    [BIG_TRANSMISSION] = true, ["po-huge-electric-pole"] = true, ["po-big-electric-fuse"] = true,
    ["po-huge-electric-fuse"] = true, ["floating-electric-pole"] = true,
  }
  local fuses = ratings.fuse_to_pole or {}
  for name, pole in pairs(data.raw["electric-pole"]) do
    local hidden = pole.hidden or name == BIG or name == "po-interface" or string.sub(name, 1, 10) == "po-hidden-"
    local w = not hidden and rating(name)
    -- substations distribute, whatever their rating (e.g. Py's Nexelit substation)
    local rated_big = w and w >= reference and not string.find(name, "substation", 1, true)
    local no_supply = not hidden and not fuses[name] and pole.supply_area_distance ~= nil and pole.supply_area_distance <= 0
    if rated_big or no_supply then
      pole.supply_area_distance = 0
      pole.localised_description = {"line-loss.transmission-description"}
      if NAMES[name] then
        pole.localised_name = {"line-loss.name-" .. name}
        for _, item in pairs(data.raw.item) do
          if item.place_result == name then item.localised_name = pole.localised_name end
        end
      end
    end
  end
end

-- Crafting menu: an "Energy" tab, adapted from Energy Category by Lumme (MIT,
-- https://mods.factorio.com/mod/EnergyCategory; icon from it): energy items in
-- rows by what they do, with poles split into transmission and distribution
-- (each by rating, poles before their fuses) and a row for transformers. With
-- Energy Category installed, its tab and rows are used and only the poles and
-- transformers are sorted here.
do
  local raw = data.raw
  local ec = raw["item-group"] and raw["item-group"]["energy"] ~= nil
  local new = {}
  if not ec then
    new[#new + 1] = {type = "item-group", name = "energy", order = "ab-line-loss",
      icon = "__line-loss__/graphics/group/energy.png", icon_size = 128}
  end
  local rows = {
    {"energy-boiling", "a[boiling]"},
    {"energy-electricity-logistics", "b[electricity-logistics]"},
    {"energy-electricity-storage", "b[electricity-storage]"},
    {"energy-electricity", "b[electricity]"},
    {"energy-heating-logistics", "c[heating-logistics]"},
    {"energy-heating", "c[heating]"},
    {"energy-fusion", "e[fusion]"},
    {"line-loss-transmission", "b[electricity-logistics]-a[line-loss]-a"},
    {"line-loss-distribution", "b[electricity-logistics]-a[line-loss]-b"},
    {"line-loss-transformers", "b[electricity-logistics]-a[line-loss]-c"},
  }
  for _, row in ipairs(rows) do
    if not (raw["item-subgroup"] and raw["item-subgroup"][row[1]]) then
      new[#new + 1] = {type = "item-subgroup", name = row[1], group = "energy", order = row[2] .. "-line-loss"}
    end
  end
  data:extend(new)
  if not ec then
    local moves = {
      ["boiler"] = {"energy-boiling", "a"}, ["heat-exchanger"] = {"energy-boiling", "c-b"},
      ["solar-panel"] = {"energy-electricity", "b"}, ["steam-engine"] = {"energy-electricity", "c"},
      ["steam-turbine"] = {"energy-electricity", "d"}, ["lightning-rod"] = {"energy-electricity", "f-a"},
      ["lightning-collector"] = {"energy-electricity", "f-b"},
      ["accumulator"] = {"energy-electricity-storage", "a"},
      ["heat-pipe"] = {"energy-heating-logistics", "a-b"},
      ["nuclear-reactor"] = {"energy-heating", "g"}, ["heating-tower"] = {"energy-heating", "f-z"},
      ["fusion-reactor"] = {"energy-fusion", "e-y"}, ["fusion-generator"] = {"energy-fusion", "e-z"},
    }
    for name, move in pairs(moves) do
      local item = raw.item[name]
      if item then item.subgroup, item.order = move[1], move[2] end
    end
  end
  for _, item in pairs(raw.item) do
    local name = item.place_result
    local pole = name and raw["electric-pole"][name]
    if pole and not (pole.hidden or item.hidden) and name ~= "po-interface" and string.sub(name, 1, 10) ~= "po-hidden-" then
      local w = rating(name)
      if w and reference then
        local carrier = not (ratings.fuse_to_pole or {})[name] and pole.supply_area_distance == 0
        local big = w >= reference and not string.find(name, "substation", 1, true)
        item.subgroup = (big or carrier) and "line-loss-transmission" or "line-loss-distribution"
        item.order = string.format("%016.0f-%s", w, string.find(name, "fuse") and "b" or "a")
      end
    elseif name and raw["power-switch"] and raw["power-switch"][name]
        and string.sub(name, 1, 14) == "po-transformer" and not item.hidden then
      item.subgroup = "line-loss-transformers"
    end
  end
end

-- Line loss transformer (0.4.0): Power Overload's transformer with Line loss's
-- own energy transfer, so parallel transformers split the load by the power
-- flow. Same entity and hidden parts as PO's (created by Line loss); PO's
-- transformers upgrade to it.
do
  local raw = data.raw
  local po = raw["power-switch"] and raw["power-switch"]["po-transformer"]
  local po_item = raw.item["po-transformer"]
  local po_recipe = raw.recipe["po-transformer"]
  if po and po_item and po_recipe then
    local NAME = "line-loss-transformer"
    local icons = {{icon = "__PowerOverload__/graphics/icons/transformer.png", icon_size = 64, tint = {0.65, 0.85, 1}}}
    local entity = table.deepcopy(po)
    entity.name = NAME
    entity.icons, entity.icon = icons, nil
    entity.minable.result = NAME
    entity.placeable_by = {item = NAME, count = 1}
    entity.next_upgrade = nil
    entity.fast_replaceable_group = "transformer"
    entity.wire_max_distance = 9               -- circuit wires on the body (copper ones go to its hidden poles)
    entity.localised_name = {"entity-name." .. NAME}
    entity.localised_description = {"entity-description." .. NAME}
    local item = table.deepcopy(po_item)
    item.name = NAME
    item.icons, item.icon = icons, nil
    item.place_result = NAME
    item.order = (po_item.order or "a") .. "-b"
    item.localised_name = {"entity-name." .. NAME}
    item.localised_description = {"entity-description." .. NAME}
    local recipe = table.deepcopy(po_recipe)
    recipe.name = NAME
    recipe.results = {{type = "item", name = NAME, amount = 1}}
    recipe.main_product = nil
    recipe.localised_name = {"entity-name." .. NAME}
    data:extend{entity, item, recipe}
    -- its circuit readings: a hidden constant combinator on the body, wired by script
    local cc = raw["constant-combinator"] and raw["constant-combinator"]["constant-combinator"]
    if cc then
      local signals = table.deepcopy(cc)
      signals.name = NAME .. "-signals"
      signals.hidden = true
      signals.flags = {"not-on-map", "not-selectable-in-game", "not-blueprintable", "not-deconstructable",
        "hide-alt-info", "not-flammable", "not-repairable", "not-upgradable", "no-copy-paste", "placeable-off-grid"}
      signals.minable, signals.placeable_by, signals.next_upgrade, signals.fast_replaceable_group = nil, nil, nil, nil
      signals.collision_mask = {layers = {}}
      signals.collision_box = {{0, 0}, {0, 0}}
      signals.selection_box = nil
      signals.sprites = util.empty_sprite()
      signals.activity_led_sprites = util.empty_sprite()
      signals.draw_circuit_wires = false
      signals.circuit_wire_max_distance = 9
      signals.icons, signals.icon = icons, nil
      signals.localised_name = {"entity-name." .. NAME}
      data:extend{signals}
    end
    -- its own hidden interfaces, so the electric network info lists it by name
    local eeis = raw["electric-energy-interface"] or {}
    for _, side in pairs({"in", "out"}) do
      local base = eeis["po-transformer-interface-hidden-" .. side]
      if base then
        local eei = table.deepcopy(base)
        eei.name = NAME .. "-interface-hidden-" .. side
        eei.icons, eei.icon = icons, nil
        eei.localised_name = {"entity-name." .. NAME}
        data:extend{eei}
        -- output: "Show as" copies named after each power source, for the electricity overview
        if side == "out" then
          local copies = {}
          local OUTPUTS = {["primary-output"] = true, ["secondary-output"] = true, ["tertiary"] = false}
          for _, kind in pairs({"generator", "burner-generator", "solar-panel", "fusion-generator", "lightning-attractor",
              "electric-energy-interface"}) do
            for pname, p in pairs(raw[kind] or {}) do
              local visible = not p.hidden and not (p.flags and (function()
                for _, f in pairs(p.flags) do if f == "hidden" then return true end end
              end)())
              local energy = p.energy_source
              -- electric-energy-interface: only those producing (modded generators, e.g. wind turbines)
              local producing = kind ~= "electric-energy-interface" or (energy and OUTPUTS[energy.usage_priority])
              if visible and producing and energy and (energy.type == "electric" or energy.type == nil)
                  and not pname:find("^po%-") and not pname:find("^line%-loss") and not pname:find("^ll%-") then
                local c = table.deepcopy(base)
                c.name = eei.name .. "-as-" .. pname
                c.icons = p.icons or (p.icon and {{icon = p.icon, icon_size = p.icon_size or 64}}) or icons
                c.icon = nil
                c.localised_name = {"line-loss-show-as.entity", p.localised_name or {"entity-name." .. pname}}
                copies[#copies + 1] = c
              end
            end
          end
          -- combined entries (not one prototype): solar panels and accumulators
          local solar, acc = raw["solar-panel"] and raw["solar-panel"]["solar-panel"], raw.accumulator and raw.accumulator.accumulator
          if solar and acc then
            local function layer(p, shift)
              local list = {}
              for _, l in pairs(p.icons or {{icon = p.icon, icon_size = p.icon_size or 64}}) do
                local c = table.deepcopy(l)
                c.scale = 0.3 * (64 / (c.icon_size or 64))
                c.shift = shift
                list[#list + 1] = c
              end
              return list
            end
            local c = table.deepcopy(base)
            c.name = eei.name .. "-as-solar-accumulator"
            c.icons = layer(solar, {-6, -6})
            for _, l in pairs(layer(acc, {6, 6})) do c.icons[#c.icons + 1] = l end
            c.icon = nil
            c.localised_name = {"line-loss-show-as.entity", {"line-loss-show-as.solar-accumulator"}}
            copies[#copies + 1] = c
          end
          if #copies > 0 then data:extend(copies) end
        end
      end
    end
    -- unlocked with PO's transformer
    for _, technology in pairs(raw.technology) do
      for _, effect in pairs(technology.effects or {}) do
        if effect.type == "unlock-recipe" and effect.recipe == "po-transformer" then
          table.insert(technology.effects, {type = "unlock-recipe", recipe = NAME})
          break
        end
      end
    end
    -- the upgrade planner turns PO's transformers into this one
    -- (only where it mines into a visible item: Factorio forbids next_upgrade otherwise,
    -- e.g. PO's -high / -low variants)
    local function mines_visible(t)
      local m = t.minable
      if not m then return true end
      local results = m.results or (m.result and {{type = "item", name = m.result}}) or {}
      for _, r in pairs(results) do
        local it = (r.type == nil or r.type == "item") and raw.item[r.name or r[1]]
        if it and it.hidden then return false end
      end
      return true
    end
    -- Power Overload's transformers are replaced by this one (0.4.1): recipes and items
    -- hidden, unlocks removed; built ones are converted by script, mine into this one,
    -- and blueprints with them are built with this one's item (then converted)
    local PO_TRANSFORMERS = {["po-transformer"] = true, ["po-transformer-high"] = true, ["po-transformer-low"] = true}
    for _, technology in pairs(raw.technology) do
      local effects = technology.effects
      for i = #(effects or {}), 1, -1 do
        if effects[i].type == "unlock-recipe" and PO_TRANSFORMERS[effects[i].recipe] then table.remove(effects, i) end
      end
    end
    for name in pairs(PO_TRANSFORMERS) do
      local recipe, item = raw.recipe[name], raw.item[name]
      if recipe then recipe.enabled, recipe.hidden = false, true end
      if item then item.hidden = true end
    end
    for _, recipe in pairs(raw.recipe) do       -- other recipes needing PO's transformer
      for _, ing in pairs(recipe.ingredients or {}) do
        if PO_TRANSFORMERS[ing.name or ing[1]] then
          if ing.name then ing.name = NAME else ing[1] = NAME end
        end
      end
    end
    for name in pairs(PO_TRANSFORMERS) do
      local t = raw["power-switch"][name]
      if t then
        t.fast_replaceable_group = "transformer"
        t.minable = t.minable or {mining_time = 0.5}
        t.minable.result, t.minable.results, t.minable.count = NAME, nil, nil
        t.placeable_by = {item = NAME, count = 1}
        t.hidden_in_factoriopedia = true
        if mines_visible(t) then t.next_upgrade = NAME end
      end
    end
  end
end
