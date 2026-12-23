--# strict
-- A write to `A & B` fits every part that names the field; only a name no part has is missing.
---@class IW.More
---@field c number
---@param io { a: number } & IW.More
return function(io)
	io.a = "x" --! error[type]@2: field `a`: expected `number`, found `"x"`
	io.a = 1
	io.c = "x" --! error[type]@2: field `c`: expected `number`, found `"x"`
	io.c = 2
	io.d = 1 --! error[missing-field]@2: no field `d` on `IW.More & { a: number }`
end
