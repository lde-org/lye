--- workspace: m1
--- file: app.lua
local lib = require("lib")
---@class EngineTree: lib.App
---@field at number
local App = lib.app("x")
function App:update()
	local picked = assert(self.rows[self.at]) --? self@24: EngineTree --? picked@8: string
	return picked
end
--- file: lib.lua
---@class lib.App
---@field rows string[]
---@field at number
---@return lib.App
function lib.app(name)
	return {}
end
