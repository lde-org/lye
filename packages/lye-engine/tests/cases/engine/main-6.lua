--- workspace: m27
--- file: 59.689974.lua
local function main()
	do
		local selector1 = 2
		local branch2 = "alpha"
		if selector1 > 1 then branch2 = 9
		elseif selector1 == 1 then branch2 = false
		else branch2 = true end
		-- @read --? selector1@2: 2
	end
	do
		local left3 = 7
		local right4 = 9
		print(left3 + right4)
	end
end
--- file: 59.691915.lua
local function main()
	do
		local selector1 = 2
		local branch2 = "alpha"
		if selector1 > 1 then branch2 = 9
		elseif selector1 == 1 then branch2 = false
		else branch2 = true end
		-- @read --? branch2@2: boolean|number|string
	end
	do
		local left3 = 7
		local right4 = 9
		print(left3 + right4)
	end
end
