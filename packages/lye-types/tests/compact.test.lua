require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
test.it("drops the rows of changed exports and keeps every holder resolvable", function()
	local store = types.global
	types.compact()
	local baseline = store.count
	local count = 2000
	local holder = types.registerHolder({})
	for index = 1, count do
		holder.ids[index] = types.global:object({ id = types.global:numberLiteral(index) })
	end
	local liveRows = store.count
	test.truthy(liveRows > baseline, "the exports allocated rows")
	for round = 1, 5 do
		for index = 1, count do
			holder.ids[index] = types.global:object({ id = types.global:numberLiteral(round * 100000 + index) })
		end
	end
	test.equal(store.count, baseline + 24000, "ten thousand changed exports allocated rows")
	local expectedHash, expectedDisplay = {}, {}
	for index = 1, count do
		expectedHash[index] = types.global:hashOf(holder.ids[index])
		expectedDisplay[index] = types.global:display(holder.ids[index])
	end
	local before = store.count
	types.compact()
	test.truthy(store.count < before, "compaction dropped the changed exports")
	test.equal(store.count, liveRows, "the row count is back to the live set's baseline")
	for index = 1, count do
		local id = holder.ids[index]
		test.truthy(id ~= 0, "the holder still names a row")
		test.equal(types.global:kindOf(id), types.KIND.object, "the holder names the same kind")
		test.equal(types.global:hashOf(id), expectedHash[index], "the holder names the same structure")
		test.equal(types.global:display(id), expectedDisplay[index], "and it displays as before")
	end
end)
test.it("compacts while a local store is alive and keeps its ids", function()
	local localStore = types.newStore()
	local value = localStore:object({ n = localStore:numberLiteral(7) })
	local holder = types.registerHolder({ value })
	local beforeHash, beforeDisplay = localStore:hashOf(value), localStore:display(value)
	types.compact()
	local id = holder.ids[1]
	test.equal(localStore:kindOf(id), types.KIND.object, "the local id stays valid")
	test.equal(localStore:hashOf(id), beforeHash, "the local row's structure was rewritten")
	test.equal(localStore:display(id), beforeDisplay, "and it displays as before")
	test.equal(localStore:fieldOf(id, "n"), localStore:numberLiteral(7), "its global child was remapped")
	localStore:drop()
	types.compact()
end)
