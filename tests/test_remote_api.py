from harness import Harness
from test_transformers import po_world
from test_split import ENGINE

# po_world: grid A-B (steam at A, 1.5 MW), one transformer at (45, 0) between B and C,
# load network C-S. Expected values come from that layout, not from the mod's code.


# size factor (0.4.13): losses x (S / 100 MW)^-0.09, the Medium being the reference
SMALL_FACTOR = (5.5e6 / 100e6) ** -0.09


def world():
    h = Harness()
    po_world(h)
    h.run(ENGINE + "MOCK.tick(1300)")
    return h


def test_transformers():
    h = world()
    lst = h.eval('remote.call("line-loss", "transformers")')
    assert len(lst) == 1
    t = lst[1]
    assert t.name == "line-loss-transformer" and t.ll and t.rating == 5.5e6
    assert (t.x, t.y) == (45, 0)
    assert t.net_in == h.eval("W.B.electric_network_id")
    assert t.net_out == h.eval("W.C.electric_network_id")
    assert t.on is True
    assert t.p_out > 0 and t.p_draw > t.p_out             # drawn = passed + its losses
    assert abs(t.load_loss - 0.02 * t.p_out ** 2 / 5.5e6 * SMALL_FACTOR) < 1e-6 * max(1, t.load_loss)
    assert abs(t.no_load - 0.005 * 5.5e6 * SMALL_FACTOR) < 1e-6
    assert h.unknown() == []


def test_topology():
    h = world()
    topo = h.eval('remote.call("line-loss", "topology")')
    poles = {p.name: p for p in topo.poles.values()}
    # four real poles and the transformer's two hidden terminals
    assert len(topo.poles) == 6
    assert poles["big-electric-pole"] is not None and poles["substation"].x == 64
    hidden = [p for p in topo.poles.values() if p.cls == "H"]
    assert len(hidden) == 2
    nets = {p.net for p in topo.poles.values()}
    assert len(nets) == 2                                  # grid side and load side
    # A-B, B-pin, pout-C, C-S (po_world wiring)
    by_name = {p.unit: (p.name, p.x) for p in topo.poles.values()}
    wires = sorted(tuple(sorted((by_name[w.a][1], by_name[w.b][1]))) for w in topo.wires.values())
    assert wires == [(0, 30), (30, 44.4), (45.6, 60), (60, 64)]
    gens = list(topo.generators.values())
    assert len(gens) == 1 and gens[0].pole == h.eval("W.A.unit_number")
    assert dict(gens[0].gen_cap) == {"steam-engine": 1.8e6}
    assert h.unknown() == []


def test_networks():
    h = world()
    nets = list(h.eval('remote.call("line-loss", "networks")').values())
    assert len(nets) == 2
    by_net = {n.network: n for n in nets}
    grid = by_net[h.eval("W.A.electric_network_id")]
    assert grid.generated == 1.5e6                         # the mock's steam output on A's network
    assert all(n.surface == 1 for n in nets)               # both on nauvis
    assert h.unknown() == []
