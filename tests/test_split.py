from harness import Harness
from test_transformers import po_world

ENGINE = """
  MOCK.engine = function()
    for _, p in pairs(storage.transformers) do
      local i, o = p.interface_in, p.interface_out
      if i and i.valid and o and o.valid then
        i.energy = i.electric_buffer_size
        o.energy = math.max(0, o.energy - 10e6 / 60)
      end
    end
  end
"""


def test_tight_ratings():
    h = Harness()
    h.run("MOCK.init()")
    normal = h.eval("line_loss_pole_rating(MOCK.make(nauvis, {name = 'big-electric-pole', position = {500, 500}}))")
    h.run("MOCK.set_global('line-loss-tight-ratings', true)")
    h.run("MOCK.raise(defines.events.on_runtime_mod_setting_changed, {setting = 'line-loss-tight-ratings'})")
    tight = h.eval("line_loss_pole_rating(MOCK.make(nauvis, {name = 'big-electric-pole', position = {510, 500}}))")
    assert normal == 300e6 and tight == 100e6


def test_two_transformers_split():
    h = Harness()
    po_world(h)
    h.run("""
      local copper = defines.wire_connector_id.pole_copper
      W.T2 = MOCK.build(nauvis, 'po-transformer', 45, 10)
      local pin, pout
      for _, e in pairs(nauvis.find_entities_filtered{name = 'po-hidden-electric-pole-in'}) do if e.position.y == 10 then pin = e end end
      for _, e in pairs(nauvis.find_entities_filtered{name = 'po-hidden-electric-pole-out'}) do if e.position.y == 10 then pout = e end end
      pin.get_wire_connector(copper, true).connect_to(W.B.get_wire_connector(copper), false)
      pout.get_wire_connector(copper, true).connect_to(W.C.get_wire_connector(copper), false)
    """ + ENGINE + """
      MOCK.tick(5)
      MOCK.flows[W.C.electric_network_id] = {["assembling-machine-2"] = {input = 20e6},
        ["line-loss-transformer-interface-hidden-out"] = {output = 20e6}}
      MOCK.tick(1300)
    """)
    shares = h.eval("""(function()
      local o = {}
      for _, p in pairs(storage.transformers) do if p.ll then o[#o + 1] = p.ll_share or -1 end end
      table.sort(o)
      return o[1], o[2], #o
    end)()""")
    a, b, n = shares
    assert n == 2
    assert a > 0 and b > 0 and abs(a + b - 1) < 0.01     # identical paths: about half each
    assert abs(a - b) < 0.1
    assert h.unknown() == []
