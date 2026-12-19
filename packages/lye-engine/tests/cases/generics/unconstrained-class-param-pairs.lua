--- workspace: m1
--- file: main.lua
-- `pairs` has a constrained generic; the field's type is the class's own unconstrained `C`,
-- which promises nothing to test against that constraint.
---@class Box<C>
---@field items C
local Box = {}

function Box:names()
	local names = {}
	for name in pairs(self.items) do
		names[#names + 1] = name
	end
	return names
end
return Box
