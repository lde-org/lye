---@overload fun(v: false|nil, msg?: string)
---@param v unknown
---@param msg string?
---@return never
local function falsy(v, msg) end

---@param x string?
local function f(x)
	falsy(x)
	local y = x --? y: nil
	return y
end

---@param u unknown
local function g(u)
	falsy(u)
	return u -- no unreachable finding: an unknown argument does not kill the continuation
end
