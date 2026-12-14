import os
from harness import Harness, HERE

LINE = """
  local M = MOCK
  W = {}
  W.A = M.build(nauvis, "big-electric-pole", 0, 0)
  W.g = M.build(nauvis, "steam-engine", 1, 1)
  W.B = M.build(nauvis, "big-electric-pole", 20, 0, {W.A})
  W.C = M.build(nauvis, "big-electric-pole", 60, 0, {W.B, W.A})   -- C wired to B and on to A
  W.S = M.build(nauvis, "substation", 23, 0, {W.B})
  W.m = M.build(nauvis, "assembling-machine-2", 24, 3)
  M.flows[W.A.electric_network_id] = {["steam-engine"] = {output = 5e6}, ["assembling-machine-2"] = {input = 5e6}}
"""


def test_overlap_groups():
    h = Harness()
    h.run("MOCK.init()")
    h.run(LINE)
    h.run("MOCK.tick(5)")
    g = h.eval("""(function()
      local st = {}
      local wires = {}
      local function k(a, b) local x, y = a.unit_number, b.unit_number if x > y then x, y = y, x end return x .. ':' .. y end
      wires[k(W.A, W.B)] = {a = W.A.unit_number, b = W.B.unit_number}
      wires[k(W.B, W.C)] = {a = W.B.unit_number, b = W.C.unit_number}
      wires[k(W.A, W.C)] = {a = W.A.unit_number, b = W.C.unit_number}
      wires[k(W.B, W.S)] = {a = W.B.unit_number, b = W.S.unit_number}
      local groups = line_loss_overlap_groups(st, function() return wires end, function(u) return MOCK.entities[u].position end)
      return #(groups[k(W.A, W.C)] or {}), rawequal(groups[k(W.B, W.S)], groups[k(W.A, W.C)])
    end)()""")
    # All four wires lie on y = 0: A-B 0..20, A-C 0..60, B-C 20..60, B-S 20..23. Wires on
    # one line overlapping by more than half a tile form a group, chained: A-C covers the
    # other three, so all four are one group.
    assert g[0] == 4
    assert g[1] is True


LINES = """(function()
  local function find(a, b)
    for _, o in pairs(MOCK.robjs) do
      if o.kind == 'draw_line' and o.valid and ((o.from == a and o.to == b) or (o.from == b and o.to == a)) then return o end
    end
  end
  return find(W.A, W.B), find(W.B, W.C), find(W.A, W.C)
end)()"""


def test_worse_wire_on_top():
    h = Harness()
    h.run("MOCK.init()")
    h.run(LINE)
    h.run("""
      P = MOCK.player(1)
      P.set_shortcut_toggled("line-loss-toggle-line-loading", true)
      MOCK.tick(800)
    """)
    ab, bc, ac = h.eval(LINES)
    assert ab.width > ac.width and ab.order > ac.order      # generation at A, load at B: A-B worst
    # A-C happens to be on top (as if drawn last), then generation moves to C: B-C worst
    h.run("""
      local ab, bc, ac = %s
      ac.bring_to_front()
      MOCK.kill(W.g)
      W.g = MOCK.build(nauvis, "steam-engine", 61, 1)
      MOCK.tick(600)
    """ % LINES)
    ab, bc, ac = h.eval(LINES)
    assert bc.width > ac.width and bc.order > ac.order
    assert h.unknown() == []
