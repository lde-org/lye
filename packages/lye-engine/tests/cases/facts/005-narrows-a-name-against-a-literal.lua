---@param v boolean|nil
local function f(v)
	local inside
	if v == true then inside = v end
--? ^ boolean?
--?                         ^ true
	local outside = v
--?              ^ false|nil|true
	return inside, outside
end
