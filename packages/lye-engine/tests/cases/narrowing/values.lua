--- workspace: m5
--- file: main.lua
---@class Box
---@field value integer
---@param name string
---@param boxes table<string, Box>
local function andValue(name, boxes)
	local x = name and boxes[name] or nil
	--? x: Box?
	if x then return x.value end
	return nil
end
---@class Box2
---@field value integer
---@param flag boolean
local function booleanAnd(flag)
	local x = flag and { value = 1 }
	if x then return x.value end
	return nil
end
---@class ValS
---@field modifyTime number
---@return ValS?
local function stat() return nil end
local function callResultAnd()
	local a = stat()
	local b = stat()
	return a and b and a.modifyTime
end
---@return ValS?, ValS?
local function stat2() return nil, nil end
local function twoResultAnd()
	local a, b = stat2()
	return a and b and a.modifyTime
end
---@return never
local function fail() end
---@param x string?
local function neverGuardCast(x)
	if not x then fail() end ---@cast x -nil
	return x:upper()
end
---@param cond boolean
local function flattenedAndOr(cond)
	local tmp = (cond and "a") or (os.getenv("TMPDIR") or "/tmp")
	--? tmp: string
	return tmp
end
local function foldedOrChain()
	local tmp = (jit.os == "Windows" and os.getenv("TEMP")) or (os.getenv("TMPDIR") or "/tmp")
	local found = ("x"):find(tmp, 1, true)
	return tmp, found
end
return { andValue, booleanAnd, callResultAnd, twoResultAnd, fail, neverGuardCast,
	flattenedAndOr, foldedOrChain }
