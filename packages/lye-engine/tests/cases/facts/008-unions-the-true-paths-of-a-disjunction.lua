--- workspace: m1
--- file: main.lua
---@param v boolean|number|string
local function f(v)
	local inside
	if type(v) == "number" or type(v) == "string" then inside = v end
--?      ^ boolean|number|string
--?                             ^ boolean|string
--?                                                          ^ number|string
	return inside
end
