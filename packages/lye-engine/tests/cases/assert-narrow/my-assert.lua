---@overload fun(v: false|nil, ...: any): never
---@param v unknown
---@param ... any
local function myAssert(v, ...) end

---@param x string|number
---@param t { a: { b: string? } }
local function f(x, t)
	myAssert(type(x) == "string")
	local s = x --? s: string
	myAssert(t.a.b)
	return #t.a.b + #s
end

---@param a string?
---@param b string?
local function g(a, b)
	myAssert(a and b)
	return #a + #b
end
