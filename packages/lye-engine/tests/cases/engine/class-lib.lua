--- workspace: m3
--- file: user.lua
local m = require("m")()
function m.extra() end --? m@10: M.Lib
--- file: m.lua
local M = {}
---@class M.Lib
---@field a number
---@return M.Lib
function M.make()
	return {}
end
return M.make
