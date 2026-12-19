--[[
	Reading a type graph from a `string.buffer`.

	The declaration table comes before the node list, so a class or alias node can name a
	declaration whose binding is written later, after every node exists. Nodes are post-order:
	every structural child has a lower index than its parent, so the reader builds each type
	immediately with no node table and no recursion.
]]

local bit = require("bit")
local ffi = require("ffi")
local buffer = require("string.buffer")
local format = require("lye-types.serial.format")
local kind = require("lye-types.kind")
local names = require("lye-types.names")
local store = require("lye-types.store")

local KIND = kind.KIND
local NAME = kind.NAME
local FLAG = kind.FLAG

local DOUBLE = format.DOUBLE
local MAGIC = format.MAGIC
local scratchBuffer = buffer.new()
local nameId = names.nameId

---@class lye.types.Reader
---@field ptr ffi.ptr<ffi.uint8_t>
---@field len integer
---@field pos integer

---@class lye.types.DecodedDecl
---@field kind integer
---@field name string
---@field file string
---@field id integer
---@field row integer?

---@param bytes string
---@return lye.types.Reader
local function readerNew(bytes)
	if bytes:sub(1, #MAGIC) ~= MAGIC then error("lye-types: not a type entry") end
	scratchBuffer:set(bytes)
	local pointer, length = scratchBuffer:ref()
	return { ptr = ffi.cast("const uint8_t*", pointer), len = length, pos = #MAGIC }
end

---@param reader lye.types.Reader
---@param needed integer
local function readerEnsure(reader, needed)
	if reader.pos + needed > reader.len then error("lye-types: truncated type bytes") end
end

---@param reader lye.types.Reader
---@return integer
local function readByte(reader)
	readerEnsure(reader, 1)
	local value = reader.ptr[reader.pos]
	reader.pos = reader.pos + 1
	return value
end

---@param reader lye.types.Reader
---@return integer
local function readVar(reader)
	local byte = readByte(reader)
	local result = bit.band(byte, 127)
	if byte < 128 then return result end
	local shift = 7
	byte = readByte(reader)
	result = result + bit.lshift(bit.band(byte, 127), shift)
	if byte < 128 then return result end
	shift = 14
	byte = readByte(reader)
	result = result + bit.lshift(bit.band(byte, 127), shift)
	if byte < 128 then return result end
	shift = 21
	byte = readByte(reader)
	result = result + bit.lshift(bit.band(byte, 127), shift)
	if byte < 128 then return result end
	shift = 28
	byte = readByte(reader)
	result = result + bit.lshift(bit.band(byte, 127), shift)
	if byte < 128 then return result end
	shift = 35
	while true do
		byte = readByte(reader)
		result = result + bit.lshift(bit.band(byte, 127), shift)
		if byte < 128 then return result end
		shift = shift + 7
	end
end

---@param reader lye.types.Reader
---@return string
local function readText(reader)
	local length = readVar(reader)
	if length == 0 then return "" end
	readerEnsure(reader, length)
	local text = ffi.string(reader.ptr + reader.pos, length)
	reader.pos = reader.pos + length
	return text
end

---@param reader lye.types.Reader
---@return number
local function readDouble(reader)
	readerEnsure(reader, 8)
	ffi.copy(DOUBLE --[[@as ffi.ptr<ffi.uint8_t>]], reader.ptr + reader.pos, 8)
	reader.pos = reader.pos + 8
	return DOUBLE[0]
end

---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@return integer
local function readIndex(reader, ids)
	local index = readVar(reader)
	if index == 0 then return 0 end
	return ids[index]
end

--- The declarations of the entry being decoded, in the header's order.
---@type lye.types.DecodedDecl[]
local decodedDecls = {}

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readPrimitive(st, reader, ids, flags, typeKind)
	if typeKind == KIND.unknown then
		if flags == 0 then return st:unknownType() end
		return store.scalarFlags(st, KIND.unknown, flags)
	end
	if typeKind == KIND.booleanLiteral then
		return st:booleanLiteral(bit.band(flags, FLAG.VALUE_TRUE) ~= 0)
	end
	if typeKind == KIND.numberLiteral then
		local text = readText(reader)
		local value = readDouble(reader)
		return st:numberLiteral(value, text)
	end
	if typeKind == KIND.stringLiteral then return st:stringLiteral(readText(reader)) end
	if typeKind == KIND.extern then return st:extern(readText(reader)) end
	if typeKind == KIND.infer then return st:infer(readText(reader)) end
	-- Flags on a primitive are part of its meaning (`implicit` any, optional `string?`, ...).
	-- Dropping them made a packed callback parameter an explicit any and a packed optional type
	-- a different row from the live one.
	if flags ~= 0 then return store.scalarFlags(st, typeKind, flags) end
	return st:primitive(NAME[typeKind] --[[@as string]])
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readGeneric(st, reader, ids, flags, typeKind)
	local constraint = readIndex(reader, ids)
	local name = readText(reader)
	return st:genericParam(name, constraint ~= 0 and constraint or nil, bit.band(flags, FLAG.VARIADIC) ~= 0)
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readAlias(st, reader, ids, flags, typeKind)
	local index = readVar(reader)
	local decl = decodedDecls[index]
	if not decl then error("lye-types: missing declaration") end
	local opaque = bit.band(flags, FLAG.OPAQUE) ~= 0
	local base = st:alias(decl.name, decl.file ~= "" and decl.file or nil, opaque)
	decl.row = base
	local argCount = readVar(reader)
	if argCount == 0 then return base end
	local names, args = {}, {}
	for position = 1, argCount do names[position] = readText(reader) end
	for position = 1, argCount do args[position] = readIndex(reader, ids) end
	return st:aliasApply(base, names, args)
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readClass(st, reader, ids, flags, typeKind)
	local index = readVar(reader)
	local decl = decodedDecls[index]
	if not decl then error("lye-types: missing declaration") end
	local argCount = readVar(reader)
	local args = {}
	for position = 1, argCount do args[position] = readIndex(reader, ids) end
	local id = st:classType(decl.name, args, nil, nil, decl.file ~= "" and decl.file or nil, nil,
		bit.band(flags, FLAG.INTERFACE) ~= 0)
	decl.row = id
	return id
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readObject(st, reader, ids, flags, typeKind)
	local count = readVar(reader)
	local fields = {}
	for _ = 1, count do
		local name = readText(reader)
		fields[name] = readIndex(reader, ids)
	end
	local key = readText(reader)
	local keyType = readIndex(reader, ids)
	local valueType = readIndex(reader, ids)
	local signature
	if key ~= "" or valueType ~= 0 then
		signature = {
			key = key, keyType = keyType ~= 0 and keyType or nil, type = valueType,
			total = bit.band(flags, FLAG.TOTAL) ~= 0 or nil,
		}
	end
	return st:object(fields, signature, bit.band(flags, FLAG.INFERRED))
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readFn(st, reader, ids, flags, typeKind)
	local params = {}
	for index = 1, readVar(reader) do params[index] = readIndex(reader, ids) end
	local values = {}
	for index = 1, readVar(reader) do values[index] = readIndex(reader, ids) end
	local overloads = {}
	for index = 1, readVar(reader) do overloads[index] = readIndex(reader, ids) end
	local variadic = readIndex(reader, ids)
	local predicates
	local predicateCount = readVar(reader)
	if predicateCount > 0 then
		predicates = {}
		for index = 1, predicateCount do
			predicates[index] = {
				index = readVar(reader),
				type = readIndex(reader, ids),
				negated = readByte(reader) ~= 0,
				asserts = readByte(reader) ~= 0,
			}
		end
	end
	local generics, constraints, consts
	local genericCount = readVar(reader)
	if genericCount > 0 then
		generics, constraints, consts = {}, {}, {}
		for _ = 1, genericCount do
			local name = readText(reader)
			generics[name] = true
			constraints[name] = readIndex(reader, ids)
			if readByte(reader) ~= 0 then consts[name] = true end
		end
	end
	local options = store.fnFlagOptions(flags)
	options.predicates = predicates
	options.variadic = variadic ~= 0 and variadic or nil
	options.generics = generics
	options.constraints = constraints
	options.consts = consts
	options.overloads = #overloads > 0 and overloads or nil
	return st:fn(params, values, options)
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readTemplate(st, reader, ids, flags, typeKind)
	local parts = {}
	local count = readVar(reader)
	for index = 1, count do
		if readByte(reader) == 1 then
			parts[index] = readIndex(reader, ids)
		else
			parts[index] = readText(reader)
		end
	end
	return st:template(parts)
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readList(st, reader, ids, flags, typeKind)
	local count = readVar(reader)
	local members = {}
	for index = 1, count do members[index] = readIndex(reader, ids) end
	-- The constructors place members in the canonical order, so a decoded row is the row a
	-- fresh computation of the same set interns.
	local built = typeKind == KIND.union and st:union(members) or st:intersection(members)
	if flags == 0 then return built end
	-- The constructor may have absorbed members (`number|integer` -> number), so its row is not
	-- a list of `count` ids. Only a row that still is one carries the written flags.
	if st:kindOf(built) ~= typeKind or st:vecCount(1, built) ~= count then return built end
	local words = { count }
	for index = 1, count do words[index + 1] = st:vecAt(1, built, index) end
	return store.intern(st, typeKind, flags, words, count + 1)
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readConditional(st, reader, ids, flags, typeKind)
	local check = readIndex(reader, ids)
	local extends = readIndex(reader, ids)
	local thenType = readIndex(reader, ids)
	local elseType = readIndex(reader, ids)
	return st:conditional(check, extends, thenType, elseType)
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readSingle(st, reader, ids, flags, typeKind)
	local element = readIndex(reader, ids)
	if typeKind == KIND.array then return st:array(element) end
	if typeKind == KIND.length then return st:length(element) end
	return st:keyof(element)
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readIndexed(st, reader, ids, flags, typeKind)
	return st:indexedAccess(readIndex(reader, ids), readIndex(reader, ids))
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param flags integer
---@param typeKind integer
---@return integer
local function readTextPair(st, reader, ids, flags, typeKind)
	local text = readText(reader)
	local first = readIndex(reader, ids)
	local second = readIndex(reader, ids)
	if typeKind == KIND.mapped then return st:mapped(text, first, second) end
	return st:operation(text, first, second)
end

---@type table<integer, fun(st: lye.types.Store, reader: lye.types.Reader, ids: ffi.array<ffi.uint32_t>, flags: integer, typeKind: integer): integer>
local READERS = {}
for _, primitiveKind in ipairs({
	KIND["nil"], KIND.boolean, KIND.number, KIND.integer, KIND.string, KIND.any, KIND.unknown,
	KIND.never, KIND.error, KIND.void, KIND.table, KIND.thread, KIND.userdata,
	KIND.lightuserdata, KIND.cdata, KIND.bool, KIND.booleanLiteral, KIND.numberLiteral,
	KIND.stringLiteral, KIND.extern, KIND.infer,
}) do
	READERS[primitiveKind] = readPrimitive
end
READERS[KIND.generic] = readGeneric
READERS[KIND.alias] = readAlias
READERS[KIND.class] = readClass
READERS[KIND.object] = readObject
READERS[KIND.fn] = readFn
READERS[KIND.template] = readTemplate
READERS[KIND.union] = readList
READERS[KIND.intersection] = readList
READERS[KIND.conditional] = readConditional
READERS[KIND.array] = readSingle
READERS[KIND.length] = readSingle
READERS[KIND.keyof] = readSingle
READERS[KIND.indexed] = readIndexed
READERS[KIND.mapped] = readTextPair
READERS[KIND.operation] = readTextPair

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param ids ffi.array<ffi.uint32_t>
---@param decl lye.types.DecodedDecl
local function readBinding(st, reader, ids, decl)
	local hasBinding = readByte(reader)
	if decl.kind == KIND.alias then
		if hasBinding ~= 0 then
			local body = readIndex(reader, ids)
			-- An alias a workspace owns answers its body through that workspace's query; the
			-- decoded body is what the entry's own alias answer primes, never a store binding.
			if body ~= 0 and decl.row and not store.declIsOwned(st, decl.id) then
				st:defineAlias(decl.row, body)
			end
		end
		return
	end
	if hasBinding == 0 then return end
	local fieldCount = readVar(reader)
	local fields = {}
	local incomplete = false
	for _ = 1, fieldCount do
		local name = readText(reader)
		local field = readIndex(reader, ids)
		-- A zero slot names no row. A section written before incomplete bindings were left out
		-- can still carry one; skip that definition rather than install a zero field id, and
		-- keep the definition the declaration's own entry or the prelude installed.
		if field == 0 then incomplete = true end
		fields[name] = field
	end
	local parentCount = readVar(reader)
	local parents = {}
	for index = 1, parentCount do parents[index] = readIndex(reader, ids) end
	local key = readText(reader)
	local keyType = readIndex(reader, ids)
	local valueType = readIndex(reader, ids)
	local total = readByte(reader) ~= 0
	local signature
	if key ~= "" or valueType ~= 0 then
		signature = { key = key, keyType = keyType ~= 0 and keyType or nil, type = valueType, total = total or nil }
	end
	local paramCount = readVar(reader)
	local params
	if paramCount > 0 then
		params = {}
		for index = 1, paramCount do params[index] = readText(reader) end
	end
	local metaCount = readVar(reader)
	local meta
	if metaCount > 0 then
		meta = {}
		for _ = 1, metaCount do
			local name = readText(reader)
			local visibility = readText(reader)
			local const = readByte(reader) ~= 0
			local deprecated = readByte(reader) ~= 0
			local optional = readByte(reader) ~= 0
			meta[name] = {
				visibility = visibility ~= "" and visibility or nil,
				const = const or nil,
				deprecated = deprecated or nil,
				optional = optional or nil,
			}
		end
	end
	-- The definition is the one the writer read for this class from its declaration set, so a
	-- decoded class answers its fields before any query runs and a generic instantiation decoded
	-- from another entry finds the same fields a session that resolved it from source does. The
	-- content hash validation is what makes this definition current; an incomplete binding is a
	-- miss and is left to the workspace.
	if decl.row and not incomplete then
		st:defineClass(decl.row, fields, parents, signature, params, meta)
	end
end

---@param ptr ffi.ptr<ffi.uint8_t>
---@param len integer
---@return lye.types.Reader
local function readerNewPtr(ptr, len)
	if len < #MAGIC or ffi.string(ptr, #MAGIC) ~= MAGIC then error("lye-types: not a type entry") end
	return { ptr = ffi.cast("const uint8_t*", ptr), len = len, pos = #MAGIC }
end

--- Restore the instance suffix a packed declaration name lost when it was written.
---@param file string
---@param persisted string
---@param suffix string
---@return string
local function instanceDeclFile(file, persisted, suffix)
	if file == persisted then return persisted .. suffix end
	if file:sub(1, #persisted) == persisted and file:sub(#persisted + 1, #persisted + 1) == ":" then
		return persisted .. suffix .. file:sub(#persisted + 1)
	end
	return file
end

---@param st lye.types.Store
---@param reader lye.types.Reader
---@param persisted string? instance-free namespace of the loading workspace
---@param suffix string? its instance suffix
---@return integer[]
---@return integer
---@return string[]
local function decodeReader(st, reader, persisted, suffix)
	local declCount = readVar(reader)
	decodedDecls = {}
	local declNames = {}
	for index = 1, declCount do
		local declKind = readByte(reader)
		local file = readText(reader)
		if persisted and suffix ~= nil and file ~= "" then
			file = instanceDeclFile(file, persisted, suffix)
		end
		local name = readText(reader)
		local id = store.declare(st, declKind, file ~= "" and nameId(file) or 0, nameId(name))
		decodedDecls[index] = { kind = declKind, name = name, file = file, id = id }
		declNames[index] = name
	end
	local rootCount = readVar(reader)
	local rootIndexes = {}
	for index = 1, rootCount do rootIndexes[index] = readVar(reader) end
	local count = readVar(reader)
	st:reserve(count + 8, count * 8)
	local ids = ffi.new("uint32_t[?]", count + 1)
	for index = 1, count do
		local typeKind = readByte(reader)
		local flags = readVar(reader)
		ids[index] = READERS[typeKind] --[[@as fun(st: lye.types.Store, reader: lye.types.Reader, ids: ffi.array<ffi.uint32_t>, flags: integer, typeKind: integer): integer]](st, reader, ids, flags, typeKind)
	end
	for index = 1, declCount do
		readBinding(st, reader, ids, decodedDecls[index] --[[@as lye.types.DecodedDecl]])
	end
	-- Decoding constructs list rows while rows still carry provisional ids, and a structural
	-- key computed there must not survive into queries against the decoded graph.
	st.canonicalKeys = {}
	st.canonicalStrings = {}
	local roots = {}
	for index = 1, rootCount do roots[index] = ids[rootIndexes[index]] end
	return roots, rootCount, declNames
end

---@param st lye.types.Store
---@param bytes string
---@return integer
local function decode(st, bytes)
	local roots = decodeReader(st, readerNew(bytes))
	return roots[1] --[[@as integer]]
end

---@param st lye.types.Store
---@param ptr ffi.ptr<ffi.uint8_t>
---@param len integer
---@param persisted string? instance-free namespace of the loading workspace
---@param suffix string? its instance suffix
---@return integer[]
---@return integer
---@return string[]
local function decodeRoots(st, ptr, len, persisted, suffix)
	return decodeReader(st, readerNewPtr(ptr, len), persisted, suffix)
end

return {
	decode = decode,
	decodeRoots = decodeRoots,
}
