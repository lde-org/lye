local sortTable = { 3, 1 }
table.sort(sortTable, function(a, b)
	local aCheck = a --? aCheck: number
	local bCheck = b --? bCheck: number
	return aCheck < bCheck
end)
local function selectSource() return "s", 1 end
local selectIndex = tonumber("1")
local selectFirst = select(1, selectSource()) --? selectFirst: "s"
local selectSecond = select(2, selectSource()) --? selectSecond: 1
local selectLast = select(-1, selectSource()) --? selectLast: 1
local selectCount = select("#", selectSource()) --? selectCount: integer
local selectUnknown = select(selectIndex, selectSource()) --? selectUnknown: "s"|1 --! error[type]: argument to `select`
local selectProtected = select(2, pcall(selectSource)) --? selectProtected: "s"
---@param ... string
local function selectVararg(...)
	local first = select(1, ...) --? first: string
	local last = select(-1, ...) --? last: string
	local count = select("#", ...) --? count: integer
	return first, last, count
end
local insertTable = { 1 }
table.insert(insertTable, 2)
---@generic T, R
---@param xs T[]
---@param f fun(x: T): R
---@return R[]
local function map(xs, f)
	return {}
end
local mapped = map({ 1 }, function(x) return "s" end) --? mapped: string[]
---@return unknown
local function settled() end
---@param a string
local function takesString(a) end
local settledValue = settled()
takesString(settledValue) --! error[type]: argument to `takesString`: expected `string`, found `unknown`
---@generic T: table, V
---@param t T
---@return V
local function constrainedCount(t) end --! error[missing-return]
local function constrainedCall()
	local n = constrainedCount(5) --! error[type]: argument to `constrainedCount`: expected `table`, found `5`
	return n
end
---@param t table<string, number>
local function takesStringMap(t) end
local function mapKeyMismatch()
	takesStringMap({ 1, 2 }) --! error[type]: argument to `takesStringMap`: expected `table<string, number>`
end
local function insertWiden()
	local arr1 = { 1, 2, 3 }
	table.insert(arr1, true)
	--? arr1: (boolean|number)[]
	return arr1
end
local function insertIndexWiden()
	local arr2 = { 1, 2, 3 }
	arr2[#arr2 + 1] = "s"
	table.insert(arr2, true)
	--? arr2: (boolean|number|string)[]
	return arr2
end
---@class CallC
---@field flag fun(self: CallC): boolean
---@param held CallC
local function entersAnnotatedClass(held)
	local heldCheck = held --? heldCheck: CallC
	return held:flag()
end
---@class CallC2
---@field flag fun(self: CallC2): boolean
---@param held CallC2?
local function narrowedMethodBase(held)
	if held == nil then return false end
	local heldCheck = held --? heldCheck: CallC2
	return held:flag()
end
local function optionalReceiver()
	---@type file*?
	local opened = nil
	local a = opened:read("*a") --! error[nil-read]
	return a
end
---@class CallTable
---@field x number
local CallTable = {}
function CallTable:set(n) self.x = n end
CallTable.extra = "e"
local callTableValue = CallTable
callTableValue:set(2)
local heldExtra = callTableValue.extra --? heldExtra: string
---@return string
local function returningString() return "x" end
local function pcallFailureValue()
	local ok, value = pcall(returningString)
	if not ok then
		local errorValue = value --? errorValue: any
		return errorValue
	end
	return value
end
local ffi = require("ffi")
ffi.cdef[[ int abs(int); typedef struct { int n; } S; ]]
local function pcallFfiForward()
	local loadedOk, loaded = pcall(ffi.load, "x") --? loaded: ffi.namespace
	local handledOk, handled = xpcall(ffi.load, function(err) return err end, "x") --? handled: ffi.namespace
	local direct = ffi.load("x")
	local madeOk, made = pcall(ffi.new, "S") --? made: S
	local directMade = ffi.new("S") --? directMade: S
	local typedOk, typed = pcall(ffi.typeof, "S") --? typed: ffi.ctype<S>
	local directTyped = ffi.typeof("S") --? directTyped: ffi.ctype<S>
	return loaded, handled, direct, made, directMade, typed, directTyped
end
---@generic T
---@param x T
---@return T
local function id(x) return x end
local function pcallGeneric()
	local ok, value = pcall(id, 1) --? value: 1
	local handled, second = xpcall(id, function(err) return err end, 1) --? second: 1
	return value, second
end
---@overload fun(x: string): string
---@overload fun(x: number): number
---@param x any
---@return any
local function pickOverload(x) return x end
local function pcallOverload()
	local ok, numberValue = pcall(pickOverload, 1) --? numberValue: number
	local handled, textValue = xpcall(pickOverload, function(err) return err end, "x") --? textValue: string
	return numberValue, textValue
end
ffi.cdef[[ int abs_again(int); ]]
local function guardedPcall()
	local ok, library = pcall(ffi.load, "x")
	if ok then
		local libraryCheck = library --? libraryCheck: ffi.namespace
		return libraryCheck
	end
end
---@class Key
local Key = {}
---@class HolderNext
---@field map table<Key, { x: number }>
local holderNext = {}
local function nextKeyValue()
	local key, value = next(holderNext.map) --? key: Key? --? value: { x: number }?
	return key, value
end
---@return { github: string }?
local function decodeGithub() return nil end
local function pcallGuardValue()
	local ok, data = pcall(decodeGithub)
	if not ok or type(data) ~= "table" then return nil end
	local flag = ok and 1 or 2
	if ok then flag = 3 end
	local held = data --? held: { github: string }
	return held, flag
end
local function findValues() return 1, "x", true end
local directIndexed = select(3, findValues()) --? directIndexed: true
---@param list string[]
local function pairsListKey(list)
	for index, value in pairs(list) do
		local indexCheck = index --? indexCheck: number
		return indexCheck, value
	end
end
---@param hex unknown
local function unknownTonumber(hex)
	local value = tonumber(hex, 16) or 0 --? value: number
	return value
end
---@param x unknown
---@return unknown
local function settledUnknown(x)
	return x
end
local function colonMissingField()
	local t = { x = 1 }
	t:nope() --! error[missing-field]: no field `nope` on
end
local function colonBoolean()
	local b = true
	b:upper() --! error[index]: cannot index value of type `boolean`
end
---@class Device
local Device = {}
---@return Device
function Device:requestDevice() return self end
---@class Adapter
local Adapter = {}
---@param opts table
---@return Device?
function Adapter:requestAdapter(opts) return nil end
---@type Adapter
local adapterInstance = {}
local safeMethod = adapterInstance:requestAdapter({ powerPreference = "high-performance" })?.:requestDevice() --? safeMethod: Device?
local function safeStringChain()
	---@type string?
	local s = nil
	local x = s?.:sub(1, 2):rep(2) --? x: string?
	return x
end
local function patternCaptures()
	local path = "/a/b"
	local dir = path:match("^(.*)[/\\]") or "." --? dir: string
	local dotted = string.match(path, "^(.*)[/\\]") or "." --? dotted: string
	return dir, dotted
end
local function basenamePattern(s)
	return string.match(s, "([^/\\]+)$") or ""
end
---@param s string
local function methodPattern(s)
	return s:match("([^/\\]+)$") or ""
end
local function pairPattern(s)
	return string.match(s, "(%a+)=(%a+)")
end
local function patternExports()
	local basename = basenamePattern("a/b") --? basename: string
	local method = methodPattern("a/b") --? method: string
	local pairFirst = pairPattern("a=1") --? pairFirst: string?
	return basename, method, pairFirst
end
local function gsubCallbacks()
	local s1 = "n=42"
	local out1 = s1:gsub("(%d+)", function(num)
		local numCheck = num --? numCheck: string
		return numCheck
	end)
	local s2 = "a=1"
	local out2 = s2:gsub("(%a+)=(%a+)", function(key, value)
		local keyCheck = key --? keyCheck: string
		local valueCheck = value --? valueCheck: string
		return keyCheck .. valueCheck
	end)
	local s3 = "n=42"
	local out3 = s3:gsub("()(%d+)", function(at, digits)
		local atCheck = at --? atCheck: integer
		return tostring(atCheck) .. digits
	end)
	local s4 = "n=42"
	local out4 = s4:gsub("%d+", function(match)
		local matchCheck = match --? matchCheck: string
		return matchCheck
	end)
	return out1, out2, out3, out4
end
local function gmatchValues()
	local s1 = "a=1 b=2"
	local it = s1:gmatch("(%a+)=(%a+)") --? it: fn() -> string, string
	local s2 = "a b"
	local one = s2:gmatch("%a+") --? one: fn() -> string
	return it, one
end
local function tableReplacement()
	local s = "a b"
	local map = {}
	local out = s:gsub("(%a+)", map) --? out: string
	return out
end
local function runtimeGmatchLoop()
	local s = "a b"
	local pattern = "%a+"
	for word in s:gmatch(pattern) do
		local seen = word --? seen: string
		print(seen)
	end
end
---@param s string
local function decodeCall(s) return s end
---@return string?
local function readCall() return nil end
local function inlineCastLast()
	local decoded = decodeCall(readCall() --[[@as string]])
	return decoded
end
local function cycleCut()
	local M = {}
	M.a = M.b(1)
	M.b = function(x, y) return M.a end
	M.b(1)
	return M --! error[dead-code]: unreachable code
end
---@generic T: table
---@param held T
---@return T
local function keepGeneric(held) return held end
local keptGeneric = keepGeneric({ 1 })
local function walksLoopTable(ctx)
	local vars = { CC = ctx.a, LIBDIR = "x" }
	for k, v in pairs(ctx.ext) do vars[k] = v end
	vars.CFLAGS = ctx.p and "-fPIC" or ""
	local env = {}
	for k, v in pairs(vars) do env[k] = v end
	return env
end
---@enum lacer.PrimitiveTag
local TAG = { TRIANGLE = 0, SPHERE = 1, CUBE = 2 }
---@class lacer.Primitive
---@field tag lacer.PrimitiveTag
local Primitive = {}
---@param value lacer.Primitive
---@return number minX
---@return number minY
---@return number minZ
---@return number maxX
---@return number maxY
---@return number maxZ
local function bounds(value) return 1, 2, 3, 4, 5, 6 end
local BOUNDS = {
	[TAG.TRIANGLE] = bounds,
	[TAG.SPHERE] = bounds,
	[TAG.CUBE] = bounds,
}
---@type lacer.Primitive
local enumValue = {}
local enumChoose = BOUNDS[enumValue.tag]
local enumResult
if enumChoose ~= nil then
	local minX, minY, minZ, maxX, maxY, maxZ = enumChoose(enumValue)
	local total = minX + minY + minZ + maxX + maxY + maxZ
	--? minX: number
	--? total: number
	enumResult = total
else
	enumResult = 0
end
local function enumTableCall() return enumResult end
local function pcallCallbackEnvironment()
	local ok, result = pcall(function() return 1 end)
	if not ok or result.code ~= 0 then return {} end --! error[index]
	return result
end
local function pcallUndeclaredC()
	local ffi2 = require("ffi")
	pcall(ffi2.cdef, "int getpid_again(void);")
	local PID = tostring(os.time())
	do
		local ok, value = pcall(function() return ffi2.C.getpid_again() end)
		if ok and value then PID = tostring(tonumber(value)) end
	end
	return PID
end
---@class FieldColonP
---@field build (fun(self: FieldColonP, n: number))?
---@param p FieldColonP
local function narrowColonField(p)
	if p.build then p:build(1) end
end
---@class BackendLoading
---@field isLoading (fun(self: BackendLoading): boolean)?
---@param backend BackendLoading
local function narrowNilColonField(backend)
	if backend.isLoading ~= nil then return backend:isLoading() end
	return false
end
---@alias ReaderCall fun(offset: number, length: number): string?
local function setmetatableCallAlias()
	local reader = setmetatable({}, {
		__call = function(self, offset, length) return nil end,
	})
	---@type ReaderCall
	local api = reader
	local text = reader(0, 1)
	return api, text
end
---@alias FCall fun(x: number): number
---@class AliasHolder
---@field f FCall
---@param g FCall
---@param c AliasHolder
local function aliasCallPositions(g, c)
	local direct = g(1)
	local field = c.f(2)
	local copy = c.f
	local viaCopy = copy(3)
	return direct, field, viaCopy
end
local function mapReadThroughLocal()
	local format = {}
	---@type table<string, table<number, string>>
	local counts = {}
	---@param count number
	---@param singular string
	---@return string
	function format.count(count, singular)
		local byCount = counts[singular]
		if byCount == nil then byCount = {}; counts[singular] = byCount end
		local known = byCount[count]
		if known ~= nil then return known end
		local text = tostring(count) .. singular
		byCount[count] = text
		return text
	end
	local v = format.count(1, "track") --? v: string
	return v
end
---@param given number
---@param index number
---@param ... number
local function selectConstVararg(given, index)
	local value = select(index, ...)
	return value + given
end
---@class AssertedAtlas
---@field width number
---@return AssertedAtlas?
---@return string?
local function fromBytes() return nil, nil end
local function assertedDirect()
	local atlas = assert(fromBytes())
	return atlas.width
end
local function assertedSplit()
	local raw = fromBytes()
	local atlas = assert(raw)
	return atlas.width
end
return { selectVararg, mapped, constrainedCall, mapKeyMismatch, insertWiden,
	insertIndexWiden, entersAnnotatedClass, narrowedMethodBase, optionalReceiver, pcallFailureValue,
	pcallFfiForward, pcallGeneric, pcallOverload, guardedPcall, nextKeyValue, pcallGuardValue,
	pairsListKey, unknownTonumber, colonMissingField, colonBoolean, safeMethod, safeStringChain,
	patternCaptures, patternExports, gsubCallbacks, gmatchValues, tableReplacement,
	runtimeGmatchLoop, inlineCastLast, cycleCut, keepGeneric, walksLoopTable, enumTableCall,
	pcallCallbackEnvironment, pcallUndeclaredC, narrowColonField, narrowNilColonField,
	setmetatableCallAlias, aliasCallPositions, mapReadThroughLocal, selectConstVararg,
	assertedDirect, assertedSplit }
