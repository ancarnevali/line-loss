import math
import os
from harness import Harness, HERE
from test_transformers import po_world


def test_copper_loss_curve():
    h = Harness()
    f = h.eval("ll_copper_loss")
    S, k = 100e6, 0.01
    assert f(0, S, k) == 0
    assert abs(f(0.5 * S, S, k) - 0.25e6) < 1      # a quarter of 1 MW
    assert abs(f(S, S, k) - 1e6) < 1               # 1% at rating
    assert abs(f(2 * S, S, k) - 4e6) < 1           # four times at double load
    # two in parallel at half load lose half of one at full load
    assert abs(2 * f(S / 2, S, k) - f(S, S, k) / 2) < 1
    assert f(10e6, 0, k) == 0.01 * 10e6           # no rating known: flat k


def test_r_int_ignores_load_loss_setting():
    h = Harness()
    h.run("MOCK.init(); MOCK.set_global('line-loss-rated-loss', 5.5); MOCK.raise(defines.events.on_runtime_mod_setting_changed, {setting = 'line-loss-rated-loss'})")
    # minimum 2%, rated 5.5%: load loss k = (r + sqrt(r^2 - m^2)) / 2, worked out here
    assert abs(h.eval("storage.settings.copper") - (0.055 + math.sqrt(0.055 ** 2 - 0.02 ** 2)) / 2) < 1e-12
    assert abs(h.eval("line_loss_r_int()") - 1 / (3.6 * 0.025)) < 1e-9


def test_r_int_defaults():
    h = Harness()
    h.run("MOCK.init()")
    assert abs(h.eval("line_loss_r_int()") - 1 / (3.6 * 0.025)) < 1e-9   # ~11.1
    # minimum 2%, rated 2.5% (defaults): c + k = 2.5%, 2 sqrt(ck) = 2% -> c = 0.5%, k = 2%
    assert abs(h.eval("storage.settings.copper") - 0.02) < 1e-12
    assert abs(h.eval("storage.settings.no_load") - 0.005) < 1e-12


def test_converted_transformer_burns():
    h = Harness()
    po_world(h)
    h.run("""
      MOCK.engine = function()      -- upstream refills the input, downstream draws 20 MW
        for _, p in pairs(storage.transformers) do
          local i, o = p.interface_in, p.interface_out
          if i and i.valid and o and o.valid then
            i.energy = i.electric_buffer_size
            o.energy = math.max(0, o.energy - 20e6 / 60)
          end
        end
      end
      MOCK.tick(700)
    """)
    burns = h.eval("""(function()
      for _, p in pairs(storage.transformers) do
        if p.ll then return p.ineff_burn, p.p_out, p.rating, p.no_load_burn end
      end end)()""")
    assert burns is not None
    ineff, p_out, rating, core = burns
    assert p_out > 15e6 and rating > 0
    factor = (rating / 100e6) ** -0.09                          # size factor (0.4.13)
    assert abs(ineff - 0.02 * p_out ** 2 / rating * factor) < 1e-6 * max(1, ineff)
    assert abs(core - 0.005 * rating * factor) < 1e-6
    assert h.unknown() == []


def test_loss_shares():
    # the two settings (minimum m, total at rating r) -> no-load c and load loss k
    h = Harness()
    shares = lambda m, r: h.eval(f'require("__line-loss__/scripts/tiers").loss_shares({m}, {r})')
    c, k = shares(0.02, 0.025)
    assert abs(c - 0.005) < 1e-12 and abs(k - 0.02) < 1e-12              # the defaults
    for m, r in ((0.01, 0.03), (0.02, 0.04), (0.035, 0.05)):
        c, k = shares(m, r)
        assert abs(c + k - r) < 1e-12 and abs(2 * math.sqrt(c * k) - m) < 1e-12
    c, k = shares(0.03, 0.02)                     # rated below minimum: best load at the rating
    assert abs(c - 0.015) < 1e-12 and abs(k - 0.015) < 1e-12
    c, k = shares(0, 0.02)                        # no minimum: no no-load loss
    assert c == 0 and abs(k - 0.02) < 1e-12

