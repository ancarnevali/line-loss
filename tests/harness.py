"""Line loss test harness: lupa + mock.lua. Each test gets a fresh Lua state.

    h = Harness(); h.lua.execute("...") ; h.init()
"""
import os
import lupa.lua52 as lupa

REPO = os.environ.get("LL_REPO", os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PO = os.environ.get("PO_DIR", "/home/claude/po_new/PowerOverload_2.4.1")
HERE = os.path.dirname(os.path.abspath(__file__))

SEARCHER = r"""
local REPO, PO = ...
local function path_of(name)
  name = name:gsub("%.lua$", "")
  local mod, rest = name:match("^__([%w%-_]+)__/(.+)$")
  if mod == "line-loss" then return REPO .. "/" .. rest .. ".lua" end
  if mod == "PowerOverload" then return PO .. "/" .. rest .. ".lua" end
  if mod == "core" and rest == "lualib/util" then return nil end
  local rel = name:gsub("%.", "/")
  for _, base in ipairs({CURRENT_MOD or PO, REPO, PO}) do
    local f = io.open(base .. "/" .. rel .. ".lua")
    if f then f:close() return base .. "/" .. rel .. ".lua" end
  end
  return nil
end
local loaded = {}
local real_require = require
require = function(name)
  if loaded[name] ~= nil then return loaded[name] end
  if name == "util" or name == "__core__/lualib/util" then
    loaded[name] = MOCK_UTIL
    return MOCK_UTIL
  end
  local p = path_of(name)
  if not p then return real_require(name) end
  local f = assert(loadfile(p))
  local r = f()
  if r == nil then r = true end
  loaded[name] = r
  return r
end
"""

UTIL = r"""
MOCK_UTIL = {
  table = {deepcopy = function(t)
    local function c(x, seen) if type(x) ~= "table" then return x end
      if seen[x] then return seen[x] end local n = {} seen[x] = n
      for k, v in pairs(x) do n[c(k, seen)] = c(v, seen) end return setmetatable(n, getmetatable(x)) end
    return c(t, {}) end},
  copy = function(t) return MOCK_UTIL.table.deepcopy(t) end,
  parse_energy = function(s)
    local num, prefix, unit = s:match("^([%d%.]+)%s*([kMGTPEZY]?)([WJ])$")
    assert(num, "bad energy " .. s)
    local mult = ({[""] = 1, k = 1e3, M = 1e6, G = 1e9, T = 1e12, P = 1e15})[prefix]
    local v = tonumber(num) * mult
    if unit == "W" then v = v / 60 end
    return v
  end,
  distance = function(a, b) return ((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) ^ 0.5 end,
}
log = function() end
table.deepcopy = MOCK_UTIL.table.deepcopy
function table_size(t) local n = 0 for _ in pairs(t) do n = n + 1 end return n end
"""

SETTINGS_STAGE = r"""
local REPO, PO = ...
mods = {PowerOverload = "2.4.1", ["line-loss"] = "0.4.5", base = "2.1.0"}
data = {raw = {}}
function data:extend(list)
  for _, s in ipairs(list) do
    self.raw[s.type] = self.raw[s.type] or {}
    self.raw[s.type][s.name] = s
  end
end
data.extend = function(self, list) if list == nil then list = self; self = data end
  for _, s in ipairs(list) do data.raw[s.type] = data.raw[s.type] or {}; data.raw[s.type][s.name] = s end end
for _, f in ipairs({{PO, "settings"}, {REPO, "settings"}, {PO, "settings-updates"},
    {REPO, "settings-updates"}, {PO, "settings-final-fixes"}, {REPO, "settings-final-fixes"}}) do
  local chunk = loadfile(f[1] .. "/" .. f[2] .. ".lua")
  CURRENT_MOD = f[1]
  if chunk then chunk() end
end
CURRENT_MOD = nil
local out = {startup = {}, global = {}, player = {}}
for kind, list in pairs(data.raw) do
  for name, s in pairs(list) do
    local v = s.default_value
    if s.forced_value ~= nil then v = s.forced_value end
    local stage = s.setting_type == "startup" and "startup" or s.setting_type == "runtime-global" and "global" or "player"
    out[stage][name] = {value = v}
  end
end
data, mods = nil, nil
settings = out
"""


class Harness:
    def __init__(self, load=True):
        self.lua = lupa.LuaRuntime(unpack_returned_tuples=True)
        lua = self.lua
        lua.execute(UTIL)
        lua.execute(SEARCHER, REPO, PO)
        lua.execute(SETTINGS_STAGE, REPO, PO)
        self.settings = lua.globals().settings
        lua.execute(open(os.path.join(HERE, "mock.lua")).read())
        # keep the settings stage values (mock.lua resets settings)
        lua.globals().settings = self.settings
        self.M = lua.globals().MOCK
        lua.execute('nauvis = MOCK.surface("nauvis"); MOCK.surface("nauvis-transformer")')
        if load:
            lua.execute(f'dofile("{REPO}/control.lua")')

    def run(self, code, *args):
        return self.lua.execute(code, *args)

    def eval(self, expr):
        return self.lua.eval(expr)

    def unknown(self):
        return sorted(self.M.unknown.keys())
