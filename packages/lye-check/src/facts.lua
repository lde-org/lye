--[[
	Edge facts: apply the narrowing a branch (or an assert, or a platform gate) proves.

	Every form narrows one slot in the environment the edge is building. A fact that narrows a
	real slot to `never` makes its edge unreachable, which is how guards and constants prune the
	CFG. `any`, `unknown` and `error` keep their own rules in the kernel.
]]

local ffi = require("ffi")
local ops = require("lye-lower.ops")

local sig = require("lye-signature")
local fields = require("lye-signature.fields")
local types = require("lye-types")
local KIND = types.KIND
local FLAG = types.FLAG

local facts = {}

--- C pointers are never Lua nil even when NULL: the NULL cdata is truthy, and `p == nil` is
--- how LuaJIT code tests for it. A pointer type therefore stays non-optional, but a nil
--- comparison against one is a real test with both edges reachable, not a proof of false.
local POINTER_CLASS = { ["ffi.ptr"] = true, ["ffi.array"] = true, ["ffi.cb*"] = true,
	["ffi.cdata*"] = true }
---@param store lye.types.Store
---@param id integer
---@return boolean
local function isPointerValue(store, id)
	if id == 0 then return false end
	local kind = store:kindOf(id)
	local depth = 0
	while kind == KIND.alias and depth < 16 do
		local body = store:aliasBody(id)
		if body == nil or body == 0 then break end
		id = body
		kind = store:kindOf(id)
		depth = depth + 1
	end
	return kind == KIND.class and POINTER_CLASS[store:textOf(id) or ""] == true
end

-- Narrowing builds a member list per union level. The lists are reused across edges and bodies;
-- a list is truncated (`list[count + 1] = nil`) before it is handed to `store:union`, which reads
-- the array's length.
---@type table<integer, integer[]>
local memberScratch = {}

---@param depth integer
---@return integer[]
local function scratchList(depth)
	local list = memberScratch[depth]
	if list == nil then list = {}; memberScratch[depth] = list end
	-- The scratch is shared by nested narrowers: a shorter result must not inherit the tail of
	-- an earlier, longer list when it is passed to `store:union`.
	for index = 1, #list do list[index] = nil end
	return list
end

---@param ctx lye.check.Context
---@param base integer
---@param name integer tree string id
---@param depth integer
---@return integer
local function fieldTypeAt(ctx, base, name, depth)
	if base == 0 or name == 0 then return 0 end
	local store = ctx.store
	local text = ctx.ir.text[name]
	if not text then return 0 end
	local baseKind = store:kindOf(base)
	-- An alias's field is its body's: a union alias keeps the nil its members without the field
	-- read, as the union written out does.
	if baseKind == KIND.alias and depth < 16 then
		local body = store:aliasBody(base)
		if body ~= nil and body ~= 0 then return fieldTypeAt(ctx, body, name, depth + 1) end
	end
	if baseKind == KIND.union then
		local found = scratchList(3 + depth)
		local count = 0
		local absent = false
		for index = 1, store:vecCount(1, base) do
			local member = store:vecAt(1, base, index)
			local fieldId = fieldTypeAt(ctx, member, name, depth + 1)
			if fieldId ~= 0 then
				count = count + 1
				found[count] = fieldId
			else
				absent = true
			end
		end
		if count == 0 then return 0 end
		-- A member that does not carry the field reads it as nil: the union's field is the
		-- carriers' types or nil, never the carriers' alone (`r.skipped` over a union where only
		-- one member declares `skipped: true` is `true?`, so its falsy edge is reachable).
		if absent then
			count = count + 1
			found[count] = store:nilType()
		end
		if count == 1 then return found[1] --[[@as integer]] end
		return store:union(found, count)
	end
	local memberKind = store:kindOf(base)
	if memberKind == KIND.class then
		local sourceFile, classIndex = fields.sourceOf(ctx.ws, base, ctx.store)
		if sourceFile ~= 0 then
			local found = fields.fieldOf(ctx.ws, sourceFile, classIndex, text)
			if found ~= 0 then return found end
		end
	end
	return store:fieldOf(base, text) or 0
end

---@param ctx lye.check.Context
---@param base integer
---@param name integer tree string id
---@return integer
function facts.fieldType(ctx, base, name)
	return fieldTypeAt(ctx, base, name, 0)
end

-- The chain of field-ref slots a nested path fact needs, reused across edges.
---@type integer[]
local pseudoChain = {}

--- Drop the narrowing scratch at a body's entry. Every list and the pseudo chain are indexed by
--- this body's depths/slots; a list the previous body left longer than this one's use would hand
--- `store:union` foreign members.
---@return nil
function facts.resetState()
	for depth = 1, #memberScratch do
		local list = memberScratch[depth]
		if list ~= nil then
			for index = 1, #list do list[index] = nil end
		end
	end
	for index = 1, #pseudoChain do pseudoChain[index] = nil end
end

--- The element type an index path pseudo-slot holds before a fact narrows it. The base and
--- key types come from the environment, so a condition over `t[i]` can initialise the path
--- when the condition itself did not read the index.
---@param ctx lye.check.Context
---@param baseType integer
---@param tag integer
---@param target ffi.array<ffi.uint32_t>
---@return integer
local function indexPseudoType(ctx, baseType, tag, target)
	local store = ctx.store
	local keyType = 0
	if tag >= 0xC0000000 then
		keyType = store:numberType()
	elseif tag >= 0xB0000000 then
		keyType = 0
	elseif tag >= 0xA0000000 then
		keyType = store:numberType()
	elseif tag >= 0x90000000 then
		local up = tag - 0x90000000
		keyType = ctx.upCur[up]
		if keyType == 0 then keyType = ctx.upTypes[up] end
	elseif tag >= 0x80000000 then
		local slot = tag - 0x80000000
		keyType = target[slot]
		if keyType == 0 then keyType = ctx.cur[slot] end
	end
	for _ = 1, 12 do
		if store:kindOf(baseType) ~= KIND.alias then break end
		local body = store:aliasBody(baseType)
		if body == nil or body == 0 then break end
		baseType = body
	end
	local kind = store:kindOf(baseType)
	local result = 0
	if kind == KIND.array then
		result = store:aOf(baseType)
	elseif kind == KIND.table then
		result = store:anyType()
	elseif kind == KIND.object or kind == KIND.class then
		local index = store:indexOf(baseType)
		if index == nil and kind == KIND.class then
			fields.bindForId(ctx.ws, baseType, store)
			index = store:indexOf(baseType)
		end
		if index then
			result = index.type
		elseif kind == KIND.object then
			local keyKind = keyType ~= 0 and store:kindOf(keyType) or nil
			local numeric = keyKind == KIND.number or keyKind == KIND.integer
				or keyKind == KIND.numberLiteral
			local held = 0
			for field = 1, store:fieldCount(baseType) do
				local name = store:fieldNameAt(baseType, field)
				local isNumeric = name:match("^%d+$") ~= nil
				if numeric == isNumeric then
					local one = store:fieldTypeAt(baseType, field)
					held = held == 0 and one or store:combine(held, one)
				end
			end
			result = held
		end
	end
	if result == 0 then return 0 end
	local resultKind = store:kindOf(result)
	if resultKind == KIND.any or resultKind == KIND.unknown or resultKind == KIND.error
		or resultKind == KIND.never or store:containsNil(result) then
		return result
	end
	return store:combine(result, store:nilType())
end

---@param ctx lye.check.Context
---@param index integer
---@param target ffi.array<ffi.uint32_t>
---@return nil
local function initialisePseudo(ctx, index, target)
	local slot = ctx.ir.facts[index].slot
	if slot == 0 or target[slot] ~= 0 then return end
	-- Walk to the deepest ancestor that already has a type (a plain local, or a pseudo-slot an
	-- earlier fact on this edge filled), then type each field level back up.
	local count = 0
	local current = slot
	while count < 8 do
		local record = ctx.ir.slots[current]
		if record.flags & ops.SLOT_FIELDREF == 0 or record.fieldBase == 0 then break end
		count = count + 1
		pseudoChain[count] = current
		if record.flags & ops.SLOT_FIELDUP ~= 0 then break end
		current = record.fieldBase
		if target[current] ~= 0 then break end
	end
	for level = count, 1, -1 do
		local record = ctx.ir.slots[pseudoChain[level]]
		local base = record.fieldBase
		local held = 0
		if record.flags & ops.SLOT_FIELDUP ~= 0 then
			-- The path starts at a capture: its value is not a body slot, so read the upvalue's
			-- narrowed environment rather than the number that names it.
			held = ctx.upCur[base]
			if held == 0 then held = ctx.upTypes[base] end
		elseif base ~= 0 then
			held = target[base]
		end
		if held ~= 0 and target[pseudoChain[level]] == 0 then
			if record.flags & ops.SLOT_INDEXREF ~= 0 then
				target[pseudoChain[level]] = indexPseudoType(ctx, held, record.fieldName, target)
			else
				target[pseudoChain[level]] = facts.fieldType(ctx, held, record.fieldName)
			end
		end
	end
end

---@param ctx lye.check.Context
---@param name integer tree string id
---@return integer
local function nameIdOf(ctx, name)
	local text = ctx.ir.text[name]
	if not text then return 0 end
	return ctx.store:nameId(text)
end


--- The primitive a `type(x) == "…"` test names, or 0 when the name has no simple type here.
---@param store lye.types.Store
---@param name string?
---@return integer
local function primitiveNamed(store, name)
	if name == "nil" then return store:nilType() end
	if name == "boolean" then return store:booleanType() end
	if name == "number" or name == "integer" then return store:numberType() end
	if name == "string" then return store:stringType() end
	if name == "table" then return store:tableType() end
	return 0
end

---@param ctx lye.check.Context
---@param slot integer
---@param target ffi.array<ffi.uint32_t>
---@param id integer?
---@return boolean reachable
local function keep(ctx, slot, target, id)
	if id == nil then
		target[slot] = ctx.store:neverType()
		return false
	end
	if ctx.store:kindOf(id) == KIND.never then
		target[slot] = id
		return false
	end
	target[slot] = id
	local up = ctx.localUp[slot]
	if up ~= 0 and ctx.store:kindOf(id) ~= KIND["nil"] then
		ctx.upCur[up] = id
	end
	return true
end



--- Whether one member survives a discriminant comparison. A shape that does not declare its keys
--- (a map, an index signature, a class built at runtime, an open type) may still hold the field:
--- a missing declaration is no proof, and a field whose type is open proves nothing either.
---@param ctx lye.check.Context
---@param store lye.types.Store
---@param member integer
---@param fieldNameId integer
---@param literal integer
---@param keep boolean
---@return boolean
local function memberFits(ctx, store, member, fieldNameId, literal, keep)
	local held = facts.fieldType(ctx, member, fieldNameId)
	if held == 0 then
		local memberKind = store:kindOf(member)
		if memberKind == KIND.table or memberKind == KIND.class or memberKind == KIND.any
			or memberKind == KIND.unknown or memberKind == KIND.error then
			return true
		end
		return store:indexOf(member) ~= nil
	end
	local heldKind = store:kindOf(held)
	if heldKind == KIND.any or heldKind == KIND.unknown or heldKind == KIND.error
		or heldKind == KIND.generic or heldKind == KIND.infer or heldKind == KIND.extern then
		return true
	end
	if keep then return store:isAssignable(literal, held) end
	return not store:isAssignable(held, literal)
end

--- Narrow a union by a discriminant field, resolving class fields through the signature layer.
---@param ctx lye.check.Context
---@param current integer
---@param fieldNameId integer
---@param literal integer
---@param keep boolean
---@return integer?
local function discriminate(ctx, current, fieldNameId, literal, keep)
	local store = ctx.store
	local currentKind = store:kindOf(current)
	if currentKind == KIND.alias then
		local body = store:aliasBody(current)
		if body ~= nil and body ~= 0 then
			current = body
			currentKind = store:kindOf(current)
		end
	end
	if currentKind ~= KIND.union then
		return memberFits(ctx, store, current, fieldNameId, literal, keep) and current or nil
	end
	local kept = scratchList(1)
	local count = 0
	for index = 1, store:vecCount(1, current) do
		local member = store:vecAt(1, current, index)
		if memberFits(ctx, store, member, fieldNameId, literal, keep) then
			count = count + 1
			kept[count] = member
		end
	end
	if count == 0 then return nil end
	if count == 1 then return kept[1] --[[@as integer]] end
	return store:union(kept, count)
end

--- Narrow a union of shapes by a `type(field)` test on one member field.
---@param ctx lye.check.Context
---@param target ffi.array<ffi.uint32_t>
---@param slot integer
---@param nameId integer
---@param keep boolean
---@return boolean reachable
local function narrowBaseByFieldType(ctx, target, slot, nameId, keep)
	local record = ctx.ir.slots[slot]
	if record.flags & ops.SLOT_FIELDREF == 0 then return true end
	-- An index path is not a named field of a union member.
	if record.flags & ops.SLOT_INDEXREF ~= 0 then return true end
	-- An upvalue path's pseudo-slot narrows the field it names; the capture's ordinal is not a
	-- body slot, so there is no environment entry to narrow here.
	if record.flags & ops.SLOT_FIELDUP ~= 0 then return true end
	local base = record.fieldBase
	local current = base ~= 0 and target[base] or 0
	if current == 0 or ctx.store:kindOf(current) ~= KIND.union then return true end
	local store = ctx.store
	local kept = scratchList(2)
	local count = 0
	for index = 1, store:vecCount(1, current) do
		local member = store:vecAt(1, current, index)
		local field = facts.fieldType(ctx, member, record.fieldName)
		if field ~= 0 then
			local narrowed
			if keep then
				narrowed = store:filterByTypeName(field, nameId)
			else
				narrowed = store:removeByTypeName(field, nameId)
			end
			if narrowed and narrowed ~= 0 and store:kindOf(narrowed) ~= KIND.never then
				count = count + 1
				kept[count] = member
			end
		elseif not keep then
			count = count + 1
			kept[count] = member
		end
	end
	if count == 0 then
		target[base] = store:neverType()
		return false
	end
	if count == 1 then
		target[base] = kept[1]
	else
		kept[count + 1] = nil
		target[base] = store:union(kept, count)
	end
	return true
end

--- Narrow a union of members by whether one of their fields survives a truthiness test, the way
--- `survivesField` reads a written-down field: a member that does not carry the field survives
--- the falsy edge only, and a field whose truth is not known survives either edge.
---@param ctx lye.check.Context
---@param target ffi.array<ffi.uint32_t>
---@param slot integer
---@param want boolean
---@return boolean reachable
local function narrowBaseByFieldPresence(ctx, target, slot, want)
	local record = ctx.ir.slots[slot]
	if record.flags & ops.SLOT_FIELDREF == 0 then return true end
	-- An index path's base value is not discriminated by an element's truthiness.
	if record.flags & ops.SLOT_INDEXREF ~= 0 then return true end
	-- A capture's field narrows through its pseudo-slot; narrowing the ordinal as if it were a
	-- body slot would overwrite an unrelated local.
	if record.flags & ops.SLOT_FIELDUP ~= 0 then return true end
	local base = record.fieldBase
	local current = base ~= 0 and target[base] or 0
	if current == 0 then return true end
	local store = ctx.store
	if store:kindOf(current) == KIND.alias and not store:hasFlag(current, FLAG.OPAQUE) then
		local body = store:aliasBody(current)
		if body ~= nil and body ~= 0 then current = body end
	end
	if store:kindOf(current) ~= KIND.union then return true end
	local kept = scratchList(12)
	local count = 0
	for index = 1, store:vecCount(1, current) do
		local member = store:vecAt(1, current, index)
		local held = facts.fieldType(ctx, member, record.fieldName)
		local survives
		if held == 0 then
			survives = not want
		else
			local known = store:truthiness(held)
			survives = known == nil and want or known == want
		end
		if survives then
			count = count + 1
			kept[count] = member
		end
	end
	if count == 0 then
		target[base] = store:neverType()
		return false
	end
	if count == 1 then
		target[base] = kept[1]
	else
		kept[count + 1] = nil
		target[base] = store:union(kept, count)
	end
	return true
end

--- The overlap of what a path already proved and what a call's surviving rows say. `any` and
--- `unknown` carry no information about the position, so the other side is the answer; two
--- concrete answers meet where one is the narrower type, and never overlap otherwise.
---@param store lye.types.Store
---@param current integer
---@param value integer
---@return integer? met nil when the two cannot both hold
local function meetMembers(store, current, value)
	if current == value then return current end
	local currentKind = store:kindOf(current)
	if currentKind == KIND.any or currentKind == KIND.unknown then return value end
	local valueKind = store:kindOf(value)
	if valueKind == KIND.any or valueKind == KIND.unknown then return current end
	local narrowValue = store:narrowToType(value, current)
	local narrowCurrent = store:narrowToType(current, value)
	if narrowValue == nil then return narrowCurrent end
	if narrowCurrent == nil then return narrowValue end
	if narrowValue == narrowCurrent then return narrowValue end
	local valueFits = store:isAssignable(narrowValue, narrowCurrent)
	local currentFits = store:isAssignable(narrowCurrent, narrowValue)
	if valueFits and not currentFits then return narrowValue end
	if currentFits and not valueFits then return narrowCurrent end
	return store:union2(narrowValue, narrowCurrent)
end

--- Apply a fact to one member of a call's result row group: the surviving rows say what every
--- sibling holds on this edge. A row a call's own edge does not prove (the failure value of a
--- protected call) is scoped: it exists only in the region the tested edge dominates. On an
--- edge into a join the base stays; inside the region the scoped answer is visible and the
--- region's exit edges restore the base.
---@param ctx lye.check.Context
---@param slot integer
---@param target ffi.array<ffi.uint32_t>
---@param kind integer
---@param factValue integer
---@param block integer? the target block, when the caller knows it
---@return boolean reachable
local function correlateGroup(ctx, slot, target, kind, factValue, block)
	local group = ctx.corrGroup and ctx.corrGroup[slot]
	if group == nil then return true end
	local position = group.position[slot]
	if position == nil then return true end
	-- A local that was never read through this temporary still carries the tested name. Add every
	-- same-name slot to the group's position so its own type answers the narrowed row.
	local origin = ctx.localOrigin[slot]
	if origin ~= 0 and group.position[origin] == nil then group.position[origin] = position end
	local testedName = ctx.nameSlot[slot]
	if testedName ~= 0 then
		for member = 1, ctx.slotCount do
			-- A declared local that carries the tested name is another read of that name; a
			-- temporary is a computed value (`x or y`'s join slot copies the name too) and is not.
			if ctx.nameSlot[member] == testedName and group.position[member] == nil
				and ctx.ir.slots[member].decl ~= 0 then
				group.position[member] = position
			end
		end
	end
	local store = ctx.store
	-- Whether this edge is the region it proves: a block with one predecessor is dominated by
	-- the edge. An edge into a join (or a continuation with several predecessors) is not.
	local dominated = block ~= nil and ctx.ir.blocks[block].predLen == 1
	local kept = ctx.corrKept
	local keptTested = ctx.corrKeptTested
	local keptCount = 0
	local keptScoped = 0
	local holdsAny = false
	-- What the path has already proved about the tested member. A row whose answer at this
	-- position cannot meet it is a row an earlier test ruled out (`if ok` after a guard that
	-- returned on `not ok`), so it does not hold on this edge whatever the new fact says.
	local tested = target[slot]
	local testedProved = tested ~= 0 and tested ~= group.base[position]
	for index = 1, #group.rows do
		local row = group.rows[index]
		local value = row[position] or store:nilType()
		-- What this row's tested value is on the edge, given the fact: the row holds when any of
		-- it survives, and the tested member's own answer is that survivor, not the row's whole
		-- value (`err and err:find(...)` over rows whose `err` is `string?` reads `string`).
		local narrowed = nil
		local holds = false
		if kind == ops.F_TRUTHY then
			narrowed = store:narrowTruthy(value)
			local heldKind = narrowed ~= nil and narrowed ~= 0 and store:kindOf(narrowed) or nil
			holds = heldKind ~= nil and heldKind ~= KIND.never and heldKind ~= KIND["nil"]
		elseif kind == ops.F_FALSY then
			narrowed = store:narrowFalsy(value)
			local heldKind = narrowed ~= nil and narrowed ~= 0 and store:kindOf(narrowed) or nil
			holds = heldKind ~= nil and heldKind ~= KIND.never
		elseif kind == ops.F_NIL then
			holds = store:containsNil(value)
			narrowed = store:nilType()
		elseif kind == ops.F_NONNIL then
			narrowed = store:nonNil(value)
			holds = narrowed ~= nil and narrowed ~= 0 and store:kindOf(narrowed) ~= KIND.never
		elseif kind == ops.F_TYPEIS then
			local name = ctx.ir.text[factValue]
			narrowed = name and store:filterByTypeName(value, store:nameId(name)) or 0
			holds = narrowed ~= nil and narrowed ~= 0 and store:kindOf(narrowed) ~= KIND.never
		elseif kind == ops.F_NOTTYPE then
			local name = ctx.ir.text[factValue]
			narrowed = name and store:removeByTypeName(value, store:nameId(name)) or 0
			holds = narrowed ~= nil and narrowed ~= 0 and store:kindOf(narrowed) ~= KIND.never
		elseif kind == ops.F_EQLIT then
			local literal = facts.constant(ctx, factValue)
			holds = store:isAssignable(literal, value)
			narrowed = value
		elseif kind == ops.F_NELIT then
			local literal = facts.constant(ctx, factValue)
			narrowed = store:removeSingleton(value, literal)
			holds = narrowed ~= nil and narrowed ~= 0 and store:kindOf(narrowed) ~= KIND.never
		end
		if holds and testedProved and meetMembers(store, tested, value) == nil then holds = false end
		if holds then
			holdsAny = true
			-- A scoped row is the edge's own answer, not the position's: outside the region the
			-- join must keep the base, so the row does not write there.
			if dominated or (group.scoped[index] or 0) == 0 then
				keptCount = keptCount + 1
				kept[keptCount] = row
				keptTested[keptCount] = narrowed
				if (group.scoped[index] or 0) ~= 0 then keptScoped = keptScoped + 1 end
			end
		end
	end
	-- No row can hold on this edge: the test is impossible.
	if not holdsAny then return false end
	-- Every surviving row is scoped and this edge enters a join: the siblings keep their base,
	-- but the tested member itself is still what the fact proves.
	if keptCount == 0 then
		local held = target[slot]
		local proved
		if kind == ops.F_TRUTHY then proved = store:narrowTruthy(held)
		elseif kind == ops.F_FALSY then proved = store:narrowFalsy(held)
		elseif kind == ops.F_NIL then proved = store:onlyNil(held)
		elseif kind == ops.F_NONNIL then proved = store:nonNil(held)
		end
		if proved == nil then return false end
		return keep(ctx, slot, target, proved)
	end
	local restore
	if dominated then
		restore = ctx.corrRestore[block]
		if restore == nil then restore = {}; ctx.corrRestore[block] = restore end
	end
	-- Every surviving row is the edge's own answer (a protected call's failure value): it
	-- replaces the position-wise base outright, `any` included.
	local onlyScoped = keptScoped == keptCount
	local members = ctx.corrMemberScratch
	for index = 1, #group.slots do
		local memberCount = 0
		for rowIndex = 1, keptCount do
			memberCount = memberCount + 1
			local row = kept[rowIndex] --[[@as integer[] ]]
			local held = row[index] or store:nilType()
			if index == position then
				local narrowed = keptTested[rowIndex]
				if narrowed ~= nil and narrowed ~= 0 then held = narrowed end
			end
			members[memberCount] = held
		end
		-- The scratch is reused across groups and bodies: a shorter member list must not hand
		-- `store:union` the tail of an earlier, longer one. The length is what `union` reads.
		for stale = memberCount + 1, #members do members[stale] = nil end
		local value = memberCount == 1 and members[1] or store:union(members, memberCount)
		for member, memberPosition in pairs(group.position) do
			if memberPosition == index then
				local current = target[member]
				local base = group.base[index]
				-- A scoped row is the failure answer of the region it dominates (a protected
				-- call's error object), whatever the path narrowed before: it replaces the value.
				-- A row an earlier test ruled out never gets here (the tested filter above).
				if current == 0 or onlyScoped then
					target[member] = value
				elseif group.declared[index] ~= 0 then
					-- The written `---@return` is the contract: the row narrows inside it (its own
					-- family), never replaces it with a narrower literal or a wider answer.
					target[member] = store:narrowToType(current, value) or current
				elseif current == base then
					-- The path proved nothing about this member yet: the rows' answer is the
					-- truth. A union the rows cannot narrow (any, unknown) is not an answer of
					-- its own, so the position-wise value stays.
					local valueKind = store:kindOf(value)
					target[member] = (valueKind == KIND.any or valueKind == KIND.unknown)
						and current or value
				else
					-- The path has narrowed this member since the call: the rows meet that
					-- narrowed value, never replace it with the row's wider answer.
					local met = meetMembers(store, current, value)
					-- No member of one side fits the other: the two can never meet, so the edge
					-- is unreachable rather than widened.
					if met == nil then return false end
					target[member] = met
				end
				-- Only a scoped answer (one the edge's region alone proves) is restored on the
				-- region's exit edges, and it restores what the path held before the region was
				-- first entered, not the call's position-wise base: a narrowing proved earlier
				-- still holds after. A later pass over the same edge finds the region's own value
				-- in the env, so the first entry recorded for a member is the one kept.
				-- A guard's narrowing of a body row or a pattern capture is still what the
				-- continuing path proves (`if not a then return end`).
				if restore ~= nil and keptScoped > 0 then
					local recorded = false
					for at = 1, #restore, 2 do
						if restore[at] == member then recorded = true; break end
					end
					if not recorded then
						restore[#restore + 1] = member
						restore[#restore + 1] = current ~= 0 and current or base
					end
				end
			end
		end
	end
	return true
end

--- Apply one fact to `target`; false means the edge is unreachable.
---@param ctx lye.check.Context
---@param index integer
---@param target ffi.array<ffi.uint32_t>
---@param edgeKind integer
---@param block integer? the target block, when the caller knows it
---@return boolean reachable
function facts.apply(ctx, index, target, edgeKind, block)
	local fact = ctx.ir.facts[index]
	local kind = fact.kind
	local slot = fact.slot
	if kind == ops.F_PLATFORM then
		local fieldName = ctx.ir.text[fact.field]
		local wanted = ctx.ir.text[fact.value]
		local platform = ctx.options.platform
		if not platform then return true end
		local actual
		if fieldName == "os" then
			actual = platform.os
		elseif fieldName == "arch" then
			actual = platform.arch
		else
			return true
		end
		if actual == 0 then return true end
		local equal = ctx.store:textOf(actual) == wanted
		if fact.aux == 1 then equal = not equal end
		return equal
	end
	if kind == ops.F_UPTRUTHY or kind == ops.F_UPFALSY or kind == ops.F_UPNONNIL then
		-- fact.slot is the upvalue ordinal for these: narrowing the capture, not a body slot.
		local current = ctx.upCur[slot]
		if current == 0 then current = ctx.upTypes[slot] end
		if current == 0 then return true end
		local store = ctx.store
		local narrowed
		if kind == ops.F_UPTRUTHY then
			narrowed = store:narrowTruthy(current)
		elseif kind == ops.F_UPFALSY then
			narrowed = store:narrowFalsy(current)
		else
			narrowed = store:nonNil(current)
		end
		if narrowed == nil then return false end
		if store:kindOf(narrowed) == KIND.never then return false end
		ctx.upCur[slot] = narrowed
		return true
	end
	if slot == 0 then return true end
	if kind == ops.F_FIELD_TRUTHY or kind == ops.F_FIELD_FALSY
		or kind == ops.F_NIL or kind == ops.F_NONNIL
		or kind == ops.F_TYPEIS or kind == ops.F_NOTTYPE
		or kind == ops.F_EQLIT or kind == ops.F_NELIT
		or kind == ops.F_PREDICATE or kind == ops.F_METAIS then
		initialisePseudo(ctx, index, target)
	end
	local store = ctx.store
	local current = target[slot]
	if current == 0 then
		if kind == ops.F_TRUTHY or kind == ops.F_FALSY or kind == ops.F_NIL or kind == ops.F_NONNIL then
			return true
		end
		return true
	end
	if store:kindOf(current) == KIND.alias and not store:hasFlag(current, FLAG.OPAQUE) then
		local body = store:aliasBody(current)
		if body ~= nil and body ~= 0 then current = body end
	end
	if kind == ops.F_METAIS then
		-- The class table's type is the type of its instances: `getmetatable(v) == Shared` proves
		-- `v` is what `setmetatable(..., Shared)` makes. Whatever wider type the value had (a
		-- `table`, a union with the class in it) becomes the class.
		local class
		if fact.aux ~= 0 then
			class = ctx.upCur[fact.aux]
			if class == 0 then class = ctx.upTypes[fact.aux] end
		else
			class = target[fact.value]
		end
		-- Only a declared class's table is also its instances' type; a bare metatable
		-- (`local RAW = { tag = "raw" }`) has a shape of its own, not the shape of what it marks.
		if class == 0 or store:kindOf(class) ~= KIND.class then return true end
		return keep(ctx, slot, target, class)
	end
	-- A correlated member's rows are the position's answers, so they decide both the reachability
	-- and the narrowed value: the position-wise value the call wrote may be one alternative only
	-- (`if ok` where `ok` is the chosen overload's `false` still runs for the `true` answer).
	if kind == ops.F_TRUTHY then
		if ctx.corrGroup and ctx.corrGroup[slot] then
			return correlateGroup(ctx, slot, target, kind, fact.value, block)
		end
		return keep(ctx, slot, target, store:narrowTruthy(current))
	end
	if kind == ops.F_FALSY then
		if ctx.corrGroup and ctx.corrGroup[slot] then
			return correlateGroup(ctx, slot, target, kind, fact.value, block)
		end
		return keep(ctx, slot, target, store:narrowFalsy(current))
	end
	if kind == ops.F_FIELD_TRUTHY then
		if not narrowBaseByFieldPresence(ctx, target, slot, true) then return false end
		return keep(ctx, slot, target, store:narrowTruthy(current))
	end
	if kind == ops.F_FIELD_FALSY then
		if not narrowBaseByFieldPresence(ctx, target, slot, false) then return false end
		return keep(ctx, slot, target, store:narrowFalsy(current))
	end
	if kind == ops.F_LOOPEXIT then
		-- The loop finished; the slot may already belong to a later local, so do not narrow it.
		return true
	end
	if kind == ops.F_NIL then
		if ctx.ir.slots[slot].flags & ops.SLOT_LOOP ~= 0 then return true end
		if isPointerValue(store, current) then return true end
		local reachable = keep(ctx, slot, target, store:onlyNil(current))
		if reachable then reachable = correlateGroup(ctx, slot, target, kind, fact.value, block) end
		return reachable
	end
	if kind == ops.F_NONNIL then
		-- A generic-for body edge asserts its first control variable is non-nil: the loop stops
		-- when the iterator returns nil, so the body only runs on a present value. `SLOT_LOOP`
		-- does not exempt that edge (only the loop widening does not carry the fact across joins).
		if isPointerValue(store, current) then return true end
		local narrowed = store:nonNil(current)
		local reachable = keep(ctx, slot, target, narrowed)
		if reachable then reachable = correlateGroup(ctx, slot, target, kind, fact.value, block) end
		return reachable
	end
	if kind == ops.F_TYPEIS then
		local name = nameIdOf(ctx, fact.value)
		if name == 0 then return true end
		-- `type(v) == "cdata"` is the FFI class lye gives a cdata value, not a bare primitive;
		-- it also narrows an `unknown` the definitions typed nothing.
		if ctx.ir.text[fact.value] == "cdata" then
			local held = sig.typeOfText(ctx.ws, ctx.file, "ffi.cdata*", ctx.fn ~= 0 and ctx.fn or 0)
			if held ~= 0 then
				if not narrowBaseByFieldType(ctx, target, slot, name, true) then return false end
				if ctx.ir.slots[slot].flags & ops.SLOT_FIELDREF ~= 0 then
					target[slot] = 0
					return true
				end
				return keep(ctx, slot, target, store:narrowToType(current, held))
			end
		end
		-- `unknown` is the strict read of something nothing typed: the test names the type it
		-- must be on this edge.
		if store:kindOf(current) == KIND.unknown then
			local primitive = primitiveNamed(store, ctx.ir.text[fact.value])
			if primitive ~= 0 then return keep(ctx, slot, target, primitive) end
			return true
		end
		local record = ctx.ir.slots[slot]
		local unionBase = false
		if record.flags & ops.SLOT_FIELDREF ~= 0 and record.fieldBase ~= 0 then
			local held = target[record.fieldBase]
			unionBase = held ~= 0 and store:kindOf(held) == KIND.union
		end
		if not narrowBaseByFieldType(ctx, target, slot, name, true) then return false end
		if record.flags & ops.SLOT_FIELDREF ~= 0 then
			-- A `type(field)` test on a *union* says which member the base is; the pseudo slot's
			-- cached field type came from the old base, so the next read derives it again. On a
			-- single object the test is about the field itself: `type(t.list) == "table"` keeps
			-- the array and drops the nil, so a later read and `ipairs` see no optional.
			if unionBase then
				target[slot] = 0
				return true
			end
			local narrowed = store:filterByTypeName(current, name)
			if narrowed == nil or narrowed == 0 then return true end
			if store:kindOf(narrowed) == KIND.never then return false end
			target[slot] = narrowed
			return true
		end
		local reachable = keep(ctx, slot, target, store:filterByTypeName(current, name))
		if reachable then reachable = correlateGroup(ctx, slot, target, kind, fact.value, block) end
		return reachable
	end
	if kind == ops.F_NOTTYPE then
		local name = nameIdOf(ctx, fact.value)
		if name == 0 then return true end
		-- Excluding one type from `unknown` still leaves everything else it may be.
		if store:kindOf(current) == KIND.unknown then return true end
		if ctx.ir.text[fact.value] == "cdata" then
			local held = sig.typeOfText(ctx.ws, ctx.file, "ffi.cdata*", ctx.fn ~= 0 and ctx.fn or 0)
			if held ~= 0 then
				if not narrowBaseByFieldType(ctx, target, slot, name, false) then return false end
				if ctx.ir.slots[slot].flags & ops.SLOT_FIELDREF ~= 0 then
					target[slot] = 0
					return true
				end
				return keep(ctx, slot, target, store:excludeType(current, held))
			end
		end
		local record = ctx.ir.slots[slot]
		local unionBase = false
		if record.flags & ops.SLOT_FIELDREF ~= 0 and record.fieldBase ~= 0 then
			local held = target[record.fieldBase]
			unionBase = held ~= 0 and store:kindOf(held) == KIND.union
		end
		if not narrowBaseByFieldType(ctx, target, slot, name, false) then return false end
		if record.flags & ops.SLOT_FIELDREF ~= 0 then
			if unionBase then
				target[slot] = 0
				return true
			end
			-- `type(t.field) ~= "table"` removes table from the field itself. Removing the only
			-- type it may hold makes the edge unreachable, which is what a constant false test
			-- proves.
			local narrowed = store:removeByTypeName(current, name)
			if narrowed == nil then
				target[slot] = store:neverType()
				return false
			end
			target[slot] = narrowed
			return true
		end
		local reachable = keep(ctx, slot, target, store:removeByTypeName(current, name))
		if reachable then reachable = correlateGroup(ctx, slot, target, kind, fact.value, block) end
		return reachable
	end
	if kind == ops.F_EQLIT or kind == ops.F_NELIT then
		if store:kindOf(current) == KIND.any then return true end
		local literal = facts.constant(ctx, fact.value)
		local reachable
		if kind == ops.F_EQLIT then
			-- `unknown == "x"` proves the strict value is that literal: there is no wider member
			-- to keep. A known base type (`string`) keeps the family instead.
			if store:kindOf(current) == KIND.unknown then
				reachable = keep(ctx, slot, target, literal)
			else
				-- A comparison keeps a base type: `s == "x"` says a `string` holds that literal,
				-- not that `s` is the literal. `narrowToType` keeps the member a literal belongs to.
				reachable = keep(ctx, slot, target, store:narrowToType(current, literal))
			end
		else
			reachable = keep(ctx, slot, target, store:removeSingleton(current, literal))
		end
		if reachable and literal ~= 0 then
			-- A comparison on a copy of a discriminant (`local name = e.name; name == "b"`)
			-- proves the same thing a direct `e.name == "b"` does: `nameOwner` is the base the
			-- field was read from, so narrow the union that base holds. Reassigning the copy
			-- clears the owner, and a write to the base replaces what this fact is applied to.
			local base, fieldName = ctx.nameOwner[slot], ctx.nameField[slot]
			if base == 0 or fieldName == 0 then
				local origin = ctx.localOrigin[slot]
				if origin ~= 0 and origin ~= slot then
					local record = ctx.ir.slots[origin]
					if record.flags & ops.SLOT_FIELDREF ~= 0
						and record.flags & ops.SLOT_FIELDUP == 0 then
						base, fieldName = record.fieldBase, record.fieldName
					end
				end
			end
			if base ~= 0 and base ~= slot and fieldName ~= 0 then
				local baseType = target[base]
				if baseType ~= 0 then
					local held = discriminate(ctx, baseType, fieldName, literal,
						kind == ops.F_EQLIT)
					if held == nil then return false end
					target[base] = held
				end
			end
		end
		if reachable then reachable = correlateGroup(ctx, slot, target, kind, fact.value, block) end
		return reachable
	end
	if kind == ops.F_FIELDEQ or kind == ops.F_FIELDNE then
		if store:kindOf(current) == KIND.any then return true end
		if not ctx.ir.text[fact.field] then return true end
		local literal = facts.constant(ctx, fact.value)
		if literal == 0 then return true end
		-- A comparison on one field of a single value narrows the field, not the value: the base
		-- is unchanged and the field's own literal fact (emitted beside this one) does the work.
		-- A `~=` the only member cannot satisfy is the exception: it rules the value out.
		if store:kindOf(current) ~= KIND.union then
			if kind == ops.F_FIELDNE
				and not memberFits(ctx, store, current, fact.field, literal, false) then
				return keep(ctx, slot, target, store:neverType())
			end
			return true
		end
		local keepMember = kind == ops.F_FIELDEQ
		return keep(ctx, slot, target,
			discriminate(ctx, current, fact.field, literal, keepMember))
	end
	if kind == ops.F_PREDICATE then
		local callee = ctx.callCallee[fact.aux]
		local predicates = callee ~= 0 and store:predicatesOf(callee) or nil
		local predicate
		if predicates then
			for predicateIndex = 1, #predicates do
				if predicates[predicateIndex].index == fact.value then
					predicate = predicates[predicateIndex]
					break
				end
			end
		end
		if not predicate then
			-- The callee declares no predicate for this parameter; the fact proves nothing.
			return true
		end
		local onTrue = edgeKind ~= ops.EK_FALSE
		if store:kindOf(predicate.type) == KIND.stringLiteral then
			local nameId = store:nameId(store:textOf(predicate.type) or "")
			local narrowed = onTrue and store:filterByTypeName(current, nameId) or store:removeByTypeName(current, nameId)
			return keep(ctx, slot, target, narrowed)
		end
		if onTrue then
			return keep(ctx, slot, target, store:intersect(current, predicate.type))
		end
		return keep(ctx, slot, target, store:excludeType(current, predicate.type))
	end
	return true
end

---@param ctx lye.check.Context
---@param target ffi.array<ffi.uint32_t>
---@param start integer
---@param length integer
---@param edgeKind integer
---@param block integer?
---@return boolean reachable
function facts.applyRange(ctx, target, start, length, edgeKind, block)
	-- Most edges carry one fact; the loop is what makes this a recording the JIT cannot keep.
	if length == 1 then return facts.apply(ctx, start, target, edgeKind, block) end
	for offset = 0, length - 1 do
		if not facts.apply(ctx, start + offset, target, edgeKind, block) then return false end
	end
	return true
end

---@param ctx lye.check.Context
---@param index integer
---@return integer
function facts.constant(ctx, index)
	local ir = ctx.ir
	local store = ctx.store
	local kind = ir.constKind[index]
	if kind == ops.K_NIL then return store:nilType() end
	if kind == ops.K_TRUE then return store:booleanLiteral(true) end
	if kind == ops.K_FALSE then return store:booleanLiteral(false) end
	if kind == ops.K_NUMBER then
		local text = ir.text[ir.constText[index]]
		return store:numberLiteral(ir.constNumber[index], text)
	end
	if kind == ops.K_STRING then
		return store:stringLiteral(ir.text[ir.constString[index]] or "")
	end
	if kind == ops.K_RAW then
		-- A number literal with a `ULL`/`LL` suffix is cdata at runtime, not a Lua number:
		-- `0xffffffffffffffffULL` has no Lua number that holds it. It is the C number the
		-- definitions describe, so arithmetic on it stays cdata and it stands where a cdata is
		-- wanted.
		local held = sig.typeOfText(ctx.ws, ctx.file, "ffi.cnum*", ctx.fn ~= 0 and ctx.fn or 0)
		if held ~= nil and held ~= 0 then return held end
		return store:cdataType()
	end
	return store:anyType()
end

return facts
