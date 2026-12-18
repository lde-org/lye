--[[
	Writing a type graph into a `string.buffer`.

	A class or alias node names its declaration, and the declaration table is written before the
	nodes, so a nominal type that holds itself needs no forward reference. The node list itself is
	post-order: every structural child is written before its parent and a child is a node index.
	Declaration bindings are written after the node list, where every index they name exists.
]]

local ffi = require("ffi")
local buffer = require("string.buffer")
local format = require("lye-types.serial.format")
local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG

local kindOf = store.kindOf
local flagsOf = store.flagsOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf
local textOf = store.textOf
local valueOf = store.valueOf
local aOf = store.aOf
local bOf = store.bOf
local cOf = store.cOf
local dOf = store.dOf
local genericsOf = store.genericsOf
local constraintsOf = store.constraintsOf
local templatePartsOf = store.templatePartsOf
local declOf = store.declOf
local declKindOf = store.declKindOf
local declNameOf = store.declNameOf
local declFileOf = store.declFileOf
local declBodyOf = store.declBodyOf
local declHashOf = store.declHashOf
local nameText = require("lye-types.names").nameText

local CHUNK = 4096
local DOUBLE = format.DOUBLE

---@class lye.types.Writer
---@field buf string.buffer
---@field ptr ffi.ptr<ffi.uint8_t>
---@field left integer
---@field pos integer
---@field declIndex table<integer, integer>

---@param buf string.buffer
---@return lye.types.Writer
local function writerNew(buf)
	buf:reset()
	local pointer, size = buf:reserve(CHUNK)
	return { buf = buf, ptr = ffi.cast("uint8_t*", pointer), left = size, pos = 0, declIndex = {} }
end

---@param writer lye.types.Writer
---@param needed integer
local function writerEnsure(writer, needed)
	if writer.left >= needed then return end
	writer.buf:commit(writer.pos)
	writer.pos = 0
	local pointer, size = writer.buf:reserve(needed > CHUNK and needed or CHUNK)
	writer.ptr = ffi.cast("uint8_t*", pointer)
	writer.left = size
end

---@param writer lye.types.Writer
---@param value integer
local function writeByte(writer, value)
	if writer.left < 1 then writerEnsure(writer, 1) end
	writer.ptr[writer.pos] = value
	writer.pos = writer.pos + 1
	writer.left = writer.left - 1
end

---@param writer lye.types.Writer
---@param value integer
local function writeVar(writer, value)
	local number = value
	if number < 128 then writeByte(writer, number); return end
	writeByte(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then writeByte(writer, number); return end
	writeByte(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then writeByte(writer, number); return end
	writeByte(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then writeByte(writer, number); return end
	writeByte(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then writeByte(writer, number); return end
	while number >= 128 do
		writeByte(writer, number % 128 + 128)
		number = math.floor(number / 128)
	end
	writeByte(writer, number)
end

---@param writer lye.types.Writer
---@param text string
local function writeText(writer, text)
	local length = #text
	writeVar(writer, length)
	if length == 0 then return end
	if writer.left < length then writerEnsure(writer, length) end
	ffi.copy(writer.ptr + writer.pos, text, length)
	writer.pos = writer.pos + length
	writer.left = writer.left - length
end

---@param writer lye.types.Writer
---@param value number
local function writeDouble(writer, value)
	if writer.left < 8 then writerEnsure(writer, 8) end
	DOUBLE[0] = value
	ffi.copy(writer.ptr + writer.pos, DOUBLE --[[@as ffi.ptr<ffi.uint8_t>]], 8)
	writer.pos = writer.pos + 8
	writer.left = writer.left - 8
end

---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
---@param id integer?
local function writeIndex(writer, indexOfId, id)
	if not id or id == 0 then
		writeVar(writer, 0)
	else
		writeVar(writer, indexOfId[id] or 0)
	end
end

---@class lye.types.Collector
---@field st lye.types.Store
---@field order integer[]
---@field indexOfId table<integer, integer>
---@field state table<integer, integer>
---@field declOrder integer[]
---@field declSeen table<integer, boolean>
---@field declIndex table<integer, integer>
---@field pending integer[]
---@field stack integer[]
---@field stackCount integer
---@field pendingCount integer
---@field orderCount integer

--- Every field a section's walk fills. Each walk owns one: reading an alias's body runs the
--- workspace query for it, and that query can encode another section before this walk is done.
---@param st lye.types.Store
---@return lye.types.Collector
local function newCollector(st)
	return {
		st = st,
		order = {},
		indexOfId = {},
		state = {},
		declOrder = {},
		declSeen = {},
		pending = {},
		stack = {},
		stackCount = 0,
		pendingCount = 0,
		orderCount = 0,
		declIndex = {},
	}
end

--- Push the structural children of a row. A class's declaration binding and an alias's body are
--- not children of the node: they are written after the node list.
---@param st lye.types.Store
---@param id integer
---@param stack integer[]
---@param count integer
---@return integer
local function pushChildren(st, id, stack, count)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.alias then
		-- An application's arguments are written before it; the declaration it names is queued
		-- when the node itself is numbered, exactly as a plain reference's is.
		local argCount = store.Methods.aliasArgCount(st, id)
		for index = 1, argCount do
			count = count + 1
			stack[count] = store.Methods.aliasArgAt(st, id, index)
		end
		return count
	elseif typeKind == KIND.class then
		for index = 1, vecCount(st, 1, id) do
			count = count + 1
			stack[count] = vecAt(st, 1, id, index)
		end
	elseif typeKind == KIND.generic then
		local constraint = aOf(st, id)
		if constraint ~= 0 then
			count = count + 1
			stack[count] = constraint
		end
	elseif typeKind == KIND.union or typeKind == KIND.intersection then
		for index = 1, vecCount(st, 1, id) do
			count = count + 1
			stack[count] = vecAt(st, 1, id, index)
		end
	elseif typeKind == KIND.array or typeKind == KIND.length or typeKind == KIND.keyof then
		count = count + 1
		stack[count] = aOf(st, id)
	elseif typeKind == KIND.indexed or typeKind == KIND.operation or typeKind == KIND.mapped then
		count = count + 1
		stack[count] = aOf(st, id)
		count = count + 1
		stack[count] = bOf(st, id)
	elseif typeKind == KIND.conditional then
		count = count + 1
		stack[count] = aOf(st, id)
		count = count + 1
		stack[count] = bOf(st, id)
		count = count + 1
		stack[count] = cOf(st, id)
		count = count + 1
		stack[count] = dOf(st, id)
	elseif typeKind == KIND.object then
		for index = 1, fieldCount(st, id) do
			count = count + 1
			stack[count] = fieldTypeAt(st, id, index)
		end
		local signature = indexOf(st, id)
		if signature then
			if signature.keyType and signature.keyType ~= 0 then
				count = count + 1
				stack[count] = signature.keyType
			end
			count = count + 1
			stack[count] = signature.type
		end
	elseif typeKind == KIND.fn then
		for index = 1, vecCount(st, 1, id) do
			count = count + 1
			stack[count] = vecAt(st, 1, id, index)
		end
		for index = 1, vecCount(st, 2, id) do
			count = count + 1
			stack[count] = vecAt(st, 2, id, index)
		end
		for index = 1, vecCount(st, 3, id) do
			count = count + 1
			stack[count] = vecAt(st, 3, id, index)
		end
		local variadic = dOf(st, id)
		if variadic ~= 0 then
			count = count + 1
			stack[count] = variadic
		end
		local constraints = constraintsOf(st, id)
		if constraints then
			for _, constraint in pairs(constraints) do
				if constraint ~= 0 then
					count = count + 1
					stack[count] = constraint
				end
			end
		end
		local predicates = store.predicatesOf(st, id)
		if predicates then
			for index = 1, #predicates do
				count = count + 1
				stack[count] = predicates[index].type
			end
		end
	elseif typeKind == KIND.template then
		local parts = templatePartsOf(st, id)
		for index = 1, #parts do
			local part = parts[index]
			if type(part) == "number" then
				count = count + 1
				stack[count] = part
			end
		end
	end
	return count
end

--- Push the types a declaration's binding names.
---@param st lye.types.Store
---@param decl integer
---@param stack integer[]
---@param count integer
---@return integer
local function pushBinding(st, decl, stack, count)
	local typeKind = declKindOf(st, decl)
	if typeKind == KIND.alias then
		local body = declBodyOf(st, decl)
		if body ~= 0 then
			count = count + 1
			stack[count] = body
		end
		return count
	end
	local def = store.declDefOf(st, decl)
	if not def then return count end
	for index = 1, #def.types do
		count = count + 1
		stack[count] = store.defTypeAt(def, index)
	end
	for index = 1, #def.parentIds do
		count = count + 1
		stack[count] = def.parentIds[index]
	end
	if def.index then
		if def.index.keyType and def.index.keyType ~= 0 then
			count = count + 1
			stack[count] = def.index.keyType
		end
		count = count + 1
		stack[count] = def.index.type
	end
	return count
end

---@param collector lye.types.Collector
---@param decl integer
local function enqueueDecl(collector, decl)
	if collector.declSeen[decl] then return end
	collector.declSeen[decl] = true
	collector.declOrder[#collector.declOrder + 1] = decl
	collector.pendingCount = collector.pendingCount + 1
	collector.pending[collector.pendingCount] = decl
end

---@param collector lye.types.Collector
---@param id integer
local function numberId(collector, id)
	if not id or id == 0 then return end
	if collector.indexOfId[id] then return end
	collector.stackCount = collector.stackCount + 1
	collector.stack[collector.stackCount] = id
	while collector.stackCount > 0 do
		local current = collector.stack[collector.stackCount] --[[@as integer]]
		collector.stack[collector.stackCount] = nil
		collector.stackCount = collector.stackCount - 1
		if current < 0 then
			local real = -current
			if not collector.indexOfId[real] then
				collector.orderCount = collector.orderCount + 1
				collector.indexOfId[real] = collector.orderCount
				collector.order[collector.orderCount] = real
				local realKind = kindOf(collector.st, real)
				if realKind == KIND.class or (realKind == KIND.alias
					and store.Methods.aliasArgCount(collector.st, real) > 0) then
					enqueueDecl(collector, declOf(collector.st, real))
				end
			end
		elseif current ~= 0 and not collector.indexOfId[current] then
			local typeKind = kindOf(collector.st, current)
			if typeKind == KIND.alias and store.Methods.aliasArgCount(collector.st, current) == 0 then
				collector.orderCount = collector.orderCount + 1
				collector.indexOfId[current] = collector.orderCount
				collector.order[collector.orderCount] = current
				enqueueDecl(collector, declOf(collector.st, current))
			else
				if collector.state[current] == 1 then error("lye-types: cyclic type graph") end
				collector.state[current] = 1
				collector.stackCount = collector.stackCount + 1
				collector.stack[collector.stackCount] = -current
				collector.stackCount = pushChildren(collector.st, current, collector.stack, collector.stackCount)
			end
		end
	end
end

---@param st lye.types.Store
---@param left integer
---@param right integer
---@return boolean
local function compareDecl(st, left, right)
	local leftHash = declHashOf(st, left)
	local rightHash = declHashOf(st, right)
	if leftHash ~= rightHash then return leftHash < rightHash end
	local leftName = nameText(declNameOf(st, left))
	local rightName = nameText(declNameOf(st, right))
	if leftName ~= rightName then return leftName < rightName end
	local leftFileId = declFileOf(st, left)
	local rightFileId = declFileOf(st, right)
	local leftFile = leftFileId ~= 0 and nameText(leftFileId) or ""
	local rightFile = rightFileId ~= 0 and nameText(rightFileId) or ""
	if leftFile ~= rightFile then return leftFile < rightFile end
	return left < right
end

---@param collector lye.types.Collector
---@param roots integer[]
---@param rootCount integer
---@return integer
local function collect(collector, roots, rootCount)
	local st = collector.st
	for index = 1, rootCount do numberId(collector, roots[index] --[[@as integer]]) end
	while collector.pendingCount > 0 do
		local decl = collector.pending[collector.pendingCount] --[[@as integer]]
		collector.pending[collector.pendingCount] = nil
		collector.pendingCount = collector.pendingCount - 1
		collector.stackCount = pushBinding(st, decl, collector.stack, collector.stackCount)
		if collector.stackCount > 0 then
			local top = collector.stack[collector.stackCount] --[[@as integer]]
			collector.stack[collector.stackCount] = nil
			collector.stackCount = collector.stackCount - 1
			if top < 0 then
				local real = -top
				if not collector.indexOfId[real] then
					collector.orderCount = collector.orderCount + 1
					collector.indexOfId[real] = collector.orderCount
					collector.order[collector.orderCount] = real
					enqueueDecl(collector, declOf(st, real))
				end
			else
				numberId(collector, top)
			end
		end
	end
	table.sort(collector.declOrder, function(left, right) return compareDecl(st, left, right) end)
	local declIndex = {}
	for index = 1, #collector.declOrder do declIndex[collector.declOrder[index]] = index end
	collector.declIndex = declIndex
	return collector.orderCount
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writePrimitive(st, id, writer, indexOfId)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.numberLiteral then
		writeText(writer, textOf(st, id) or tostring(valueOf(st, id)))
		writeDouble(writer, valueOf(st, id))
	elseif typeKind == KIND.stringLiteral or typeKind == KIND.extern or typeKind == KIND.infer then
		writeText(writer, textOf(st, id) or "")
	end
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeGeneric(st, id, writer, indexOfId)
	writeIndex(writer, indexOfId, aOf(st, id))
	writeText(writer, textOf(st, id) or "")
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeAlias(st, id, writer, indexOfId)
	writeVar(writer, writer.declIndex[declOf(st, id)] or 0)
	local argCount = store.Methods.aliasArgCount(st, id)
	writeVar(writer, argCount)
	for index = 1, argCount do
		writeText(writer, nameText(store.Methods.aliasNameAt(st, id, index)))
	end
	for index = 1, argCount do
		writeIndex(writer, indexOfId, store.Methods.aliasArgAt(st, id, index))
	end
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeClass(st, id, writer, indexOfId)
	writeVar(writer, writer.declIndex[declOf(st, id)] or 0)
	writeVar(writer, vecCount(st, 1, id))
	for index = 1, vecCount(st, 1, id) do writeIndex(writer, indexOfId, vecAt(st, 1, id, index)) end
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeObject(st, id, writer, indexOfId)
	local count = fieldCount(st, id)
	writeVar(writer, count)
	for index = 1, count do
		writeText(writer, fieldNameAt(st, id, index))
		writeIndex(writer, indexOfId, fieldTypeAt(st, id, index))
	end
	local signature = indexOf(st, id)
	writeText(writer, signature and signature.key or "")
	writeIndex(writer, indexOfId, signature and signature.keyType or 0)
	writeIndex(writer, indexOfId, signature and signature.type or 0)
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeFn(st, id, writer, indexOfId)
	local params = vecCount(st, 1, id)
	writeVar(writer, params)
	for index = 1, params do writeIndex(writer, indexOfId, vecAt(st, 1, id, index)) end
	local values = vecCount(st, 2, id)
	writeVar(writer, values)
	for index = 1, values do writeIndex(writer, indexOfId, vecAt(st, 2, id, index)) end
	local overloads = vecCount(st, 3, id)
	writeVar(writer, overloads)
	for index = 1, overloads do writeIndex(writer, indexOfId, vecAt(st, 3, id, index)) end
	writeIndex(writer, indexOfId, dOf(st, id))
	local predicates = store.predicatesOf(st, id)
	writeVar(writer, predicates and #predicates or 0)
	if predicates then
		for index = 1, #predicates do
			local predicate = predicates[index]
			writeVar(writer, predicate.index)
			writeIndex(writer, indexOfId, predicate.type)
			writeByte(writer, predicate.negated and 1 or 0)
			writeByte(writer, predicate.asserts and 1 or 0)
		end
	end
	local generics = genericsOf(st, id)
	local constraints = constraintsOf(st, id)
	local names = {}
	if generics then
		for name in pairs(generics) do names[#names + 1] = name end
	end
	table.sort(names)
	writeVar(writer, #names)
	local consts = store.constsOf(st, id)
	for index = 1, #names do
		writeText(writer, names[index])
		writeIndex(writer, indexOfId, constraints and constraints[names[index]] or 0)
		writeByte(writer, consts and consts[names[index]] and 1 or 0)
	end
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeTemplate(st, id, writer, indexOfId)
	local parts = templatePartsOf(st, id)
	writeVar(writer, #parts)
	for index = 1, #parts do
		local part = parts[index]
		if type(part) == "number" then
			writeByte(writer, 1)
			writeIndex(writer, indexOfId, part)
		else
			writeByte(writer, 0)
			writeText(writer, part)
		end
	end
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeList(st, id, writer, indexOfId)
	local count = vecCount(st, 1, id)
	writeVar(writer, count)
	for index = 1, count do writeIndex(writer, indexOfId, vecAt(st, 1, id, index)) end
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeConditional(st, id, writer, indexOfId)
	writeIndex(writer, indexOfId, aOf(st, id))
	writeIndex(writer, indexOfId, bOf(st, id))
	writeIndex(writer, indexOfId, cOf(st, id))
	writeIndex(writer, indexOfId, dOf(st, id))
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeSingle(st, id, writer, indexOfId)
	writeIndex(writer, indexOfId, aOf(st, id))
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writePair(st, id, writer, indexOfId)
	writeIndex(writer, indexOfId, aOf(st, id))
	writeIndex(writer, indexOfId, bOf(st, id))
end

---@param st lye.types.Store
---@param id integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeOperation(st, id, writer, indexOfId)
	writeText(writer, textOf(st, id) or "")
	writeIndex(writer, indexOfId, aOf(st, id))
	writeIndex(writer, indexOfId, bOf(st, id))
end

---@type table<integer, fun(st: lye.types.Store, id: integer, writer: lye.types.Writer, indexOfId: table<integer, integer>): nil>
local WRITERS = {}
for _, primitiveKind in ipairs({
	KIND["nil"], KIND.boolean, KIND.number, KIND.integer, KIND.string, KIND.any, KIND.unknown,
	KIND.never, KIND.error, KIND.void, KIND.table, KIND.thread, KIND.userdata,
	KIND.lightuserdata, KIND.cdata, KIND.bool, KIND.booleanLiteral, KIND.stringLiteral,
	KIND.extern, KIND.infer, KIND.alias,
}) do
	WRITERS[primitiveKind] = writePrimitive
end
WRITERS[KIND.numberLiteral] = writePrimitive
WRITERS[KIND.generic] = writeGeneric
WRITERS[KIND.alias] = writeAlias
WRITERS[KIND.class] = writeClass
WRITERS[KIND.object] = writeObject
WRITERS[KIND.fn] = writeFn
WRITERS[KIND.template] = writeTemplate
WRITERS[KIND.union] = writeList
WRITERS[KIND.intersection] = writeList
WRITERS[KIND.conditional] = writeConditional
WRITERS[KIND.array] = writeSingle
WRITERS[KIND.length] = writeSingle
WRITERS[KIND.keyof] = writeSingle
WRITERS[KIND.indexed] = writePair
WRITERS[KIND.mapped] = writeOperation
WRITERS[KIND.operation] = writeOperation

---@param st lye.types.Store
---@param decl integer
---@param writer lye.types.Writer
---@param indexOfId table<integer, integer>
local function writeBinding(st, decl, writer, indexOfId)
	local typeKind = declKindOf(st, decl)
	if typeKind == KIND.alias then
		local body = declBodyOf(st, decl)
		writeByte(writer, body ~= 0 and 1 or 0)
		if body ~= 0 then writeIndex(writer, indexOfId, body) end
		return
	end
	local def = store.declDefOf(st, decl)
	-- An unresolved field slot names no type. Such a binding is not written at all: a zero in
	-- its place would decode as a type id, and installing it would overwrite the definition the
	-- declaration's own entry or the prelude provides with one whose fields point at nothing.
	local fields = nil
	if def then
		fields = {}
		for index = 1, #def.names do
			local field = store.defTypeAt(def, index)
			if field == 0 then fields = false; break end
			fields[index] = field
		end
	end
	if not def or fields == false then writeByte(writer, 0); return end
	---@cast fields integer[]
	writeByte(writer, 1)
	writeVar(writer, #def.names)
	for index = 1, #def.names do
		writeText(writer, def.names[index] or "")
		writeIndex(writer, indexOfId, fields[index])
	end
	writeVar(writer, #def.parentIds)
	for index = 1, #def.parentIds do writeIndex(writer, indexOfId, def.parentIds[index]) end
	writeText(writer, def.index and def.index.key or "")
	writeIndex(writer, indexOfId, def.index and def.index.keyType or 0)
	writeIndex(writer, indexOfId, def.index and def.index.type or 0)
	writeByte(writer, def.index and def.index.total and 1 or 0)
	local params = store.declParamsOf(st, decl)
	writeVar(writer, params and #params or 0)
	if params then
		for index = 1, #params do writeText(writer, nameText(params[index])) end
	end
	local meta = def.meta
	local metaCount = 0
	if meta then for _ in pairs(meta) do metaCount = metaCount + 1 end end
	writeVar(writer, metaCount)
	if meta then
		-- A map has no order, but the prelude bytes must be the same on every generation: write
		-- the field metadata in name order instead of the hash order `pairs` happens to give.
		local metaNames = {}
		for name in pairs(meta) do metaNames[#metaNames + 1] = name end
		table.sort(metaNames)
		for index = 1, #metaNames do
			local name = metaNames[index]
			local entry = meta[name] --[[@as lye.types.FieldMeta]]
			writeText(writer, name)
			writeText(writer, entry.visibility or "")
			writeByte(writer, entry.const and 1 or 0)
			writeByte(writer, entry.deprecated and 1 or 0)
			writeByte(writer, entry.optional and 1 or 0)
		end
	end
end

local INSTANCE_PREFIX = "@lye-sig-workspace:"

--- A workspace's declarations are encoded under the instance-free namespace, so a packed cache
--- written by one workspace instance is found by any other instance of the same root. The reader
--- appends its own instance suffix again.
---@param text string
---@return string
local function persistedDeclFile(text)
	if text:sub(1, #INSTANCE_PREFIX) ~= INSTANCE_PREFIX then return text end
	local base, digits, rest = text:match("^(.*)#(%d+)$")
	if not base then base, digits, rest = text:match("^(.*)#(%d+)(:.*)$") end
	if not base then return text end
	return base .. (rest or "")
end

---@param st lye.types.Store
---@param roots integer[]
---@param rootCount integer
---@return string
local function buildSection(st, roots, rootCount)
	local collector = newCollector(st)
	local count = collect(collector, roots, rootCount)
	local buf = buffer.new()
	local writer = writerNew(buf)
	writer.declIndex = collector.declIndex
	local declOrder = collector.declOrder
	writeVar(writer, #declOrder)
	for index = 1, #declOrder do
		local decl = declOrder[index]
		writeByte(writer, declKindOf(st, decl))
		local file = declFileOf(st, decl)
		writeText(writer, file ~= 0 and persistedDeclFile(nameText(file)) or "")
		writeText(writer, nameText(declNameOf(st, decl)) or "")
	end
	local indexOfId = collector.indexOfId
	writeVar(writer, rootCount)
	for index = 1, rootCount do writeVar(writer, indexOfId[roots[index]] or 0) end
	writeVar(writer, count)
	for index = 1, count do
		local current = collector.order[index] --[[@as integer]]
		local typeKind = kindOf(st, current)
		local flags = flagsOf(st, current)
		if bit.band(flags, FLAG.CAPPED) ~= 0 then flags = flags - FLAG.CAPPED end
		writeByte(writer, typeKind)
		writeVar(writer, flags)
		WRITERS[typeKind] --[[@as fun(st: lye.types.Store, id: integer, writer: lye.types.Writer, indexOfId: table<integer, integer>)]](st, current, writer, indexOfId)
	end
	for index = 1, #declOrder do
		writeBinding(st, declOrder[index], writer, indexOfId)
	end
	writer.buf:commit(writer.pos)
	return format.MAGIC .. buf:tostring()
end

---@param st lye.types.Store
---@param id integer
---@return string
local function encode(st, id)
	return buildSection(st, { id }, 1)
end

---@param st lye.types.Store
---@param buf string.buffer
---@param ids integer[]
---@param count integer
local function encodeRoots(st, buf, ids, count)
	buf:put(buildSection(st, ids, count))
end

return {
	encode = encode,
	encodeRoots = encodeRoots,
}
