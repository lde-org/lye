--# requirePaths ?.lua
--- workspace: m2
--- file: mod.lua
---@class CallOpt
---@field x integer?
local ANCHOR = {}
local M = {}
---@param v integer
---@return CallOpt
function M.make(v) return { x = v } end
return M
--- file: use.lua
local M = require("mod")
local o = M.make(1)
return o.x
--- file: mod2.lua
return { x = 1 }
--- file: uses.lua
local function g()
	local loadedOk, loaded = pcall(require, "mod2") --? loaded: { x: number }
	local direct = require("mod2") --? direct: { x: number }
	return loaded, direct
end
return g
