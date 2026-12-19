--[[
	Re-interning a local type into the global range.

	A local store's rows die with the store, so a signature or a module export that is persisted
	must name global ids. The walk copies through the global constructors, which interning makes
	idempotent: an exported type that already exists globally comes back as its existing id.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local NAME = kind.NAME
local FLAG = kind.FLAG
local LOCAL_BASE = kind.LOCAL_BASE

local Methods = store.Methods
local kindOf = store.kindOf
local flagsOf = store.flagsOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf
local classDef = store.classDef
local textOf = store.textOf
local valueOf = store.valueOf
local aOf = store.aOf
local bOf = store.bOf
local cOf = store.cOf
local dOf = store.dOf
local fileName = require("lye-types.names").nameText

local exported

---@param st lye.types.Store
---@param target lye.types.Store
---@param id integer
---@param memo table<integer, integer>
---@return integer
local function exportId(st, target, id, memo)
	if id < LOCAL_BASE then return id end
	local found = memo[id]
	if found then return found end
	return exported(st, target, id, memo)
end

---@param st lye.types.Store
---@param target lye.types.Store
---@param id integer
---@param memo table<integer, integer>
---@return integer
exported = function(st, target, id, memo)
	if id < LOCAL_BASE then return id end
	local cached = memo[id]
	if cached then return cached end
	local typeKind = kindOf(st, id)
	if typeKind == KIND["nil"] or typeKind == KIND.boolean or typeKind == KIND.number
		or typeKind == KIND.integer or typeKind == KIND.string or typeKind == KIND.any
		or typeKind == KIND.never or typeKind == KIND.error or typeKind == KIND.void
		or typeKind == KIND.table or typeKind == KIND.thread or typeKind == KIND.userdata
		or typeKind == KIND.lightuserdata or typeKind == KIND.cdata or typeKind == KIND.bool then
		return target:primitive(NAME[typeKind] --[[@as string]])
	end
	if typeKind == KIND.unknown then
		local flags = flagsOf(st, id)
		if flags == 0 then return target:unknownType() end
		return store.scalarFlags(target, KIND.unknown, flags)
	end
	if typeKind == KIND.booleanLiteral then
		return target:booleanLiteral(bit.band(flagsOf(st, id), FLAG.VALUE_TRUE) ~= 0)
	end
	if typeKind == KIND.numberLiteral then
		return target:numberLiteral(valueOf(st, id), textOf(st, id))
	end
	if typeKind == KIND.stringLiteral then return target:stringLiteral(textOf(st, id) --[[@as string]]) end
	if typeKind == KIND.extern then return target:extern(textOf(st, id) --[[@as string]]) end
	if typeKind == KIND.infer then return target:infer(textOf(st, id) --[[@as string]]) end
	if typeKind == KIND.generic then
		local constraint = aOf(st, id)
		return target:genericParam(textOf(st, id) --[[@as string]],
			constraint ~= 0 and exportId(st, target, constraint, memo) or nil,
			bit.band(flagsOf(st, id), FLAG.VARIADIC) ~= 0)
	end
	if typeKind == KIND.alias then
		local decl = store.declOf(st, id)
		local fileId = store.declFileOf(st, decl)
		local file = fileId ~= 0 and fileName(fileId) or nil
		local out = target:alias(textOf(st, id) --[[@as string]], file, bit.band(flagsOf(st, id), FLAG.OPAQUE) ~= 0)
		memo[id] = out
		local argCount = store.Methods.aliasArgCount(st, id)
		if argCount > 0 then
			-- The declaration's binding is exported once, when the plain reference is reached;
			-- an application carries its own substituted arguments.
			local names, args = {}, {}
			for index = 1, argCount do
				names[index] = fileName(store.Methods.aliasNameAt(st, id, index))
				args[index] = exportId(st, target, store.Methods.aliasArgAt(st, id, index), memo)
			end
			out = target:aliasApply(out, names, args)
			memo[id] = out
			return out
		end
		local body = st:aliasBody(id)
		if body then target:defineAlias(out, exportId(st, target, body, memo)) end
		return out
	end
	if typeKind == KIND.class then
		local decl = store.declOf(st, id)
		local fileId = store.declFileOf(st, decl)
		local file = fileId ~= 0 and fileName(fileId) or nil
		local args = {}
		for index = 1, vecCount(st, 1, id) do
			args[index] = exportId(st, target, vecAt(st, 1, id, index), memo)
		end
		local flags = flagsOf(st, id)
		local out = target:classType(textOf(st, id) --[[@as string]], args, nil, nil, file, nil,
			bit.band(flags, FLAG.INTERFACE) ~= 0)
		memo[id] = out
		-- The declaration's generic definition: instances substitute it on read.
		local def = store.declDefOf(st, decl) or nil
		if def then
			local fields = {}
			for index = 1, #def.names do
				fields[def.names[index]] = exportId(st, target, store.defTypeAt(def, index), memo)
			end
			local parents = {}
			for index = 1, #def.parentIds do
				parents[index] = exportId(st, target, def.parentIds[index], memo)
			end
			local indexSignature = indexOf(st, id)
			local mappedIndex
			if indexSignature then
				mappedIndex = {
					key = indexSignature.key,
					keyType = indexSignature.keyType and exportId(st, target, indexSignature.keyType, memo) or nil,
					type = exportId(st, target, indexSignature.type, memo),
					total = indexSignature.total or nil,
				}
			end
			target:defineClass(out, fields, parents, mappedIndex, nil, def.meta)
		end
		return out
	end
	if typeKind == KIND.array then
		return target:array(exportId(st, target, aOf(st, id), memo))
	end
	if typeKind == KIND.length then
		return target:length(exportId(st, target, aOf(st, id), memo))
	end
	if typeKind == KIND.keyof then
		return target:keyof(exportId(st, target, aOf(st, id), memo))
	end
	if typeKind == KIND.indexed then
		return target:indexedAccess(exportId(st, target, aOf(st, id), memo),
			exportId(st, target, bOf(st, id), memo))
	end
	if typeKind == KIND.operation then
		return target:operation(textOf(st, id) --[[@as string]], exportId(st, target, aOf(st, id), memo),
			exportId(st, target, bOf(st, id), memo))
	end
	if typeKind == KIND.mapped then
		return target:mapped(textOf(st, id) --[[@as string]], exportId(st, target, aOf(st, id), memo),
			exportId(st, target, bOf(st, id), memo))
	end
	if typeKind == KIND.conditional then
		return target:conditional(exportId(st, target, aOf(st, id), memo),
			exportId(st, target, bOf(st, id), memo),
			exportId(st, target, cOf(st, id), memo),
			exportId(st, target, dOf(st, id), memo))
	end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		local members = {}
		for index = 1, vecCount(st, 1, id) do
			members[index] = exportId(st, target, vecAt(st, 1, id, index), memo)
		end
		if typeKind == KIND.union then return target:union(members) end
		return target:intersection(members)
	end
	if typeKind == KIND.object then
		local fields = {}
		for index = 1, fieldCount(st, id) do
			fields[fieldNameAt(st, id, index)] = exportId(st, target, fieldTypeAt(st, id, index), memo)
		end
		local indexSignature = indexOf(st, id)
		local mappedIndex
		if indexSignature then
			mappedIndex = {
				key = indexSignature.key,
				keyType = indexSignature.keyType and exportId(st, target, indexSignature.keyType, memo) or nil,
				type = exportId(st, target, indexSignature.type, memo),
				total = indexSignature.total or nil,
			}
		end
		local flags = flagsOf(st, id)
		return target:object(fields, mappedIndex, bit.band(flags, FLAG.INFERRED))
	end
	if typeKind == KIND.fn then
		local variadic = dOf(st, id)
		local params = {}
		for index = 1, vecCount(st, 1, id) do
			params[index] = exportId(st, target, vecAt(st, 1, id, index), memo)
		end
		local values = {}
		for index = 1, vecCount(st, 2, id) do
			values[index] = exportId(st, target, vecAt(st, 2, id, index), memo)
		end
		local overloads
		if vecCount(st, 3, id) > 0 then
			overloads = {}
			for index = 1, vecCount(st, 3, id) do
				overloads[index] = exportId(st, target, vecAt(st, 3, id, index), memo)
			end
		end
		local constraints = {}
		local writtenConstraints = store.constraintsOf(st, id)
		if writtenConstraints then
			for name, constraint in pairs(writtenConstraints) do
				constraints[name] = constraint ~= 0 and exportId(st, target, constraint, memo) or 0
			end
		end
		local options = store.fnFlagOptions(flagsOf(st, id))
		options.predicates = store.predicatesOf(st, id)
		options.variadic = variadic ~= 0 and exportId(st, target, variadic, memo) or nil
		options.generics = store.genericsOf(st, id)
		options.constraints = constraints
		options.consts = store.constsOf(st, id)
		options.overloads = overloads
		return target:fn(params, values, options)
	end
	if typeKind == KIND.template then
		local list = store.templatePartsOf(st, id)
		local parts = {}
		for index = 1, #list do
			local part = list[index]
			if type(part) == "number" then
				parts[index] = exportId(st, target, part, memo)
			else
				parts[index] = part
			end
		end
		return target:template(parts)
	end
	return id
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function exportType(st, id)
	if id < LOCAL_BASE then return id end
	return exported(st, st.global or st, id, {})
end

Methods.exportType = exportType
Methods.export = exportType

return {
	export = exportType,
}
