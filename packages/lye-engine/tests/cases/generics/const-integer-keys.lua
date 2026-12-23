--# strict
-- A `const` generic keeps the integer keys of a literal, written in place or read from a local.
---@generic const T
---@param value T
---@return T
local function keep(value) return value end
local held = keep({ [0] = { a = 1 }, [1] = { b = "x" } })
--? held: { 0: { a: 1 }, 1: { b: "x" } }
local mixed = keep({ [0] = "z", "a", "b" })
--? mixed: { 0: "z", 1: "a", 2: "b" }
local inner = keep({ x = { [0] = 1, [4] = "s" } })
--? inner: { x: { 0: 1, 4: "s" } }
local entries = { [0] = { a = 1 }, [1] = { a = 2 } }
---@param byInteger table<integer, { a: number }>
local function use(byInteger) return byInteger end
use(entries)
return function()
	local first = held[0].a
	--? first: 1
	return first, mixed, inner
end
