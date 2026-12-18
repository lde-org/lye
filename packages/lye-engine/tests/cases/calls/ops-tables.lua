--- workspace: m5
--- file: main.lua
local t40
t40 = 1
local s40
s40 = "x"
--? t40: number
--? s40: string
local x41 = nil
local y41 = x41 + 1 --! error[operator]
local x42 = 5
x42 = "foo"
local y42 = x42
--? x42: "foo"
--? y42: "foo"
---@type string|number?
local x43 = 1
if type(x43) == "string" then
	local held43 = x43
	--? held43: string
	return held43
end
---@type number
local x44 = 5
x44 = "foo" --! error[type]
--? x44: "foo"
local m45 = { a = 1 }
m45[1] = "s"
--? m45: table<number|string, number|string>
local m46 = { x = 1 }
m46[1] = 2
--? m46: table<"x", number>
local m47 = { 1, "a", x = 2 }
local v47 = m47[1]
--? v47: number
---@type fun(n: number): number
local f48 = function(n)
	return n:upper() --! error[index]
end
---@type fun(n: number): number
local f49 = function(n, extra)
	return extra:upper()
end
---@class HCall
---@field call fun(n: number)
---@type HCall
local h50 = {}
h50.call = function(n)
	return n:upper() --! error[index]
end
---@class LoopSlotS
---@field n integer
---@param held LoopSlotS
local function loopControlSlots(held)
	local total = 0
	for i = 1, 3 do total = total + held.n end
	for i = 1, 3 do total = total + held.n end
	for i = 1, 3 do total = total + held.n end
	for i = 1, 3 do total = total + held.n end
	for i = 1, 3 do total = total + held.n end
	for i = 1, 3 do total = total + held.n end
	for i = 1, 3 do total = total + held.n end
	return total
end
---@class CallOpClass
---@operator call(n: number): number
---@type CallOpClass
local callOpValue = {}
local function callOpUses(n)
	return callOpValue(n)
end
---@param m table<string, integer>
---@param k string
local function nilWriteMap(m, k)
	m[k] = nil
	m["x"] = nil
	return m
end
local cur54 = { [0] = 1 }
local j54 = 2
cur54[j54] = 3.5
---@type table<string, true>
local m55 = {}
m55["k"] = true
--? m55: table<string, true>
---@param m table<integer, number>
---@param i integer
---@param s string
local function integerMapKey(m, i, s)
	m[i] = 1
	return m[s] --! error[type]: table key: expected `integer`, found `string`
end
local function inferredMapOpen(k)
	local m = {}
	local held = m[k] or {}
	held.count = 1
	return held.count
end
---@param k string
local function computedMapKey(k)
	local m = {}
	m[k] = "s"
	--? m: table<string, string>
	return m
end
local t59 = { "a" }
local found59
for _, v59 in ipairs(t59) do
	if v59 then found59 = v59 end
end
local seenFound = found59
--? seenFound: string?
print(seenFound)
---@return unknown
local function g60() end
local x60 = g60()
local y60 = x60.field --! error[unknown]: cannot index value of type `unknown`
local left61, right61 = 7, "text"
left61, right61 = right61, left61
--? left61: string
--? right61: number
local value62
local first62 = value62
value62 = 3
--? first62: nil
--? value62: number
local value63 = 2
value63 = value63 + 3
--? value63: number
---@param value string?
local function assertedAfterNil(value)
	if value == nil then value = "fallback" end
	assert(value)
	local after64 = value
	--? after64: string
	return after64
end
local function computedWrittenField()
	local map = { a = 1 }
	local key = "d"
	map[key] = 8
	local v65 = map[key]
	--? v65: 8
	return v65
end
local badMeta = setmetatable({}, { __pluss = function() end }) --! hint[metamethod]
local badMetaValue = setmetatable({}, { __add = 5 }) --! error[type]
---@param mode "linux"
local function literalComparison(mode)
	if mode == "windows" then return 1 end --! error[type]: the other operand can never be
	return 2
end
local function wrapperRaising(f)
	if f == 2 then return end
	error("x")
end
local function wrapRaising(f) wrapperRaising(f) end
wrapRaising(2)
local afterRaising = 1
---@class TypedRow
---@field id number
local function loopEntries()
	---@type TypedRow[]
	local entries = {}
	for at = 1, 3 do entries[at] = { id = at } end
	local first = entries[1]
	if first then return first.id end
	return 0
end
local function branchEntries(cond)
	local entries = { { id = 1 }, { id = 2 } }
	if cond then entries[#entries + 1] = { id = 3 } end
	local first = entries[1]
	if first then return first.id end
	return 0
end
local function optionalEntries(cond)
	---@type TypedRow[]?
	local kept
	if cond then kept = {}; kept[#kept + 1] = { id = 1 } end
	if kept ~= nil then
		local row = kept[1]
		if row then return row.id end
	end
	return 0
end
return { t40, s40, y41, x42, y42, x44, f48, f49, h50, loopControlSlots, callOpUses,
	nilWriteMap, cur54, m55, integerMapKey, inferredMapOpen, computedMapKey,
	seenFound, y60, left61, right61, first62, value62, value63, assertedAfterNil,
	computedWrittenField, badMeta, badMetaValue, literalComparison, wrapRaising,
	afterRaising, loopEntries, branchEntries, optionalEntries }
