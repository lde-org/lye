--[[
	The structural child columns of every AST node kind. A subtree is the id range between the
	first structural child and the node; the lowering pre-pass reads these tables instead of
	asking the tree one kind at a time.
]]

local ast = require("lye-parser.ast")

local K = ast.KIND
local C = ast.COLUMN

local shape = {}

--- Node-valued columns, in the order a reader wants them. A kind absent here has none.
---@type table<integer, integer[]>
shape.SINGLE = {
	[K.prefix] = { C.b },
	[K.call] = { C.a },
	[K.index] = { C.a, C.c },
	[K.unary] = { C.b },
	[K.binary] = { C.b, C.c },
	[K.ternary] = { C.a, C.b, C.c },
	[K["function"]] = { C.a },
	[K["if"]] = { C.a },
	[K["while"]] = { C.a },
	[K["repeat"]] = { C.a },
	[K.forLoop] = { C.a, C.b, C.c },
	[K.assignment] = { C.a, C.b },
}

--- Node-list columns.
---@type table<integer, integer[]>
shape.SLICES = {
	[K.chunk] = { C.child },
	[K.localName] = { C.child },
	[K.const] = { C.child },
	[K.returnStmt] = { C.child },
	[K.call] = { C.d },
	[K["function"]] = { C.c },
	[K["if"]] = { C.b, C.e },
	[K["while"]] = { C.b },
	[K["repeat"]] = { C.b },
	[K.forLoop] = { C.d, C.e },
	[K.doBlock] = { C.a },
	[K.assignment] = { C.c, C.d, C.e },
}


---@param first integer[]
---@param tree lye.Tree
---@param slice integer
---@param minimum integer
---@return integer
local function sliceMin(first, tree, slice, minimum)
	local ids, heads, lengths = tree.ids, tree.sliceHeads, tree.sliceLengths
	local base = assert(heads[slice])
	local length = assert(lengths[slice])
	if length >= 1 then
		local value = assert(first[assert(ids[base])])
		if value < minimum then minimum = value end
	end
	if length >= 2 then
		local value = assert(first[assert(ids[base + 1])])
		if value < minimum then minimum = value end
	end
	for at = 2, length - 1 do
		local value = assert(first[assert(ids[base + at])])
		if value < minimum then minimum = value end
	end
	return minimum
end

--- The first node id of a subtree, computed from the static child tables. `first` is indexed
--- by absolute node id and must already hold the children's values.
---@param tree lye.Tree
---@param id integer
---@param kind integer
---@param first integer[]
---@return integer
function shape.firstOf(tree, id, kind, first)
	local minimum = id
	local singletons = shape.SINGLE[kind]
	if singletons then
		local child = tree:slot(id, assert(singletons[1]))
		if child ~= 0 then
			local value = assert(first[child])
			if value < minimum then minimum = value end
		end
		local column = singletons[2]
		if column ~= nil then
			child = tree:slot(id, column)
			if child ~= 0 then
				local value = assert(first[child])
				if value < minimum then minimum = value end
			end
		end
		column = singletons[3]
		if column ~= nil then
			child = tree:slot(id, column)
			if child ~= 0 then
				local value = assert(first[child])
				if value < minimum then minimum = value end
			end
		end
	end
	local slices = shape.SLICES[kind]
	if slices then
		local slice = tree:slot(id, assert(slices[1]))
		minimum = sliceMin(first, tree, slice, minimum)
		local column = slices[2]
		if column ~= nil then
			slice = tree:slot(id, column)
			if slice ~= 0 then minimum = sliceMin(first, tree, slice, minimum) end
		end
		column = slices[3]
		if column ~= nil then
			slice = tree:slot(id, column)
			if slice ~= 0 then minimum = sliceMin(first, tree, slice, minimum) end
		end
		for index = 4, #slices do
			minimum = sliceMin(first, tree, tree:slot(id, slices[index]), minimum)
		end
	end
	if kind == K.table then
		local fields = tree:slot(id, C.a)
		local length = tree:sliceLength(fields)
		if length >= 1 then
			local record = tree.fields[tree:sliceAt(fields, 1)]
			if record.key ~= 0 then local v = assert(first[record.key]); if v < minimum then minimum = v end end
			if record.value ~= 0 then local v = assert(first[record.value]); if v < minimum then minimum = v end end
		end
		if length >= 2 then
			local record = tree.fields[tree:sliceAt(fields, 2)]
			if record.key ~= 0 then local v = assert(first[record.key]); if v < minimum then minimum = v end end
			if record.value ~= 0 then local v = assert(first[record.value]); if v < minimum then minimum = v end end
		end
		for index = 3, length do
			local record = tree.fields[tree:sliceAt(fields, index)]
			if record.key ~= 0 then local v = assert(first[record.key]); if v < minimum then minimum = v end end
			if record.value ~= 0 then local v = assert(first[record.value]); if v < minimum then minimum = v end end
		end
		local maps = tree:slot(id, C.b)
		length = tree:sliceLength(maps)
		if length >= 1 then
			local record = tree.mapEntries[tree:sliceAt(maps, 1)]
			if record.value ~= 0 then local v = assert(first[record.value]); if v < minimum then minimum = v end end
		end
		if length >= 2 then
			local record = tree.mapEntries[tree:sliceAt(maps, 2)]
			if record.value ~= 0 then local v = assert(first[record.value]); if v < minimum then minimum = v end end
		end
		for index = 3, length do
			local record = tree.mapEntries[tree:sliceAt(maps, index)]
			if record.value ~= 0 then local v = assert(first[record.value]); if v < minimum then minimum = v end end
		end
	elseif kind == K["if"] then
		local records = tree:slot(id, C.d)
		local count = tree:sliceLength(records)
		for index = 1, count do
			local record = tree.elseIfs[tree:sliceAt(records, index)]
			if record.condition ~= 0 then
				local v = assert(first[record.condition])
				if v < minimum then minimum = v end
			end
			local body = record.body
			local length = tree:sliceLength(body)
			for at = 1, length do
				local value = assert(first[tree:sliceAt(body, at)])
				if value < minimum then minimum = value end
			end
		end
	end
	return minimum
end

shape.C = C

return shape
