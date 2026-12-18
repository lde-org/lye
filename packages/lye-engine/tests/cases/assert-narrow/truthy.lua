---@class Box
---@field item string?
---@overload fun(v: false|nil, msg?: string): never
---@param v unknown
---@param msg string?
local function truthy(v, msg) end
---@param x string?
local function f(x)
	truthy(x)
	local y = x --? y: string
	return #x
end
---@param b Box
local function g(b)
	truthy(b.item)
	return #b.item
end
---@param u unknown
local function h(u)
	truthy(u)
	local v = u --? v: unknown
	return v
end
---@param n nil
local function dead(n)
	truthy(n)
	return 1 --! error[dead-code]: unreachable code
end
