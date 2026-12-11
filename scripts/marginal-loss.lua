-- Marginal loss map (Line losses view, toolkit tick "Marginal loss"): each pole
-- as a dot coloured by the extra power its network loses per extra MW drawn
-- there (solve.lua computes it after each solve while someone looks). Green
-- low, yellow, red high, relative to the highest on the surface; blue where
-- drawing more lowers the losses. Hovering a pole shows the figure.
--
-- UPS: nothing runs while nobody has the tick on. Dots are kept and only
-- recoloured when their step changes, at most DOTS_PER_TICK per tick.
-- Savegame: drawings and their state in storage.marginal_loss, created lazily.

local DOTS_PER_TICK = 400
local HOVER_INTERVAL = 10
local STEPS = colour_scale.STEPS
local BLUE = {0.15, 0.45, 1.0}
local IDLE = {r = 0.5, g = 0.5, b = 0.5, a = 1}

local function state()
  storage.marginal_loss = storage.marginal_loss or {dots = {}, hover = {}}
  return storage.marginal_loss
end

-- Players who have the tick on (Line losses view)
local function viewers()
  local list = {}
  for _, player in pairs(game.connected_players) do
    if toolkit_tick(player.index, "mlf") then list[#list + 1] = player.index end
  end
  table.sort(list)
  return list
end

-- (solve.lua: run the marginal loss stage only while someone looks)
function line_loss_mlf_wanted()
  for _, player in pairs(game.connected_players) do
    if toolkit_tick(player.index, "mlf") then return true end
  end
  return false
end

-- step: 1..STEPS above zero, -1..-STEPS below
local function look(step)
  if step == 0 then return IDLE end
  if step < 0 then
    local f = math.min(1, -step / STEPS)
    return {r = 0.6 - 0.45 * f, g = 0.7 - 0.25 * f, b = BLUE[3], a = 1}
  end
  return (colour_scale.relative_look(step))
end

local function clear(ml)
  for _, dot in pairs(ml.dots) do
    if dot.obj and dot.obj.valid then dot.obj.destroy() end
  end
  ml.dots, ml.queue, ml.pos, ml.tick, ml.players_key = {}, nil, nil, nil, nil
end

local function clear_hover(ml, index)
  local h = ml.hover[index]
  if h and h.obj and h.obj.valid then h.obj.destroy() end
  ml.hover[index] = nil
end

-- A new solve (or new viewers): queue every pole with its step
local function plan(ml, mlf, players)
  local graph = storage.wire_graph or {}
  local maxpos, maxneg = {}, {}
  for unit, v in pairs(mlf) do
    local node = graph[unit]
    local e = node and not node.h and node.e
    if e and e.valid then
      local si = e.surface.index
      if v > (maxpos[si] or 0) then maxpos[si] = v end
      if -v > (maxneg[si] or 0) then maxneg[si] = -v end
    end
  end
  local queue = {}
  for unit, v in pairs(mlf) do
    local node = graph[unit]
    local e = node and not node.h and node.e
    if e and e.valid then
      local si, step = e.surface.index, 0
      if v > 0 and (maxpos[si] or 0) > 0 then
        step = colour_scale.power_step(v, maxpos[si])
      elseif v < 0 and (maxneg[si] or 0) > 0 then
        step = -colour_scale.power_step(-v, maxneg[si])
      end
      queue[#queue + 1] = {unit, step}
    end
  end
  table.sort(queue, function(a, b) return a[1] < b[1] end)
  -- dots of poles no longer listed
  local listed = {}
  for _, item in ipairs(queue) do listed[item[1]] = true end
  for unit, dot in pairs(ml.dots) do
    if not listed[unit] then
      if dot.obj and dot.obj.valid then dot.obj.destroy() end
      ml.dots[unit] = nil
    end
  end
  ml.queue, ml.pos = queue, 1
end

local function draw_queued(ml, players)
  local graph = storage.wire_graph or {}
  local queue, done = ml.queue, 0
  while ml.pos <= #queue and done < DOTS_PER_TICK do
    local unit, step = queue[ml.pos][1], queue[ml.pos][2]
    ml.pos = ml.pos + 1
    local dot = ml.dots[unit]
    if dot and dot.obj and dot.obj.valid then
      if dot.step ~= step then
        dot.obj.color, dot.step = look(step), step
        done = done + 1
      end
    else
      local node = graph[unit]
      local e = node and node.e
      if e and e.valid then
        ml.dots[unit] = {step = step, obj = rendering.draw_circle{
          color = look(step), radius = 2.4, filled = true, target = e, surface = e.surface,
          players = players, render_mode = "chart",
        }}
        done = done + 1
      end
    end
  end
  if ml.pos > #queue then ml.queue, ml.pos = nil, nil end
end

local function update_hover(ml, players, mlf)
  local on = {}
  for _, index in ipairs(players) do on[index] = true end
  for index in pairs(ml.hover) do
    if not on[index] then clear_hover(ml, index) end
  end
  for _, index in ipairs(players) do
    local player = game.get_player(index)
    local pole = player and player.selected
    local v = pole and pole.valid and pole.type == "electric-pole" and mlf and mlf[pole.unit_number]
    if not v then
      clear_hover(ml, index)
    else
      local text = {"line-loss-mlf.hover", string.format("%.2f", 100 * v)}
      local key = pole.unit_number .. ":" .. string.format("%.2f", 100 * v)
      local h = ml.hover[index]
      if not (h and h.key == key and h.obj and h.obj.valid) then
        clear_hover(ml, index)
        ml.hover[index] = {key = key, obj = rendering.draw_text{
          text = text, surface = pole.surface, target = {entity = pole, offset = {x = 0, y = -1.6}},
          color = {1, 1, 1}, scale = 1.5 * player.display_scale, alignment = "center",
          scale_with_zoom = true, players = {player},
        }}
      end
    end
  end
end

-- (line-loading.lua: on_tick)
function marginal_loss_tick(tick)
  local ml = storage.marginal_loss
  local players = viewers()
  if #players == 0 then
    if ml then
      clear(ml)
      for index in pairs(ml.hover) do clear_hover(ml, index) end
    end
    return
  end
  ml = state()
  local mlf, solved = kirchhoff_mlf()
  local key = table.concat(players, ",")
  if ml.players_key ~= key then
    clear(ml)
    ml.players_key = key
  end
  if mlf and solved and ml.tick ~= solved then
    ml.tick = solved
    plan(ml, mlf, players)
  end
  if ml.queue then draw_queued(ml, players) end
  if tick % HOVER_INTERVAL == 0 then update_hover(ml, players, mlf) end
end

-- (line-loading.lua: everything cleared)
function marginal_loss_clear()
  local ml = storage.marginal_loss
  if not ml then return end
  clear(ml)
  for index in pairs(ml.hover) do clear_hover(ml, index) end
end
