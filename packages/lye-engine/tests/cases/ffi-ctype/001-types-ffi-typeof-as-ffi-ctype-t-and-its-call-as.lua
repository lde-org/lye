--# strict
--# severity no-any=hint,unsafe-any=hint
--# hide plain-table,opaque-cdata,untyped-param
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; } Point; ]]
local pointType = ffi.typeof("Point")
local point = pointType()
--?           ^ ffi.ctype<Point>
local x = point.x
--?       ^ Point
local intsType = ffi.typeof("int[?]")
local ints = intsType(4)
--?          ^ ffi.ctype<ffi.array<ffi.int>>
local first = ints[0]
--?           ^ ffi.array<ffi.int>
return x, first
--?    ^ number
--?       ^ ffi.int
