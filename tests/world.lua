-- a basic world: 2 steam engines at pole A, big poles A-B-C (30 tiles), substation S at C with machines
W = {}
local M = MOCK
W.A = M.build(nauvis, "big-electric-pole", 0, 0)
W.g1 = M.build(nauvis, "steam-engine", 1, 1)
W.g2 = M.build(nauvis, "steam-engine", -1, 1)
W.B = M.build(nauvis, "big-electric-pole", 30, 0, {W.A})
W.C = M.build(nauvis, "big-electric-pole", 60, 0, {W.B})
W.S = M.build(nauvis, "substation", 64, 0, {W.C})
W.m = {}
for i = 1, 6 do W.m[i] = M.build(nauvis, "assembling-machine-2", 60 + i, 3) end
local net = W.A.electric_network_id
M.flows[net] = {["steam-engine"] = {output = 1.5e6}, ["assembling-machine-2"] = {input = 1.5e6}}
