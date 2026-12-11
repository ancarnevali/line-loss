-- Colour scale of the Line loading and Line losses views, adjustable per
-- player in the Line Loss Toolkit:
--   power (relative to the busiest wire): a contrast exponent,
--           step = STEPS x (power / busiest)^gamma; gamma 1 = linear
--   rated (share of the wire's rating): where yellow and red start
--   losses, share (Line losses, relative to the wire losing most): contrast
-- Steps to colours and widths for these drawings (and the Line losses view's
-- relative scale) live here; line-loading.lua draws. A player at the defaults
-- shares the common drawing; otherwise line-loading.lua gives them their own.
-- Slider moves are applied at most every APPLY_EVERY ticks.

local STEPS = 20
local APPLY_EVERY = 10
local DEFAULTS = {power = {gamma = 1}, rated = {yellow = 0.6, red = 0.8}, losses = {gamma = 1}, share = {gamma = 1}}
local GREEN, YELLOW, RED = {0.15, 0.80, 0.20}, {1.00, 0.85, 0.10}, {0.90, 0.12, 0.10}

local function mix(a, b, t)
  t = math.max(0, math.min(1, t))
  return {r = a[1] + (b[1] - a[1]) * t, g = a[2] + (b[2] - a[2]) * t, b = a[3] + (b[3] - a[3]) * t, a = 1}
end

colour_scale = {STEPS = STEPS}

-- storage.colour_scale[player index] = {power = {gamma}, rated = {yellow, red}, losses = {gamma}, share = {gamma}}
local function store(index)
  storage.colour_scale = storage.colour_scale or {}
  storage.colour_scale[index] = storage.colour_scale[index] or {}
  return storage.colour_scale[index]
end

---@param index uint
---@param base "power"|"rated"|"losses"|"share"
---@return table  the player's values for that drawing (defaults filled in)
function colour_scale.params(index, base)
  local own = ((storage.colour_scale or {})[index] or {})[base] or {}
  local out = {}
  for k, v in pairs(DEFAULTS[base] or {}) do out[k] = own[k] or v end
  return out
end

---@return boolean  the player is at the defaults for that drawing
function colour_scale.is_default(index, base)
  if not DEFAULTS[base] then return true end
  local p = colour_scale.params(index, base)
  for k, v in pairs(DEFAULTS[base]) do
    if math.abs(p[k] - v) > 1e-9 then return false end
  end
  return true
end

-- A key of the values, so line-loading.lua knows when to recolour
function colour_scale.key(index, base)
  local p = colour_scale.params(index, base)
  if p.gamma then return string.format("g%.2f", p.gamma) end
  return string.format("r%.2f/%.2f", p.yellow, p.red)
end

---@return integer  drawing step of a wire carrying (or losing) w, the busiest vmax
function colour_scale.power_step(w, vmax, p)
  if vmax <= 0 then return 0 end
  local gamma = (p and p.gamma) or 1
  return math.max(1, math.floor(STEPS * (w / vmax) ^ gamma + 0.5))
end

-- Relative scale (Line loading power, Line losses): green, yellow at half, red
function colour_scale.relative_look(step)
  local f = step / STEPS
  local colour = f < 0.5 and mix(GREEN, YELLOW, f / 0.5) or mix(YELLOW, RED, (f - 0.5) / 0.5)
  return colour, 4 + 16 * f
end

-- Share of the rating: green, yellow from p.yellow, red from p.red
function colour_scale.rated_look(step, p)
  p = p or DEFAULTS.rated
  local f = step / STEPS
  local y, r = p.yellow, p.red
  local colour = f < y and mix(GREEN, YELLOW, f / y) or mix(YELLOW, RED, (f - y) / math.max(1e-6, r - y))
  return colour, 4 + 16 * math.min(1, f)
end

-- Toolkit options -----------------------------------------------------------------

local FLOW = "line-loss-scale"

local function slider_row(flow, name, caption, tooltip, min, max, value, text)
  local row = flow.add{type = "flow", direction = "horizontal"}
  row.style.vertical_align = "center"
  row.add{type = "label", caption = caption, tooltip = tooltip}
  local s = row.add{type = "slider", name = name, minimum_value = min, maximum_value = max,
    value = value, value_step = 0.05, discrete_slider = true, tooltip = tooltip}
  s.style.width = 120
  row.add{type = "label", name = name .. "-value", caption = text}
end

local function pct(v) return string.format("%d%%", math.floor(v * 100 + 0.5)) end

---@param frame LuaGuiElement  the toolkit
---@param index uint
---@param view string?  the view on
---@param rated boolean  "Show as % of rating" ticked (Line loading)
---@param share boolean  "loss as % of power carried" ticked (Line losses)
function colour_scale.add_options(frame, index, view, rated, share)
  local flow = frame[FLOW]
  if flow then flow.clear() else flow = frame.add{type = "flow", name = FLOW, direction = "vertical"} end
  flow.visible = view == "power" or view == "losses"
  if not flow.visible then return end
  if view == "losses" then
    local base = share and "share" or "losses"
    local p = colour_scale.params(index, base)
    slider_row(flow, "line-loss-scale-" .. base, {"line-loss-scale.gamma"}, {"line-loss-scale.losses-tooltip"},
      0.2, 1, p.gamma, string.format("%.2f", p.gamma))
  elseif rated then
    local p = colour_scale.params(index, "rated")
    slider_row(flow, "line-loss-scale-yellow", {"line-loss-scale.yellow"}, {"line-loss-scale.yellow-tooltip"},
      0.05, 0.95, p.yellow, pct(p.yellow))
    slider_row(flow, "line-loss-scale-red", {"line-loss-scale.red"}, {"line-loss-scale.red-tooltip"},
      0.1, 1, p.red, pct(p.red))
  else
    local p = colour_scale.params(index, "power")
    slider_row(flow, "line-loss-scale-gamma", {"line-loss-scale.gamma"}, {"line-loss-scale.gamma-tooltip"},
      0.2, 1, p.gamma, string.format("%.2f", p.gamma))
  end
  flow.add{type = "button", name = "line-loss-scale-reset", caption = {"line-loss-scale.reset"},
    style = "mini_button_aligned_to_text_vertically"}
end

local SLIDERS = {
  ["line-loss-scale-gamma"] = {"power", "gamma"},
  ["line-loss-scale-yellow"] = {"rated", "yellow"},
  ["line-loss-scale-red"] = {"rated", "red"},
  ["line-loss-scale-losses"] = {"losses", "gamma"},
  ["line-loss-scale-share"] = {"share", "gamma"},
}

local function mark(index)
  storage.colour_scale_pending = storage.colour_scale_pending or {}
  storage.colour_scale_pending[index] = true
end

local function set_value(element, value, text)
  element.slider_value = value
  local label = element.parent[element.name .. "-value"]
  if label then label.caption = text end
end

-- (control.lua: on_gui_value_changed)
function colour_scale.on_value_changed(event)
  local element = event.element
  if not (element and element.valid) then return end
  local which = SLIDERS[element.name]
  if not which then return end
  local index = event.player_index
  local base, key = which[1], which[2]
  local s = store(index)
  s[base] = s[base] or {}
  local v = math.floor(element.slider_value * 20 + 0.5) / 20
  s[base][key] = v
  local label = element.parent[element.name .. "-value"]
  if label then label.caption = key == "gamma" and string.format("%.2f", v) or pct(v) end
  if base == "rated" then
    -- red always above yellow
    local p = colour_scale.params(index, "rated")
    local flow = element.parent.parent
    local function find(name)
      for _, row in pairs(flow.children) do
        if row[name] then return row[name] end
      end
    end
    if key == "yellow" and p.red <= v then
      s.rated.red = math.min(1, v + 0.05)
      local other = find("line-loss-scale-red")
      if other then set_value(other, s.rated.red, pct(s.rated.red)) end
    elseif key == "red" and p.yellow >= v then
      s.rated.yellow = math.max(0.05, v - 0.05)
      local other = find("line-loss-scale-yellow")
      if other then set_value(other, s.rated.yellow, pct(s.rated.yellow)) end
    end
  end
  mark(index)
end

-- (line-loading.lua: on_gui_click) Reset: the defaults of the drawing shown
---@return boolean  handled
function colour_scale.on_click(element, index, view, rated, share)
  if element.name ~= "line-loss-scale-reset" then return false end
  local s = store(index)
  if view == "losses" then s[share and "share" or "losses"] = nil else s[rated and "rated" or "power"] = nil end
  local frame = element.parent and element.parent.parent
  if frame then colour_scale.add_options(frame, index, view, rated, share) end
  mark(index)
  return true
end

-- Players whose values changed since the last apply (every APPLY_EVERY ticks)
---@return uint[]?
function colour_scale.take_pending(tick)
  local pending = storage.colour_scale_pending
  if not pending or not next(pending) or tick % APPLY_EVERY ~= 0 then return nil end
  local list = {}
  for index in pairs(pending) do list[#list + 1] = index end
  table.sort(list)
  storage.colour_scale_pending = {}
  return list
end
