---@class C
---@field f fun(self: C): number
local C = {}
function C:f()
	print("x")
end
return C
