-- Refresh a panel in place: the panel is described as a list of specs, and the
-- elements already there are reused where they match (same type, name, style
-- and style overrides), changing only caption, tooltip, state and tags.
-- Elements are added or destroyed only where the layout changes, because
-- destroying an element stops the player dragging the panel.
--
-- spec: {type, name?, caption?, tooltip?, state?, tags?, style?, direction?,
--        font?, font_color?, vertical_align?, children? (specs, for flows),
--        after? (function(element), run on every refresh)}

local gui_sync = {}

local function key_of(spec)
  local c = spec.font_color
  return table.concat({spec.type, spec.name or "", spec.style or "", spec.direction or "", spec.font or "",
    c and (c[1] .. "," .. c[2] .. "," .. c[3]) or "", spec.vertical_align or ""}, "|")
end

local function with_key(tags, key)
  local t = {}
  for k, v in pairs(tags or {}) do t[k] = v end
  t.gui_sync = key
  return t
end

local function create(container, spec, key)
  local e = container.add{type = spec.type, name = spec.name, caption = spec.caption, tooltip = spec.tooltip,
    state = spec.state, style = spec.style, direction = spec.direction, tags = with_key(spec.tags, key)}
  if spec.font then e.style.font = spec.font end
  if spec.font_color then e.style.font_color = spec.font_color end
  if spec.vertical_align then e.style.vertical_align = spec.vertical_align end
  return e
end

---@param container LuaGuiElement
---@param specs table[]
function gui_sync.sync(container, specs)
  local children = container.children
  local n = #specs
  local rebuild_from = nil
  for i = 1, n do
    local spec = specs[i]
    local key = key_of(spec)
    local e = not rebuild_from and children[i]
    if e and e.valid and e.tags and e.tags.gui_sync == key then
      if spec.caption ~= nil then e.caption = spec.caption end
      e.tooltip = spec.tooltip or ""
      if spec.state ~= nil then e.state = spec.state end
      e.tags = with_key(spec.tags, key)
    else
      if not rebuild_from then
        rebuild_from = i
        for j = #children, i, -1 do children[j].destroy() end
      end
      e = create(container, spec, key)
    end
    if spec.children then gui_sync.sync(e, spec.children) end
    if spec.after then spec.after(e) end
  end
  if not rebuild_from then
    for j = #children, n + 1, -1 do children[j].destroy() end
  end
end

return gui_sync
