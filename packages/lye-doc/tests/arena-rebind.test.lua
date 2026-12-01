--[[
	Tests that a collection leaves the name tables a type reads valid.

	`lye-doc.type` resolves a field name through the arena's interner and keeps the map it found,
	the way the type algebra keeps the columns. A collection reclaims the names no live row reads
	and renumbers the ones it keeps, so a reader still holding the sweep's old map would resolve
	every field after it to an id no field map stores: the field reads as missing, and a narrowing
	that depends on it keeps the wrong member or drops them all. The interner is compacted in
	place for that reason, and this test holds a class across a collection that reclaims the names
	interned before it.
]]

local test = require("lde-test")
local arena = require("lye-doc.arena")
local types = require("lye-doc.type")

local A = arena.global()

test.it("resolves a field after a collection renumbers the names below it", function()
	-- The junk rows are the names the collection reclaims: every probe name is interned after
	-- them, so the ids of the probe's field map move down when the sweep compacts the interner.
	local function internJunk()
		for index = 1, 32 do types.extern("ArenaRebindJunkName" .. index) end
	end
	internJunk()
	local before = A:stats().names
	local circle = types.classType("ArenaRebindCircle", {}, {}, {}, {})
	circle:setField("arenaRebindKind", types.stringValue("circle"))
	circle:setField("arenaRebindRadius", types.NUMBER)
	local square = types.classType("ArenaRebindSquare", {}, {}, {}, {})
	square:setField("arenaRebindKind", types.stringValue("square"))
	square:setField("arenaRebindSide", types.NUMBER)
	local shapes = types.union({ circle, square })
	local stats = A:collect()
	test.truthy(stats.names < before, "the collection reclaimed the junk names")
	-- `else` of `if shape.arenaRebindKind == "circle"`: the member whose kind is not the literal.
	local other = types.narrowDiscriminant(shapes, "arenaRebindKind", types.stringValue("circle"), false)
	test.truthy(other, "the negative branch keeps the square")
	if not other then return end
	test.equal(types.display(other), "ArenaRebindSquare", "and only the square")
	local side = types.fieldOf(other, "arenaRebindSide")
	test.truthy(side, "the kept member still carries its field")
	if not side then return end
	test.equal(types.display(side), "number",
		"the kept member still reads its field by name")
end)

test.it("keeps the interner tables the arena handed out", function()
	-- A reader outside `arena.lua` may name the two tables once and keep them, and a collection
	-- must not leave it reading a sweep that is gone. Compacting in place is that promise.
	local strings, stringIds = A.strings, A.stringIds
	for index = 1, 8 do types.extern("ArenaRebindInPlaceName" .. index) end
	A:collect()
	test.equal(A.strings, strings, "a collection keeps the name array it handed out")
	test.equal(A.stringIds, stringIds, "and the id map")
end)
