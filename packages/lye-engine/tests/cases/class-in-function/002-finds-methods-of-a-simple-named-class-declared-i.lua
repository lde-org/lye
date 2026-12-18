--# strict
--# severity no-any=hint,unsafe-any=hint
--# hide plain-table,opaque-cdata,untyped-param
local function build()
	---@class Box
	---@field value number
	local Box = {}
	Box.__index = Box
	---@param v number
	function Box:put(v)
		self.value = v
	end
	---@return number
	function Box:get()
		return self.value
	end
	return Box
end
build()
---@type Box
local box = {}
box:put(2)
local value = box:get()
return box, value
