--- workspace: m1
--- file: main.lua
-- An application inside arithmetic sees the captured variable it is given.
---@alias Digit<C> C extends "3" ? 3 : C extends "1" ? 1 : 0
---@alias Parse<S, Acc = 0> S extends "" ? Acc : S extends `${infer C}${infer R}` ? Parse<R, Acc * 10 + Digit<C>> : Acc
---@type Parse<"3">
local x = 3
---@type Parse<"313">
local y = 313
return x, y
