-- Pole ratings follow Power Overload's defaults, which other mods raise
-- (Krastorio 2, Pyanodon: big 2 GW, substation 400 MW). Power Overload creates
-- its settings in its own settings-final-fixes, which runs before this one.
-- Defaults only, no locks: every rating stays adjustable.
--   big transmission pole = the big electric pole
--   compact substation    = the substation
--   every pole rated above the big electric pole (huge pole and fuse, other
--   mods' poles) x 1/3, or x 2/3 with Krastorio 2 / Pyanodon: 1 GW huge pole in
--   the base game, 6.67 GW with Krastorio 2
local strings = data.raw["string-setting"] or {}
local function setting(pole) return strings["power-overload-max-power-" .. pole] end

local PREFIX = {[""] = 1, k = 1e3, K = 1e3, M = 1e6, G = 1e9, T = 1e12, P = 1e15}
local function watts(text)
  local number, prefix = string.match(text or "", "^%s*([%d%.]+)%s*(%a?)W%s*$")
  number = tonumber(number)
  local scale = PREFIX[prefix or ""]
  return number and scale and number * scale or nil
end
local function energy(w)
  for _, unit in ipairs({{1e12, "TW"}, {1e9, "GW"}, {1e6, "MW"}, {1e3, "kW"}}) do
    if w >= unit[1] then return string.format("%.3g", w / unit[1]) .. unit[2] end
  end
  return string.format("%.3g", w) .. "W"
end

local big, substation = setting("big-electric-pole"), setting("substation")
local transmission, compact = setting("line-loss-big-transmission-pole"), setting("line-loss-compact-substation")
if big and transmission then transmission.default_value = big.default_value end
if substation and compact then compact.default_value = substation.default_value end
local NERF = (mods["Krastorio2"] or mods["Krastorio2-spaced-out"] or mods["pycoalprocessing"]) and 2 / 3 or 1 / 3
local OWN = {["line-loss-big-transmission-pole"] = true, ["line-loss-compact-substation"] = true}
local big_w = big and watts(big.default_value)
if big_w then
  local PREFIX_NAME = "power-overload-max-power-"
  for name, s in pairs(strings) do
    if string.sub(name, 1, #PREFIX_NAME) == PREFIX_NAME then
      local pole = string.sub(name, #PREFIX_NAME + 1)
      local w = watts(s.default_value)
      if w and w > big_w and not OWN[pole] and not string.find(pole, "^po%-interface") then
        s.default_value = energy(w * NERF)
        s.allowed_values = nil
        if pole == "po-huge-electric-pole" then s.localised_description = {"line-loss.po-huge-note"} end
      end
    end
  end
end
