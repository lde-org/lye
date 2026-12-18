local V
---@class R.V
---@field h any
V = {}
V.__index = V
---@return boolean
function V:is() return true end
---@type R.V
local v = setmetatable({ h = 1 }, V)
local ok = v:is()
return V, ok
--?       ^ boolean
