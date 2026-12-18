--# requirePaths ?.lua
--- file: a.lua
local ffi = require("ffi")
ffi.cdef("enum { N = 4 };")
return {}
--- file: b.lua
local ffi = require("ffi")
ffi.cdef("int x[N];")
return {}
--- edit: 1 a.lua
-ffi.cdef("enum { N = 4 };")
--- edit: 2 b.lua
@@ -2,1 +2,1 @@
 ffi.cdef("int x[N];") --! error[cdef]: unexpected symbol, near `N`
