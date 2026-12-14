import math
from harness import Harness
from test_transformers import po_world
from test_split import ENGINE


def ll_parts(h):
    return h.eval("""(function()
      local o = {}
      for u, p in pairs(storage.transformers) do if p.ll then o[#o + 1] = p end end
      table.sort(o, function(a, b) return a.unit < b.unit end)
      return o
    end)()""")


def test_tier_ratings():
    h = Harness()
    h.run("MOCK.init()")
    r = h.eval("""(function()
      local function at(name, x) return ll_tier_rating(MOCK.make(nauvis, {name = name, position = {x, 200}})) end
      return at('line-loss-transformer', 0), at('line-loss-power-transformer', 5), at('line-loss-grid-transformer', 10)
    end)()""")
    assert r == (5.5e6, 100e6, 800e6)


def test_converted_is_small_and_rated_by_tier():
    h = Harness()
    po_world(h)
    h.run("MOCK.tick(700)")
    p = ll_parts(h)[1]
    assert p.transformer.name == "line-loss-transformer" and p.rating == 5.5e6


def upgrade(h, name):
    """Fast replace: the old body goes, the new tier is built at the same spot."""
    h.run(f"""
      local p
      for _, x in pairs(storage.transformers) do if x.ll then p = x end end
      local old = p.transformer
      local pos, cb = old.position, old.get_or_create_control_behavior()
      old.destroy()
      W.U = MOCK.build(nauvis, '{name}', pos.x, pos.y)
    """)


def test_upgrade_in_place_keeps_parts_and_wires():
    h = Harness()
    po_world(h)
    h.run("MOCK.tick(700)")
    h.run("OLD_PIN = (function() for _, x in pairs(storage.transformers) do if x.ll then return x.pole_in end end end)()")
    upgrade(h, "line-loss-power-transformer")
    h.run("MOCK.tick(700)")
    parts = ll_parts(h)
    assert len(parts) == 1
    p = parts[1]
    assert p.transformer.name == "line-loss-power-transformer" and p.rating == 100e6
    assert h.eval("""OLD_PIN.valid and (function() for _, x in pairs(storage.transformers) do
      if x.ll then return rawequal(x.pole_in, OLD_PIN) end end end)()""")      # same hidden pole, kept
    assert h.eval("""(function()
      for _, c in pairs(OLD_PIN.get_wire_connector(defines.wire_connector_id.pole_copper, false).connections) do
        if c.target.owner == W.B then return true end
      end
      return false end)()""")
    assert p.interface_in.valid and p.interface_out.valid
    assert h.unknown() == []


def test_bigger_tier_takes_more_of_the_split():
    from test_split import test_two_transformers_split  # noqa: F401 (same layout)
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
      MOCK.tick(5)
    """)
    # the one at y = 10 becomes a Grid transformer
    h.run("""
      for _, x in pairs(storage.transformers) do
        if x.ll and x.transformer.position.y == 10 then
          local pos = x.transformer.position
          x.transformer.destroy()
          W.G = MOCK.build(nauvis, 'line-loss-grid-transformer', pos.x, pos.y)
        end
      end
    """ + ENGINE + """
      MOCK.tick(5)
      MOCK.flows[W.C.electric_network_id] = {["assembling-machine-2"] = {input = 20e6},
        ["line-loss-transformer-interface-hidden-out"] = {output = 20e6}}
      MOCK.tick(1300)
    """)
    shares = {p.transformer.name: p.ll_share for p in ll_parts(h).values()}
    # Expected value worked out here from the documented model, not from the mod's code:
    # wire cost = length x mean pole resistance (big pole and hidden terminals r = 1, no
    # mixed-wire multiplier); R_INT = 1 / (3.6 x 0.025%) x sqrt(300 MW / S). All power
    # comes from A and goes to S, so the two paths are two resistors between B and C:
    # B -> pin, R_INT, pout -> C. Pins at x 44.4, pouts at x 45.6; B at 30, C at 60.
    r0 = 1 / (3.6 * 0.025)
    small = 2 * 14.4 + r0 * math.sqrt(300 / 5.5)                   # y = 0
    grid = 2 * math.hypot(14.4, 10) + r0 * math.sqrt(300 / 800)    # y = 10
    expected = small / (small + grid)                               # ~0.73
    assert abs(shares["line-loss-grid-transformer"] - expected) < 0.02
    assert abs(shares["line-loss-grid-transformer"] + shares["line-loss-transformer"] - 1) < 0.01


UNLOCK = "for _, f in pairs(game.forces) do for _, n in pairs({'line-loss-power-transformer', 'line-loss-grid-transformer'}) do f.recipes[n] = {name = n, enabled = true} end end"


def migrate(h):
    h.run("storage.ll_tiers_0413_noticed = nil; MOCK.printed = {}; MOCK.config_changed(); MOCK.tick(700)")


def test_busy_small_upgraded_for_free():
    # 0.4.13: with 5 / 100 MW, no-load 0.5%, load loss 2% and the size factor, worked out
    # here: the Medium loses less than the Small above ~10 MW, so a Small at 80 MW moves up
    h = Harness()
    po_world(h)
    h.run(ENGINE.replace("10e6", "80e6") + "MOCK.tick(700)")
    h.run(UNLOCK)
    h.run("OLD_PIN = (function() for _, x in pairs(storage.transformers) do if x.ll then return x.pole_in end end end)()")
    h.run("for _, x in pairs(storage.transformers) do if x.ll then x.name = 'Kept'; x.transformer.power_switch_state = true end end")
    migrate(h)
    parts = ll_parts(h)
    assert len(parts) == 1
    p = parts[1]
    assert p.transformer.name == "line-loss-power-transformer" and p.rating == 100e6
    assert p.name == "Kept"
    assert h.eval("""(function() for _, x in pairs(storage.transformers) do
      if x.ll then return rawequal(x.pole_in, OLD_PIN) end end end)()""")      # same hidden pole
    assert h.eval("""(function()
      for _, c in pairs(OLD_PIN.get_wire_connector(defines.wire_connector_id.pole_copper, false).connections) do
        if c.target.owner == W.B then return true end
      end
      return false end)()""")
    printed = h.eval("MOCK.printed[1]")
    assert printed is not None and printed[1] == "line-loss.tiers-notice-0413" and printed[5] == 1
    h.run("MOCK.printed = {}; MOCK.config_changed()")
    assert h.eval("#MOCK.printed") == 0       # once per save
    assert h.unknown() == []


def test_not_upgraded_to_an_unresearched_tier():
    h = Harness()
    po_world(h)
    h.run(ENGINE.replace("10e6", "80e6") + "MOCK.tick(700)")
    h.run("for _, f in pairs(game.forces) do for _, n in pairs({'line-loss-power-transformer', 'line-loss-grid-transformer'}) do f.recipes[n] = {name = n, enabled = false} end end")
    h.run("for _, t in pairs(game.forces.player.technologies) do t.researched = false end")
    migrate(h)
    assert ll_parts(h)[1].transformer.name == "line-loss-transformer"
    assert h.eval("#MOCK.printed") == 0


def test_no_upgrade_below_the_handover():
    h = Harness()
    po_world(h)
    h.run(ENGINE.replace("10e6", "3e6") + "MOCK.tick(700)")
    h.run(UNLOCK)
    migrate(h)
    assert ll_parts(h)[1].transformer.name == "line-loss-transformer"
    assert h.eval("#MOCK.printed") == 0


def test_configuration_change_rerates():
    # a save made with the old 50 MW Small: re-rated to 5.5 MW, with its size factor
    h = Harness()
    po_world(h)
    h.run(ENGINE + "MOCK.tick(700)")
    h.run("for _, p in pairs(storage.transformers) do p.rating, p.loss_factor = 50e6, 1 end")
    h.run("MOCK.config_changed(); MOCK.tick(120)")
    r, f = h.eval("(function() for _, p in pairs(storage.transformers) do return p.rating, p.loss_factor end end)()")
    assert r == 5.5e6
    assert abs(f - (5.5e6 / 100e6) ** -0.09) < 1e-9


def test_size_factor_per_tier():
    # bigger transformers lose a smaller share: (S / 100 MW)^-0.09
    f = h_eval_factors()
    assert abs(f[0] - (100 / 5.5) ** 0.09) < 1e-9  # Small 5.5 MW: x1.298
    assert f[1] == 1                               # Medium: the settings' own figures
    assert abs(f[2] - 8 ** -0.09) < 1e-9          # Big 800 MW: x0.829


def test_handover_points():
    # f1(c S1/P + k P/S1) = f2(c S2/P + k P/S2), solved here for P
    def cross(S1, S2, c=0.005, k=0.02):
        f1, f2 = (S1 / 100e6) ** -0.09, (S2 / 100e6) ** -0.09
        return math.sqrt(c * (f2 * S2 - f1 * S1) / (k * (f1 / S1 - f2 / S2)))
    h = Harness()
    t = 'require("__line-loss__/scripts/tiers")'
    for S1, S2 in ((5.5e6, 100e6), (100e6, 800e6)):
        assert abs(h.eval(f"{t}.handover({S1}, {S2}, 0.005, 0.02)") - cross(S1, S2)) < 1
    assert h.eval(f"{t}.handover(5.5e6, 100e6, 0, 0.02)") is None


def h_eval_factors():
    h = Harness()
    return [h.eval(f'require("__line-loss__/scripts/tiers").size_factor({S})') for S in (5.5e6, 100e6, 800e6)]
