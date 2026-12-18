--[[
The built-in `Self` annotation type is a generic variable bound to the receiver's actual class.
Inside a class method (or a function-typed class field) it is resolved through an implicit
generic parameter constrained to the declaring class; a method call binds that variable from its
receiver, so a base method returning `Self` returns the subclass when called on one.
]]

local columns = require("lye-skeleton.columns")
local context = require("lye-signature.context")
local kind = require("lye-types.kind")
local signatureState = require("lye-signature.state")

local KIND = kind.KIND
local FLAG = kind.FLAG

---@class lye.sig.SelfTypeApi
local selfType = {}

--- Whether a written type text names `Self` as an identifier of its own.
---@param text string?
---@return boolean
function selfType.mentions(text)
	return type(text) == "string"
		and text:find("%f[%w_]Self%f[^%w_]") ~= nil
end

---@param record lye.skeleton.Function
---@return boolean
local function hasWrittenSelf(record)
	for index = 1, columns.annotationGenericCount(record) do
		local name = columns.annotationGeneric(record, index)
		if name == "Self" then return true end
	end
	return false
end

--- Whether the annotations of this function mention `Self`, and `Self` was not explicitly
--- declared as one of its own generics (the legacy spelling).
---@param record lye.skeleton.Function
---@return boolean
function selfType.recordUses(record)
	if hasWrittenSelf(record) then return false end
	local paramCount = columns.paramCount(record)
	for index = 1, paramCount do
		if selfType.mentions(columns.paramTypeText(record, index)) then return true end
	end
	for index = 1, columns.annotationReturnCount(record) do
		if selfType.mentions(columns.annotationReturn(record, index)) then return true end
	end
	for index = 1, columns.annotationOverloadCount(record) do
		if selfType.mentions(columns.annotationOverload(record, index)) then return true end
	end
	if selfType.mentions(columns.annotationVararg(record)) then return true end
	local _, predicateType = columns.annotationPredicate(record)
	if selfType.mentions(predicateType) then return true end
	if selfType.mentions(columns.annotationTypeText(record)) then return true end
	return false
end

--- The class type that constrains `Self` for a record whose method belongs to a class.
---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.skeleton.Function
---@return integer
function selfType.receiverClass(ws, file, record)
	if record == nil or record.className == nil then return 0 end
	local className = record.className
	local fields = signatureState.get("fields")
	local receiver = fields.receiverOf(ws, file, record)
	if receiver ~= 0 then return receiver end
	local recordFile = ws.files[file]
	local classIndex = recordFile and (recordFile.classByName[className]
		or recordFile.classByName[className:match("([^%.]+)$") or ""])
	local class = classIndex and recordFile.skeleton.classes[classIndex]
	if class == nil then return 0 end
	return fields.classOf(ws, file, class.name)
end

--- The class `Self` is constrained to for a method: normally its declaring class, but for a
--- method table (`methods.__index = methods`, used by `setmetatable(instance, Methods)`) it is
--- the instance class that uses that table. Then `function Methods:m` and a declared
--- `---@param self Self` see the StyleBuilder-style instance fields, while a call still binds
--- the receiver's actual subclass.
---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.skeleton.Function?
---@param classIndex integer?
---@param class lye.skeleton.Class?
---@return integer
function selfType.constraintClass(ws, file, record, classIndex, class)
	local recordFile = ws.files[file]
	if recordFile == nil then return 0 end
	local classType = class and recordFile.classId and classIndex
		and recordFile.classId[classIndex] or 0
	if classType == 0 and record ~= nil then
		classType = selfType.receiverClass(ws, file, record)
	end
	if class == nil then return classType end
	local ownerLocal = class.ownerLocal
	if ownerLocal == nil then return classType end
	local skeleton = recordFile.skeleton
	local localName = columns.fileLocalName(skeleton, ownerLocal)
	local tableIndex = localName and recordFile.tableByName[localName] or 0
	if tableIndex == 0 then return classType end
	for index = 1, #skeleton.classes do
		local other = skeleton.classes[index]
		if other ~= class and other.methodTable == tableIndex then
			local otherType = recordFile.classId and recordFile.classId[index] or 0
			if otherType == 0 then
				otherType = signatureState.get("fields").classOf(ws, file, other.name)
			end
			if otherType ~= 0 then return otherType end
		end
	end
	return classType
end

--- Add the implicit Self generic to the current parse frame. The caller has already pushed the
--- class's generic frame; written generics added afterwards shadow this one by name.
---@param ws lye.sig.Workspace
---@param constraint integer
---@return integer
function selfType.addScope(ws, constraint)
	local id = ws.store:genericParam("Self", constraint ~= 0 and constraint or nil)
	context.addGeneric(ws.store:nameId("Self"), id)
	return id
end

local wrapType

---@param st lye.types.Store
---@param id integer
---@return boolean
local function kindOfFn(st, id)
	return st:kindOf(id) == KIND.fn
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function storeHasSelfGeneric(st, id)
	local nameIds = st:genericNamesOf(id)
	if nameIds == nil then return false end
	for index = 1, #nameIds do
		if st:nameTextOf(nameIds[index]) == "Self" then return true end
	end
	return false
end

--- Copy a function with the implicit Self generic added to its declaration. Existing parameters,
--- returns, flags, overloads, predicates and other generics are kept in place.
---@param st lye.types.Store
---@param id integer
---@param selfGeneric integer
---@return integer
local function wrapFn(st, id, selfGeneric)
	if kindOfFn(st, id) and storeHasSelfGeneric(st, id) then return id end
	local paramCount = st:vecCount(1, id)
	local params = {}
	for index = 1, paramCount do params[index] = st:vecAt(1, id, index) end
	local returnCount = st:vecCount(2, id)
	local returns = {}
	for index = 1, returnCount do returns[index] = st:vecAt(2, id, index) end
	local overloads
	local overloadCount = st:vecCount(3, id)
	if overloadCount > 0 then
		overloads = {}
		for index = 1, overloadCount do
			overloads[index] = wrapType(st, st:vecAt(3, id, index), selfGeneric)
		end
	end
	local generics, order = {}, {}
	local nameIds = st:genericNamesOf(id)
	if nameIds ~= nil then
		for index = 1, #nameIds do
			local name = st:nameTextOf(nameIds[index])
			if name ~= nil then
				generics[name] = true
				order[#order + 1] = name
			end
		end
	end
	if generics.Self then return id end
	generics.Self = true
	order[#order + 1] = "Self"
	local constraints = {}
	local existingConstraints = st:constraintsOf(id)
	if existingConstraints ~= nil then
		for name, value in pairs(existingConstraints) do constraints[name] = value end
	end
	local constraint = selfGeneric ~= 0 and st:wordAt(selfGeneric, 0) or 0
	if constraint ~= 0 then constraints.Self = constraint end
	local consts
	local existingConsts = st:constsOf(id)
	if existingConsts ~= nil then
		consts = {}
		for name, value in pairs(existingConsts) do consts[name] = value end
	end
	local variadic = st:hasFlag(id, FLAG.VARIADIC)
	return st:fn(params, returnCount > 0 and returns or nil, {
		isVariadic = variadic,
		isSpread = st:hasFlag(id, FLAG.SPREAD),
		method = st:hasFlag(id, FLAG.METHOD),
		receiver = st:hasFlag(id, FLAG.RECEIVER),
		implicitSelf = st:hasFlag(id, FLAG.IMPLICIT_SELF),
		noescape = st:hasFlag(id, FLAG.NOESCAPE),
		async = st:hasFlag(id, FLAG.ASYNC),
		deprecated = st:hasFlag(id, FLAG.DEPRECATED),
		nodiscard = st:hasFlag(id, FLAG.NODISCARD),
		variadic = variadic and st:wordAt(id, 3) or nil,
		generics = generics,
		genericOrder = order,
		constraints = constraints,
		consts = consts,
		overloads = overloads,
		predicates = st:predicatesOf(id),
		extraFlags = st:hasFlag(id, FLAG.NEVER_CANDIDATE) and FLAG.NEVER_CANDIDATE or 0,
	}, paramCount)
end

--- Add the Self generic to a parsed field type: a function-typed field declares the generic on
--- its callable, and a union or intersection wraps the callable members that hold it.
---@param st lye.types.Store
---@param id integer
---@param selfGeneric integer
---@return integer
wrapType = function(st, id, selfGeneric)
	if id == 0 or selfGeneric == 0 then return id end
	local typeKind = st:kindOf(id)
	if typeKind == KIND.fn then return wrapFn(st, id, selfGeneric) end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		local count = st:vecCount(1, id)
		local members = {}
		local changed = false
		for index = 1, count do
			local member = st:vecAt(1, id, index)
			local wrapped = wrapType(st, member, selfGeneric)
			members[index] = wrapped
			if wrapped ~= member then changed = true end
		end
		if not changed then return id end
		if typeKind == KIND.union then return st:union(members, count) end
		return st:intersection(members, count)
	end
	return id
end

selfType.wrap = wrapType
selfType.wrapFn = wrapFn

return selfType
