--[[
	Index and FFI-pointer helpers for field reads and writes: known constant keys, finite key
	sets, alias unwrapping and the optionality an index signature adds to a read.
]]

local ast = require("lye-parser.ast")
local types = require("lye-types")
local diag = require("lye-check.diag")
local sigFields = require("lye-signature.fields")

local KIND = types.KIND
local FLAG = types.FLAG
local CODE = diag.CODE

---@class lye.check.IndexOps
local indexOps = {}

--- Whether a value is `ffi.ptr<unknown>` (`void *`), which has no element to index.
---@param store lye.types.Store
---@param id integer
---@return boolean
local function ffiVoidPointer(store, id)
	if store:kindOf(id) ~= KIND.class or store:textOf(id) ~= "ffi.ptr" then return false end
	if store:vecCount(1, id) < 1 then return false end
	local argument = store:vecAt(1, id, 1)
	if argument == 0 then return false end
	local argumentKind = store:kindOf(argument)
	return argumentKind == KIND.unknown or argumentKind == KIND.void
end

--- The written length of an `ffi.array<T, N>`, or nil for a pointer, a VLA, or an unknown N.
---@param store lye.types.Store
---@param id integer
---@return integer?
local function ffiArrayLength(store, id)
	if store:kindOf(id) ~= KIND.class or store:textOf(id) ~= "ffi.array" then return nil end
	-- Only a length written as a literal is a promise. An omitted VLA argument, a generic or a
	-- length that came from another declaration leaves the slot empty or open, and `vecAt` must
	-- not be read as a number there: the read is what made the warning depend on load order.
	if store:vecCount(1, id) < 2 then return nil end
	local written = store:vecAt(1, id, 2)
	if written == 0 or store:kindOf(written) ~= KIND.numberLiteral then return nil end
	local value = store:valueOf(written)
	if type(value) ~= "number" or value < 1 then return nil end
	return value
end

--- The value of a constant integer index, or nil when the key is computed.
---@param store lye.types.Store
---@param id integer
---@return integer?
local function ffiConstantIndex(store, id)
	local kind = store:kindOf(id)
	if kind == KIND.numberLiteral then
		local value = store:valueOf(id)
		if value == math.floor(value) then return value end
	elseif kind == KIND.integer then
		return store:valueOf(id)
	end
	return nil
end

--- A constant integer index read from the key's AST as well as its type: `-1` lowers to a
--- negation whose result type is just `number`, but the node still says which constant it is.
---@param ctx lye.check.Context
---@param keySlot integer
---@param key integer
---@return integer?
local function ffiConstantIndexAt(ctx, keySlot, key)
	local index = key ~= 0 and ffiConstantIndex(ctx.store, key) or nil
	if index ~= nil then return index end
	local tree = ctx.tree
	local node = ctx.resultNode ~= nil and ctx.resultNode[keySlot] or 0
	if tree == nil or node == 0 then return nil end
	local kind = tree:kind(node)
	if kind == ast.KIND.unary and tree:op(node) == "-" then
		local operand = tree:operand(node) --[[@as integer]]
		if operand == 0 then return nil end
		local operandKind = tree:kind(operand)
		if operandKind ~= ast.KIND.number and operandKind ~= ast.KIND.literal then return nil end
		local value = tonumber(tree:value(operand))
		if value ~= nil and value == math.floor(value) then return -value end
	elseif kind == ast.KIND.number or kind == ast.KIND.literal then
		local value = tonumber(tree:value(node))
		if value ~= nil and value == math.floor(value) then return value end
	end
	return nil
end

--- Report a constant index outside a known array length. The engine does not bounds-check, so
--- this is a warning about a write or read that reaches past the storage the header declared.
---@param ctx lye.check.Context
---@param base integer
---@param key integer
---@param keySlot integer
---@param node integer
---@return nil
local function ffiBounds(ctx, base, key, keySlot, node)
	if key == 0 then return end
	local store = ctx.store
	local length = ffiArrayLength(store, base)
	if length == nil then return end
	local index = ffiConstantIndexAt(ctx, keySlot, key)

	if index == nil then return end
	if index < 0 then
		diag.emit(ctx, CODE["index-out-of-bounds"], node, 1, -index, base, length)
	elseif index >= length then
		diag.emit(ctx, CODE["index-out-of-bounds"], node, 0, index, base, length)
	end
end

--- Dynamic index reads answer `V?`: a key value no declaration pins may name a missing entry.
---@param text string
---@return integer
local function indexKeyHash(text)
	local hash = 0
	for index = 1, #text do
		hash = (hash * 131 + text:byte(index)) % 0x10000000
	end
	return hash
end

-- A tag in the high half of the field column identifies an index key; it mirrors the lowering's
-- tag so a condition or write can share one path slot.
local ONE_INDEX_TAG = 0xA0000000 + indexKeyHash("1")

---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
local function finiteKeyType(store, id, depth)
	if id == 0 or depth > 12 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.alias then
		local body = store:aliasBody(id)
		return body ~= nil and body ~= 0 and finiteKeyType(store, body, depth + 1)
	end
	if kind == KIND.stringLiteral or kind == KIND.numberLiteral
		or kind == KIND.booleanLiteral or kind == KIND.boolean then
		return true
	end
	if kind == KIND.union then
		local count = store:vecCount(1, id)
		if count == 0 then return false end
		for index = 1, count do
			if not finiteKeyType(store, store:vecAt(1, id, index), depth + 1) then return false end
		end
		return true
	end
	return false
end

---@param store lye.types.Store
---@param id integer
---@return integer
local function unwrapAlias(store, id)
	for _ = 1, 16 do
		if store:kindOf(id) ~= KIND.alias then break end
		local body = store:aliasBody(id)
		if body == nil or body == 0 then break end
		id = body
	end
	return id
end

--- Whether a type is (or transparently aliases) a `---@opaque` nominal type.
---@param store lye.types.Store
---@param id integer
---@return boolean
local function opaqueAliasType(store, id)
	if id == 0 then return false end
	for _ = 1, 16 do
		if store:kindOf(id) ~= KIND.alias then return false end
		if store:hasFlag(id, FLAG.OPAQUE) then return true end
		local body = store:aliasBody(id)
		if body == nil or body == 0 or body == id then return false end
		id = body
	end
	return false
end

--- Whether the base is a finite-key total record and `key` can only name one of its keys.
---@param ctx lye.check.Context
---@param base integer
---@param key integer
---@return boolean
local function indexIsTotal(ctx, base, key)
	local store = ctx.store
	base = unwrapAlias(store, base)
	local index = store:indexOf(base)
	if index == nil and store:kindOf(base) == KIND.class then
		sigFields.bindForId(ctx.ws, base, store)
		index = store:indexOf(base)
	end
	if index == nil then return false end
	local keyType = store:indexKeyTypeOf(base, index) or 0
	if index.total and opaqueAliasType(store, keyType) then
		if key == 0 then return false end
		local keyKind = store:kindOf(key)
		if keyKind == KIND.any or keyKind == KIND.unknown or keyKind == KIND.generic
			or keyKind == KIND.infer or keyKind == KIND.extern then
			return false
		end
		return store:isAssignable(key, keyType)
	end
	if not finiteKeyType(store, keyType, 0) then return false end
	if key == 0 then return false end
	local keyKind = store:kindOf(key)
	if keyKind == KIND.any or keyKind == KIND.unknown or keyKind == KIND.generic
		or keyKind == KIND.infer or keyKind == KIND.extern then
		return false
	end
	return store:isAssignable(key, keyType)
end

--- Whether a shape or class carries a declared field, not just an index signature that
--- answers the same name through `fieldOf`.
---@param ctx lye.check.Context
---@param base integer
---@param name string
---@return boolean
local function declaresField(ctx, base, name)
	local store = ctx.store
	for index = 1, store:fieldCount(base) do
		if store:fieldNameAt(base, index) == name then return true end
	end
	if store:kindOf(base) ~= KIND.class then return false end
	local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, store)
	if sourceFile == 0 then return false end
	local record = ctx.ws.files[sourceFile]
	local class = record and record.skeleton.classes[classIndex]
	if class == nil then return false end
	for index = 1, #(class.fields or {}) do
		if class.fields[index].name == name then return true end
	end
	return false
end

--- What a shape holds under a key that is one of several numbers (`t[flag and 1 or 2]`), when it
--- has every one of those positions.
---@param store lye.types.Store
---@param shape integer
---@param key integer a union
---@return integer?
local function exactPositions(store, shape, key)
	local held = 0
	for index = 1, store:vecCount(1, key) do
		local member = store:vecAt(1, key, index)
		if store:kindOf(member) ~= KIND.numberLiteral then return nil end
		local one = store:fieldOf(shape, tostring(store:valueOf(member) or 0))
		if one == nil then return nil end
		held = held == 0 and one or store:combine(held, one)
	end
	return held ~= 0 and held or nil
end

---@param ctx lye.check.Context
---@param base integer
---@param key integer
---@param result integer
---@return integer
local function optionalIndexRead(ctx, base, key, result)
	if result == 0 then return result end
	local store = ctx.store
	local kind = store:kindOf(result)
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.error or kind == KIND.never then
		return result
	end
	if store:containsNil(result) then return result end
	base = unwrapAlias(store, base)
	local baseKind = store:kindOf(base)
	if baseKind ~= KIND.array and baseKind ~= KIND.object and baseKind ~= KIND.class
		and baseKind ~= KIND.table then
		return result
	end
	if baseKind == KIND.class then
		local name = store:textOf(base) or ""
		if name:sub(1, 4) == "ffi." then return result end
	end
	-- A known literal numeric key on a shape reads that declared position unchanged.
	if key ~= 0 then
		local keyKind = store:kindOf(key)
		if keyKind == KIND.numberLiteral and baseKind == KIND.object then
			local text = tostring(store:valueOf(key) or "")
			if declaresField(ctx, base, text) then return result end
		elseif keyKind == KIND.union and baseKind == KIND.object then
			if exactPositions(store, base, key) ~= nil then return result end
		elseif keyKind == KIND.stringLiteral then
			local text = store:textOf(key) or ""
			if declaresField(ctx, base, text) then return result end
		end
	end
	if indexIsTotal(ctx, base, key) then return result end
	return store:combine(result, store:nilType())
end

--- Whether a named read through a map/index signature may be missing. Declared fields and
--- known keys on shapes keep their type; an index signature with a finite key set is total.
---@param ctx lye.check.Context
---@param base integer
---@param nameText string
---@param result integer
---@return boolean
local function fieldReadMayBeMissing(ctx, base, nameText, result)
	if result == 0 then return false end
	local store = ctx.store
	local kind = store:kindOf(result)
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.error or kind == KIND.never then
		return false
	end
	if store:containsNil(result) then return false end
	base = unwrapAlias(store, base)
	local baseKind = store:kindOf(base)
	if baseKind ~= KIND.object and baseKind ~= KIND.class and baseKind ~= KIND.table then
		return false
	end
	if baseKind == KIND.class then
		local baseName = store:textOf(base) or ""
		if baseName:sub(1, 4) == "ffi." then return false end
	end
	if declaresField(ctx, base, nameText) then return false end
	local index = store:indexOf(base)
	if index == nil and baseKind == KIND.class then
		sigFields.bindForId(ctx.ws, base, store)
		index = store:indexOf(base)
	end
	if index == nil then return false end
	local keyType = store:indexKeyTypeOf(base, index) or 0
	if finiteKeyType(store, keyType, 0)
		and store:isAssignable(store:stringLiteral(nameText), keyType) then
		return false
	end
	return true
end

--- Whether a declared shape has positional fields 1..positions, all non-nil: an annotated
--- tuple application proves constant loop indices in range the same way a built array's
--- tracked length does.
---@param ctx lye.check.Context
---@param baseType integer
---@param positions integer
---@return boolean
local function tupleCovers(ctx, baseType, positions)
	if baseType == 0 or positions <= 0 then return false end
	local store = ctx.store
	baseType = unwrapAlias(store, baseType)
	if store:kindOf(baseType) ~= KIND.object then return false end
	for position = 1, positions do
		local field = store:fieldOf(baseType, tostring(position))
		if field == nil or field == 0 or store:containsNil(field) then return false end
	end
	return true
end

indexOps.ffiVoidPointer = ffiVoidPointer
indexOps.ffiArrayLength = ffiArrayLength
indexOps.ffiConstantIndex = ffiConstantIndex
indexOps.ffiConstantIndexAt = ffiConstantIndexAt
indexOps.ffiBounds = ffiBounds
indexOps.ONE_INDEX_TAG = ONE_INDEX_TAG
indexOps.indexKeyHash = indexKeyHash
indexOps.finiteKeyType = finiteKeyType
indexOps.unwrapAlias = unwrapAlias
indexOps.opaqueAliasType = opaqueAliasType
indexOps.indexIsTotal = indexIsTotal
indexOps.declaresField = declaresField
indexOps.optionalIndexRead = optionalIndexRead
indexOps.exactPositions = exactPositions
indexOps.fieldReadMayBeMissing = fieldReadMayBeMissing
indexOps.tupleCovers = tupleCovers

return indexOps
