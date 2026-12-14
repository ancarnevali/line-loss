-- Line loss transformer tiers (0.4.6): each has its own nameplate rating S
-- (not a throughput limit: it sets the load and no-load losses and the share in
-- the split). Shared by the data stage (tooltips) and the runtime.
-- The small tier keeps the original prototype name, so existing transformers,
-- items and blueprints become small transformers with nothing to convert.

local tiers = {}

tiers.list = {
  {name = "line-loss-transformer", rating = 5.5e6, cost = 1, tint = {0.65, 0.80, 1.00}},          -- Small transformer
  {name = "line-loss-power-transformer", rating = 100e6, cost = 6, tint = {0.70, 1.00, 0.70}},   -- Medium transformer
  {name = "line-loss-grid-transformer", rating = 800e6, cost = 12, tint = {1.00, 0.85, 0.60}},      -- Big transformer
}
tiers.by_name = {}
for i, t in ipairs(tiers.list) do
  t.index = i
  tiers.by_name[t.name] = t
end

local REFERENCE = 300e6       -- the big pole's rating in the base game

-- Size (0.4.13): bigger transformers lose a smaller share, as real ones do (losses
-- grow slower than the rating). Both loss settings are the Medium's figures; a tier
-- rated S pays them times (S / Medium)^-SIZE_EXPONENT.
local SIZE_EXPONENT = 0.09
local SIZE_REFERENCE = 100e6  -- the Medium's rating

-- Ratings scale with the big pole's default (Krastorio 2, Pyanodon: as Power
-- Overload scales its poles); never with tight ratings
function tiers.scale(shared, mods)
  local ok, names = pcall(shared.get_pole_names, mods)
  local value = ok and names and names["big-electric-pole"]
  if not value then return 1 end
  local okp, watts = pcall(shared.validate_and_parse_energy, value, true)
  if okp and type(watts) == "number" and watts > 0 then return watts / REFERENCE end
  return 1
end

-- Rated power (W) of a tier at a quality multiplier (1 = normal)
function tiers.rating(name, scale, quality_multiplier)
  local t = tiers.by_name[name]
  if not t then return nil end
  return t.rating * (scale or 1) * (quality_multiplier or 1)
end

-- Loss multiplier of a transformer rated `rating` W (quality and scale included)
function tiers.size_factor(rating, scale)
  if not (rating and rating > 0) then return 1 end
  return (rating / (SIZE_REFERENCE * (scale or 1))) ^ -SIZE_EXPONENT
end

-- The two transformer loss settings (0.4.13), as shares: the minimum loss m (at the
-- best load) and the total loss at rated load r, both for the Medium. Underneath:
-- no-load c and load loss k at rating, with c + k = r and 2·sqrt(c·k) = m. r below
-- m counts as m (the best load is then the rating).
function tiers.loss_shares(m, r)
  m, r = math.max(m or 0, 0), math.max(r or 0, 0)
  if r < m then r = m end
  local d = math.sqrt(r * r - m * m)
  return (r - d) / 2, (r + d) / 2        -- c, k
end

-- Power (W) above which a transformer rated S2 loses less than one rated S1 < S2, with
-- no-load c and load loss k: f1(c·S1/P + k·P/S1) = f2(c·S2/P + k·P/S2). nil if never.
function tiers.handover(S1, S2, c, k, scale)
  if not (c > 0 and k > 0) then return nil end
  local f1, f2 = tiers.size_factor(S1, scale), tiers.size_factor(S2, scale)
  local num, den = c * (f2 * S2 - f1 * S1), k * (f1 / S1 - f2 / S2)
  if num > 0 and den > 0 then return math.sqrt(num / den) end
end

-- The big pole's rating at that scale: reference for the internal resistance
function tiers.reference(scale)
  return REFERENCE * (scale or 1)
end

return tiers
