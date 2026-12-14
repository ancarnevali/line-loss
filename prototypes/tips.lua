-- Tips and tricks (0.4.7): category, entries, their simulations (scenes in
-- scripts/tips.lua), tip 5's scripted unlock technology, and the hidden entities
-- the scenes use. All hidden: nothing here changes a save.

local raw = data.raw

-- Scene entities --------------------------------------------------------------------

-- an invisible pole that connects a source or load where it stands (placed on top of
-- a line's pole, so its wire has no length)
local hidden_pole = raw["electric-pole"]["po-hidden-electric-pole-in"]
if hidden_pole then
  local tap = table.deepcopy(hidden_pole)
  tap.name = "ll-tips-tap"
  tap.supply_area_distance = 3
  tap.maximum_wire_distance = 64
  tap.localised_name = {"entity-name.ll-tips-tap"}
  data:extend{tap}
end

local function tint(t, c)
  if type(t) ~= "table" then return end
  if t.filename or t.filenames then if not t.draw_as_shadow then t.tint = c end end
  for _, v in pairs(t) do if type(v) == "table" then tint(v, c) end end
end
local eei = raw["electric-energy-interface"]["electric-energy-interface"]
local function interface(name, priority, colour)
  colour = colour or {1, 1, 1}
  local e = table.deepcopy(eei)
  e.name = name
  e.localised_name = {"entity-name." .. name}
  e.localised_description = nil
  e.hidden = true
  e.minable = nil
  e.gui_mode = "none"
  e.energy_source = {
    type = "electric",
    usage_priority = priority,
    buffer_capacity = "1GJ",
    input_flow_limit = priority == "secondary-input" and "10TW" or "0W",
    output_flow_limit = priority == "secondary-input" and "0W" or "10TW",
  }
  e.energy_production = "0W"
  e.energy_usage = "0W"
  tint(e.picture, colour)
  tint(e.pictures, colour)
  tint(e.animation, colour)
  tint(e.animations, colour)
  return e
end
-- look like the generators they stand for: a steam engine, a solar panel
local function look(e, sprite, animation, icon_of)
  if not (sprite or animation) then return e end
  e.picture, e.pictures, e.animation, e.animations = sprite, nil, animation, nil
  if icon_of and icon_of.icon then e.icon, e.icon_size, e.icons = icon_of.icon, icon_of.icon_size, nil end
  return e
end
if eei then
  local steam = raw.generator and raw.generator["steam-engine"]
  local solar = raw["solar-panel"] and raw["solar-panel"]["solar-panel"]
  data:extend{
    look(interface("ll-tips-source", "secondary-output"), nil, steam and table.deepcopy(steam.horizontal_animation), steam),
    look(interface("ll-tips-solar", "primary-output"), solar and table.deepcopy(solar.picture), nil, solar),
    interface("ll-tips-load", "secondary-input", {0.7, 1, 0.7}),
  }
end

-- Tip 5 unlocks by script (30 MW of power production capacity) ----------------------


-- Category and entries ---------------------------------------------------------------

-- right after Power Overload's category (else the base game's electric network one)
local order = "z[line-loss]"
local cats = raw["tips-and-tricks-item-category"] or {}
for _, name in ipairs({"power-overload", "electric-network"}) do
  if cats[name] and cats[name].order then order = cats[name].order .. "-z[line-loss]" break end
end
data:extend{{type = "tips-and-tricks-item-category", name = "line-loss", order = order}}

local MODS = {"PowerOverload", "line-loss"}
local function sim(n)
  return {
    mods = MODS,
    init_update_count = 600,
    generate_map = true,      -- else the map generator is off: no chunks past the start area
    init = 'remote.call("line-loss-tips", "start", ' .. n .. ')',
  }
end
local function research(tech) return {type = "research", technology = tech} end
-- unlocked with the technology that unlocks a recipe (always, if none does). A research
-- trigger also fires for technologies researched before the tip existed, unlike a
-- build-entity trigger, which only counts entities built from then on.
local function unlocks(recipe)
  for name, tech in pairs(raw.technology) do
    for _, effect in ipairs(tech.effects or {}) do
      if effect.type == "unlock-recipe" and effect.recipe == recipe then return research(name) end
    end
  end
  return true
end

local PLAYTEST = false  -- true: every tip unlocked (playtesting); false before publishing
local entries = {
  -- {name, order, tag, unlock (trigger table, or true = always), simulation tip, indent, title}
  {"line-loss-tips", "a", "", true, nil, nil, true},
  {"line-loss-tip-1", "b01", "[entity=small-electric-pole]", true, 1, 1},
  {"line-loss-tip-2", "b02", "[entity=po-huge-electric-pole]", research("electric-energy-distribution-1"), 2, 1},
  {"line-loss-tip-3", "b03", "[entity=line-loss-big-transmission-pole]", research("electric-energy-distribution-1"), 3, 1},
  {"line-loss-tip-4", "b04", "[entity=medium-electric-pole]", research("electric-energy-distribution-1"), 4, 1},
  {"line-loss-tip-5", "b05", "[entity=steam-engine]", research("solar-energy"), 5, 1},
  {"line-loss-tip-6", "b06", "[entity=solar-panel]", research("solar-energy"), 6, 1},
  {"line-loss-tip-7", "b07", "[entity=line-loss-transformer]", unlocks("line-loss-transformer"), 7, 1},
  {"line-loss-tip-8", "b08", "[entity=line-loss-power-transformer]", research("electric-energy-distribution-2"), 8, 1},
  {"line-loss-tip-11", "b09", "[entity=po-big-electric-fuse]", true, 11, 1},
  {"line-loss-tips-advanced", "c00", "", true, nil, 1, true},
  {"line-loss-tip-9", "c01", "[entity=line-loss-power-transformer]", unlocks("line-loss-power-transformer"), 9, 2},
  {"line-loss-tip-13", "c01b", "[entity=line-loss-transformer]", unlocks("line-loss-power-transformer"), 13, 2},
  {"line-loss-tip-14", "c01c", "[entity=line-loss-grid-transformer]", unlocks("line-loss-power-transformer"), 14, 2},
  {"line-loss-tip-10", "c02", "[entity=line-loss-power-transformer]", research("circuit-network"), 10, 2},
  {"line-loss-tip-12", "c03", "[entity=line-loss-big-transmission-pole]", true, 12, 2},
}
for _, e in ipairs(entries) do
  local item = {
    type = "tips-and-tricks-item",
    name = e[1],
    category = "line-loss",
    order = e[2],
    tag = e[3],
    indent = e[6],
    is_title = e[7] or nil,
    simulation = e[5] and sim(e[5]) or nil,
  }
  if e[1] == "line-loss-tips-advanced" then item.localised_description = "" end   -- title only, no text
  if e[4] == true or PLAYTEST then
    item.starting_status = "unlocked"
  else
    item.trigger = e[4]
  end
  data:extend{item}
end
