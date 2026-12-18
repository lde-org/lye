--- file: main.lua
local first = global_name --! warning[undefined-global]: undefined global `global_name`
local function outer()
	local a = global_name --! warning[undefined-global]: undefined global `global_name`
	local child = function()
		return 1
	end
	local b = other_global --! warning[undefined-global]: undefined global `other_global`
	return a, b, child
end
return outer, first
--- edit: 1 main.lua
local first = global_name --! warning[undefined-global]: undefined global `global_name`
local function outer()
	local a = global_name --! warning[undefined-global]: undefined global `global_name`
	local child = function()
		return     1
	end
	local b = other_global --! warning[undefined-global]: undefined global `other_global`
	return a, b, child
end
return outer, first --? rechecked: 0 --? relowered: 0
