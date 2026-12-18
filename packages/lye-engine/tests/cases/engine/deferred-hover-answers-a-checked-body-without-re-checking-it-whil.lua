--# defer
--# query-first
--- file: deferred-hover.lua
local function first()
	local a = 1 --? a@8: number
	return a --? widen a@9: number
end
local function second()
	local b = "s"
	return b
end
