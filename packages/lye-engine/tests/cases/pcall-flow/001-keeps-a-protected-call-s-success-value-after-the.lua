local ffi = require("ffi")
local loaded, dbus = pcall(ffi.load, "dbus-1")
if not loaded then dbus = nil end
local function use()
	if dbus == nil then return nil end
	return dbus.foo
end
return use
