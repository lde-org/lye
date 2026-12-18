--# requirePaths ?.lua
--- file: lib.lua
local Lib
local mt = {}
mt.__call = function(self, value) return value % 2 end
Lib = setmetatable({}, mt)
function Lib.method() return 1 end
return Lib
--- file: user.lua
local Lib = require("lib")
local function run()
	local value = Lib(7)
	local other = Lib.method()
	return value, other
end
return run()
--- file: lib2.lua
local Lib = setmetatable({}, {
	__index = {},
	__call = function(self, value) return value % 2 end,
})
function Lib.method() return 1 end
return Lib
--- file: user2.lua
local Lib = require("lib2")
local function run()
	local value = Lib(7)
	local other = Lib.method()
	return value, other
end
return run()
