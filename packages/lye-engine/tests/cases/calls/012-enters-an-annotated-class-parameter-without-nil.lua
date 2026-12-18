--- workspace: m8
--- file: main.lua
---@class C
---@field flag fun(self: C): boolean
---@param held C
local function f(held)
	return held:flag()
--?     ^ C
end
