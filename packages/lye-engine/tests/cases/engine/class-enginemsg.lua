--- workspace: m2
--- file: app.lua
---@class EngineMsg
---@field at number
---@class EngineBase
---@field update (fun(self: EngineBase, message: any, window: any): number?)?
---@return EngineBase
local function make() return {} end
---@class EngineThing: EngineBase
---@field rows string[]
---@field at number
local Foo = make()
---@param message EngineMsg
function Foo:update(message, window)
	local picked = assert(self.rows[self.at]) --? self@24: EngineThing --? picked@8: string
	return picked, message
end
