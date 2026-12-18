--# defer
--- workspace: m2
--- file: a.lua
local ffi = require("ffi")
ffi.cdef("typedef int foo;")
return {}
--- file: b.lua
local ffi = require("ffi")
ffi.cdef("foo y;")
return {}
--- edit: 1 a.lua
-ffi.cdef("typedef int foo;")
--- edit: 2 a.lua
@@ -2,0 +2,1 @@
+ffi.cdef("typedef int foo;")
