--- workspace: m4
--- file: main.lua
local a1 = nil --? a1: nil
local b1 = true --? b1: true
local c1 = 1 --? c1: 1
local d1 = "s" --? d1: "s"
local x2 = 1
local y2 = x2 --? y2: 1
---@type number
local n3 = 1
n3 = "s" --! error[type]: expected `number`, found `"s"`
local list4 = { 1, 2, 3 }
list4[#list4 + 1] = 9
table.insert(list4, 6)
for _, v4 in ipairs(list4) do end
local n4 = #list4 --? n4: number
local listCheck4 = list4 --? listCheck4: number[]
const k5 = 1
k5 = 2 --! error[const]: cannot assign to const `k5`
local x6 = noSuchGlobal --! warning[undefined-global]: undefined global `noSuchGlobal`
local s7 = string --? s7: stringlib
local t8 = {}
t8.a = 1
local x8 = t8.a --? x8: number
---@type { a: number }
local t9 = { a = 1 }
t9.b = 2 --! error[missing-field]: no field `b` on `{ a: number }`
---@class Item
---@field start integer
---@type { id: string, item: Item, extra: integer }[]
local list10 = { { id = "a", item = { start = 1 }, extra = 2 } }
local extra10 = list10[1].extra --? extra10: integer
---@type number?
local o11 = nil
local r11 = o11 + 1 --! error[nil-read]
local n12 = 1
local x12 = n12.field --! error[index]: cannot index value of type `number`
---@param v unknown
local function f13(v)
	return v.field
end
local a15 = { 1, 2 }
local x15 = a15[1] --? x15: number
local a16 = 1 + 2 --? a16: number
local b16 = 1 / 2 --? b16: number
local a17 = "1" + 1 --! error[operator]: operator `+` cannot be applied to `string`
--? a17: number
---@param v number?
local function f18(v)
	return v + 1 --! error[nil-read]
end
local a19 = 1 < 2 --? a19: boolean
local b19 = 1 == 2 --? b19: boolean
---@param s string
local function f20(s)
	return s == 1 --! error[type]: the other operand can never be `1`
end
---@param s string
local function f21(s)
	return s < 1 --! error[operator]: operator `<` cannot be applied to `string` and `number`
end
local x22 = 1
local b22 = type(x22) == "num" --! error[type]: `type()` never returns `"num"`
local a23 = #"s" --? a23: number
local b23 = not true --? b23: boolean
local a24 = #1 --! error[operator]: operator `#` cannot be applied to `number`
for i25 = 1, 10 do
	local x25 = i25 --? x25: number
	print(x25)
end
---@param v string?
local function f26(v)
	assert(v)
	local after26 = v --? after26: string
	return v:upper()
end
local x27 = string.format() --! warning[missing-argument]: missing argument `argument 1` in call to `string.format`
local x28 = math.abs("s") --! error[type]: argument to `math.abs`: expected `number`, found `"s"`
local x29 = table.concat({}, "", 1, 2, 3) --! warning[too-many-arguments]: too many arguments to `table.concat`: expected 4, found 5
local x30 = math.abs(-1) --? x30: number
---@return number
local function f31()
	return "s" --! error[type]: expected `number`, found `"s"`
end
---@return number
local function f32() end --! error[missing-return]: missing return value of type `number`
---@return string? a
---@return MissingType? b # --! error[unknown-type]: MissingType
local function f33()
	return nil
end
---@return string? subject
---@return integer argument
local function f34(found)
	if not found then return nil end
	return "s", 2
end
---@return integer block, ready to continue; 0 when it does not fit
local function f35()
	return 0
end
local function f36() end
local g36 = f36 --? g36: fn()
---@nodiscard
---@return number
local function f37()
	return 1
end
f37() --! warning[discard]: unused result of `f37`
local function g38()
	error("x")
	local unreachable = 1 --! error[dead-code]
end
return { a1, b1, c1, d1, y2, n3, n4, k5, x8, extra10, x15, a16, b16, a17, a19, b19,
	b22, a23, b23, x27, x30, f13, f18, f20, f21, f26, f31, f32, f33, f34, f35, f36,
	g36, f37, g38 }
