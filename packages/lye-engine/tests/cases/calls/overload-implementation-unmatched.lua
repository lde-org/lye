--- workspace: m1
--- file: main.lua
-- A body whose signature widens its overloads is the implementation: a call only it accepts
-- matches no written call form.
---@overload fun(x: "add", a: number, b: number): number
---@overload fun(x: "join", a: string, b: string): string
---@param x "add"|"join"
---@param a number|string
---@param b number|string
---@return number|string
local function combine(x, a, b)
	if x == "add" then return a end
	return b
end
combine("add", "a", "b") --! error[type]: no overload of `combine` matches the arguments: expected one of `fun(x: "add", a: number, b: number): number`, `fun(x: "join", a: string, b: string): string`
local n = combine("add", 1, 2) --? n: number
local s = combine("join", "a", "b") --? s: string
return n, s
