-- Power Overload's side, as far as Line loss sees it: a po-transformer built with
-- raise_built (or by MOCK.build) gets PO's hidden poles and interfaces.
MOCK.proto["constant-combinator"] = nil
local function cc_proto()
  local p = {name = "constant-combinator", type = "constant-combinator", localised_name = "cc",
    supply_area_distance = 0, get_supply_area_distance = function() return 0 end}
  MOCK.proto["constant-combinator"] = p
end
cc_proto()
MOCK.on_create = function(e, spec)
  if e.name ~= "po-transformer" then return end
  local s, p = e.surface, e.position
  local alt = game.get_surface(s.name .. "-transformer")
  for _, k in pairs({{"po-hidden-electric-pole-in", -0.6, "po-transformer-interface-hidden-in"},
      {"po-hidden-electric-pole-out", 0.6, "po-transformer-interface-hidden-out"}}) do
    local pos = {x = p.x + k[2], y = p.y}
    local pole = MOCK.make(s, {name = k[1], position = pos})
    local ap = MOCK.make(alt, {name = "po-hidden-electric-pole-alt", position = pos})
    MOCK.make(alt, {name = k[3], position = pos})
    local c = defines.wire_connector_id.pole_copper
    ap.get_wire_connector(c, true).connect_to(pole.get_wire_connector(c, true), false, defines.wire_origin.script)
  end
end
