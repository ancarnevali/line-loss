from harness import Harness
from test_transformers import po_world
from test_split import ENGINE

TICK = "MOCK.handlers[defines.events.on_tick]"


def world():
    h = Harness()
    po_world(h)
    h.run(ENGINE + "MOCK.tick(700)")
    return h


def shares(h):
    return h.eval("""(function()
      for _, p in pairs(storage.transformers) do if p.ll then return p.ll_share, p.p_out end end
    end)()""")


def test_api_version_and_refresh():
    h = world()
    assert h.eval('remote.call("line-loss", "api_version")') == 1
    r = h.eval('remote.call("line-loss", "refresh")')
    # po_world: grid net (A, B, input terminal) and load net (C, S, output terminal)
    assert r.nets == 2 and r.nodes == 6
    assert r.ticks >= 1 and r.built is not None


def test_profiling_wraps_and_unwraps_tick():
    h = world()
    h.run("PLAIN = " + TICK)
    assert h.eval('remote.call("line-loss", "set_profiling", true)') is True
    assert h.eval("rawequal(PLAIN, " + TICK + ")") is False
    assert h.eval('remote.call("line-loss", "time_usage")') == (None, None)   # no full second yet
    h.run("MOCK.tick(130)")
    p, t = h.eval('remote.call("line-loss", "time_usage")')
    assert p.adds == 60 and t % 60 == 59               # one profiler summing 60 ticks
    assert h.eval('remote.call("line-loss", "set_profiling", false)') is False
    assert h.eval("rawequal(PLAIN, " + TICK + ")") is True
    assert h.eval("storage.ll_profiling") is None
    assert h.unknown() == []


def test_time_usage_is_one_second_not_cumulative():
    """Each tick costs 1 unit on the mock's clock (bumped inside Line loss's on_tick),
    so every full second must read 60, the same every second. (0.4.10 used restart(),
    which keeps the old time: the sums grew every second.)"""
    h = world()
    h.run("""
      local update = update_transformers
      update_transformers = function(...) MOCK.clock = (MOCK.clock or 0) + 1 return update(...) end
      remote.call("line-loss", "set_profiling", true)
    """)
    h.run("MOCK.tick(120 - game.tick % 60)")  # through the first whole second (profiling skips the partial one)
    p, t = h.eval('remote.call("line-loss", "time_usage")')
    seen = [p.ms()]
    for _ in range(3):
        h.run("MOCK.tick(60)")
        p, t = h.eval('remote.call("line-loss", "time_usage")')
        seen.append(p.ms())
    assert seen == [60, 60, 60, 60]


def test_profiling_does_not_change_the_game():
    a, b = world(), world()
    b.run('remote.call("line-loss", "set_profiling", true)')
    a.run("MOCK.tick(1300)")
    b.run("MOCK.tick(1300)")
    assert shares(a) == shares(b)


def test_on_load_registers_from_the_save():
    h = world()
    h.run("PLAIN = " + TICK)
    h.run("storage.ll_profiling = true; MOCK.on_load()")
    assert h.eval("rawequal(PLAIN, " + TICK + ")") is False
    h.run("storage.ll_profiling = nil; MOCK.on_load()")
    assert h.eval("rawequal(PLAIN, " + TICK + ")") is True


def test_profiling_switches_off_when_nobody_reads():
    """Lease: profiling stays on while time_usage() is read; unread for more than
    600 ticks (e.g. the recorder removed mid-recording) it switches itself off."""
    h = world()
    h.run('PLAIN = ' + TICK + '; remote.call("line-loss", "set_profiling", true)')
    for _ in range(20):                                   # read every second: stays on
        h.run('MOCK.tick(60); remote.call("line-loss", "time_usage")')
    assert h.eval("storage.ll_profiling") is True
    h.run("MOCK.tick(600)")                               # unread for 10 s: still within the lease
    assert h.eval("storage.ll_profiling") is True
    h.run("MOCK.tick(120)")                               # past it
    assert h.eval("storage.ll_profiling") is None
    assert h.eval("rawequal(PLAIN, " + TICK + ")") is True
