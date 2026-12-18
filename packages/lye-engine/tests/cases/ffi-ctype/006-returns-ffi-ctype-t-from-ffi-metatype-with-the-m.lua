--# strict
--# severity no-any=hint,unsafe-any=hint
--# hide plain-table,opaque-cdata,untyped-param
--- workspace: m2
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; } Point; ]]
---@class PointClass: Point
---@field x number
---@field label string
local PointClass = {}
local baseType = ffi.typeof("Point")
local direct = ffi.metatype("Point", PointClass)
local fromDirect = direct()
--?                ^ ffi.ctype<PointClass>
local nested = ffi.metatype(ffi.typeof("Point"), PointClass)
local fromNested = nested()
--?                ^ ffi.ctype<PointClass>
local fromVariable = ffi.metatype(baseType, PointClass)
local fromVar = fromVariable()
--?             ^ ffi.ctype<PointClass>
return fromDirect.label, fromNested.label, fromVar.label
--?    ^ PointClass
--?                      ^ PointClass
--?                                        ^ PointClass
