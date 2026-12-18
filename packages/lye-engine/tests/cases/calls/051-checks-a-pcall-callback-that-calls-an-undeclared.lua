--- workspace: m13
--- file: main.lua
local ffi = require("ffi")
pcall(ffi.cdef, "int getpid(void);")
local PID = tostring(os.time())
do
	local ok, value = pcall(function() return ffi.C.getpid() end)
	if ok and value then PID = tostring(tonumber(value)) end
end
return PID
