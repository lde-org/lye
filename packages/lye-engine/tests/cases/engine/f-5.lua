--- workspace: m13
--- file: engine-test.lua
---@param x { kind: "a" } | { kind: "b" }
local function f(x)
	if x.kind == "a" then
		-- the live arm --? x@6: { kind: "b" }
	else
	end
end
