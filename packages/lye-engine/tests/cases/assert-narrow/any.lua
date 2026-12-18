---@overload fun(v: false|nil, msg?: string): never
---@param v unknown
---@param msg string?
local function truthy(v, msg) end
---@param v any
local function truthyAny(v)
	truthy(v, "message")
	return 1
end
---@param v any
local function truthyAnyOnly(v)
	truthy(v)
	return 2
end
---@param v any
local function assertAny(v)
	assert(v, "message")
	return 3
end
return truthyAny, truthyAnyOnly, assertAny
