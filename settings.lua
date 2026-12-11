-- Rate the big transmission pole like the big electric pole, and the compact
-- substation like the substation, in Power Overload (and so in this mod's
-- resistance and core-loss ratings)
require("__PowerOverload__/registry")
-- (defaults set again in settings-final-fixes from Power Overload's big pole
-- and substation, which other mods raise)
PowerOverload.register_pole{name = "line-loss-big-transmission-pole", default = "300MW"}
PowerOverload.register_pole{name = "line-loss-compact-substation", default = "125MW"}

data:extend{
  {
    type = "bool-setting",
    name = "line-loss-enabled",
    setting_type = "runtime-global",
    default_value = true,
    order = "a"
  },
  {
    type = "double-setting",
    name = "line-loss-per-tile",
    setting_type = "runtime-global",
    default_value = 0.025,
    minimum_value = 0,
    maximum_value = 1,
    order = "b"
  },
  {
    type = "double-setting",
    name = "line-loss-mixed-wires",
    setting_type = "runtime-global",
    default_value = 2,
    minimum_value = 1,
    maximum_value = 10,
    order = "bb"
  },
  {
    type = "double-setting",
    name = "line-loss-transformer-efficiency",
    setting_type = "runtime-global",
    default_value = 0.99,
    minimum_value = 0.01,
    maximum_value = 1,
    order = "d"
  },
  {
    type = "double-setting",
    name = "line-loss-no-load",
    setting_type = "runtime-global",
    default_value = 0.1,
    minimum_value = 0,
    maximum_value = 5,
    order = "e"
  },
  {
    type = "bool-setting",
    name = "line-loss-machine-status",
    setting_type = "runtime-global",
    default_value = true,
    order = "ca"
  },
  {
    type = "string-setting",
    name = "line-loss-pole-overload",
    setting_type = "runtime-global",
    default_value = "destroy",
    allowed_values = {"destroy", "damage", "fire"},
    order = "cc"
  },
  {
    type = "bool-setting",
    name = "line-loss-tight-ratings",
    setting_type = "runtime-global",
    default_value = false,
    order = "cd"
  },
  {
    type = "bool-setting",
    name = "line-loss-detailed-panel",
    setting_type = "runtime-per-user",
    default_value = false,
    order = "z"
  },
  {
    type = "bool-setting",
    name = "line-loss-show-loss-check",
    setting_type = "runtime-per-user",
    default_value = false,
    order = "zb"
  },
  {
    type = "bool-setting",
    name = "line-loss-panel-same-unit",
    setting_type = "runtime-per-user",
    default_value = false,
    order = "za"
  },
  {
    type = "bool-setting",
    name = "line-loss-feeders-neglect-low",
    setting_type = "runtime-per-user",
    default_value = true,
    order = "zc"
  },
  {
    type = "bool-setting",
    name = "line-loss-sim-script-time",
    setting_type = "runtime-per-user",
    default_value = false,
    order = "zd"
  },
}
