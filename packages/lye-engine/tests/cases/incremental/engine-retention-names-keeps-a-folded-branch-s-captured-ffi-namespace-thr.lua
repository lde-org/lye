--# defer
--# query-first
--- file: e4e.lua
local ffi = require("ffi")
ffi.cdef [[
	unsigned long long GetTickCount64(void);
]]
local function wall()
	if ffi.os == "Windows" then
		local lib = ffi.load("kernel32")
		return function() return lib.GetTickCount64() end --? node@28: ffi.namespace
	end
end
return wall
--- edit: 1 e4e.lua
@@ -1,1 +1,1 @@
-local ffi = require("ffi")
+local ~ffi = require("ffi")
@@ -8,1 +8,1 @@
 		return function() return lib.GetTickCount64() end --? node@28: ffi.namespace
--- edit: 2 e4e.lua
@@ -1,1 +1,1 @@
-local ~ffi = require("ffi")
+local ffi = require("ffi")
@@ -8,1 +8,1 @@
 		return function() return lib.GetTickCount64() end --? node@28: ffi.namespace
