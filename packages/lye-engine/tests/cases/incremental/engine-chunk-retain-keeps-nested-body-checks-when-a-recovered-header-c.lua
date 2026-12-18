--# defer
--# query-first
--- file: q3-min.lua
test.it("two apps are two apps", function() --? node@1: unknown --! warning[undefined-global]: undefined global `test`
	function first:init()
	end
end)
--- edit: 1 q3-min.lua
test.it("two apps are two apps", function() --? node@1: unknown --! warning[undefined-global]: undefined global `test`
	local x = function first:init() --? node@27: unknown --! warning[undefined-global]: undefined global `init` --! error[unknown]: cannot call value of type `unknown`
	end
end)
--- edit: 2 q3-min.lua
test.it("two apps are two apps", function() --? node@1: unknown --! warning[undefined-global]: undefined global `test`
	function first:init()
	end
end)
