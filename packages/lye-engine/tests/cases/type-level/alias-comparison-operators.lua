--- workspace: m1
--- file: main.lua
-- Comparisons of literal types are boolean literals.
---@alias Eq<A, B> A == B
---@alias Ne<A, B> A ~= B
---@alias Lt<A, B> A < B
---@alias Le<A, B> A <= B
---@alias Gt<A, B> A > B
---@alias Ge<A, B> A >= B
---@type Eq<2, 3>
local a = false
---@type Eq<"x", "x">
local b = true
---@type Ne<1, 2>
local c = true
---@type Lt<2, 3>
local d = true
---@type Le<3, 3>
local e = true
---@type Gt<2, 3>
local f = false
---@type Ge<1 + 1, 3>
local g = false
---@type Eq<2, 2>
local h = false --! error[type]: expected `true`, found `false`
return a, b, c, d, e, f, g, h
