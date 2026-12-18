--- workspace: m2
--- file: main.lua
---@param v number|string|nil
local function f(v)
	local inside
	if not v then
--?     ^ nil|number|string
	else
		inside = v
--?        ^ number|string
	end
	return inside
end
