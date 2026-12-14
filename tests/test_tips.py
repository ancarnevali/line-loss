import pytest
from harness import Harness

ENGINE = """
  MOCK.engine = function()
    for _, p in pairs(storage.transformers) do
      local i, o = p.interface_in, p.interface_out
      if i and i.valid and o and o.valid then
        i.energy = i.electric_buffer_size
        o.energy = math.max(0, o.energy - 50e6 / 60)
      end
    end
  end
"""


@pytest.mark.parametrize("n", list(range(1, 15)))
def test_scene_runs(n):
    h = Harness()
    h.run("MOCK.init()")
    h.run(ENGINE)
    h.run(f'remote.call("line-loss-tips", "start", {n})')
    h.run("MOCK.tick(3700)")
    assert h.eval("storage.ll_tips.n") == n
    assert h.eval("#storage.ll_tips.ents") > 3
    assert h.unknown() == []
