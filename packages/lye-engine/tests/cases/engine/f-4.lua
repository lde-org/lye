--- workspace: m12
--- file: engine-test.lua
local function f(member, KIND)
	if member:kin"d() ~= KIND.object or member:field("variant") then return false end --! warning[undefined-global]@52: undefined global `variant` --! error[unknown]@52: cannot call value of type `unknown`
	return true
end
