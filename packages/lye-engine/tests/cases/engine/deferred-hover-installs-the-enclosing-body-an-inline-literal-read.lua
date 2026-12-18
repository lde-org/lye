--# defer
--# query-first
--- file: deferred-hover.lua
---@param cb fun(x: string)
local function take(cb)
	return cb
end
take(function(x)
	return x --? x@9: string
end)
local function outer()
	take(function(x)
		return x --? x@10: string
	end)
end
