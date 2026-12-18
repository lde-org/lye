--# strict
--# severity untyped-param=error
--# hide no-any,plain-table,unsafe-any,opaque-cdata
--# requirePaths ?.lua
--- file: alias.lua
---@alias Tick fun(at: number, window: string): number?
return {}
--- file: use.lua
local alias = require("alias")
---@class UI
---@field onTick fun(self: UI, fn: Tick): unknown
local UI = {}
function UI:every()
	return self:onTick(function(at, window)
		return at
	end)
end
return UI
