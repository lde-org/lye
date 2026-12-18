--- workspace: m25
--- file: 59.696553.lua
local function main()
	local captured1 = 0
	---@param n number
	---@return number
	local function add2(n)
		captured1 = captured1 + n
		return captured1
	end
	add2(2)
	add2(3)
	-- @read --? captured1@1: number
end
