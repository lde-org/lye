---@overload fun(v: false|nil, msg?: any): never
---@generic T
---@param v T
---@param msg any?
---@return T
local function check(v, msg) return v end
---@param x integer?
local function f(x)
	local z = check(x) --? z: integer
	return z + 1
end
