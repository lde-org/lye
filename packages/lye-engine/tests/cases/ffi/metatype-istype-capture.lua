--- workspace: m1
--- file: main.lua
-- A captured `ffi.metatype` result is the ctype of its metatable class, so `ffi.istype`
-- narrows to that class inside a closure too.
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; } P; ]]
---@class PM: P
---@field x number
local PM = {}
local Type = ffi.metatype("P", PM)
---@param value unknown
local function probe(value)
	if ffi.istype(Type, value) then
		---@type number
		local check = value.x
		return check
	end
	return 0
end
return probe
