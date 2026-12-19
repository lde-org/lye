--- workspace: m1
--- file: main.lua
-- C calls an `ffi.cast` callback through the header's pointer type, so its return is checked.
local ffi = require("ffi")
ffi.cast("int (*)(int)", function(value)
	return "no" --! error[type]: expected `number`, found `"no"`
end)
ffi.cast("int (*)(int)", function(value)
	return value + 1
end)
