--- workspace: m20
--- file: engine-test.lua
local function main()
	do
		---@type string | number
		local value = "text"
		value = 3
		-- marker value --? value@2: number
	end
	do
		---@type "on" | "off"
		local mode = "on"
		mode = "off"
	end
end
