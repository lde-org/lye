--- file: main.lua
---@param x
local function f(x)
	return x --? x@9: any
end
--- edit: 1 main.lua
---@param x string
local function f(x)
	return x --? x@9: string
end
