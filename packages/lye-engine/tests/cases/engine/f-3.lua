--- workspace: m10
--- file: engine-test.lua
---@param x { kind: "a" } | { kind: "b" }
local function f(x)
	if x.kind == "a" then
	elseif x.kind == "b" then
	else
		local dead = x --? x@16: never
		return dead
	end
end
