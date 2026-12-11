-- Pole power ratings (W, normal quality) from Power Overload's startup
-- settings, and the line resistance derived from them. Works in both the data
-- and the control stage. Everything here is derived from startup settings and
-- active mods, so it is the same on every client and never needs saving.

local REFERENCE_POLE = "big-electric-pole"

local ratings = {}

-- "Tight pole ratings" (map setting): ratings low enough that lines run near
-- them: a third of Power Overload's default rating (not the startup setting),
-- up to the next 5 MW; the small pole keeps its default (base game: small 10,
-- medium 20, substation 45, big 100 MW, huge 1 GW). Line loss's big transmission
-- pole and compact substation as the big pole and the substation; fuses follow
-- their pole. Resistance follows them too (r = sqrt(big / pole)).
local TIGHT_AS = {["line-loss-big-transmission-pole"] = "big-electric-pole", ["line-loss-compact-substation"] = "substation"}
local MW = 1e6

local function make_tight(shared, mods, rating, fuse_to_pole)
  local defaults = {}
  local ok, names = pcall(shared.get_pole_names, mods)
  for name, value in pairs(ok and names or {}) do
    local okp, watts = pcall(shared.validate_and_parse_energy, value, true)
    if okp and type(watts) == "number" and watts > 0 then defaults[name] = watts end
  end
  return function(prototype_name)
    local name = fuse_to_pole[prototype_name] or prototype_name
    if string.sub(name, 1, 12) == "po-interface" then return rating(prototype_name) end  -- not a line
    local w = defaults[TIGHT_AS[name] or name] or rating(prototype_name)
    if not w then return nil end
    if name == "small-electric-pole" then return w end
    return math.max(5, math.ceil(w / MW / 3 / 5 - 1e-9) * 5) * MW
  end
end

---@param shared table   Power Overload's shared.lua
---@param startup table  settings.startup
---@param mods table     mods (data stage) or script.active_mods (control stage)
---@return fun(prototype_name: string): number?  resistance per tile (big pole = 1), nil if unrated
function ratings.make_resistance_lookup(shared, startup, mods, tight)
  local aliases = (shared.get_pole_aliases and shared.get_pole_aliases()) or {}
  -- A fuse is the same line as its pole, so it uses its pole's rating rather
  -- than its own (fuses are rated lower so that they blow first).
  local fuse_to_pole = {}
  if shared.get_poles_to_make_fuses and shared.get_name_for_fuse and shared.get_prototype_name_for_pole then
    for _, pole_name in pairs(shared.get_poles_to_make_fuses(mods)) do
      fuse_to_pole[shared.get_name_for_fuse(pole_name)] = shared.get_prototype_name_for_pole(pole_name)
    end
  end

  local function rating(prototype_name)
    local name = fuse_to_pole[prototype_name] or prototype_name
    local setting = startup["power-overload-max-power-" .. (aliases[name] or name)]
    local value = setting and setting.value
    if type(value) ~= "string" then return nil end
    local ok, watts = pcall(shared.validate_and_parse_energy, value, true)
    if ok and type(watts) == "number" and watts > 0 then return watts end
    return nil
  end

  ratings.last_rating = rating  -- raw W lookup, see make_rating_lookup
  ratings.fuse_to_pole = fuse_to_pole  -- fuse prototype -> its pole's prototype
  if tight then rating = make_tight(shared, mods, rating, fuse_to_pole) end
  local reference = rating(REFERENCE_POLE)
  local cache = {}
  return function(prototype_name)
    local r = cache[prototype_name]
    if r == nil then
      local own = reference and rating(prototype_name)
      -- r = sqrt(P_ref / P_pole): a pole rated for 30x less power has ~5.5x
      -- the resistance per tile
      r = own and math.sqrt(reference / own) or false
      cache[prototype_name] = r
    end
    return r or nil
  end
end

-- Rated power (W, normal quality) of a pole prototype, from Power Overload's
-- settings (or the tight ratings); fuses use their pole's rating. nil if unrated.
---@return fun(prototype_name: string): number?
function ratings.make_rating_lookup(shared, startup, mods, tight)
  ratings.make_resistance_lookup(shared, startup, mods)
  local rating = ratings.last_rating
  if tight then rating = make_tight(shared, mods, rating, ratings.fuse_to_pole) end
  local cache = {}
  return function(prototype_name)
    local w = cache[prototype_name]
    if w == nil then
      w = rating(prototype_name) or false
      cache[prototype_name] = w
    end
    return w or nil
  end
end

-- Power for display, three significant digits at most: 503W, 47.4kW, 1.25MW.
-- Power Overload's formatter prints every digit below 1 kW.
local POWER_UNITS = {"W", "kW", "MW", "GW", "TW", "PW"}
---@param watts number
---@return string
function ratings.format_power(watts)
  if not (watts == watts) or watts == math.huge or watts == -math.huge then return "0W" end
  local sign = watts < 0 and "-" or ""
  local v, i = math.abs(watts), 1
  while v >= 999.5 and i < #POWER_UNITS do
    v, i = v / 1000, i + 1
  end
  local text
  if v >= 99.95 then
    text = string.format("%.0f", v)
  elseif v >= 9.995 then
    text = string.format("%.1f", v)
  else
    text = string.format("%.2f", v)
  end
  if text:find("%.") then text = text:gsub("0+$", ""):gsub("%.$", "") end
  if text == "0" then sign = "" end
  return sign .. text .. POWER_UNITS[i]
end

-- Unit for a set of figures shown together: the one that suits the largest
-- (W = 1, kW = 2, ...)
---@param largest number  watts
---@return integer
function ratings.power_unit(largest)
  local v, i = math.abs(largest or 0), 1
  if not (v == v) or v == math.huge then return 1 end
  while v >= 999.5 and i < #POWER_UNITS do
    v, i = v / 1000, i + 1
  end
  return i
end

-- Power in a fixed unit, so figures shown together share it: 1MW, 0.1MW,
-- 0.326MW. Three significant digits at most, trailing zeros dropped;
-- "<0.001MW" when a non-zero value would round to zero.
---@param watts number
---@param unit integer  from ratings.power_unit
---@return string
function ratings.format_power_in(watts, unit)
  if not (watts == watts) or watts == math.huge or watts == -math.huge then watts = 0 end
  local v = watts / 1000 ^ (unit - 1)
  local a = math.abs(v)
  local text
  if a >= 99.95 then
    text = string.format("%.0f", v)
  elseif a >= 9.995 then
    text = string.format("%.1f", v)
  elseif a >= 0.9995 then
    text = string.format("%.2f", v)
  else
    text = string.format("%.3f", v)
  end
  if text:find("%.") then text = text:gsub("0+$", ""):gsub("%.$", "") end
  if text == "0" or text == "-0" then
    if watts ~= 0 and unit > 1 then return "<0.001" .. POWER_UNITS[unit] end
    text = "0"
  end
  return text .. POWER_UNITS[unit]
end

return ratings
