--[[
	An empty skeleton used only by the corrupt-cache test, which needs to seed a cache entry
	without parsing. All other tests build real skeletons from Lua source.
]]

local expr = require("lye-skeleton.expr")

local fixture = {}

---@return lye.skeleton.Skeleton
function fixture.build()
	local skeleton = {
		functions = {},
		columns = { fileLocalTotal = 0 },
		tables = {},
		classes = {},
		aliases = {},
		casts = {},
		inlineCasts = {},
		requires = {},
		globals = {},
		cdefs = {},
		captures = {},
		exports = {},
		strings = {},
		stringHashes = {},
		pool = expr.newPool(),
		textLength = 0,
		hash = 1,
		declHash = 2,
		moduleHash = 3
	}
	return skeleton --[[@as lye.skeleton.Skeleton]]
end

return fixture
