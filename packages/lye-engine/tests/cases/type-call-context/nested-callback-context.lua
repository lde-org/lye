--# strict
-- A callback learns its parameters from the call at every depth of the literal it is written in.
---@class NC.Type<T>
---@field value T
---@alias NC.Values<F> { [K in keyof F]: F[K]["value"] }
---@generic I
---@param spec { inputs: I, main: fun(io: NC.Values<I>) }
local function flat(spec) return spec end
---@generic I
---@param spec { stage: { vertex: { inputs: I, main: fun(io: NC.Values<I>) } } }
local function nested(spec) return spec end
---@param stages { main: fun(io: { a: number }) }[]
local function list(stages) return stages end
---@param held NC.Type<number>
return function(held)
	flat({ inputs = { a = held }, main = function(io)
		local one = io.a --? one: number
		return one
	end })
	nested({ stage = { vertex = { inputs = { a = held }, main = function(io)
		local two = io.a --? two: number
		return two
	end } } })
	list({ { main = function(io)
		local three = io.a --? three: number
		return three
	end } })
end
