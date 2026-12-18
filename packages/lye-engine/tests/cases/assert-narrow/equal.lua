---@generic T
---@param a unknown
---@param b T
---@return asserts a is T
local function equal(a, b) end
---@overload fun(a: nil, b: nil, msg?: string): never
---@param a unknown
---@param b unknown
---@param msg string?
local function notEqual(a, b, msg) end

---@param kind "open"|"close"|nil
---@param n number
local function f(kind, n)
	notEqual(kind, nil)
	local k = kind --? k: "close"|"open"
	equal(kind, "open")
	local o = kind --? o: "open"
	equal(n, 1)
	local m = n --? m: number
	return k, o, m
end
