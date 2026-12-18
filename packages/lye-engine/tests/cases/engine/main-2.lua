--- workspace: m15
--- file: engine-test.lua
local function main()
	do
		---@param flag boolean
		---@return number, string
		local function pair(flag)
			if flag then
				return 6, "first"
			end
			return 2, "second"
		end
		local numberResult, stringResult = pair(true)
		-- marker number --? numberResult@2: number
		-- marker string --? stringResult@2: string
	end
	do
		local ok, value = pcall(function() return 4 end)
		print(ok, value)
	end
end
