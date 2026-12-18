---@class R.Bag
---@field [string] number
---@param m table<string, number>
---@param list string[]
---@param bag R.Bag
---@param k string
---@param i integer
local function optionalReads(m, list, bag, k, i)
	local a = m[k] --? a: number?
	local b = list[i] --? b: string?
	local c = bag[k] --? c: number?
	return a, b, c
end
---@class R.Item
---@field name string
---@param item R.Item
---@param k string
local function declaredShapeKeys(item, k)
	local shape = { name = "x", count = 1 }
	local a = shape.name --? a: string
	local b = shape["count"] --? b: number
	local c = item.name --? c: string
	return a, b, c
end
---@param m table<string, number>
---@param k string
local function sameKeyWrite(m, k)
	m[k] = 1
	local v = m[k] --? v: 1
	return v + 1
end
---@param m table<string, number>
---@param k string
local function guardedPresence(m, k)
	local a, b, c = 0, 0, 0
	if m[k] then
		a = m[k] + 1
	end
	assert(m[k])
	b = m[k] + 1
	if m[k] ~= nil then
		c = m[k] + 1
	end
	return a, b, c
end
---@param m table<string, number>
---@param k string
local function copiedGuard(m, k)
	local v = m[k]
	if v then
		return v + 1
	end
	return 0
end
---@param methods table<string, fun(): number>
---@param key string
local function cachedLookup(methods, key)
	local cached = methods[key] --? cached: (fn() -> number)?
	if cached then return cached() end
	local fresh = function() return 0 end
	methods[key] = fresh
	return fresh()
end
---@param list number[]
local function boundedNumericFor(list)
	local total = 0
	for i = 1, #list do
		total = total + list[i]
	end
	for i = #list, 1, -1 do
		total = total + list[i]
	end
	return total
end
---@param record table<"a" | "b", number>
---@param key "a" | "b"
local function finiteKeys(record, key)
	local a = record[key] --? a: number
	local b = record["a"] --? b: number
	return a + b
end
---@type table<"a" | "b", number>
local finiteRecord = { a = 1 } --! error[missing-field]: `b`
---@param m table<string, number>
---@param k string
---@param v number
local function fillPresent(m, k, v)
	if m[k] == nil then m[k] = v end
	local a = m[k] + 1
	m[k] = m[k] or v
	local b = m[k] + 1
	return a + b
end
---@param list number[]
local function whileBounded(list)
	local i = 1
	local total = 0
	while i <= #list do
		total = total + list[i]
		i = i + 1
	end
	return total
end
---@param list number[]
local function lastAfterGuard(list)
	local total = 0
	if #list > 0 then
		total = total + list[#list]
	end
	return total
end
---@param list number[]
local function localLengthAlias(list)
	local n = #list
	local total = 0
	for i = 1, n do
		total = total + list[i]
	end
	return total
end
---@class R.Queue
---@field order { name: string, value: number }[]
local Queue = {}
---@param self R.Queue
---@param values number[]
local function fieldBaseAndBuilt(self, values)
	local entries = {}
	for i = 1, #values do
		entries[#entries + 1] = { value = values[i], playlist = values[i] }
	end
	local list = {}
	for at = 1, #entries do list[at] = entries[at].playlist end
	for at = 1, #self.order do
		local value = self.order[at]
		if value > 0 then self.order[at] = value - 1 end
	end
	for at = #self.order, 1, -1 do
		if self.order[at].name == "x" then return self.order[at] end
	end
	return list
end
---@param widths table<number, number>
---@param pixels number[]
local function writeThenReadInLoop(widths, pixels)
	for at = 1, #pixels do
		widths[at] = pixels[at]
		local total = widths[at] + 1
	end
end
---@param list number[]
---@param start integer
local function lowerBoundLoop(list, start)
	local total = 0
	for i = start, #list do
		total = total + list[i]
	end
	return total
end
---@param map table<string, number>
---@param list number[]
local function loopValuesNonNil(map, list)
	local total = 0
	for _, v in pairs(map) do total = total + v end
	for _, v in ipairs(list) do total = total + v end
	for _, v in next, list do total = total + v end
	return total
end
---@param m table<string, number>
---@param k string
local function earlyReturnNil(m, k)
	if m[k] == nil then return 0 end
	return m[k] + 1
end
---@param cells number[]
local function constantIndexGuards(cells)
	local count = #cells
	local total = 0
	if count == 0 then return total end
	if count == 1 then total += cells[1] end
	if count == 2 then total += cells[1] + cells[2] end
	if count >= 3 then total += cells[1] + cells[2] + cells[3] end
	if #cells == 2 then total += cells[1] + cells[2] end
	if #cells >= 2 then total += cells[1] + cells[2] end
	if #cells > 0 then total += cells[1] end
	if 2 <= count then total += cells[1] + cells[2] end
	return total
end
---@class R.Holder
---@field items { name: string }[]
---@param list number[]
---@param holder R.Holder
---@param i integer
local function moduloPositive(list, holder, i)
	local a = 0
	if #list > 0 then
		a = list[(i % #list) + 1]
		local b = list[(i - 1) % #list + 1]
		a = a + b
	end
	local name = ""
	if #holder.items > 0 then
		name = holder.items[(i % #holder.items) + 1].name
	end
	--? a: number
	return a, name
end
---@param tuple { [1]: number, [2]: number }
---@param i integer
local function moduloBuiltAndTuple(tuple, i)
	local built = { 10, 20 }
	local a = built[(i % #built) + 1]
	local b = tuple[(i - 1) % #tuple + 1]
	return a + b
end
---@param list number[]
---@param i integer
local function moduloOptional(list, i)
	local v = list[(i % #list) + 1] --? v: number?
	return v
end
return { optionalReads, declaredShapeKeys, sameKeyWrite, guardedPresence, copiedGuard,
	cachedLookup, boundedNumericFor, finiteKeys, fillPresent, whileBounded, lastAfterGuard,
	localLengthAlias, fieldBaseAndBuilt, writeThenReadInLoop, lowerBoundLoop, loopValuesNonNil,
	earlyReturnNil, constantIndexGuards, moduloPositive, moduloBuiltAndTuple, moduloOptional }
