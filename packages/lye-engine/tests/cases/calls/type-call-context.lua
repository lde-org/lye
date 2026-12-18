--- workspace: m7
--- file: main.lua
local typeNumber = type(1) --? typeNumber: "number"
local typeString = type("x") --? typeString: "string"
local typeBoolean = type(true) --? typeBoolean: "boolean"
local typeNil = type(nil) --? typeNil: "nil"
local typeTable = type({}) --? typeTable: "table"
local typeFunction = type(function() end) --? typeFunction: "function"
local function directPcall()
	local ok = pcall(function()
		return "s" + 1 --! error[operator]
	end)
	return ok
end
local function aliasedPcall()
	local p = pcall
	local ok = p(function()
		return "s" + 1 --! error[operator]
	end)
	return ok
end
local function directXpcall()
	local ok = xpcall(function()
		return "s" + 1 --! error[operator]
	end, function(err) return err end)
	return ok
end
local function aliasedXpcall()
	local p = xpcall
	local ok = p(function()
		return "s" + 1 --! error[operator]
	end, function(err) return err end)
	return ok
end
---@class TypeContextA
---@field type "a"
---@field width number
---@generic T
---@param expected T
---@param opts { action: fun(): T }
---@param cb fun(): any
---@return T
local function useContext(expected, opts, cb) return expected end
---@type TypeContextA
local expectedContext
---@type TypeContextA
local out = useContext(expectedContext,
	{ action = function() return { type = "a", width = 1 } end },
	function() end) --? out: TypeContextA
return { typeNumber, typeString, typeBoolean, typeNil, typeTable, typeFunction,
	directPcall, aliasedPcall, directXpcall, aliasedXpcall, out }
