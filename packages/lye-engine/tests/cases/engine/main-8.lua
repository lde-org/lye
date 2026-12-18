--- workspace: m29
--- file: 59.694499.lua
local function main()
	local left1, right2 = 7, "other"
	left1, right2 = right2, left1
	-- @read --? left1@1: number|string
end
--- file: 59.695432.lua
local function main()
	local left1, right2 = 7, "other"
	left1, right2 = right2, left1
	-- @read --? right2@1: number|string
end
