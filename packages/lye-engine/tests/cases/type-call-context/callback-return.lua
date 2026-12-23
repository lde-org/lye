--# strict
-- What a callback returns is checked where it returns it, against what the callee was promised.
---@param spec { main: fun(io: { a: number }): { b: string } }
local function take(spec) return spec end
---@param make fun(): string
local function text(make) return make end
---@generic T
---@param make fun(): T
---@return T
local function learn(make) return make() end
take({ main = function(io) return { b = io.a } end }) --! error[type]@41: field `b`: expected `string`, found `number`
take({ main = function(io) return { b = "s" .. io.a } end })
take({ main = function(io)
	if io.a > 1 then return { b = "s" } end
	return { b = io.a } --! error[type]@15: field `b`: expected `string`, found `number`
end })
text(function() return 1 end) --! error[type]@17: expected `string`, found `1`
text(function() return "s" end)
local learned = learn(function() return { n = 1 } end)
return learned.n
