import math
import os
from harness import Harness, HERE
from test_transformers import po_world
from test_split import ENGINE

# Expected values are worked out here from the documented model, not from the mod's
# code: wire cost = length x mean pole resistance (big poles and hidden transformer
# terminals r = 1, no mixed-wire multiplier between them); every transformer adds
# R_INT = 1 / (3.6 x 0.025%) x sqrt(300 MW / S) between its input and output pins.
R0 = 1 / (3.6 * 0.025)
R_SMALL = R0 * math.sqrt(300 / 5.5)

# Two Small transformers between the grid (all generation at A) and the load network
# (C, load at S): T1 at (45, 0) from B, T2 at (15, 10) straight from A with a long
# output wire to C. Pins sit 0.6 left (in) and right (out) of each transformer.
PATH_T1 = 30 + 14.4 + R_SMALL + 14.4                                   # A-B, B-pin, pout-C
PATH_T2 = math.hypot(14.4, 10) + R_SMALL + math.hypot(44.4, 10)       # A-pin, pout-C
EXPECTED_T1 = PATH_T2 / (PATH_T1 + PATH_T2)                            # two resistors A..C

T2_WIRING = """
  local copper = defines.wire_connector_id.pole_copper
  W.T2 = MOCK.build(nauvis, 'po-transformer', 15, 10)
  local pin, pout
  for _, e in pairs(nauvis.find_entities_filtered{name = 'po-hidden-electric-pole-in'}) do if e.position.y == 10 then pin = e end end
  for _, e in pairs(nauvis.find_entities_filtered{name = 'po-hidden-electric-pole-out'}) do if e.position.y == 10 then pout = e end end
  pin.get_wire_connector(copper, true).connect_to(W.A.get_wire_connector(copper), false)
  pout.get_wire_connector(copper, true).connect_to(W.C.get_wire_connector(copper), false)
"""

# Grid side: generation only (no machines there, so no loads at A or B besides the
# transformers); its output does not match the draws, so loads are scaled (as in game
# when the 5 s statistics lag behind).
FLOWS = """
  MOCK.tick(5)
  MOCK.flows[W.A.electric_network_id] = {["steam-engine"] = {output = 1.5e6}}
  MOCK.flows[W.C.electric_network_id] = {["assembling-machine-2"] = {input = 20e6},
    ["line-loss-transformer-interface-hidden-out"] = {output = 20e6}}
  MOCK.tick(1300)
"""

SHARES = """(function()
  local a, b
  for _, p in pairs(storage.transformers) do
    if p.ll then if p.transformer.position.y == 0 then a = p.ll_share else b = p.ll_share end end
  end
  return a, b
end)()"""

# The input potentials at the pins with the group's draws taken out, from the mod's
# own function and the output net's cached input side
FREE = """(function()
  local st = storage.kirchhoff
  for _, net in pairs(st.topo.nets) do
    local zg = net.ll_zg
    if zg and zg.Z then
      local f = line_loss_input_free_potentials(zg, st.solved[zg.g], st.V)
      return f[1], f[2]
    end
  end
end)()"""


def run(h, no_input=False):
    if no_input:
        h.run("line_loss_test_no_input_side = true")
    h.run(T2_WIRING + ENGINE + FLOWS)
    assert h.unknown() == []
    return h.eval(SHARES)


def test_input_side_counts():
    h = Harness()
    po_world(h)
    t1, t2 = run(h)
    assert abs(t1 - EXPECTED_T1) < 0.02
    assert abs(t1 + t2 - 1) < 0.01
    # output side only (before 0.4.7): T1's 14 tiles against T2's 46 decide alone
    h = Harness()
    po_world(h)
    o1, _ = run(h, no_input=True)
    out1 = R_SMALL + math.hypot(44.4, 10)
    out2 = R_SMALL + 14.4
    assert abs(o1 - out1 / (out1 + out2)) < 0.02


def test_free_potentials_equal():
    """All generation at A and no other loads on the grid side: with the draws taken
    out, nothing flows there, so both pins sit at the same potential."""
    h = Harness()
    po_world(h)
    run(h)
    a, b = h.eval(FREE)
    assert abs(a - b) <= 1e-6 * max(abs(a), abs(b), 1)


def test_input_net_solved_after_output_net():
    """Same layout, built load side first: the load network gets the lower net id and
    is solved first, so the split reads the grid side's record from the previous
    refresh. Same expected share."""
    h = Harness()
    h.run(open(os.path.join(HERE, "dump.lua")).read())
    h.run(open(os.path.join(HERE, "po.lua")).read())
    h.run("MOCK.init()")
    h.run("""
      local M = MOCK
      W = {}
      W.C = M.build(nauvis, "big-electric-pole", 60, 0)
      W.S = M.build(nauvis, "substation", 64, 0, {W.C})
      W.m = {}
      for i = 1, 6 do W.m[i] = M.build(nauvis, "assembling-machine-2", 60 + i, 3) end
      W.A = M.build(nauvis, "big-electric-pole", 0, 0)
      W.g1 = M.build(nauvis, "steam-engine", 1, 1)
      W.g2 = M.build(nauvis, "steam-engine", -1, 1)
      W.B = M.build(nauvis, "big-electric-pole", 30, 0, {W.A})
      local copper = defines.wire_connector_id.pole_copper
      W.T = MOCK.build(nauvis, 'po-transformer', 45, 0)
      local pin, pout
      for _, e in pairs(nauvis.find_entities_filtered{name = 'po-hidden-electric-pole-in'}) do if e.position.y == 0 then pin = e end end
      for _, e in pairs(nauvis.find_entities_filtered{name = 'po-hidden-electric-pole-out'}) do if e.position.y == 0 then pout = e end end
      pin.get_wire_connector(copper, true).connect_to(W.B.get_wire_connector(copper), false)
      pout.get_wire_connector(copper, true).connect_to(W.C.get_wire_connector(copper), false)
    """)
    t1, t2 = run(h)
    order = h.eval("""(function()
      local net_of = storage.kirchhoff.topo.net_of
      return net_of[W.C.unit_number], net_of[W.A.unit_number]
    end)()""")
    assert order[0] < order[1]          # the load side really is solved first
    assert abs(t1 - EXPECTED_T1) < 0.02
    assert abs(t1 + t2 - 1) < 0.01


def test_non_finite_split_never_reaches_the_engine():
    """0.4.11 crash: a non-finite split result was written to the buffers
    ("real number expected got inf"). Force one: the split must keep the measured
    split, every buffer stays a real number, and the system is logged once."""
    h = Harness()
    po_world(h)
    h.run("""
      LOGS = {}
      log = function(m) LOGS[#LOGS + 1] = m end
      line_loss_input_free_potentials = function() return {math.huge, -math.huge} end
    """)
    run(h)
    caps = h.eval("""(function()
      local out = {}
      for _, p in pairs(storage.transformers) do
        if p.ll then
          for _, e in pairs({p.interface_in, p.interface_out}) do out[#out + 1] = e.electric_buffer_size end
          out[#out + 1] = p.ll_share or 0
        end
      end
      return out
    end)()""")
    assert all(c == c and abs(c) != float("inf") for c in caps.values())
    assert h.eval("#LOGS") == 1
    assert h.unknown() == []
