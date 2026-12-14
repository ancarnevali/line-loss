import os
from harness import Harness, HERE


def world(h, extra=""):
    h.run(open(os.path.join(HERE, "dump.lua")).read())
    h.run("MOCK.init()")
    h.run(open(os.path.join(HERE, "world.lua")).read())
    h.run(extra)


def solved(h):
    return h.eval("(function() local n=0 for _ in pairs(kirchhoff_wire_loads() or {}) do n=n+1 end return n end)()")


def test_basic_solve():
    h = Harness()
    world(h)
    h.run("MOCK.tick(700)")
    assert solved(h) == 3
    assert h.unknown() == []
    # a shared machine count: 6 machines, all at the substation
    assert h.eval("storage.kirchhoff.topo.mcount[W.S.unit_number][1][2]") == 6


def test_machine_destroyed_mid_gens_stage():
    """0.4.4 crash (topology.lua:200): a machine found by a pole's search is
    destroyed before the gens stage ends."""
    h = Harness()
    world(h, "W.D = MOCK.build(nauvis, 'big-electric-pole', 90, 0, {W.C})")
    h.run("line_loss_test_work = 45")    # one area search per tick
    h.run("""
      killed = false
      for _ = 1, 700 do
        MOCK.tick()
        local job = storage.kirchhoff.job
        local t = job and job.stage == 'gens' and job.t
        if not killed and t and t.mlist[W.S.unit_number] then
          MOCK.kill(W.m[1]); killed = true
        end
      end
    """)
    assert h.eval("killed")
    assert solved(h) > 0
    # five left, and the next rebuild counts them
    h.run("storage.wire_graph_rev = storage.wire_graph_rev + 1; MOCK.tick(300)")
    assert h.eval("storage.kirchhoff.topo.mcount[W.S.unit_number][1][2]") == 5


def test_machine_shared_between_poles():
    """0.4.4 even split: a machine covered by two poles counts 1/2 at each."""
    h = Harness()
    world(h, "W.S2 = MOCK.build(nauvis, 'substation', 70, 3, {W.S})")
    h.run("MOCK.tick(700)")
    a = h.eval("storage.kirchhoff.topo.mcount[W.S.unit_number][1][2]")
    b = h.eval("storage.kirchhoff.topo.mcount[W.S2.unit_number][1][2]")
    assert abs(a + b - 6) < 1e-9 and b > 0


def test_capacity_counts_generators_only():
    """Panels' capacity (gen_cap) leaves accumulators out; the solve's source list
    (cap_list) keeps them, as discharging accumulators are spread over their poles by
    it. Expected: two vanilla steam engines (900 kW each) and one accumulator (300 kW)."""
    h = Harness()
    world(h, "W.acc = MOCK.build(nauvis, 'accumulator', 0, -1)")
    h.run("MOCK.tick(700)")
    gen_cap, sources = h.eval("""(function()
      local ga = storage.kirchhoff.topo.gen_at[W.A.unit_number]
      local s = {}
      for _, item in ipairs(ga.cap_list) do s[item[1]] = item[2] end
      return ga.gen_cap, s
    end)()""")
    assert dict(gen_cap) == {"steam-engine": 1.8e6}
    assert dict(sources) == {"steam-engine": 1.8e6, "accumulator": 300e3}
    assert h.unknown() == []
