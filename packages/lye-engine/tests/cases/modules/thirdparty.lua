local requireAlias = require
local function capturesRequire()
	local missing = requireAlias("definitely-missing")
	return missing.version
end
---@param name string
local function computedRequire(name)
	local mod = require("pl." .. name)
	return mod.field
end
local function callableMeta()
	local m = setmetatable({}, { __call = function(self, x) return x end })
	return m(1)
end
local function classCall()
	local cl = {}
	cl.__index = cl
	function cl.__call(self, ...) return self end
	return setmetatable(cl, {})()
end
local function growsReturnedShape()
	local function make() return { base = 1 } end
	local handler = make()
	handler.error = function() end
	handler.error()
	return handler.base
end
---@param token unknown
---@param ordered boolean
---@param tokens unknown[]
local function deadAfterNever(token, ordered, tokens)
	if type(token) ~= "string" then
		error("bad token")
	end
	if ordered then
		return tokens[1]
	end
	return nil
end
local PlainC = {}
PlainC.__index = PlainC
function PlainC:new() return setmetatable({ count = 0 }, PlainC) end
function PlainC:inc()
	self.count = self.count + 1
	return self.count
end
local function unpackFallback()
	local unpack = rawget(_G, "unpack") or rawget(table, "unpack")
	return unpack({ 1, 2 })
end
return { capturesRequire, computedRequire, callableMeta, classCall, growsReturnedShape,
	deadAfterNever, PlainC, unpackFallback }
