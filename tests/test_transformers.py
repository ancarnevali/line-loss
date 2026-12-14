import os
from harness import Harness, HERE

COND = "{first_signal = {type = 'item', name = 'iron-plate'}, comparator = '<', constant = 5}"
LCOND = "{first_signal = {type = 'item', name = 'copper-plate'}, comparator = '>', constant = 7}"


def po_world(h):
    h.run(open(os.path.join(HERE, "dump.lua")).read())
    h.run(open(os.path.join(HERE, "po.lua")).read())
    h.run("MOCK.init()")
    h.run(open(os.path.join(HERE, "world.lua")).read())
    # B -/- C replaced by a PO transformer between them; a combinator wired red to its body
    h.run(f"""
      local copper = defines.wire_connector_id.pole_copper
      W.B.get_wire_connector(copper).disconnect_from(W.C.get_wire_connector(copper))
      W.T = MOCK.build(nauvis, 'po-transformer', 45, 0)
      local pin = nauvis.find_entities_filtered{{name = 'po-hidden-electric-pole-in'}}[1]
      local pout = nauvis.find_entities_filtered{{name = 'po-hidden-electric-pole-out'}}[1]
      pin.get_wire_connector(copper, true).connect_to(W.B.get_wire_connector(copper), false)
      pout.get_wire_connector(copper, true).connect_to(W.C.get_wire_connector(copper), false)
      W.cc = MOCK.make(nauvis, {{name = 'constant-combinator', position = {{45, 3}}}})
      W.cc.get_wire_connector(defines.wire_connector_id.circuit_red, true)
        .connect_to(W.T.get_wire_connector(defines.wire_connector_id.circuit_red, true), false)
      local cb = W.T.get_or_create_control_behavior()
      cb.circuit_enable_disable = true
      cb.circuit_condition = {COND}
      cb.connect_to_logistic_network = true
      cb.logistic_condition = {LCOND}
    """)


def ll_body(h):
    return h.eval("nauvis.find_entities_filtered{name = 'line-loss-transformer'}[1]")


CHECK = """
  local e = ...
  local cb = e.get_control_behavior()
  local red = e.get_wire_connector(defines.wire_connector_id.circuit_red, false)
  local wired = false
  for _, c in pairs(red and red.connections or {}) do if c.target.owner == W.cc then wired = true end end
  return cb and cb.circuit_enable_disable, cb and cb.circuit_condition and cb.circuit_condition.constant,
    cb and cb.connect_to_logistic_network, cb and cb.logistic_condition and cb.logistic_condition.constant, wired
"""


def test_conversion_keeps_circuit_settings():
    h = Harness()
    po_world(h)
    h.run("MOCK.tick(5)")
    body = ll_body(h)
    assert body is not None
    f = h.eval(f"function(...) {CHECK} end")
    assert f(body) == (True, 5, True, 7, True)
    # the hidden poles' wires carried over (B upstream, C downstream)
    assert h.eval("""(function()
      for _, p in pairs(storage.transformers) do if p.ll then
        local function to(pole, e)
          for _, c in pairs(pole.get_wire_connector(defines.wire_connector_id.pole_copper, false).connections) do
            if c.target.owner == e then return true end
          end
          return false
        end
        return to(p.pole_in, W.B) and to(p.pole_out, W.C)
      end end end)()""")
    # and back (/ll-revert-transformers)
    h.run("ll_revert_all(); MOCK.tick(2)")
    po = h.eval("nauvis.find_entities_filtered{name = 'po-transformer'}[1]")
    assert po is not None and ll_body(h) is None
    assert f(po) == (True, 5, True, 7, True)


def test_no_refresh_while_converting():
    """A refresh neither starts nor goes on while conversions are queued."""
    h = Harness()
    po_world(h)
    h.run("MOCK.tick(400)")                       # converted, solved once
    h.run("""
      while game.tick % 300 ~= 12 do MOCK.tick() end
      storage.ll_convert = {}
      for i = 1, 15 do storage.ll_convert[i] = 1000000 + i end   -- 3 ticks of conversions
      MOCK.tick()                                   -- tick 13: refresh would start
      started = storage.kirchhoff.job ~= nil
      -- a running job is dropped when conversions get queued
      line_loss_test_work = 20
      for _ = 1, 400 do if storage.kirchhoff.job then break end MOCK.tick() end
      storage.ll_convert = {1000100, 1000101, 1000102, 1000103, 1000104, 1000105}
      MOCK.tick()
      dropped = storage.kirchhoff.job == nil
    """)
    assert h.eval("started") is False
    assert h.eval("dropped") is True
