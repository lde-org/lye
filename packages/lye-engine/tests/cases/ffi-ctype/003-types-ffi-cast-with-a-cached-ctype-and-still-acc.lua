--# strict
--# severity no-any=hint,unsafe-any=hint
--# hide plain-table,opaque-cdata,untyped-param
--- workspace: m1
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; } Point; ]]
local pointPointerType = ffi.typeof("Point*")
local pointer = ffi.cast(pointPointerType, nil)
local fromString = ffi.cast("Point*", nil)
local intPointer = ffi.cast("int*", nil)
return pointer.x, fromString.x, intPointer[0]
--?    ^ ffi.ptr<Point>
--?               ^ ffi.ptr<Point>
--?                             ^ ffi.ptr<ffi.int>
