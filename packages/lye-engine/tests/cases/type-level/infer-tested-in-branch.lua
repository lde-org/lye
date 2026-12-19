--- workspace: m1
--- file: main.lua
-- A captured `infer` variable is tested by a conditional inside the branch that captured it.
---@alias Check<S> S extends `a ${infer D} ${infer R}` ? D extends "0" ? "zero" : "not" : "no"
---@type Check<"a 0 b">
local x = "zero"
---@type Check<"a 1 b">
local y = "not"
return x, y
