--[[
	Tests for reclaiming arena rows.

	A type is a handle over a row, and only the handle is a Lua value the collector can see: a
	row's children are raw ids in the shared columns. A collection therefore roots a row at its
	handle, marks every id the row reaches, and frees only what nothing reaches. These tests hold
	one part of a graph and prove the rest survives with the same display, then prove the freed
	rows are reused rather than the arena growing without end.
]]

local test = require("lde-test")
local arena = require("lye-doc.arena")
local types = require("lye-doc.type")

local A = arena.global()

test.it("reuses the rows of types no handle reaches", function()
	local before = A:stats()
	local function discard()
		for index = 1, 32 do types.extern("ArenaDiscarded" .. index) end
	end
	discard()
	local stats = A:collect()
	local rows = A.count
	if stats.free == 0 then
		-- A compacting collection renumbers the survivors and keeps no free list: the dead rows
		-- are gone from the arrays, and the next row is appended after the live set.
		test.equal(stats.rows, rows, "a compacting collection leaves exactly the live rows")
		local function remake()
			for index = 1, 16 do types.extern("ArenaRemade" .. index) end
		end
		remake()
		test.equal(A.count, rows + 16, "the remake appends rows after a compaction")
	else
		test.truthy(stats.free >= 32, "the discarded types went on the free list: " .. stats.free)
		local free = #A.freeRows
		local function remake()
			for index = 1, 16 do types.extern("ArenaRemade" .. index) end
		end
		remake()
		test.equal(A.count, rows, "the remake reused reclaimed rows instead of growing the arena")
		test.equal(#A.freeRows, free - 16, "and took them off the free list")
	end
	test.truthy(A.count <= before.rows + 32, "the arena stayed at its high-water mark")
end)

test.it("keeps a type reachable only through a live union's members", function()
	local function build()
		local inner = types.extern("ArenaMember")
		return types.union({ inner, types.STRING })
	end
	local held = build()
	local shown = types.display(held)
	A:collect()
	test.equal(held:memberCount(), 2, "the union still has both members")
	test.equal(types.display(held:memberAt(1)), "ArenaMember", "the member row survived the collection")
	test.equal(types.display(held), shown, "and the union still reads the same")
end)

test.it("keeps a type reachable only through a live field or parameter", function()
	local function buildField()
		local inner = types.extern("ArenaField")
		local shape = types.classType("ArenaFieldHolder", {}, {}, {}, {})
		shape:setField("child", inner)
		return shape
	end
	local shape = buildField()
	local function buildFn()
		local param = types.extern("ArenaParam")
		local returns = types.extern("ArenaReturn")
		return types.fn({ param }, returns, false, false)
	end
	local fn = buildFn()
	local shapeShown, fnShown = types.display(shape), types.display(fn)
	A:collect()
	test.equal(types.display(assert(shape:field("child"))), "ArenaField", "the field's row survived")
	test.equal(types.display(assert(fn:paramAt(1))), "ArenaParam", "the parameter's row survived")
	test.equal(types.display(assert(fn:returns())), "ArenaReturn", "the return's row survived")
	test.equal(types.display(shape), shapeShown, "the shape still reads the same")
	test.equal(types.display(fn), fnShown, "the callable still reads the same")
end)

test.it("keeps the ids a live row holds in its side maps", function()
	local function build()
		local shape = types.classType("ArenaOperators", {}, {}, {}, {})
		shape:setOperators({
			add = types.fn({ types.NUMBER }, types.STRING, false, false),
		})
		local alternative = types.fn({}, types.extern("ArenaAlternative"), false, false)
		shape:setAlternatives({ { alternative } } --[[@as lye.doc.ValueList[] ]])
		shape:setLiteralFields({ tag = types.extern("ArenaLiteral") })
		return shape
	end
	local shape = build()
	A:collect()
	local operators = shape:operators()
	---@cast operators table<string, lye.Type>
	test.equal(types.display(operators.add), "fn(number) -> string", "an operator survived")
	local alternatives = shape:alternatives()
	---@cast alternatives lye.Type[][]
	test.equal(types.display(alternatives[1][1]), "fn() -> ArenaAlternative",
		"an alternative survived")
	local literals = shape:literalFields()
	---@cast literals table<string, lye.Type>
	test.equal(types.display(literals.tag), "ArenaLiteral", "a literal field survived")
end)

test.it("keeps a shared field map shared and alive", function()
	local first = types.classType("ArenaShared", {}, {}, {}, {})
	first:setField("value", types.NUMBER)
	local second = first:copy()
	local map = A.rows[first.id].map
	A:collect()
	test.equal(A.rows[first.id].map, map, "the first row kept its map id")
	test.equal(A.rows[second.id].map, map, "the copy still shares that map")
	test.equal(types.display(assert(second:field("value"))), "number", "and the shared field is readable below")
	second:setField("value", types.STRING)
	test.equal(types.display(assert(first:field("value"))), "string",
		"a write through the copy is visible through the row it copied")
end)

test.it("keeps a promotion target a live row reaches", function()
	local function build()
		local placeholder = types.mutable()
		return types.array(placeholder)
	end
	local held = build()
	A:collect()
	local target = held:element()
	test.truthy(target:isMutable(), "the placeholder row survived as the element")
	test.equal(types.promote(target, types.NUMBER), true, "it can still be promoted in place")
	test.equal(held:element():kind(), types.KIND.number, "and the array sees the promotion")
end)

test.it("keeps a conditional's resolver when its handle is collected", function()
	local function build()
		local conditional = types.lazyConditional(types.NUMBER, types.NUMBER,
			"ArenaResolved", "ArenaOtherwise", function() return types.NUMBER end)
		return types.array(conditional)
	end
	local held = build()
	A:collect()
	local conditional = held:element()
	test.equal(types.settleConditional(conditional):kind(), types.KIND.number,
		"the resolver kept beside the row still parses the branch it selects")
end)

test.it("collects through the growth trigger only after the rows grew", function()
	local B = arena.new()
	test.truthy(B:maybeCollect(), "the first safe point collects")
	test.equal(B:maybeCollect(), nil, "an arena that did not grow is left alone")
	local function make()
		for _ = 1, 80 do B:newType(types.KIND.extern) end
	end
	make()
	test.truthy(B:maybeCollect(), "a row count past the threshold collects")
	test.equal(B:maybeCollect(), nil, "and the next pass is quiet again")
end)

test.it("keeps the column cache valid after the slabs are compacted", function()
	types.enableDisplayCache()
	local keep = {} ---@type lye.Type[]
	local function build()
		local dropped = {} ---@type lye.Type[]
		for index = 1, 40 do
			local member = types.extern("ArenaCompactMember" .. index)
			dropped[index] = types.union({ member, types.NUMBER })
			dropped[index]:setField("tag", types.STRING)
		end
		return dropped
	end
	local unions = build()
	for index = 1, 40, 4 do keep[#keep + 1] = unions[index] end
	unions = nil
	local slabBefore, fieldBefore = A.slabCount, A.fieldCount
	local shown = types.display(keep[1])
	local stats = A:collect()
	test.truthy(stats.slab < slabBefore, "the uint32 slab was compacted: "
		.. slabBefore .. " -> " .. stats.slab)
	test.truthy(stats.fieldSlab < fieldBefore, "the field slab was compacted: "
		.. fieldBefore .. " -> " .. stats.fieldSlab)
	for index, held in ipairs(keep) do
		test.equal(held:memberCount(), 2, "every kept union still has its members (" .. index .. ")")
		test.equal(types.display(held:memberAt(1)), "ArenaCompactMember" .. ((index - 1) * 4 + 1),
			"the compacted slab still reads the same member")
		test.equal(types.display(assert(held:field("tag"))), "string",
			"and the compacted field slab reads too")
	end
	test.equal(types.display(keep[1]), shown, "the rebound column cache shows the same type")
	types.disableDisplayCache()
end)
