--[[
	A union kept a member that had already become another one. A table literal's rendering was
	cached while the literal was still empty; the writes that filled it land on the same row
	without dropping that rendering, so the union walk read `{}` for one member and the settled
	shape for the other, even though the two rows then held the same thing. The union named one
	type twice, and `farm.scopeFor` answered `T|T`. Members are compared by the structure their
	rows hold now, not by a rendering that can be older than the shape.
]]

local test = require("lde-test")
local types = require("lye-doc.type")

local settledGlobal, growingGlobal

--- The number of union members the two shapes make when the first was read before the write.
---@param write fun()
local function membersAfter(write)
	-- The rendering is on while the shape grows, the way the typing rounds run it: the stale entry
	-- is what the old union walk read as a different member.
	types.enableDisplayCache()
	types.display(growingGlobal)
	types.display(settledGlobal)
	write()
	local union = types.union({ settledGlobal, growingGlobal })
	local count = union:kind() == types.KIND.union and union:memberCount() or 1
	types.disableDisplayCache()
	return count
end

test.it("a shape a later write filled is the other shape in a union", function()
	settledGlobal = types.object({}, { key = "string", type = types.NUMBER })
	growingGlobal = types.object({})
	local count = membersAfter(function()
		growingGlobal:setIndexed("string", nil, types.NUMBER)
	end)
	test.equal(count, 1)
end)

test.it("a field map filled later is the other shape too", function()
	settledGlobal = types.object({ name = types.STRING })
	growingGlobal = types.object({})
	local count = membersAfter(function()
		growingGlobal:setField("name", types.STRING)
	end)
	test.equal(count, 1)
end)
