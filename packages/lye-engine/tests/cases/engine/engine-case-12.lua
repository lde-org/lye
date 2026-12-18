--- workspace: m11
--- file: engine-test.lua
	local function main()
	do
		local map1 = { a = 1, b = 2 }
		-- @obs:0 map1 map-literal --? map1@2: { a: number, b: number }
		local mapTotal2 = 0
		for mapKey3, mapValue4 in pairs(map1) do
			mapTotal2 = mapTotal2 + mapValue4
		end
		map1.c = 2
		local mapRead5 = map1.c
		local dynamic6 = "d"
		map1[dynamic6] = 1
		local dynamicRead7 = map1[dynamic6]
	end
	do
		local forwardFn12
		local function forwardMake13()
			return function()
				return forwardFn12()
			end
		end
		local forwardClosure14 = forwardMake13()
		function forwardFn12() return 8 end
		local forwardCall15 = forwardClosure14()
	end
	end
	main()
