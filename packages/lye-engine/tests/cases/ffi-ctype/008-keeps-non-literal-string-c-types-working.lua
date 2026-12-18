--# strict
--# severity no-any=hint,unsafe-any=hint
--# hide plain-table,opaque-cdata,untyped-param
--- workspace: m3
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; } Point; ]]
---@type table<string, string>
local defs = { point = "Point" }
---@type table<string, string>
---@format disable-next
local formatted = { point = "Point", other = "Point*" }
local literalDefs = { point = "Point", other = "Point*" }
---@param name string
local function use(name)
	local ctype = ffi.typeof(name)
	local made = ffi.new(name)
	local defName = defs[name]
	assert(defName)
	local casted = ffi.cast(defName, nil)
	local formattedName = formatted[name]
	assert(formattedName)
	local formattedCast = ffi.cast(formattedName, nil)
	local alsoName = defs[name]
	assert(alsoName)
	local also = ffi.typeof(alsoName)
	local concat = ffi.typeof("Vk" .. name)
	local byLiteral
	for key, funcType in pairs(literalDefs) do
		byLiteral = ffi.typeof(funcType)
	end
	return ctype, made, casted, formattedCast, also, concat, byLiteral
end
local function untyped(ffiName)
	return ffi.typeof("Vk" .. ffiName)
end
return use, untyped
