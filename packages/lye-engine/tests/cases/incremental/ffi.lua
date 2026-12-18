--# defer
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[
	i --! error[cdef]@2: declaration specifier expected, near `i`
]]
return {}
--- edit: 1 main.lua
-	i
+	in --! error[cdef]@2: declaration specifier expected, near `in`
--- edit: 2 main.lua
-	in
+	int --! error[cdef]@5: '<identifier>' expected, near `<eof>`
--- edit: 3 main.lua
@@ -3,1 +3,1 @@
 	int --! error[cdef]@5: '<identifier>' expected, near `<eof>`
--- edit: 4 main.lua
-	int
+	int x
--- edit: 5 main.lua
-	int x
+	int x[ --! error[cdef]@8: unexpected symbol, near `<eof>`
--- edit: 6 main.lua
-	int x[
+	int x[- --! error[cdef]@9: unexpected symbol, near `<eof>`
--- edit: 7 main.lua
-	int x[-
+	int x[-1 --! error[cdef]@10: size of C type is unknown or too large
--- edit: 8 main.lua
-	int x[-1
+	int x[-1] --! error[cdef]@10: size of C type is unknown or too large
--- edit: 9 main.lua
-	int x[-1]
+	int x[-1]; --! error[cdef]@10: size of C type is unknown or too large
