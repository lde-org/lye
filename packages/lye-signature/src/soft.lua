--[[
	The shallow evaluator over skeleton expression roots.

	A root is an integer slot into the skeleton's flat expression pool. Evaluation is iterative:
	root-local node ids are pre-order, so descending ids visits every child before its parent, and
	one node's subtree is a contiguous range: asking for one node evaluates that range only. The
	cost of a root is linear in the source it was written with, so no answer is cut by its size.
	The only recursion is a name whose value is another expression root, bounded by the nesting cap.
]]

local types = require("lye-types")
local columns = require("lye-skeleton.columns")
local query = require("lye-signature.query")
local context = require("lye-signature.context")
local exprKinds = require("lye-skeleton.expr")
local ffiDialect = require("lye-signature.ffi")
local patternResults = require("lye-signature.pattern")
local signatureState = require("lye-signature.state")
local exprRead = require("lye-signature.expr_read")
local constArgument = require("lye-signature.const_argument")

local kindAt, childAt, textAt, listAt, listLength = exprRead.kindAt, exprRead.childAt, exprRead.textAt, exprRead.listAt, exprRead.listLength
local requiredNameAt = exprRead.requiredNameAt

---@class lye.sig.SoftApi
local soft = {}
local EXPR = exprKinds.EXPR
local REF = exprKinds.REF
soft.EXPR, soft.REF = EXPR, REF
local MAX_NESTED = 8
-- Local summaries open their own nesting budget like a query does, so an answer cannot depend
-- on how deep its caller was already evaluating. Total stack depth still needs its own bound.
local MAX_TOTAL_NESTED = 96

---@class lye.sig.SoftState
---@field ws lye.sig.Workspace
---@field file integer
---@field fn integer
---@field root integer
---@field skeleton lye.skeleton.Skeleton
---@field value integer[]
---@field skip table<integer, boolean>
---@field guardStart integer?
---@field guardCount integer?
---@field depth integer

---@type lye.sig.SoftState[]
local states = {}
local nest = query.softNest
-- Function-local summaries being evaluated up the stack. A write that reads the name it writes
-- (`s = s * 2`, `size = size + n`) reaches its own summary; that edge is the cycle's bottom, so
-- the member is `never` and the initializer decides the name's type instead of `any`.
local activeLocal = {}
-- The function-local summaries that `MAX_TOTAL_NESTED` cut inside the outermost one, innermost
-- first. `held` answers a second read of a cut one, so a chain is walked once.
---@type { depth: integer, cuts: integer, rounds: integer, held: table<integer, integer>, pending: integer[] }
local deep = { depth = 0, cuts = 0, rounds = 0, held = {}, pending = {} }
local MAX_SETTLE_ROUNDS = 64

--- Drop the evaluator's per-depth value tables and nesting after a finished (or aborted) tree.
--- Every entry is keyed by node index of one skeleton, so a value the previous tree left behind
--- would answer for a different tree's node.
---@return nil
--- Drop the per-depth tables entirely (not just their entries) when a workspace closes: a table
--- keyed by expression-node ids keeps its array part after the entries are cleared.
---@return nil
function soft.release()
	for depth = 1, #states do states[depth] = nil end
	nest.depth = 0
	nest.base = 0
end

---@return nil
function soft.resetState()
	activeLocal = {}
	deep.depth = 0
	nest.depth = 0
	nest.base = 0
end

--- Build a table type with its fields in name order. A prelude encodes its type graph, so an
--- object built from a `pairs` walk would differ between two runs of the generator.
---@param store lye.types.Store
---@param values table<string, integer>
---@param index { key: string, keyType: integer?, type: integer }?
---@param flags integer?
---@return integer
local function objectFields(store, values, index, flags)
	local names = {}
	for name in pairs(values) do names[#names + 1] = name end
	table.sort(names)
	---@type integer[]
	local nameIds = {}
	---@type integer[]
	local typeIds = {}
	for position = 1, #names do
		nameIds[position] = store:nameId(names[position])
		typeIds[position] = values[names[position]]
	end
	return store:objectOf(#names, nameIds, typeIds, index, flags)
end

---@param pool lye.skeleton.ExprPool
---@param index integer
---@param label string
---@return integer
local function poolIndex(pool, index, label)
	return index
end

---@param pool lye.skeleton.ExprPool
---@param root integer
---@param node integer
---@param label string
---@return integer
local function poolSlot(pool, root, node, label)
	return root + node - 1
end


--- One semantic argument of a call. A method call's explicit list leaves the receiver out, so
--- semantic argument `n` is explicit argument `n - 1`; a dot call's list is the semantic list.
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param semantic integer
---@return integer
local function callArgument(skeletonTable, root, node, semantic)
	local kind = kindAt(skeletonTable, root, node)
	local explicit = kind == EXPR.methodCall and semantic - 1 or semantic
	if explicit < 1 or explicit > listLength(skeletonTable, root, node) then return 0 end
	return listAt(skeletonTable, root, node, explicit)
end

--- Read the literal pattern written at argument 2 of a string-library call, when it has one.
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return { captures: integer, positions: boolean[], infallible: boolean }? info
---@return boolean plain whether `find` was called with its plain flag set
local function patternCallInfo(skeletonTable, root, node)
	local kind = kindAt(skeletonTable, root, node)
	if kind ~= EXPR.call and kind ~= EXPR.methodCall then return nil, false end
	local patternNode = callArgument(skeletonTable, root, node, 2)
	if patternNode == 0 or kindAt(skeletonTable, root, patternNode) ~= EXPR.stringLiteral then
		return nil, false
	end
	local text = textAt(skeletonTable, root, patternNode)
	if text == nil then return nil, false end
	local captures, positions, infallible, malformed = patternResults.read(text)
	if malformed then return nil, false end
	local info = { captures = captures, positions = positions, infallible = infallible }
	local plainNode = callArgument(skeletonTable, root, node, 4)
	local plain = plainNode ~= 0 and kindAt(skeletonTable, root, plainNode) == EXPR.trueLiteral
	return info, plain
end

--- The pattern call's type at one result position, or nil when the node is not one of the string
--- library's pattern calls. The callee/method type id is matched against the prelude string
--- library, so a shadowing local or a user table's `match` field keeps its own answer.
---@param ws lye.sig.Workspace
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param position integer
---@param calleeType integer
---@param baseValue integer
---@param methodType integer
---@param info { captures: integer, positions: boolean[], infallible: boolean }
---@param plain boolean
---@return integer?
local function patternCallValue(ws, skeletonTable, root, node, position, calleeType, baseValue, methodType, info, plain)
	local kind = kindAt(skeletonTable, root, node)
	local subject
	if kind == EXPR.methodCall then
		if baseValue == 0 then return nil end
		local baseKind = ws.store:kindOf(baseValue)
		if baseKind ~= types.KIND.string and baseKind ~= types.KIND.stringLiteral then return nil end
		subject = patternResults.subjectFor(ws, methodType)
	else
		subject = patternResults.subjectFor(ws, calleeType)
	end
	if subject == nil then return nil end
	if subject == "find" and plain then
		info = { captures = 0, positions = {}, infallible = false }
	end
	local values = patternResults.values(ws.store, subject, info)
	return values[position] or ws.store:nilType()
end

---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function refAt(skeletonTable, root, node)
	local ref = skeletonTable.pool.ref[poolSlot(skeletonTable.pool, root, node, "ref")]
	return ref ~= 0 and ref or REF.global
end

---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function refIndexAt(skeletonTable, root, node)
	return skeletonTable.pool.refIndex[poolSlot(skeletonTable.pool, root, node, "refIndex")]
end

--- The function that declares the parameter a `REF.param` names, recorded by the skeleton from
--- the declaration identity (not matched by name).
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function refFuncAt(skeletonTable, root, node)
	return skeletonTable.pool.refFunc[poolSlot(skeletonTable.pool, root, node, "refFunc")]
end

--- The `ffi` dialect call a callee expression names, or nil. The base must be the prelude module:
--- a local `require("ffi")` bound, or the global the definitions declare. A local table that
--- merely shares the name is not the dialect.
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param callee integer
---@return string?
local function ffiCallNameOf(skeletonTable, root, callee)
	if kindAt(skeletonTable, root, callee) ~= EXPR.field then return nil end
	local base = childAt(skeletonTable, root, callee, "a")
	if base == 0 or kindAt(skeletonTable, root, base) ~= EXPR.name then return nil end
	if textAt(skeletonTable, root, base) ~= "ffi" then return nil end
	local field = textAt(skeletonTable, root, callee)
	if not field or not ffiDialect.callNames[field] then return nil end
	local refKind = refAt(skeletonTable, root, base)
	if refKind == REF.moduleLocal then
		local index = refIndexAt(skeletonTable, root, base)
		if index < 1 or index > columns.fileLocalCount(skeletonTable) or columns.fileLocalRequireName(skeletonTable, index) ~= "ffi" then
			return nil
		end
	elseif refKind ~= REF.global then
		return nil
	end
	return field
end

---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@return integer
function soft.exprKind(ws, file, root, node)
	return kindAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@return string?
function soft.exprText(ws, file, root, node)
	return textAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node)
end

--- The binding kind of a name expression: `EXPR.REF` param, moduleLocal, functionLocal,
--- global or self. Only meaningful when `exprKind` is `EXPR.name`.
---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@return integer
function soft.exprRef(ws, file, root, node)
	return refAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node)
end

--- The declared local, parameter or summary slot a name expression binds to.
---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@return integer
function soft.exprRefIndex(ws, file, root, node)
	return refIndexAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node)
end

--- The function that declares a parameter or function local a name expression binds to.
---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@return integer
function soft.exprRefFunc(ws, file, root, node)
	return refFuncAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node)
end

--- One operand of an expression node, as a node id relative to the same root.
---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@param column "a"|"b"|"c"
---@return integer
function soft.exprChild(ws, file, root, node, column)
	return childAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node, column)
end


--- Bind every workspace class a field read can reach through `base` (directly, or as a member
--- of a union, intersection or alias) before the kernel reads its definition. An unbound class
--- has no fields yet, so reading it directly made the answer depend on whether some earlier
--- query happened to bind it.
---@param ws lye.sig.Workspace
---@param base integer
---@param depth integer
local function bindReachable(ws, base, depth)
	if depth > 4 then return end
	local store = ws.store
	local typeKind = store:kindOf(base)
	if typeKind == types.KIND.class then
		local fields = signatureState.get("fields")
		local owner, classIndex = fields.sourceOf(ws, base, ws.store)
		if owner ~= 0 then signatureState.get("fields").classFieldsFor(ws, owner, classIndex) end
	elseif typeKind == types.KIND.union or typeKind == types.KIND.intersection then
		for index = 1, store:vecCount(1, base) do bindReachable(ws, store:vecAt(1, base, index), depth + 1) end
	elseif typeKind == types.KIND.alias then
		local body = store:aliasBody(base)
		if body then bindReachable(ws, body, depth + 1) end
	elseif typeKind == types.KIND.generic then
		local constraint = store:aOf(base)
		if constraint ~= 0 and constraint ~= base then bindReachable(ws, constraint, depth + 1) end
	end
end

--- A generic value is read through its written constraint: a chain returning `Self: Builder`
--- reads the next method from the builder.
---@param store lye.types.Store
---@param base integer
---@return integer
local function constraintBase(store, base)
	for _ = 1, 16 do
		if store:kindOf(base) ~= types.KIND.generic then return base end
		local constraint = store:aOf(base)
		if constraint == 0 or constraint == base then return base end
		base = constraint
	end
	return base
end

---@param ws lye.sig.Workspace
---@param file integer
---@param base integer
---@param name string
---@return integer
local function fieldType(ws, file, base, name)
	if base == 0 then return ws.store:anyType() end
	base = constraintBase(ws.store, base)
	local typeKind = ws.store:kindOf(base)
	if typeKind == types.KIND.error then return base end
	local fields = signatureState.get("fields")
	local owner, classIndex = fields.sourceOf(ws, base, ws.store)
	if owner ~= 0 then
		local found = fields.fieldOf(ws, owner, classIndex, name)
		if found ~= 0 then return fields.instanceField(ws, base, found, ws.store) end
		return ws.store:anyType()
	end
	bindReachable(ws, base, 0)
	local found = ws.store:fieldOf(base, name)
	return found or ws.store:anyType()
end

---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@return integer
local function tableSource(ws, file, root, node)
	if node == 0 or kindAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node) ~= EXPR.name then return 0 end
	local text = textAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, node)
	if not text then return 0 end
	return (ws.files[file] --[[@as lye.sig.File]]).tableByName[text] or 0
end

--- Whether a class record is a class *value* rather than a plain table the skeleton also named
--- (the second argument of `setmetatable` and every `function t.f` base create a class record).
--- Only a class with declarations, writes or named methods carries the instance shape a caller
--- reads; an empty record is a bare metatable object.
---@param skeleton lye.skeleton.Skeleton
---@param classIndex integer
---@return boolean
local function classIsValue(skeleton, classIndex)
	local class = skeleton.classes[classIndex]
	if not class then return false end
	if class.declaredBy == "annotation" or class.annotatedLocal ~= nil then return true end
	if #class.fields > 0 or #class.selfWrites > 0 then return true end
	for index = 1, #skeleton.functions do
		if skeleton.functions[index].className == class.name then return true end
	end
	return false
end

--- The class a `setmetatable(t, C)` metatable names. A `---@class lde.Lockfile` written above a
--- module local is registered under its full name while the code names the local (`Lockfile`);
--- the class's `annotatedLocal` links the two.
---@param record lye.sig.File
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer classIndex
local function metatableClassIndex(record, skeleton, root, node)
	local text = textAt(skeleton, root, node)
	if not text then return 0 end
	if refAt(skeleton, root, node) == REF.moduleLocal then
		local localIndex = refIndexAt(skeleton, root, node)
		for index = 1, #skeleton.classes do
			if skeleton.classes[index].annotatedLocal == localIndex then return index end
		end
	end
	return record.classByName[text] or 0
end

--- A field read through a required module answers from the module's own table record, so it
--- depends on one `Q_TFIELD` instead of the whole exported table. Evaluating the export made every
--- field of the module a dependency of every read of one field, which closed module-sized cycles
--- that the settle then answered `unknown`.
---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param base integer
---@param name string
---@return integer the field's type, or 0 when this is not a plain table-module field read
local function requiredModuleField(ws, file, root, base, name)
	local requireName = requiredNameAt(ws, file, (ws.files[file] --[[@as lye.sig.File]]).skeleton, root, base)
	if not requireName then return 0 end
	local target = signatureState.get("module").requiredFile(ws, file, requireName)
	if not target then return 0 end
	local returned = target.skeleton.returnExpr
	local returnExpr = returned and returned.expr
	if not returnExpr or kindAt(target.skeleton, returnExpr, 1) ~= EXPR.name then return 0 end
	local tableName = textAt(target.skeleton, returnExpr, 1)
	local fields = signatureState.get("fields")
	-- A module table with a class of the same name (or `<name>lib`) exports that class: `fs`
	-- returns `fslib`, and its fields are the class's, not the table's.
	local tname = tableName --[[@as string]]
	local classIndex = target.classByName[tname] or target.classByName[tname .. "lib"]
	if classIndex then
		local declared = fields.fieldOf(ws, target.index, classIndex, name)
		if declared ~= 0 then return declared end
	end
	local tableIndex = tableName and target.tableByName[tableName]
	if not tableIndex then return 0 end
	return fields.tableFieldOf(ws, target.index, tableIndex, name)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer
function soft.globalField(ws, file, name)
	local globals = ws.prelude.globals
	if globals ~= 0 then
		local found = ws.store:fieldOf(globals, name)
		if found then return found end
	end
	-- A name the definitions do not declare and no owned file writes is one the user never
	-- defined: its read is the strict `unknown`, not an invented `any`. A global an owned file
	-- writes is that write's value, which the skeleton records (answering `any`).
	local declared = signatureState.get("init").globalOf(ws, name)
	if declared ~= 0 then return declared end
	return ws.store:unknownType()
end

--- The function a callee expression names, without reading a call node's arguments. The
--- protected call types its forwarded callee with this: the call node it sits in belongs to
--- `pcall`, so its argument list is not the callee's.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@param callee integer
---@return integer
local function resolveCalleeTarget(ws, file, fn, root, callee)
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local kind = callee ~= 0 and kindAt(skeleton, root, callee) or 0
	if kind == EXPR.name then
		local text = textAt(skeleton, root, callee)
		local refKind = refAt(skeleton, root, callee)
		if refKind == REF.moduleLocal then
			local index = refIndexAt(skeleton, root, callee)
			if index >= 1 and index <= columns.fileLocalCount(skeleton) then
				local functionIndex = columns.fileLocalFunction(skeleton, index)
				if functionIndex and columns.fileLocalWriteCount(skeleton, index) <= 1 then
					return functionIndex
				end
				if columns.fileLocalWriteCount(skeleton, index) == 1 then
					local init = columns.fileLocalInit(skeleton, index)
					if init == nil then init = columns.fileLocalWriteExpr(skeleton, index, 1) end
					functionIndex = init and soft.functionIndexOf(ws, file, init) or 0
					if functionIndex ~= 0 then return functionIndex end
				end
			end
		elseif refKind == REF.functionLocal then
			local record = skeleton.functions[fn] --[[@as lye.skeleton.Function]]
			local index = refIndexAt(skeleton, root, callee)
			local count = record and columns.localCount(record) or 0
			if count > 0 and index >= 1 and index <= count then
				local init = columns.localInit(record, index)
				local functionIndex = init and soft.functionIndexOf(ws, file, init) or 0
				if functionIndex ~= 0 then return functionIndex end
			end
		end
		if refKind == REF.global and text then
			local fileRecord = ws.files[file] --[[@as lye.sig.File]]
			local owners = fileRecord.fnByOwnerGlobal
			local found = owners and owners[text]
			if found then return found end
		end
	elseif kind == EXPR.field then
		local base = childAt(skeleton, root, callee, "a")
		local field = textAt(skeleton, root, callee)
		if base ~= 0 and kindAt(skeleton, root, base) == EXPR.name and field then
			local baseName = textAt(skeleton, root, base)
			for _, export in ipairs(skeleton.exports) do
				if export.base == baseName and export.field == field and export.functionIndex then
					return export.functionIndex
				end
			end
			for _, tableRecord in ipairs(skeleton.tables) do
				if tableRecord.name == baseName then
					for index = 1, #tableRecord.writes do
						if tableRecord.writes[index] == field then
							local writeRoot = tableRecord.writeExprs[index]
							if writeRoot and kindAt(skeleton, writeRoot, 1) == EXPR.functionLiteral then
								return skeleton.pool.a[poolIndex(skeleton.pool, writeRoot, "a")]
							end
						end
					end
				end
			end
		end
	end
	return 0
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@param node integer
---@return integer
---@return string?
local function resolveCallTarget(ws, file, fn, root, node)
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local callee = childAt(skeleton, root, node, "a")
	local kind = callee ~= 0 and kindAt(skeleton, root, callee) or 0
	if kind == EXPR.name then
		local text = textAt(skeleton, root, callee)
		if text == "require" then
			local args = listLength(skeleton, root, node)
			if args >= 1 then
				local first = listAt(skeleton, root, node, 1)
				if kindAt(skeleton, root, first) == EXPR.stringLiteral then
					return -1, textAt(skeleton, root, first)
				end
			end
		end
	end
	return resolveCalleeTarget(ws, file, fn, root, callee), nil
end


---@param store lye.types.Store
---@param sig integer
---@return integer
local function firstReturn(store, sig)
	if sig == 0 then return store:anyType() end
	local kind = store:kindOf(sig)
	if kind == types.KIND.union then
		local members, count = {}, 0
		for index = 1, store:vecCount(1, sig) do
			local member = store:vecAt(1, sig, index)
			if store:kindOf(member) == types.KIND.fn then
				count = count + 1
				members[count] = firstReturn(store, member)
			end
		end
		if count > 0 then return store:union(members, #(members)) end
		return store:anyType()
	end
	if kind ~= types.KIND.fn then return store:anyType() end
	if store:vecCount(2, sig) == 0 then return store:nilType() end
	return store:vecAt(2, sig, 1)
end

--- The first result of a call, with a deferred `T[K]` read resolved: the declaration's
--- `rawget<T: table, K>(t: T, k: K): T[K]` answers what the key holds, not an indexed type.
---@param store lye.types.Store
---@param sig integer
---@return integer
local function firstReturnAt(store, sig)
	local first = firstReturn(store, sig)
	if store:kindOf(first) == types.KIND.indexed then
		local resolved = store:indexedAccess(store:aOf(first), store:bOf(first))
		if store:kindOf(resolved) ~= types.KIND.indexed then return resolved end
	end
	return first
end

--- Whether a parameter can be left out at a call site. Mirrors `calls.isOptionalParam`: an
--- implicit or settled parameter says nothing about presence, and a nullable one is optional.
---@param store lye.types.Store
---@param id integer
---@return boolean
local function optionalParam(store, id)
	if id == 0 then return true end
	local kind = store:kindOf(id)
	if kind == types.KIND.any or kind == types.KIND.unknown or kind == types.KIND.error then return true end
	return store:containsNil(id)
end

--- Whether a call's argument types fit one overload signature. The checker has the full matcher
--- in `lye-check.calls`; this is the part signature inference needs so a named overload (like
--- `jni.call(..., "float", ...)`) answers its own return instead of the implementation's union.
---@param store lye.types.Store
---@param fn integer
---@param argc integer
---@param argTypes integer[]
---@return boolean
local function overloadAccepts(store, fn, argc, argTypes)
	local params = store:vecCount(1, fn)
	local variadic = store:hasFlag(fn, types.FLAG.VARIADIC)
	local variadicType = variadic and store:kindOf(fn) == types.KIND.fn and store:wordAt(fn, 3) or 0
	local required = 0
	for index = 1, params do
		if not optionalParam(store, store:vecAt(1, fn, index)) then required = index end
	end
	if argc < required then return false end
	local nameIds = store:genericNamesOf(fn)
	local bindings
	if nameIds then
		local names = {}
		for index = 1, #nameIds do names[store:nameTextOf(nameIds[index])] = true end
		local fit
		bindings, fit = store:bind(fn, argTypes, argc)
		if fit == false then return false end
		for name in pairs(names) do
			if bindings[name] == nil then bindings[name] = store:anyType() end
		end
	end
	for index = 1, argc do
		local wanted
		if index <= params then
			wanted = store:vecAt(1, fn, index)
		elseif variadic then
			wanted = variadicType
			if wanted == 0 then wanted = store:anyType() end
		else
			return false
		end
		if bindings then wanted = store:substitute(wanted, bindings) end
		if wanted ~= 0 and not (store:kindOf(wanted) == types.KIND.any and store:hasFlag(wanted, types.FLAG.IMPLICIT))
			and not store:hasInfer(wanted) then
			local have = argTypes[index]
			if have == nil or have == 0 then have = store:anyType() end
			if not store:isAssignable(have, wanted) then return false end
		end
	end
	return true
end

---@param store lye.types.Store
---@param fn integer
---@param argc integer
---@param argTypes integer[]
---@return integer score
---@return boolean strict
local function overloadFit(store, fn, argc, argTypes)
	local params = store:vecCount(1, fn)
	local limit = params < argc and params or argc
	local score, strict = 0, true
	for index = 1, params do
		local pattern = store:vecAt(1, fn, index)
		local kind = store:kindOf(pattern)
		if kind == types.KIND.any or kind == types.KIND.infer then strict = false end
		if index <= limit and (kind == types.KIND.stringLiteral or kind == types.KIND.numberLiteral or kind == types.KIND.booleanLiteral) then
			local have = argTypes[index]
			if have == nil or have == 0 then have = store:anyType() end
			if store:isAssignable(have, pattern) then score = score + 1 end
		end
	end
	return score, strict
end

---@param store lye.types.Store
---@param fn integer
---@param argc integer
---@param argTypes integer[]
---@return boolean
local function overloadComplete(store, fn, argc, argTypes)
	local nameIds = store:genericNamesOf(fn)
	if not nameIds or #nameIds == 0 then return true end
	local bindings, fit = store:bind(fn, argTypes, argc)
	if fit == false then return false end
	local bound = 0
	for index = 1, #nameIds do
		local value = bindings[store:nameTextOf(nameIds[index])]
		if value ~= nil and value ~= 0 then
			local kind = store:kindOf(value)
			if kind ~= types.KIND.unknown and kind ~= types.KIND.any then bound = bound + 1 end
		end
	end
	return bound == #nameIds
end

--- Pick the overload a call's evaluated argument types fit, or the primary signature when none
--- does. Unknown arguments do not select an overload, just as in the checker.
---@param store lye.types.Store
---@param fn integer
---@param argc integer
---@param argTypes integer[]
---@param probing boolean? a partition probe: wildcard arguments do not decide the overload
---@return integer
local function chooseOverload(store, fn, argc, argTypes, probing)
	local overloadCount = store:vecCount(3, fn)
	if overloadCount == 0 then return fn end
	local anyArgument = false
	for index = 1, argc do
		local held = argTypes[index]
		if held ~= nil and held ~= 0 then
			local heldKind = store:kindOf(held)
			if heldKind == types.KIND.unknown or heldKind == types.KIND.error then
				if probing then return 0 end
				return fn
			end
			if heldKind == types.KIND.any and not probing then anyArgument = true end
		end
	end
	local chosen, chosenScore, chosenStrict, chosenComplete = 0, -1, false, false
	for index = 1, overloadCount do
		local candidate = store:vecAt(3, fn, index)
		if candidate ~= 0 and anyArgument and store:vecCount(2, candidate) > 0
			and store:kindOf(store:vecAt(2, candidate, 1)) == types.KIND.never then
			candidate = 0
		end
		if candidate ~= 0 and overloadAccepts(store, candidate, argc, argTypes) then
			local score, strict = overloadFit(store, candidate, argc, argTypes)
			local complete = overloadComplete(store, candidate, argc, argTypes)
			if chosen == 0 or (complete and not chosenComplete)
				or (complete == chosenComplete and (strict and not chosenStrict
					or (strict == chosenStrict and score > chosenScore))) then
				chosen, chosenScore, chosenStrict, chosenComplete = candidate, score, strict, complete
			end
		end
	end
	return chosen ~= 0 and chosen or fn
end

---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
local function mentionsGeneric(store, id, depth)
	if id == 0 or depth > 12 then return false end
	local typeKind = store:kindOf(id)
	if typeKind == types.KIND.generic then return true end
	if typeKind == types.KIND.union or typeKind == types.KIND.intersection then
		for index = 1, store:vecCount(1, id) do
			if mentionsGeneric(store, store:vecAt(1, id, index), depth + 1) then return true end
		end
		return false
	end
	if typeKind == types.KIND.array then return mentionsGeneric(store, store:aOf(id), depth + 1) end
	if typeKind == types.KIND.object then
		for index = 1, store:fieldCount(id) do
			if mentionsGeneric(store, store:fieldTypeAt(id, index), depth + 1) then return true end
		end
	end
	return false
end

--- Narrow call arguments through the never-returning candidates, the same R1 subtraction the
--- checker applies, so a return inferred from `assert(...)` keeps the narrowed generic.
---@param store lye.types.Store
---@param fn integer
---@param argc integer
---@param argTypes integer[]
---@return integer[]
local function narrowNeverArguments(store, fn, argc, argTypes)
	if not store:hasFlag(fn, types.FLAG.NEVER_CANDIDATE) then return argTypes end
	local overloadCount = store:vecCount(3, fn)
	---@type integer[]
	local neverCandidates = {}
	local neverCount = 0
	for index = 0, overloadCount do
		local candidate = index == 0 and fn or store:vecAt(3, fn, index)
		if candidate ~= 0 and store:kindOf(candidate) == types.KIND.fn and store:vecCount(2, candidate) > 0
			and store:kindOf(store:vecAt(2, candidate, 1)) == types.KIND.never then
			if neverCount >= 4 then return argTypes end
			neverCount = neverCount + 1
			neverCandidates[neverCount] = candidate
		end
	end
	if neverCount == 0 then return argTypes end
	local narrowed = {}
	for index = 1, argc do narrowed[index] = argTypes[index] end
	local limit = argc < 4 and argc or 4
	for index = 1, limit do
		local current = narrowed[index]
		if current ~= nil and current ~= 0 and store:kindOf(current) ~= types.KIND.error then
			---@type integer[]
			local removed = {}
			local removedCount = 0
			for candidateIndex = 1, neverCount do
				local candidate = assert(neverCandidates[candidateIndex])
				local param = 0
				if index <= store:vecCount(1, candidate) then
					param = store:vecAt(1, candidate, index)
				elseif store:hasFlag(candidate, types.FLAG.VARIADIC) then
					param = store:variadicOf(candidate)
				end
				if param ~= 0 then
					local paramKind = store:kindOf(param)
					if paramKind ~= types.KIND.any and paramKind ~= types.KIND.unknown and paramKind ~= types.KIND.error
						and not mentionsGeneric(store, param, 0) then
						if paramKind == types.KIND.union then
							for memberIndex = 1, store:vecCount(1, param) do
								local member = store:vecAt(1, param, memberIndex)
								narrowed[index] = member
								if chooseOverload(store, fn, argc, narrowed, true) == candidate then
									removedCount = removedCount + 1
									removed[removedCount] = member
								end
							end
						else
							narrowed[index] = param
							if chooseOverload(store, fn, argc, narrowed, true) == candidate then
								removedCount = removedCount + 1
								removed[removedCount] = param
							end
						end
						narrowed[index] = current
					end
				end
			end
			if removedCount > 0 then
				local unwanted = removedCount == 1 and removed[1] or store:union(removed, removedCount)
				local excluded = store:excludeType(current, unwanted)
				narrowed[index] = excluded ~= nil and excluded or store:neverType()
			end
		end
	end
	return narrowed
end

--- The first result of a call expression, with the matching overload and its generics applied.
---@param store lye.types.Store
---@param callee integer
---@param argc integer
---@param argTypes integer[]
---@return integer
local function callFirstReturn(store, callee, argc, argTypes)
	local args = narrowNeverArguments(store, callee, argc, argTypes)
	local fn = chooseOverload(store, callee, argc, args)
	if store:kindOf(fn) ~= types.KIND.fn then return firstReturnAt(store, fn) end
	if store:genericsOf(fn) then
		local bindings = store:bind(fn, args, argc)
		local names = store:genericNamesOf(fn)
		local constraints = store:constraintsOf(fn)
		if names then
			for index = 1, #names do
				local name = store:nameTextOf(names[index])
				if bindings[name] == nil then bindings[name] = constraints and constraints[name] or store:unknownType() end
			end
		end
		return firstReturnAt(store, store:instantiate(fn, bindings))
	end
	return firstReturnAt(store, fn)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param index integer
---@return integer
local function parameterAt(ws, file, fn, index)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	if not record then return ws.store:anyType() end
	local paramCount = columns.paramCount(record)
	if index < 1 or index > paramCount then return ws.store:anyType() end
	local name, typeText = columns.paramName(record, index), columns.paramTypeText(record, index)
	if name == "..." then return ws.store:anyType() end
	local id = ws.held[ws.implicitAny]
	if typeText and typeText ~= "" then
		context.pushFrame(ws, file)
		local writtenGenericCount = columns.annotationGenericCount(record)
		for genericIndex = 1, writtenGenericCount do
			local genericName, constraintText, _, pack = columns.annotationGeneric(record, genericIndex)
			local constraint = 0
			if constraintText then constraint = context.parseQuiet(constraintText, record.start, record.stop) or 0 end
			context.addGeneric(
				ws.store:nameId(genericName),
				ws.store:genericParam(genericName, constraint ~= 0 and constraint or nil, pack)
			)
		end
		id = context.parseQuiet(typeText, record.start, record.stop) or ws.held[ws.errorUnknown]
		context.popFrame()
	end
	if columns.paramOptional(record, index) then
		id = ws.store:union({ id --[[@as integer]], ws.store:nilType() }, #({ id, ws.store:nilType() }))
	end
	return id --[[@as integer]]
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer
local function receiverAt(ws, file, fn)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	if not record then return ws.store:anyType() end
	local receiver = signatureState.get("fields").receiverOf(ws, file, record)
	return (receiver ~= 0 and receiver or ws.held[ws.implicitAny]) --[[@as integer]]
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer
local function varargAt(ws, file, fn)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	if not record then return ws.store:anyType() end
	local varargTypeText = columns.annotationVararg(record)
	if varargTypeText and varargTypeText ~= "" then
		context.pushFrame(ws, file)
		local writtenGenericCount = columns.annotationGenericCount(record)
		for genericIndex = 1, writtenGenericCount do
			local genericName, constraintText, _, pack = columns.annotationGeneric(record, genericIndex)
			local constraint = 0
			if constraintText then constraint = context.parseQuiet(constraintText, record.start, record.stop) or 0 end
			context.addGeneric(
				ws.store:nameId(genericName),
				ws.store:genericParam(genericName, constraint ~= 0 and constraint or nil, pack)
			)
		end
		local id = context.parseQuiet(varargTypeText, record.start, record.stop) or ws.store:anyType()
		context.popFrame()
		return id
	end
	return ws.held[ws.implicitAny] --[[@as integer]]
end

--- Parse a type text written in a function's body in the scopes that text can name: each
--- enclosing function's generics outermost first, the method's class generics, then the
--- function's own. Quiet: the body check resolves the same text at its declaration and reports
--- there, so this secondary read must not add a finding at the function start.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param text string
---@param start integer
---@param stop integer
---@return integer?
local function parseBodyText(ws, file, fn, text, start, stop)
	local fileRecord = ws.files[file]
	local skeleton = fileRecord and fileRecord.skeleton
	local record = skeleton and skeleton.functions[fn]
	if record == nil then return context.parseQuiet(text, start, stop) end
	local chain = {}
	local parent = record.parent
	while parent and parent ~= 0 do
		chain[#chain + 1] = parent
		parent = skeleton.functions[parent] and skeleton.functions[parent].parent or 0
	end
	-- Outermost first, so a nested name shadows an enclosing one.
	local frames = 0
	for at = #chain, 1, -1 do
		local owner = skeleton.functions[chain[at]] --[[@as lye.skeleton.Function]]
		context.pushFrame(ws, file)
		frames = frames + 1
		if owner.className then
			local classIndex = fileRecord.classByName[owner.className] or fileRecord.classByName[owner.className:match(
				"([^%.]+)$"
			) or ""]
			local class = classIndex and skeleton.classes[classIndex] --[[@as lye.skeleton.Class?]]
			for index = 1, class and #class.generics or 0 do
				local generic = (class --[[@as lye.skeleton.Class]]).generics[index] --[[@as lye.skeleton.Generic]]
				context.addGeneric(ws.store:nameId(generic.name), ws.store:genericParam(generic.name, nil, generic.pack))
			end
		end
		for index = 1, columns.annotationGenericCount(owner) do
			local name, constraintText, _, pack = columns.annotationGeneric(owner, index)
			local constraint = 0
			if constraintText then
				constraint = context.parseQuiet(constraintText, owner.start, owner.stop) or 0
			end
			context.addGeneric(ws.store:nameId(name), ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack))
		end
	end
	context.pushFrame(ws, file)
	frames = frames + 1
	local classIndex = record.className and (fileRecord.classByName[record.className] or fileRecord.classByName[record.className:match(
		"([^%.]+)$"
	) or ""])
	local class = classIndex and skeleton.classes[classIndex] --[[@as lye.skeleton.Class?]]
	for index = 1, class and #class.generics or 0 do
		local generic = class.generics[index] --[[@as lye.skeleton.Generic]]
		context.addGeneric(ws.store:nameId(generic.name), ws.store:genericParam(generic.name, nil, generic.pack))
	end
	for index = 1, columns.annotationGenericCount(record) do
		local name, constraintText, _, pack = columns.annotationGeneric(record, index)
		local constraint = 0
		if constraintText then
			constraint = context.parseQuiet(constraintText, record.start, record.stop) or 0
		end
		context.addGeneric(ws.store:nameId(name), ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack))
	end
	local id = context.parseQuiet(text, start, stop)
	for _ = 1, frames do context.popFrame() end
	return id
end

--- Whether two expression nodes read the same reference location: one name node, or a field
--- chain whose base is a name. A guard fact only narrows the value it is about.
---@param skeletonTable lye.skeleton.Skeleton
---@param rootA integer
---@param nodeA integer
---@param rootB integer
---@param nodeB integer
---@param level integer
---@return boolean
local function sameReference(skeletonTable, rootA, nodeA, rootB, nodeB, level)
	if level > 8 then return false end
	local kindA = kindAt(skeletonTable, rootA, nodeA)
	if kindA ~= kindAt(skeletonTable, rootB, nodeB) then return false end
	if kindA == EXPR.name then
		local refA = refAt(skeletonTable, rootA, nodeA)
		if refA ~= refAt(skeletonTable, rootB, nodeB) then return false end
		if refA == REF.param or refA == REF.moduleLocal or refA == REF.functionLocal then
			return refIndexAt(skeletonTable, rootA, nodeA) == refIndexAt(skeletonTable, rootB, nodeB)
		end
		return (textAt(skeletonTable, rootA, nodeA) or "") == (textAt(skeletonTable, rootB, nodeB) or "")
	end
	if kindA == EXPR.field then
		if (textAt(skeletonTable, rootA, nodeA) or "") ~= (textAt(skeletonTable, rootB, nodeB) or "") then
			return false
		end
		local baseA = childAt(skeletonTable, rootA, nodeA, "a")
		local baseB = childAt(skeletonTable, rootB, nodeB, "a")
		if baseA == 0 or baseB == 0 then return false end
		return sameReference(skeletonTable, rootA, baseA, rootB, baseB, level + 1)
	end
	return false
end

--- The primitive type a written literal has. Narrowing a reference by `x == <literal>` gives this:
--- the branch runs only on values equal to the literal, so a string literal leaves `string`.
---@param ws lye.sig.Workspace
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function literalTypeAt(ws, skeletonTable, root, node)
	local kind = kindAt(skeletonTable, root, node)
	if kind == EXPR.stringLiteral then
		return ws.store:stringLiteral(textAt(skeletonTable, root, node) or "")
	elseif kind == EXPR.numberLiteral then
		local written = textAt(skeletonTable, root, node) or ""
		local value = require("lye-lexer.number").parse(written)
		return value and ws.store:numberLiteral(value, written) or ws.store:numberType()
	elseif kind == EXPR.trueLiteral then
		return ws.store:booleanLiteral(true)
	elseif kind == EXPR.falseLiteral then
		return ws.store:booleanLiteral(false)
	end
	return 0
end

---@param kind integer
---@return boolean
local function isLiteralKind(kind)
	return kind == EXPR.stringLiteral or kind == EXPR.numberLiteral or kind == EXPR.trueLiteral or kind == EXPR.falseLiteral
end

---@param ws lye.sig.Workspace
---@param base integer
---@param literal integer
---@return integer
local function narrowToLiteral(ws, base, literal)
	local store = ws.store
	local widened = store:widenLiterals(literal)
	local baseKind = store:kindOf(base)
	-- `any` is a value the code never said anything about; a guard that compares it to a literal
	-- is the statement about it. A known union keeps only the members that can equal it.
	if baseKind == types.KIND.any or baseKind == types.KIND.unknown then return widened end
	return store:intersect(base, widened)
end

--- Narrow `base` by one guard fact: the condition wrote at an `if` branch, read as a rule over
--- the fact's expression summary. Only the forms whose fact is a statement about one reference
--- distribute over `and`/`or`/`not` without flow state: a bare reference, a nil comparison, an
--- equality with a literal, and the conjunctions/disjunctions that assert the fact on every
--- operand.
---@param ws lye.sig.Workspace
---@param file integer
---@param factRoot integer
---@param node integer
---@param positive boolean the condition evaluated true at the return
---@param valueRoot integer the returned expression's root
---@param valueNode integer its node
---@param base integer
---@param level integer
---@return integer
--- Whether two initializer roots are the same written call. `local a, b = f()` encodes one
--- initializer root per name, so the pcall status/value correlation compares the call's callee
--- and written arguments rather than a root index.
---@param skeletonTable lye.skeleton.Skeleton
---@param rootA integer
---@param rootB integer
---@return boolean
local function sameCallShape(skeletonTable, rootA, rootB)
	if kindAt(skeletonTable, rootA, 1) ~= EXPR.call or kindAt(skeletonTable, rootB, 1) ~= EXPR.call then
		return false
	end
	local calleeA = childAt(skeletonTable, rootA, 1, "a")
	local calleeB = childAt(skeletonTable, rootB, 1, "a")
	if calleeA == 0 or calleeB == 0 then return calleeA == calleeB end
	if kindAt(skeletonTable, rootA, calleeA) ~= kindAt(skeletonTable, rootB, calleeB) then return false end
	if (textAt(skeletonTable, rootA, calleeA) or "") ~= (textAt(skeletonTable, rootB, calleeB) or "") then
		return false
	end
	local baseA = kindAt(skeletonTable, rootA, calleeA) == EXPR.field and childAt(skeletonTable, rootA, calleeA, "a") or 0
	local baseB = kindAt(skeletonTable, rootB, calleeB) == EXPR.field and childAt(skeletonTable, rootB, calleeB, "a") or 0
	if (baseA == 0) ~= (baseB == 0) then return false end
	if baseA ~= 0 and (textAt(skeletonTable, rootA, baseA) or "") ~= (textAt(skeletonTable, rootB, baseB) or "") then
		return false
	end
	local count = listLength(skeletonTable, rootA, 1)
	if count ~= listLength(skeletonTable, rootB, 1) then return false end
	for index = 1, count do
		local argumentA = listAt(skeletonTable, rootA, 1, index)
		local argumentB = listAt(skeletonTable, rootB, 1, index)
		if kindAt(skeletonTable, rootA, argumentA) ~= kindAt(skeletonTable, rootB, argumentB) then
			return false
		end
		if (textAt(skeletonTable, rootA, argumentA) or "") ~= (textAt(skeletonTable, rootB, argumentB) or "") then
			return false
		end
	end
	return true
end

local expressionReturnAt
local callValueAt
local pcallReturnAt

--- The primitive a `type(x) == "…"` test names, or 0 for a kind with no written primitive.
---@param store lye.types.Store
---@param name string
---@return integer
local function primitiveNamed(store, name)
	if name == "nil" then return store:nilType() end
	if name == "boolean" then return store:booleanType() end
	if name == "number" or name == "integer" then return store:numberType() end
	if name == "string" then return store:stringType() end
	if name == "table" then return store:tableType() end
	if name == "function" then return store.functionId or 0 end
	return 0
end

--- The argument of a `type(x)` call that is one side of a `==`/`~=` comparison with a string
--- literal, when that argument is the value this guard is about. The comparator's other side
--- names the Lua kind: `type(x) == "number"`. Answers the argument node, nil for any other call.
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param valueRoot integer
---@param valueNode integer
---@return integer?
local function typeTestSubject(skeletonTable, root, node, valueRoot, valueNode)
	if kindAt(skeletonTable, root, node) ~= EXPR.call then return nil end
	local callee = childAt(skeletonTable, root, node, "a")
	if callee == 0 or kindAt(skeletonTable, root, callee) ~= EXPR.name then return nil end
	if (textAt(skeletonTable, root, callee) or "") ~= "type" then return nil end
	if listLength(skeletonTable, root, node) ~= 1 then return nil end
	local argument = listAt(skeletonTable, root, node, 1)
	if argument == 0 or not sameReference(skeletonTable, root, argument, valueRoot, valueNode, 0) then
		return nil
	end
	return argument
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param factRoot integer
---@param node integer
---@param positive boolean
---@param valueRoot integer
---@param valueNode integer
---@param base integer
---@param level integer
---@return integer
local function narrowByGuard(ws, file, fn, factRoot, node, positive, valueRoot, valueNode, base, level)
	if base == 0 or level > 8 then return base end
	local skeletonTable = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local kind = kindAt(skeletonTable, factRoot, node)
	if kind == EXPR.unary then
		if (textAt(skeletonTable, factRoot, node) or "") == "not" then
			local operand = childAt(skeletonTable, factRoot, node, "a")
			if operand == 0 then return base end
			return narrowByGuard(ws, file, fn, factRoot, operand, not positive, valueRoot, valueNode, base, level + 1)
		end
		return base
	elseif kind == EXPR.binary then
		local op = textAt(skeletonTable, factRoot, node) or ""
		local left = childAt(skeletonTable, factRoot, node, "a")
		local right = childAt(skeletonTable, factRoot, node, "b")
		if op == "and" or op == "&&" then
			-- A false conjunction says nothing about either operand; a true one asserts both.
			if not positive then return base end
			local held = narrowByGuard(ws, file, fn, factRoot, left, true, valueRoot, valueNode, base, level + 1)
			return narrowByGuard(ws, file, fn, factRoot, right, true, valueRoot, valueNode, held, level + 1)
		elseif op == "or" or op == "||" then
			-- A true disjunction says nothing about either operand; a false one denies both.
			if positive then return base end
			local held = narrowByGuard(ws, file, fn, factRoot, left, false, valueRoot, valueNode, base, level + 1)
			return narrowByGuard(ws, file, fn, factRoot, right, false, valueRoot, valueNode, held, level + 1)
		elseif op == "==" or op == "~=" then
			local leftKind = left ~= 0 and kindAt(skeletonTable, factRoot, left) or 0
			local rightKind = right ~= 0 and kindAt(skeletonTable, factRoot, right) or 0
			-- `type(value) == "number"`: the guard proves a Lua kind. A positive test keeps the
			-- members of that kind (and names the primitive an `unknown` must be); a failing one
			-- removes them. Without this the returned `value` stayed `unknown`, so a caller of a
			-- narrowing function saw an operator on a type nothing had narrowed.
			local compared = typeTestSubject(skeletonTable, factRoot, left, valueRoot, valueNode)
			local nameNode = compared ~= nil and right or 0
			if compared == nil then
				compared = typeTestSubject(skeletonTable, factRoot, right, valueRoot, valueNode)
				nameNode = compared ~= nil and left or 0
			end
			if compared ~= nil then
				local nameType = nameNode ~= 0 and literalTypeAt(ws, skeletonTable, factRoot, nameNode) or 0
				local typeName = nameType ~= 0 and ws.store:textOf(nameType) or nil
				if typeName ~= nil then
					local baseKind = ws.store:kindOf(base)
					local held = positive == (op == "==")
					if held then
						if baseKind == types.KIND.unknown or baseKind == types.KIND.error then
							local primitive = primitiveNamed(ws.store, typeName)
							return primitive ~= 0 and primitive or base
						end
						local narrowed = ws.store:filterByTypeName(base, ws.store:nameId(typeName))
						return narrowed ~= nil and narrowed ~= 0 and narrowed or base
					end
					-- Excluding a kind from `unknown` still leaves everything else it may be.
					if baseKind == types.KIND.unknown or baseKind == types.KIND.any or baseKind == types.KIND.error then
						return base
					end
					local narrowed = ws.store:removeByTypeName(base, ws.store:nameId(typeName))
					return narrowed ~= nil and narrowed ~= 0 and narrowed or base
				end
			end
			local target = 0
			if leftKind == EXPR.nilLiteral and right ~= 0 and sameReference(
				skeletonTable,
				factRoot,
				right,
				valueRoot,
				valueNode,
				0
			) then
				target = right
			elseif rightKind == EXPR.nilLiteral and left ~= 0 and sameReference(
				skeletonTable,
				factRoot,
				left,
				valueRoot,
				valueNode,
				0
			) then
				target = left
			end
			if target == 0 then
				-- `x == "..."` (or `x ~= "..."` false) leaves the literal. The reverse truth of
				-- `~=` is the exclusion, which no kernel type states, so the base stays.
				local literal = 0
				if isLiteralKind(leftKind) and sameReference(skeletonTable, factRoot, right, valueRoot, valueNode, 0) then
					literal = left
				elseif isLiteralKind(rightKind) and sameReference(skeletonTable, factRoot, left, valueRoot, valueNode, 0) then
					literal = right
				end
				if literal == 0 then return base end
				if positive ~= (op == "==") then return base end
				local literalType = literalTypeAt(ws, skeletonTable, factRoot, literal)
				return literalType ~= 0 and narrowToLiteral(ws, base, literalType) or base
			end
			-- `x == nil` true and `x ~= nil` false both leave only nil.
			local nonNil = positive ~= (op == "==")
			return nonNil and (ws.store:nonNil(base) or base) or (ws.store:onlyNil(base) or base)
		end
		return base
	elseif kind == EXPR.name or kind == EXPR.field then
		if sameReference(skeletonTable, factRoot, node, valueRoot, valueNode, 0) then
			local narrowed = positive and ws.store:narrowTruthy(base) or ws.store:narrowFalsy(base)
			return narrowed or base
		end
		-- `local ok, value = pcall(f)` ties the value's failure row to the status local. A guard
		-- on the status selects the success or failure row even though the value itself is a
		-- different local, which sameReference above cannot see.
		if kind == EXPR.name and valueNode ~= 0 and kindAt(skeletonTable, valueRoot, valueNode) == EXPR.name then
			local factKind = refAt(skeletonTable, factRoot, node)
			local valueKind = refAt(skeletonTable, valueRoot, valueNode)
			local factIndex = refIndexAt(skeletonTable, factRoot, node)
			local valueIndex = refIndexAt(skeletonTable, valueRoot, valueNode)
			local factFn = refFuncAt(skeletonTable, factRoot, node)
			if factFn == 0 then factFn = fn end
			local valueFn = refFuncAt(skeletonTable, valueRoot, valueNode)
			if valueFn == 0 then valueFn = fn end
			local factInit, factPosition
			local valueInit, valuePosition
			if factKind == REF.functionLocal and valueKind == REF.functionLocal and factFn ~= 0 and factFn == valueFn then
				local record = skeletonTable.functions[factFn]
				if record ~= nil then
					factInit = columns.localInit(record, factIndex)
					factPosition = columns.localResultPosition(record, factIndex)
					valueInit = columns.localInit(record, valueIndex)
					valuePosition = columns.localResultPosition(record, valueIndex)
				end
			elseif factKind == REF.moduleLocal and valueKind == REF.moduleLocal then
				factInit = columns.fileLocalInit(skeletonTable, factIndex)
				factPosition = columns.fileLocalResultPosition(skeletonTable, factIndex)
				valueInit = columns.fileLocalInit(skeletonTable, valueIndex)
				valuePosition = columns.fileLocalResultPosition(skeletonTable, valueIndex)
			end
			if factPosition == 0 or factPosition == nil then factPosition = 1 end
			if factInit ~= nil and factInit ~= 0 and valueInit ~= nil and valueInit ~= 0 and (factInit == valueInit or sameCallShape(
				skeletonTable,
				factInit,
				valueInit
			)) and factPosition == 1 and valuePosition ~= nil and valuePosition > 1 then
				local callee = childAt(skeletonTable, factInit, 1, "a")
				local name = callee ~= 0 and kindAt(skeletonTable, factInit, callee) == EXPR.name and textAt(
					skeletonTable,
					factInit,
					callee
				) or nil
				if name == "pcall" or name == "xpcall" then
					local declaring = factKind == REF.functionLocal and factFn or 0
					local success = pcallReturnAt(ws, file, declaring, factInit, valuePosition, nil, nil, true)
					if success ~= nil and success ~= 0 then
						return positive and success or ws.store:stringType()
					end
				end
			end
		end
	end
	return base
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@return integer
function soft.referenceFunction(ws, file, fn, root)
	if root == 0 then return 0 end
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	if kindAt(skeleton, root, 1) ~= EXPR.name then return 0 end
	local refKind = refAt(skeleton, root, 1)
	local refIndex = refIndexAt(skeleton, root, 1)
	local functionIndex
	if refKind == REF.moduleLocal then
		if refIndex >= 1 and refIndex <= columns.fileLocalCount(skeleton) then
			functionIndex = columns.fileLocalFunction(skeleton, refIndex)
		end
	elseif refKind == REF.functionLocal then
		-- A reference to a function local is answered by the function whose body names it; the
		-- summary alone does not carry the function row.
		return 0
	end
	if functionIndex == nil or functionIndex == 0 then return 0 end
	return query.get(ws, query.Q_SIG, file, functionIndex)
end

--- The function an expression's value is, read from the summary alone: a function literal, or a
--- name bound to a module-local function. 0 when the summary does not say.
---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@return integer
function soft.functionIndexOf(ws, file, root)
	if root == 0 then return 0 end
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local kind = kindAt(skeleton, root, 1)
	if kind == EXPR.functionLiteral then
		return skeleton.pool.a[poolSlot(skeleton.pool, root, 1, "a")]
	end
	if kind ~= EXPR.name or refAt(skeleton, root, 1) ~= REF.moduleLocal then return 0 end
	local refIndex = refIndexAt(skeleton, root, 1)
	if refIndex < 1 or refIndex > columns.fileLocalCount(skeleton) then return 0 end
	return columns.fileLocalFunction(skeleton, refIndex) or 0
end

--- The type of a reference read at a `return`, narrowed by every fact in effect there.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param guardStart integer 0-based slot in the function's guard columns
---@param guardCount integer?
---@param valueRoot integer
---@param valueNode integer
---@param base integer
---@return integer
local function narrowByGuards(ws, file, fn, guardStart, guardCount, valueRoot, valueNode, base)
	if guardCount == nil or guardCount == 0 or base == 0 then return base end
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	for index = 0, guardCount - 1 do
		local positive = columns.guardPositiveAt(record, guardStart + index)
		local expr = columns.guardExprAt(record, guardStart + index)
		base = narrowByGuard(ws, file, fn, expr, 1, positive, valueRoot, valueNode, base, 0)
	end
	return base
end

--- The innermost function whose source range holds `offset`, 0 for the module body.
---@param skeleton lye.skeleton.Skeleton
---@param offset integer
---@return integer
local function enclosingFunction(skeleton, offset)
	local functions = skeleton.functions
	local found, foundStart = 0, -1
	for index = 1, #functions do
		local record = functions[index]
		if record.start <= offset and offset <= record.stop and record.start > foundStart then
			found, foundStart = index, record.start
		end
	end
	return found
end

--- The type a local carries after its latest `---@cast`, or 0. This is the single cast entry
--- point for both module and function locals; branches that build a shape must not run after it.
--- A cast binds the innermost same-named declaration in its own function body: a cast written
--- in a nested closure names the closure's local, never a captured outer local of that name.
---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@param owner integer the function body the declaration belongs to, 0 for the module
---@param from integer? the declaration's own offset: a cast before it cannot name it
---@return integer
local function localCastType(ws, file, name, owner, from)
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local castType, castOffset = 0, -1
	for index = 1, #(skeleton.casts or {}) do
		local cast = skeleton.casts[index] --[[@as lye.skeleton.Cast]]
		if cast.name == name and cast.offset > castOffset and cast.offset >= (from or 0) and enclosingFunction(
			skeleton,
			cast.offset
		) == (owner or 0) and not cast.spec:match("^[-+~]") then
			local sourceText = ws.files[file] and ws.files[file].text or ""
			local start = cast.offset
			local found = sourceText:find(cast.spec, start + 1, true)
			if found ~= nil then start = found - 1 end
			local stop = start + #cast.spec - 1
			local parsed = parseBodyText(ws, file, owner or 0, cast.spec, start, stop)
			if parsed ~= nil and parsed ~= 0 then castOffset, castType = cast.offset, parsed end
		end
	end
	return castType
end

--- One value of a `select(n, ...)` list: the varargs from position `n`, flattened. A forwarding
--- `return select(2, f())` hands back f's second value at this list's first position.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param skeletonTable lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param position integer
---@param guardStart integer?
---@param guardCount integer?
---@return integer?
local function selectValueAt(ws, file, fn, skeletonTable, root, node, position, guardStart, guardCount)
	local callee = childAt(skeletonTable, root, node, "a")
	if callee == 0 or kindAt(skeletonTable, root, callee) ~= EXPR.name or textAt(skeletonTable, root, callee) ~= "select" then
		return nil
	end
	local store = ws.store
	local count = listLength(skeletonTable, root, node)
	local selector = count >= 2 and listAt(skeletonTable, root, node, 1) or 0
	local selectorKind = selector ~= 0 and kindAt(skeletonTable, root, selector) or 0
	local selectorText = selector ~= 0 and textAt(skeletonTable, root, selector) or nil
	-- The selector is the constant the call names: a number, a unary minus over one, or the
	-- `"#"` count. Anything else leaves the pack's positions unknown.
	local wanted, fromEnd, countOnly
	if selectorKind == EXPR.numberLiteral then
		wanted = tonumber(selectorText --[[@as string]]) --[[@as integer]]
	elseif selectorKind == EXPR.stringLiteral and selectorText == "#" then
		countOnly = true
	elseif selectorKind == EXPR.unary and selectorText == "-" then
		local operand = childAt(skeletonTable, root, selector, "a")
		if operand ~= 0 and kindAt(skeletonTable, root, operand) == EXPR.numberLiteral then
			local number = tonumber(textAt(skeletonTable, root, operand) --[[@as string]]) --[[@as integer]]
			wanted = -number
			fromEnd = true
		end
	end
	if countOnly then
		-- `select("#", ...)` answers how many values the pack holds, as an integer; it gives back
		-- one value, so only the first position of a returned list is that count.
		return position == 1 and store:integerType() or store:nilType()
	end
	--- The call at `argument` names a function: its fixed return count, the target, and whether
	--- the return list continues past that fixed part.
	---@param argument integer
	---@return integer? fixed
	---@return integer target
	---@return boolean variadic
	local function callShape(argument)
		local target = resolveCallTarget(ws, file, fn, root, argument)
		if target == 0 then return nil, 0, false end
		local declared = signatureState.get("init").returnCount(ws, file, target)
		if declared < 0 then
			local annotated = columns.annotationReturnCount(((ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[target]) --[[@as lye.skeleton.Function]])
			return annotated > 0 and annotated - 1 or 0, target, true
		end
		return declared, target, false
	end
	--- One value of the pack at `packIndex` (1-based over flattened values), or nil when the
	--- pack has no such value.
	---@param packIndex integer
	---@return integer?
	local function valueAt(packIndex)
		local seen = 0
		for index = 2, count do
			local argument = listAt(skeletonTable, root, node, index)
			local argumentKind = kindAt(skeletonTable, root, argument)
			if argumentKind == EXPR.call then
				local fixed, target, variadic = callShape(argument)
				if fixed ~= nil then
					if packIndex <= seen + fixed then
						return callValueAt(ws, file, fn, root, argument, packIndex - seen, guardStart, guardCount)
					end
					seen = seen + fixed
					if index == count and variadic then
						-- The tail: a call whose list continues past its fixed returns.
						return signatureState.get("init").returnOf(ws, file, target, packIndex - seen)
					end
				elseif index == count then
					return callValueAt(ws, file, fn, root, argument, packIndex - seen, guardStart, guardCount)
				end
			elseif argumentKind == EXPR.vararg then
				-- The vararg pack has no fixed length: any position in it answers its element.
				return varargAt(ws, file, fn)
			else
				seen = seen + 1
				if seen == packIndex then return soft.evalAt(ws, file, fn, root, guardStart, guardCount, argument) end
			end
		end
		return nil
	end
	--- The fixed number of values the pack holds, or nil when a variadic tail makes it unbounded.
	---@return integer?
	local function fixedLength()
		local fixed = 0
		for index = 2, count do
			local argument = listAt(skeletonTable, root, node, index)
			local argumentKind = kindAt(skeletonTable, root, argument)
			if argumentKind == EXPR.call then
				local held, _, variadic = callShape(argument)
				if held == nil then return nil end
				fixed = fixed + held
				if variadic then return nil end
			elseif argumentKind == EXPR.vararg then
				return nil
			else
				fixed = fixed + 1
			end
		end
		return fixed
	end
	if fromEnd then
		local fixed = fixedLength()
		if fixed ~= nil then
			-- The p-th value of `select(-n, pack)` is pack[fixed + n + p].
			local packIndex = (fixed --[[@as integer]]) + (wanted --[[@as integer]]) + position
			if packIndex >= 1 then return valueAt(packIndex) or store:nilType() end
			return store:nilType()
		end
		-- The tail's own element is the last value the pack can give.
		local last = count >= 2 and listAt(skeletonTable, root, node, count) or 0
		local lastKind = last ~= 0 and kindAt(skeletonTable, root, last) or 0
		if lastKind == EXPR.vararg then return varargAt(ws, file, fn) end
		if lastKind == EXPR.call then
			local fixed, target, variadic = callShape(last)
			if fixed ~= nil and variadic then return signatureState.get("init").returnOf(ws, file, target, fixed + 1) end
			if fixed ~= nil then return valueAt(fixed) or store:nilType() end
		end
		return store:nilType()
	end
	if wanted ~= nil then
		-- The p-th value of `select(n, pack)` is pack[n + p - 1].
		local packIndex = wanted + position - 1
		local fixed = fixedLength()
		if fixed ~= nil and packIndex > fixed then return store:nilType() end
		return valueAt(packIndex) or store:nilType()
	end
	-- A non-constant selector hands back some suffix of the pack: every position it can give is
	-- one of the pack's values, so the answer is their union.
	local values = {}
	for index = 2, count do
		local argument = listAt(skeletonTable, root, node, index)
		local argumentKind = kindAt(skeletonTable, root, argument)
		if argumentKind == EXPR.call then
			local fixed, target, variadic = callShape(argument)
			if fixed == nil then
				values[#values + 1] = callValueAt(ws, file, fn, root, argument, 1, guardStart, guardCount)
			else
				for valueIndex = 1, fixed do
					values[#values + 1] = callValueAt(ws, file, fn, root, argument, valueIndex, guardStart, guardCount)
				end
				if variadic then values[#values + 1] = signatureState.get("init").returnOf(ws, file, target, fixed + 1) end
			end
		elseif argumentKind == EXPR.vararg then
			values[#values + 1] = varargAt(ws, file, fn)
		else
			values[#values + 1] = soft.evalAt(ws, file, fn, root, guardStart, guardCount, argument)
		end
	end
	if #values == 0 then return store:nilType() end
	return store:union(values, #values)
end

--- One value of a call at a node of a pool root: the callee's per-position return, or the
--- expression's own first value. `expressionReturnAt` below is the root case.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@param node integer
---@param position integer
---@param guardStart integer?
---@param guardCount integer?
---@return integer
callValueAt = function(ws, file, fn, root, node, position, guardStart, guardCount)
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local kind = kindAt(skeleton, root, node)
	if kind == EXPR.call or kind == EXPR.methodCall then
		local info, plain = patternCallInfo(skeleton, root, node)
		if info ~= nil then
			local calleeType, baseValue, methodType = 0, 0, 0
			if kind == EXPR.methodCall then
				local base = childAt(skeleton, root, node, "a")
				baseValue = base ~= 0 and soft.evalAt(ws, file, fn, root, guardStart, guardCount, base) or 0
				local name = textAt(skeleton, root, node) or ""
				local source = tableSource(ws, file, root, base)
				methodType = source ~= 0 and signatureState.get("fields").tableFieldOf(ws, file, source, name) or 0
				if methodType == 0 then
					methodType = fieldType(ws, file, baseValue ~= 0 and baseValue or ws.store:anyType(), name)
				end
			else
				local callee = childAt(skeleton, root, node, "a")
				calleeType = callee ~= 0 and soft.evalAt(ws, file, fn, root, guardStart, guardCount, callee) or 0
			end
			local value = patternCallValue(ws, skeleton, root, node, position, calleeType, baseValue, methodType, info, plain)
			if value ~= nil then return value end
		end
	end
	if kind == EXPR.call then
		local callee = childAt(skeleton, root, node, "a")
		local selected = selectValueAt(ws, file, fn, skeleton, root, node, position, guardStart, guardCount)
		if selected ~= nil then return selected end
		if callee ~= 0 and kindAt(skeleton, root, callee) == EXPR.name and (textAt(skeleton, root, callee) == "pcall" or textAt(
			skeleton,
			root,
			callee
		) == "xpcall") then
			local held = pcallReturnAt(ws, file, fn, root, position, guardStart, guardCount, nil, node)
			if held then return held end
		end
		local target, moduleName = resolveCallTarget(ws, file, fn, root, node)
		if target ~= 0 then
			return signatureState.get("init").returnOf(ws, file, target, position)
		end
		if moduleName then
			local held = signatureState.get("module").moduleType(ws, file, moduleName)
			if ws.store:kindOf(held) == types.KIND.fn then
				if position == 1 then return firstReturn(ws.store, held) end
				local count = ws.store:vecCount(2, held)
				if position <= count then return ws.store:vecAt(2, held, position) end
			end
		end
		if callee ~= 0 then
			local calleeType = soft.evalAt(ws, file, fn, root, guardStart, guardCount, callee)
			if ws.store:kindOf(calleeType) == types.KIND.fn then
				if position == 1 then return firstReturn(ws.store, calleeType) end
				if position <= ws.store:vecCount(2, calleeType) then
					return ws.store:vecAt(2, calleeType, position)
				end
			elseif ws.store:kindOf(calleeType) == types.KIND.union and position == 1 then
				return firstReturn(ws.store, calleeType)
			end
		end
	elseif kind == EXPR.methodCall then
		local base = childAt(skeleton, root, node, "a")
		local name = textAt(skeleton, root, node) or ""
		local source = tableSource(ws, file, root, base)
		local method = source ~= 0 and signatureState.get("fields").tableFieldOf(ws, file, source, name) or 0
		if method == 0 then
			local baseValue = base ~= 0 and soft.evalAt(ws, file, fn, root, guardStart, guardCount, base) or ws.store:anyType()
			method = fieldType(ws, file, baseValue, name)
		end
		if ws.store:kindOf(method) == types.KIND.fn then
			if position == 1 then return firstReturn(ws.store, method) end
			if position <= ws.store:vecCount(2, method) then return ws.store:vecAt(2, method, position) end
		end
	end
	if position == 1 then
		return soft.evalAt(ws, file, fn, root, guardStart, guardCount, node)
	end
	return ws.store:anyType()
end

---@param state lye.sig.SoftState
---@return integer
local function evalNilLiteral(state)
	return state.ws.store:nilType()
end

---@param state lye.sig.SoftState
---@return integer
local function evalTrueLiteral(state)
	return state.ws.store:booleanLiteral(true)
end

---@param state lye.sig.SoftState
---@return integer
local function evalFalseLiteral(state)
	return state.ws.store:booleanLiteral(false)
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalNumberLiteral(state, node)
	local ws = state.ws
	local written = textAt(state.skeleton, state.root, node) or ""
	local value = tonumber(written)
	return value and ws.store:numberLiteral(value, written) or ws.store:numberType()
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalStringLiteral(state, node)
	-- The skeleton stores the literal's decoded value; never compile analyzed text.
	return state.ws.store:stringLiteral(textAt(state.skeleton, state.root, node) or "")
end

--- The type a list's elements have together. Literals of different shapes stay open to each
--- other's fields: `{ { a = 1 }, { a = 2, b = "x" } }` answers `b` with nil for the first.
---@param store lye.types.Store
---@param elements integer[]
---@return integer
local function joinElements(store, elements)
	local joined = #elements == 1 and elements[1] or store:union(elements, #elements)
	if store:kindOf(joined) ~= types.KIND.union then return joined end
	local members = {}
	for index = 1, store:vecCount(1, joined) do
		local member = store:vecAt(1, joined, index)
		if store:kindOf(member) == types.KIND.object and store:fieldCount(member) > 0 then
			local shape = {}
			for field = 1, store:fieldCount(member) do
				shape[store:fieldNameAt(member, field)] = store:fieldTypeAt(member, field)
			end
			member = objectFields(store, shape, store:indexOf(member), types.FLAG.INFERRED)
		end
		members[index] = member
	end
	return store:union(members, #members)
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalTable(state, node)
	local ws = state.ws
	local store = ws.store
	local skeleton, root, value = state.skeleton, state.root, state.value
	local length = listLength(skeleton, root, node)
	local keyed = exprRead.keyedCount(skeleton, root, node)
	local fields, elements = {}, {}
	for index = 1, length do
		local child = listAt(skeleton, root, node, index)
		local childType = child ~= 0 and value[child] or store:anyType()
		childType = store:widenLiterals(childType)
		local name = exprRead.entryName(skeleton, root, node, index) or ""
		if name ~= "" then fields[name] = childType end
		if index <= keyed or name == "" then elements[#elements + 1] = childType end
	end
	if #elements > 0 then
		local element = joinElements(store, elements)
		if keyed == 0 and #elements == length then
			return store:array(element)
		end
		return objectFields(store, fields, { key = "integer", keyType = store:integerType(), type = element })
	end
	return objectFields(store, fields)
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalCast(state, node)
	-- `inner --[[@as T]]`: the cast's type text travels in the pool, so a packed
	-- dependency answers it without source. Quiet: the body check reports a bad text.
	local ws = state.ws
	local skeleton, root, value = state.skeleton, state.root, state.value
	local inner = childAt(skeleton, root, node, "a")
	local innerType = inner ~= 0 and value[inner] or 0
	local written = textAt(skeleton, root, node) or ""
	local typed = written ~= "" and signatureState.get("init").parseTypeTextQuiet(ws, state.file, written, state.fn) or nil
	return typed or (innerType ~= 0 and innerType or ws.store:anyType())
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalName(state, node)
	local ws, file, fn = state.ws, state.file, state.fn
	local skeleton, root = state.skeleton, state.root
	local refKind = refAt(skeleton, root, node)
	local refIndex = refIndexAt(skeleton, root, node)
	local text = textAt(skeleton, root, node) or ""
	local result
	if refKind == REF.param then
		local record = skeleton.functions[fn]
		if text == "self" and record and record.isMethod and refIndex == 1 then
			local declaring = refFuncAt(skeleton, root, node)
			result = receiverAt(ws, file, declaring ~= 0 and declaring or fn)
		else
			-- The function that declares the parameter, recorded by the skeleton from the
			-- declaration identity. A nested closure reading an enclosing parameter reads
			-- it from the function that declares it, not from the closure's own (empty)
			-- parameter list.
			local declaring = refFuncAt(skeleton, root, node)
			if declaring == 0 or not skeleton.functions[declaring] then declaring = fn end
			result = parameterAt(ws, file, declaring, refIndex)
		end
	elseif refKind == REF.moduleLocal then
		result = query.get(ws, query.Q_LOCAL, file, refIndex)
	elseif refKind == REF.functionLocal then
		local declaring = refFuncAt(skeleton, root, node)
		if declaring == 0 or not skeleton.functions[declaring] then declaring = fn end
		result = soft.localSummaryType(ws, file, declaring, refIndex)
	elseif refKind == REF.self then
		result = receiverAt(ws, file, fn)
	else
		result = soft.globalField(ws, file, text)
	end
	if state.guardCount ~= nil and state.guardCount > 0 and state.guardStart ~= nil then
		result = narrowByGuards(ws, file, fn, state.guardStart, state.guardCount, root, node, result)
	end
	return result
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalField(state, node)
	local ws, file, fn = state.ws, state.file, state.fn
	local skeleton, root, value = state.skeleton, state.root, state.value
	local base = childAt(skeleton, root, node, "a")
	local name = textAt(skeleton, root, node) or ""
	local result = requiredModuleField(ws, file, root, base, name)
	local source = result ~= 0 and 0 or tableSource(ws, file, root, base)
	if result ~= 0 then
		-- answered per field by the target module's table record
	elseif source ~= 0 then
		result = signatureState.get("fields").tableFieldOf(ws, file, source, name)
		if result == 0 then
			result = fieldType(ws, file, base ~= 0 and value[base] or ws.store:anyType(), name)
		end
	else
		result = fieldType(ws, file, base ~= 0 and value[base] or ws.store:anyType(), name)
	end
	if state.guardCount ~= nil and state.guardCount > 0 and state.guardStart ~= nil then
		result = narrowByGuards(ws, file, fn, state.guardStart, state.guardCount, root, node, result)
	end
	-- Bottom is strict: a read of nothing is nothing. `unknown`/`any` here would seed a
	-- cycle unit with a non-bottom value and keep it rotating.
	if base ~= 0 and value[base] ~= nil and ws.store:kindOf(value[base]) == types.KIND.never then
		result = value[base]
	end
	return result
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalIndex(state, node)
	local ws, file = state.ws, state.file
	local skeleton, root, value = state.skeleton, state.root, state.value
	local store = ws.store
	local base = childAt(skeleton, root, node, "a")
	local key = childAt(skeleton, root, node, "b")
	local written = key ~= 0 and kindAt(skeleton, root, key) == EXPR.stringLiteral and textAt(skeleton, root, key) or nil
	local direct = written and requiredModuleField(ws, file, root, base, written) or 0
	local baseType = direct ~= 0 and 0 or (base ~= 0 and value[base] or store:anyType())
	local result
	if written then
		local source = direct ~= 0 and 0 or tableSource(ws, file, root, base)
		if direct ~= 0 then
			-- answered per field by the target module's table record
			result = direct
		elseif source ~= 0 then
			result = signatureState.get("fields").tableFieldOf(ws, file, source, written)
			if result == 0 then result = fieldType(ws, file, baseType, written) end
		else
			result = fieldType(ws, file, baseType, written)
		end
	else
		local baseKind = store:kindOf(baseType)
		if baseKind == types.KIND.array then
			result = store:aOf(baseType)
		elseif baseKind == types.KIND.object or baseKind == types.KIND.class or baseKind == types.KIND.table then
			-- A map's element is its index signature on every kind that carries one:
			-- `table<number, string>` is a class in this store, and asking only objects
			-- made `m[k]` any, so a cached map read `any` and its function returned any.
			local indexed = store:indexOf(baseType)
			result = indexed and indexed.type or store:anyType()
		else
			result = store:anyType()
		end
	end
	if base ~= 0 and value[base] ~= nil and store:kindOf(value[base]) == types.KIND.never then
		result = value[base]
	end
	return result
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalCall(state, node)
	local ws, file, fn = state.ws, state.file, state.fn
	local skeleton, root, value = state.skeleton, state.root, state.value
	local store = ws.store
	local callee = childAt(skeleton, root, node, "a")
	local dialect = callee ~= 0 and ffiCallNameOf(skeleton, root, callee) or nil
	local typed = 0
	-- `ffi.metatype` needs the metatable's table literal, which the checker reads from the
	-- parser tree; the literal-only calls share the dialect's one rule.
	if dialect ~= nil and dialect ~= "metatype" then
		local first = listAt(skeleton, root, node, 1)
		local written
		if first ~= 0 and kindAt(skeleton, root, first) == EXPR.stringLiteral then
			written = textAt(skeleton, root, first)
		end
		if written then
			typed = ffiDialect.callOfLiteral(ws, file, "ffi." .. dialect, written)
		elseif dialect == "load" then
			typed = ffiDialect.callOfLiteral(ws, file, "ffi.load", "")
		end
	elseif dialect == "metatype" then
		-- `ffi.metatype("P", PM)` answers the ctype of the class the file associates with `P`,
		-- the same value `ffi.typeof("P")` has once the metatype is set.
		local first = listAt(skeleton, root, node, 1)
		local written = first ~= 0 and kindAt(skeleton, root, first) == EXPR.stringLiteral and textAt(skeleton, root, first) or nil
		if written then typed = ffiDialect.callOfLiteral(ws, file, "ffi.typeof", written) end
	end
	if typed == 0 and (dialect == "cast" or dialect == "new") then
		local first = listAt(skeleton, root, node, 1)
		local firstType = first ~= 0 and value[first] or 0
		if firstType ~= 0 and store:kindOf(firstType) == types.KIND.fn then
			local returned = store:returnsOf(firstType) or 0
			if returned ~= 0 and store:kindOf(returned) == types.KIND.class then
				typed = returned
			end
		end
	end
	local selected
	if typed == 0 and callee ~= 0 and kindAt(skeleton, root, callee) == EXPR.name and textAt(skeleton, root, callee) == "select" then
		selected = selectValueAt(ws, file, fn, skeleton, root, node, 1, state.guardStart, state.guardCount)
	end
	local result
	if typed ~= 0 then
		-- A written C type is the dialect's rule, not the declaration's generic return:
		-- the export of a module field answers the same type the checker saw in its file.
		result = typed
	elseif selected ~= nil then
		result = selected
	else
		local target, moduleName = resolveCallTarget(ws, file, fn, root, node)
		if moduleName then
			result = signatureState.get("module").moduleType(ws, file, moduleName)
		elseif target == fn and target ~= 0 then
			-- A self-call while the body's returns are being computed adds no new answer:
			-- the recursive branch contributes only its non-recursive returns (decision 3).
			result = store:neverType()
		elseif target ~= 0 then
			local signature = query.get(ws, query.Q_SIG, file, target)
			if store:genericsOf(signature) then
				local countArgs = listLength(skeleton, root, node)
				local argTypes = {}
				for index = 1, countArgs do argTypes[index] = value[listAt(skeleton, root, node, index)] or store:anyType() end
				constArgument.keep(store, skeleton, root, node, value, signature, argTypes, 0)
				local bindings = store:bind(signature, argTypes, #argTypes)
				local names = store:genericNamesOf(signature)
				local constraints = store:constraintsOf(signature)
				if names then
					for index = 1, #names do
						local name = store:nameText(names[index])
						if bindings[name] == nil then
							bindings[name] = constraints and constraints[name] or store:unknownType()
						end
					end
				end
				result = firstReturnAt(store, store:instantiate(signature, bindings))
			else
				result = signatureState.get("init").returnOf(ws, file, target, 1)
			end
		else
			local calleeType = callee ~= 0 and value[callee] or 0
			-- A require whose name is not a literal resolves to no file: its export is the
			-- unconstrained value any, not the require function's declared `unknown`.
			local dynamicRequire = callee ~= 0 and kindAt(skeleton, root, callee) == EXPR.name and textAt(
				skeleton,
				root,
				callee
			) == "require"
			if dynamicRequire then
				result = store:anyType()
			elseif calleeType == 0 then
				-- Nothing typed the callee: `unknown`, not an invented `any`.
				result = store:unknownType()
			elseif store:kindOf(calleeType) == types.KIND.never then
				-- Calling bottom is bottom. The unit's first round must not turn its
				-- recursive call into `unknown`, or the ring starts rotating.
				result = calleeType
			elseif store:kindOf(calleeType) == types.KIND.fn then
				local countArgs = listLength(skeleton, root, node)
				local argTypes = {}
				for index = 1, countArgs do
					local argNode = listAt(skeleton, root, node, index)
					argTypes[index] = argNode ~= 0 and value[argNode] or store:anyType()
				end
				constArgument.keep(store, skeleton, root, node, value, calleeType, argTypes, 0)
				result = callFirstReturn(store, calleeType, countArgs, argTypes)
			elseif store:kindOf(calleeType) == types.KIND.any then
				-- `any` is a known unconstrained value (an unresolved module, a prelude hole):
				-- calling it answers `any`, the same as reading a field of it.
				result = store:anyType()
			else
				-- A table or class carrying a `__call` metamethod is called through it: the
				-- module export of a class library is such a value, and its call answers
				-- the metamethod's return with the receiver removed.
				local signature = store:callSignatureOf(calleeType)
				if signature == 0 then
					result = store:unknownType()
				elseif store:genericsOf(signature) then
					local countArgs = listLength(skeleton, root, node)
					local argTypes = {}
					for index = 1, countArgs do argTypes[index] = value[listAt(skeleton, root, node, index)] or store:anyType() end
					constArgument.keep(store, skeleton, root, node, value, signature, argTypes, 0)
					local bindings = store:bind(signature, argTypes, #argTypes)
					local names = store:genericNamesOf(signature)
					local constraints = store:constraintsOf(signature)
					if names then
						for index = 1, #names do
							local name = store:nameText(names[index])
							if bindings[name] == nil then bindings[name] = constraints and constraints[name] or store:unknownType() end
						end
					end
					result = firstReturnAt(store, store:instantiate(signature, bindings))
				else
					result = firstReturnAt(store, signature)
				end
			end
		end
	end
	if store:kindOf(result) == types.KIND.any then
		local info, plain = patternCallInfo(skeleton, root, node)
		if info ~= nil then
			local calleeNode = childAt(skeleton, root, node, "a")
			local calleeType = calleeNode ~= 0 and value[calleeNode] or 0
			local patternTyped = patternCallValue(ws, skeleton, root, node, 1, calleeType, 0, 0, info, plain)
			if patternTyped ~= nil then result = patternTyped end
		end
	end
	return result
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalMethodCall(state, node)
	local ws, file = state.ws, state.file
	local skeleton, root, value = state.skeleton, state.root, state.value
	local store = ws.store
	local base = childAt(skeleton, root, node, "a")
	local name = textAt(skeleton, root, node) or ""
	local safe = skeleton.pool.safe[poolSlot(skeleton.pool, root, node, "safe")] ~= 0
	local baseValue = base ~= 0 and value[base] or 0
	-- A `?.:` guarded suffix only runs on a present receiver; the chain's value is nil
	-- when the guarded receiver was. Look the method up on the non-nil part.
	if safe and baseValue ~= 0 and store:containsNil(baseValue) then
		baseValue = store:nonNil(baseValue) or 0
	end
	local source = tableSource(ws, file, root, base)
	local method = 0
	-- A string value answers through the string library's table, the same question the
	-- checker asks of a string receiver; a union with nil already gave its non-nil part.
	if baseValue ~= 0 then
		local baseKind = store:kindOf(baseValue)
		if baseKind == types.KIND.string or baseKind == types.KIND.stringLiteral then
			local modules = ws.prelude and ws.prelude.modules
			local stringModule = modules and modules.string
			if stringModule and stringModule ~= 0 then
				local found = store:fieldOf(stringModule, name)
				if found ~= nil and found ~= 0 then method = found end
			end
		end
	end
	if method == 0 and source ~= 0 then
		method = signatureState.get("fields").tableFieldOf(ws, file, source, name)
	end
	if method == 0 then
		method = fieldType(ws, file, baseValue ~= 0 and baseValue or store:anyType(), name)
	end
	local methodKind = store:kindOf(method)
	local result
	if methodKind == types.KIND.error then
		result = method
	elseif methodKind == types.KIND.fn then
		if store:genericsOf(method) then
			local countArgs = listLength(skeleton, root, node)
			local argTypes = { baseValue ~= 0 and baseValue or store:anyType() }
			for index = 1, countArgs do
				local argNode = listAt(skeleton, root, node, index)
				argTypes[index + 1] = argNode ~= 0 and value[argNode] or store:anyType()
			end
			constArgument.keep(store, skeleton, root, node, value, method, argTypes, 1)
			local bindings = store:bind(method, argTypes, #argTypes)
			if bindings.Self == nil and baseValue ~= 0 and store:hasFlag(method, types.FLAG.METHOD) then
				local receiver = store:nonNil(baseValue)
				if receiver ~= nil and receiver ~= 0 then bindings.Self = receiver end
			end
			local names = store:genericNamesOf(method)
			local constraints = store:constraintsOf(method)
			if names then
				for index = 1, #names do
					local name = store:nameText(names[index])
					if bindings[name] == nil then
						bindings[name] = constraints and constraints[name] or store:unknownType()
					end
				end
			end
			result = firstReturnAt(store, store:instantiate(method, bindings))
		else
			result = firstReturn(store, method)
		end
	else
		result = store:anyType()
	end
	if store:kindOf(result) == types.KIND.any then
		local info, plain = patternCallInfo(skeleton, root, node)
		if info ~= nil then
			local typed = patternCallValue(ws, skeleton, root, node, 1, 0, baseValue, method, info, plain)
			if typed ~= nil then result = typed end
		end
	end
	if safe then
		result = store:union2(result ~= 0 and result or store:anyType(), store:nilType())
	end
	if baseValue ~= 0 and store:kindOf(baseValue) == types.KIND.never then
		result = baseValue
	end
	return result
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalSetmetatable(state, node)
	local ws, file = state.ws, state.file
	local skeleton, root, value = state.skeleton, state.root, state.value
	local store = ws.store
	local second = childAt(skeleton, root, node, "b")
	local recordFile = ws.files[file]
	-- `setmetatable(t, mt)` answers `t`, so a class the first argument names is the
	-- value. Only its own metatable's `__call` (below) is borrowed, not its class.
	local first = childAt(skeleton, root, node, "a")
	local result = store:anyType()
	if first ~= 0 and kindAt(skeleton, root, first) == EXPR.name then
		local firstClass = metatableClassIndex(recordFile --[[@as lye.sig.File]], skeleton, root, first)
		if firstClass ~= 0 and classIsValue(skeleton, firstClass) then
			query.get(ws, query.Q_DECLS, file, 0)
			result = signatureState.get("fields").classFieldsFor(ws, file, firstClass)
		end
	end
	if store:kindOf(result) == types.KIND.any then
		local firstType = first ~= 0 and value[first] or store:anyType()
		result = firstType
		local metaType = second ~= 0 and value[second] or 0
		local firstKind = store:kindOf(firstType)
		-- A class table written as a name is the metatable even when its value skips
		-- evaluation: its fields are what `__index` answers. Keep the class index so the
		-- merge can ask for the lazy method names, not only the kernel row's fields. An
		-- empty literal is its own answer: asking the class's fields from the constructor
		-- that builds it would close the query cycle.
		local firstFieldCount = firstKind == types.KIND.object and store:fieldCount(firstType) or 0
		local metaClassType, metaClassIndex = 0, 0
		if firstFieldCount > 0 and second ~= 0 and kindAt(skeleton, root, second) == EXPR.name then
			local found = metatableClassIndex(recordFile --[[@as lye.sig.File]], skeleton, root, second)
			if found ~= 0 and classIsValue(skeleton, found) then
				query.get(ws, query.Q_DECLS, file, 0)
				metaClassType = signatureState.get("fields").classFieldsFor(ws, file, found)
				if metaClassType ~= 0 then metaClassIndex = found end
			end
		end
		if metaType == 0 then metaType = metaClassType end
		if metaType ~= 0 and firstKind == types.KIND.object then
			local call = fieldType(ws, file, metaType, "__call")
			local inheritedType = fieldType(ws, file, metaType, "__index")
			local explicitIndex = inheritedType
			local metaKind = store:kindOf(metaType)
			if inheritedType == 0 and metaKind == types.KIND.class then inheritedType = metaType end
			if inheritedType == 0 and metaClassType ~= 0 then inheritedType = metaClassType end
			local classFields = signatureState.get("fields")
			local classFile, classIndex = 0, 0
			if metaClassIndex ~= 0 then
				classFile, classIndex = file, metaClassIndex
			elseif store:kindOf(inheritedType) == types.KIND.class then
				classFile, classIndex = classFields.sourceOf(ws, inheritedType, store)
			end
			-- A metatable may answer fields through `__index` and calls through `__call`;
			-- the result is an open shape either way. Merging the members the metatable's
			-- `__index` reaches keeps a method table's methods on the instance without
			-- making the instance the metatable's class.
			local inheritedKind = inheritedType ~= 0 and store:kindOf(inheritedType) or 0
			if explicitIndex ~= 0 and store:kindOf(explicitIndex) == types.KIND.class then
				result = explicitIndex
			elseif inheritedKind == types.KIND.class or inheritedKind == types.KIND.object or classFile ~= 0 or store:kindOf(
				call
			) == types.KIND.fn then
				local fields = {}
				for index = 1, store:fieldCount(firstType) do
					fields[store:fieldNameAt(firstType, index)] = store:fieldTypeAt(firstType, index)
				end
				if classFile ~= 0 then
					-- A class binding has a lazy field set: its declared `---@field`s and
					-- learned methods are not all in its kernel row. Ask the field names a
					-- class presents and resolve each, so an instance keeps `save`.
					for _, name in ipairs(classFields.classFieldNames(ws, classFile, classIndex)) do
						if fields[name] == nil then
							local held = fieldType(ws, file, inheritedType, name)
							if held ~= 0 then fields[name] = held end
						end
					end
				elseif inheritedKind == types.KIND.object then
					for index = 1, store:fieldCount(inheritedType) do
						local name = store:fieldNameAt(inheritedType, index)
						if fields[name] == nil then
							fields[name] = store:fieldTypeAt(inheritedType, index)
						end
					end
				end
				if store:kindOf(call) == types.KIND.fn then fields["__call"] = call end
				result = objectFields(store, fields, store:indexOf(firstType), types.FLAG.INFERRED)
			end
		elseif metaType ~= 0 and firstKind == types.KIND.class then
			local call = fieldType(ws, file, metaType, "__call")
			if store:kindOf(call) == types.KIND.fn then
				local fields = {}
				for index = 1, store:fieldCount(firstType) do
					fields[store:fieldNameAt(firstType, index)] = store:fieldTypeAt(firstType, index)
				end
				fields["__call"] = call
				result = objectFields(store, fields, store:indexOf(firstType), types.FLAG.INFERRED)
			end
		end
	end
	return result
end

--- What a class operand's `---@operator` answers for an expression, or 0. Lua asks the left
--- operand first and the right one only when the left has none.
---@param ws lye.sig.Workspace
---@param op string
---@param left integer
---@param right integer
---@return integer
local function declaredOperator(ws, op, left, right)
	local operators = signatureState.get("operators")
	local name = operators.BINARY[op]
	if name == nil then return 0 end
	local result = operators.resolve(ws, ws.store, left, name, right)
	if result == 0 then result = operators.resolve(ws, ws.store, right, name, left) end
	return result
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalBinary(state, node)
	local ws = state.ws
	local store = ws.store
	local skeleton, root, value = state.skeleton, state.root, state.value
	local op = textAt(skeleton, root, node) or ""
	local left = childAt(skeleton, root, node, "a")
	local right = childAt(skeleton, root, node, "b")
	local leftType = left ~= 0 and value[left] or store:anyType()
	local rightType = right ~= 0 and value[right] or store:anyType()
	if op == "+" or op == "-" or op == "*" or op == "%" or op == "^" or op == "/" or op == "|" or op == "&" or op == "~" or op == "<<" or op == ">>" then
		local declared = declaredOperator(ws, op, leftType, rightType)
		if declared ~= 0 then return declared end
		if store:kindOf(leftType) == types.KIND.integer and store:kindOf(rightType) == types.KIND.integer and op ~= "/" and op ~= "^" then
			return store:integerType()
		end
		return store:numberType()
	end
	if op == ".." then
		local declared = declaredOperator(ws, op, leftType, rightType)
		return declared ~= 0 and declared or store:stringType()
	end
	if op == "==" or op == "~=" or op == "<" or op == "<=" or op == ">" or op == ">=" then
		return store:booleanType()
	end
	if op == "and" then
		local falsy = store:narrowFalsy(leftType) or types.NEVER
		if falsy == types.NEVER then return rightType end
		return store:union({ falsy, rightType }, #({ falsy, rightType }))
	end
	if op == "or" then
		local truthy = store:narrowTruthy(leftType) or types.NEVER
		return store:union({ truthy, rightType }, #({ truthy, rightType }))
	end
	if op == "??" then
		local nonNil = store:nonNil(leftType) or types.NEVER
		return store:union({ nonNil, rightType }, #({ nonNil, rightType }))
	end
	return store:anyType()
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalUnary(state, node)
	local ws = state.ws
	local store = ws.store
	local skeleton, root, value = state.skeleton, state.root, state.value
	local op = textAt(skeleton, root, node) or ""
	local operand = childAt(skeleton, root, node, "a")
	if op == "not" then return store:booleanType() end
	local operators = signatureState.get("operators")
	local name = operators.UNARY[op]
	local declared = operand ~= 0 and name ~= nil
		and operators.resolve(ws, store, value[operand] or store:anyType(), name, 0) or 0
	if declared ~= 0 then return declared end
	if op == "#" then return store:integerType() end
	if operand ~= 0 and store:kindOf(value[operand] or store:anyType()) == types.KIND.integer then
		return store:integerType()
	end
	return store:numberType()
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalConditional(state, node)
	local ws = state.ws
	local store = ws.store
	local skeleton, root, value = state.skeleton, state.root, state.value
	local thenNode = childAt(skeleton, root, node, "b")
	local elseNode = childAt(skeleton, root, node, "c")
	local thenType = value[thenNode] or store:anyType()
	local elseType = value[elseNode] or store:anyType()
	return store:union({ thenType, elseType }, 2)
end

---@param state lye.sig.SoftState
---@param node integer
---@return integer
local function evalFunctionLiteral(state, node)
	local ws = state.ws
	local skeleton = state.skeleton
	return query.get(ws, query.Q_SIG, state.file, skeleton.pool.a[poolSlot(skeleton.pool, state.root, node, "a")])
end

---@param state lye.sig.SoftState
---@return integer
local function evalVararg(state)
	return varargAt(state.ws, state.file, state.fn)
end

---@type table<integer, fun(state: lye.sig.SoftState, node: integer): integer>
local EVAL = {
	[EXPR.nilLiteral] = evalNilLiteral,
	[EXPR.trueLiteral] = evalTrueLiteral,
	[EXPR.falseLiteral] = evalFalseLiteral,
	[EXPR.numberLiteral] = evalNumberLiteral,
	[EXPR.stringLiteral] = evalStringLiteral,
	[EXPR.table] = evalTable,
	[EXPR.cast] = evalCast,
	[EXPR.name] = evalName,
	[EXPR.field] = evalField,
	[EXPR.index] = evalIndex,
	[EXPR.call] = evalCall,
	[EXPR.methodCall] = evalMethodCall,
	[EXPR.setmetatable] = evalSetmetatable,
	[EXPR.binary] = evalBinary,
	[EXPR.unary] = evalUnary,
	[EXPR.conditional] = evalConditional,
	[EXPR.functionLiteral] = evalFunctionLiteral,
	[EXPR.vararg] = evalVararg,
}

--- The last node of the subtree under `node`. Ids are pre-order, so the subtree is the range from
--- `node` to here, and its last node is reached through the last child of each node on the way.
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function subtreeEnd(skeleton, root, node)
	if node == 1 then return skeleton.pool.rootCount[root] end
	while true do
		local last = 0
		if kindAt(skeleton, root, node) ~= EXPR.functionLiteral then
			last = math.max(childAt(skeleton, root, node, "a"), childAt(skeleton, root, node, "b"),
				childAt(skeleton, root, node, "c"))
		end
		for index = 1, listLength(skeleton, root, node) do
			last = math.max(last, listAt(skeleton, root, node, index))
		end
		if last <= node then return node end
		node = last
	end
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@param guardStart integer? 0-based slot in the function's guard columns
---@param guardCount integer?
---@param wanted integer? node of this root to answer for; the root's own value when nil
---@return integer
local function evalRoot(ws, file, fn, root, guardStart, guardCount, wanted)
	if not root or root == 0 then return ws.store:anyType() end
	-- The nesting limit spans one evaluation plus the queries it enters. A query computation
	-- opens its own budget (`query.lua` sets `base` to the current depth), so an answer memoized
	-- inside one query is not cut by how many evaluations its caller had open. Cycles between
	-- queries are cut by the query state, and the query stack by `MAX_DEPTH`.
	if nest.depth == 0 then
		nest.base = 0
		soft.resetState()
	end
	local depth = nest.depth + 1
	nest.depth = depth
	if depth - nest.base > MAX_NESTED or depth > MAX_TOTAL_NESTED then
		nest.limited = (nest.limited or 0) + 1
		if depth > MAX_TOTAL_NESTED then deep.cuts = deep.cuts + 1 end
		nest.depth = depth - 1
		return ws.store:anyType()
	end
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	-- Fresh tables per evaluation: clearing the previous node-keyed table with `pairs` made
	-- every caller loop trace abort at the nested loop.
	local value = {}
	-- A field (or string index) read through a required module is answered from that module's own
	-- table record. Its base must not be evaluated: a require'd local's value is the whole module
	-- export, and asking for it would close a module-sized cycle that the answer does not need.
	local skip = {}
	local state = states[depth]
	if not state then
		state = {
			ws = ws, file = file, fn = fn, root = root, skeleton = skeleton,
			value = value, skip = skip, guardStart = guardStart, guardCount = guardCount, depth = depth,
		}
		states[depth] = state
	else
		state.ws, state.file, state.fn = ws, file, fn
		state.root = root
		state.skeleton = skeleton
		state.value = value
		state.skip = skip
		state.guardStart = guardStart
		state.guardCount = guardCount
		state.depth = depth
	end
	local first = wanted or 1
	local count = subtreeEnd(skeleton, root, first)
	for node = first, count do
		local nodeKind = kindAt(skeleton, root, node)
		if nodeKind == EXPR.setmetatable then
			-- `setmetatable(t, C)` answers the class row; evaluating `C` as a value would ask for
			-- the module local, whose table type reevaluates this function's signature.
			local second = childAt(skeleton, root, node, "b")
			if second ~= 0 and kindAt(skeleton, root, second) == EXPR.name and metatableClassIndex(
				ws.files[file] --[[@as lye.sig.File]],
				skeleton,
				root,
				second
			) ~= 0 then
				skip[second] = true
			end
		elseif nodeKind == EXPR.field or nodeKind == EXPR.index then
			local name
			if nodeKind == EXPR.field then
				name = textAt(skeleton, root, node)
			else
				local key = childAt(skeleton, root, node, "b")
				if key ~= 0 and kindAt(skeleton, root, key) == EXPR.stringLiteral then
					name = textAt(skeleton, root, key)
				end
			end
			if name then
				local base = childAt(skeleton, root, node, "a")
				if base ~= 0 and requiredModuleField(ws, file, root, base, name) ~= 0 then
					skip[base] = true
				end
			end
		end
	end
	for node = count, first, -1 do
		local kind = kindAt(skeleton, root, node)
		local handler = EVAL[kind]
		local result = ws.store:anyType()
		if skip[node] then
			-- answered by the field read that names it; no value is needed for the base
		elseif handler ~= nil then
			result = handler(state, node)
		end
		-- A query with no answer says so with 0, and this evaluator's answer is a type: what it
		-- cannot type is `any`. Storing the 0 would hand the parent expression a member that is not
		-- a type id at all — `x or f()` where `f` names an unresolved module — and a union built
		-- from it reads the zero row of the store.
		if not skip[node] then
			if result == 0 then result = ws.store:anyType() end
			value[node] = result
		end
	end
	nest.depth = depth - 1
	return value[first] or ws.store:anyType()
end

--- Evaluate one expression root, or one node of it.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@param guardStart integer? 0-based slot in the function's guard columns
---@param guardCount integer?
---@param wanted integer? node of this root to answer for; the root's own value when nil
---@return integer
--- Drop empty table literals from a summary's write union when another member is a real table.
--- `local m = counts[k]; if not m then m = {} end` grows the literal into the map family the
--- other write names; joining the bare `{}` made an indexed read through `m` answer `any`, and
--- that `any` then spread to every caller of the function.
---@param store lye.types.Store
---@param members integer[]
---@param count integer
---@return integer kept
local function dropEmptyGrown(store, members, count)
	if count < 2 then return count end
	local tableish = false
	for index = 1, count do
local id = members[index] --[[@as integer]]
			if id ~= 0 then
			local kind = store:kindOf(id)
			if kind == types.KIND.table or kind == types.KIND.array then
				tableish = true
			elseif (kind == types.KIND.class or kind == types.KIND.object) and store:indexOf(id) ~= nil then
				tableish = true
			end
		end
		if tableish then break end
	end
	if not tableish then return count end
	local kept = 0
	for index = 1, count do
		local id = members[index]
		local empty = id ~= 0 and store:kindOf(id --[[@as integer]]) == types.KIND.object and store:fieldCount(id --[[@as integer]]) == 0 and store:indexOf(id --[[@as integer]]) == nil
		if not empty then
			kept = kept + 1
			members[kept] = id
		end
	end
	for index = kept + 1, count do members[index] = nil end
	return kept
end

--- Captured names are joined from several writes, and a write that reads the name it writes is
--- a cycle the summary answers as bottom. When that cycle settles as a bare `any`, it must not
--- poison the concrete writes the name also has: the any's own site already reports it.
---@param store lye.types.Store
---@param members integer[]
---@param count integer
---@return integer
local function dropBareAny(store, members, count)
	if count < 2 then return count end
	local concrete = 0
	for index = 1, count do
		local id = members[index] --[[@as integer]]
		if id ~= 0 and store:kindOf(id) ~= types.KIND.any then concrete = concrete + 1 end
	end
	if concrete == 0 then return count end
	local kept = 0
	for index = 1, count do
		local id = members[index] --[[@as integer]]
		if id ~= 0 and store:kindOf(id) ~= types.KIND.any then
			kept = kept + 1
			members[kept] = id
		end
	end
	for index = kept + 1, count do members[index] = nil end
	return kept
end

--- The shape a function-local table name builds in one function scope: the methods written
--- `function T.f(...)` in that body. Such a table is created by an assignment after a bare
--- declaration, so no table record names its fields; the local summary substitutes this shape
--- for the empty literal the assignment wrote.
---@param ws lye.sig.Workspace
---@param file integer
---@param declaring integer
---@param name string
---@return integer
local function localTableShape(ws, file, declaring, name)
	local skeletonTable = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local values = {}
	for index = 1, #skeletonTable.functions do
		local record = skeletonTable.functions[index] --[[@as lye.skeleton.Function]]
		if record.parent == declaring and record.className == name and record.name then
			local field = record.name:match("[.:]([^.:]+)$")
			if field and field ~= "__index" and values[field] == nil then
				values[field] = query.get(ws, query.Q_SIG, file, index)
			end
		end
	end
	if next(values) == nil then return 0 end
	return objectFields(ws.store, values)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param declaring integer
---@param refIndex integer
---@return integer
local function localSummary(ws, file, declaring, refIndex)
	local result
	-- A module-scope reference encoded as a function-local one (a packed dependency skeleton has
	-- no function body for the module) is still the module local: answer it from Q_LOCAL, whose
	-- summary honours the declaration's annotation and inline cast.
	if declaring == 0 then return query.get(ws, query.Q_LOCAL, file, refIndex) end
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local record = skeleton.functions[declaring] --[[@as lye.skeleton.Function]]
	local key = ((file * 65536) + declaring) * 65536 + refIndex
	local startRevision = ws.revision
	local unit = ws.unitValues
	local settled = ws.localSummaryCache
	if settled == nil or settled.revision ~= startRevision then
		settled = { revision = startRevision }
		ws.localSummaryCache = settled
	end
	local cachedSummary = settled[key]
	if cachedSummary ~= nil then return cachedSummary end
	local provisionalCache
	if unit ~= nil then
		-- A cycle round's provisional answers change each round; its memo lives only for that round's
		-- value table, so a seed never leaks into the settled answer or the next round.
		provisionalCache = ws.provisionalSummaryCache
		if provisionalCache == nil or provisionalCache.unit ~= unit or provisionalCache.revision ~= startRevision then
			provisionalCache = { unit = unit, revision = startRevision }
			ws.provisionalSummaryCache = provisionalCache --[[@as lye.sig.ProvisionalSummaryCache]]
		end
		cachedSummary = provisionalCache[key]
		if cachedSummary ~= nil then return cachedSummary end
	end
	if activeLocal[key] then
		-- The name's own summary is already up the stack: this read is the cycle's back edge. The
		-- initializer is the concrete value the name starts with, so the edge is bottom, not `any`.
		local never = ws.store:neverType()
		if provisionalCache ~= nil then provisionalCache[key] = never end
		return never
	end
	local summaryCount = record and columns.localCount(record) or 0
	-- A summary is memoized, so its own nesting belongs to it alone: sharing the caller's budget
	-- made a first answer cut differently from the cached one.
	local savedBase = nest.base or 0
	local limitedBefore = nest.limited or 0
	if summaryCount > 0 and refIndex >= 1 and refIndex <= summaryCount then
		activeLocal[key] = true
		nest.base = nest.depth
		local annotationType = columns.localAnnotation(record, refIndex)
		local init = columns.localInit(record, refIndex)
		local writeCount = columns.localWriteCount(record, refIndex)
		local castType = localCastType(ws, file, columns.localName(record, refIndex), declaring)
		if castType ~= 0 then
			result = castType
		elseif annotationType and annotationType ~= "" then
			-- A function-local summary has no annotation span of its own; the function
			-- start is the nearest written position, and a finding must not fall back
			-- to 1:1.
			local fnRecord = skeleton.functions[declaring]
			local spanStart = fnRecord and fnRecord.start or 0
			result = parseBodyText(ws, file, declaring, annotationType, spanStart, spanStart) or ws.store:anyType()
		elseif init and writeCount == 0 then
			local position = columns.localResultPosition(record, refIndex)
			result = position > 1 and expressionReturnAt(ws, file, declaring, init, position, nil, nil) or soft.eval(
				ws,
				file,
				declaring,
				init
			)
		elseif writeCount > 0 then
			local members = {}
			if init then
				-- `local ok, value = f()`: the initializer is shared by every target, so this
				-- summary reads its own result position, not the initializer's first result.
				local initValue = 0
				local position = columns.localResultPosition(record, refIndex)
				if position > 1 then
					local initKind = kindAt(skeleton, init, 1)
					if initKind == EXPR.call or initKind == EXPR.methodCall then
						initValue = expressionReturnAt(ws, file, declaring, init, position, nil, nil)
					end
				end
				if initValue == 0 then initValue = soft.eval(ws, file, declaring, init) end
				members[#members + 1] = initValue
			end
			-- A bare local given its table by an assignment in a branch is a constructor:
			-- the branch's `function T.f` statements are the fields. The empty literal
			-- alone answered `table`, so the first empty table write is the shape.
			local constructionShape = 0
			if not (init ~= nil and init ~= 0 and kindAt(skeleton, init, 1) == EXPR.table) then
				local localName = columns.localName(record, refIndex)
				local tableIndex = columns.localTableIndex(record, refIndex)
				for index = 1, writeCount do
					local writeExpr = columns.localWriteExpr(record, refIndex, index)
					if writeExpr ~= nil and kindAt(skeleton, writeExpr, 1) == EXPR.table and listLength(skeleton, writeExpr, 1) == 0 then
						if tableIndex then
							constructionShape = signatureState.get("fields").tableShapeOf(ws, file, tableIndex)
						end
						if constructionShape == 0 then
							constructionShape = localTableShape(ws, file, declaring, localName)
						end
						break
					end
				end
			end
			for index = 1, writeCount do
				local writeExpr = columns.localWriteExpr(record, refIndex, index)
				if constructionShape ~= 0 and writeExpr ~= nil and kindAt(skeleton, writeExpr, 1) == EXPR.table then
					members[#members + 1] = constructionShape
					constructionShape = 0
				else
					members[#members + 1] = soft.eval(ws, file, declaring, writeExpr)
				end
			end
			local count = dropEmptyGrown(ws.store, members, #(members))
			count = dropBareAny(ws.store, members, count)
			result = ws.store:widenLiterals(ws.store:union(members, count))
		else
			result = ws.store:nilType()
		end
		-- A constructor local's fields are written after its literal: the table record
		-- carries those writes, so the returned value is the built shape, not `{}`.
		local tableIndex = columns.localTableIndex(record, refIndex)
		-- The shape override is for a constructor local (`local t = { ... }` with fields
		-- written after it). A local whose initializer is an index read and only one of
		-- whose writes builds a table (`local m = counts[k]; if not m then m = {} end`)
		-- takes the joined map family, not the empty literal's shape.
		local initIsTable = init == nil or kindAt(skeleton, init, 1) == EXPR.table
		if castType == 0 and tableIndex and initIsTable and not (annotationType and annotationType ~= "") then
			local shape = signatureState.get("fields").tableShapeOf(ws, file, tableIndex)
			-- The shape already joins the literal fields with every write made on the
			-- path that returns the table, so it is the value the constructor returns.
			-- A write inside a branch can leave the field absent, so a table with one returns
			-- its written fields as optional beside the literal's own.
			local tableRecord = ws.files[file] and (ws.files[file] --[[@as lye.sig.File]]).skeleton.tables[tableIndex]
			if shape ~= 0 and tableRecord and not tableRecord.definite and #tableRecord.writes > 0 then
				local literal = {}
				for index = 1, #tableRecord.fields do literal[tableRecord.fields[index]] = true end
				local built = {}
				for field = 1, ws.store:fieldCount(shape) do
					local name = ws.store:fieldNameAt(shape, field)
					local held = ws.store:fieldTypeAt(shape, field)
					if not literal[name] then held = ws.store:union2(held, ws.store:nilType()) end
					built[name] = held
				end
				result = objectFields(ws.store, built, ws.store:indexOf(shape), types.FLAG.INFERRED)
			elseif shape ~= 0 and tableRecord and tableRecord.definite then
				if tableRecord.metatable then
					-- `setmetatable(t, mt)` may answer names through `__index`, so the
					-- built shape is open, not the closed constructor shape.
					local open = {}
					for field = 1, ws.store:fieldCount(shape) do
						open[ws.store:fieldNameAt(shape, field)] = ws.store:fieldTypeAt(shape, field)
					end
					shape = objectFields(ws.store, open, ws.store:indexOf(shape), types.FLAG.INFERRED)
				end
				result = shape
			end
		end
	else
		result = ws.store:anyType()
	end
	nest.base = savedBase
	local limited = (nest.limited or 0) ~= limitedBefore
	activeLocal[key] = nil
	if result ~= nil and ws.revision == startRevision and not limited then
		if unit == nil and ws.unitValues == nil then
			-- A summary that met its own declaration before the enclosing query settled can
			-- answer `unknown`, and a cut can answer `error`; keeping either would outlive the
			-- query that resolves it and feed a later cycle unit a non-bottom seed.
			local resultKind = ws.store:kindOf(result)
			if resultKind ~= types.KIND.unknown and resultKind ~= types.KIND.error then settled[key] = result end
		elseif provisionalCache ~= nil and ws.unitValues == unit then
			provisionalCache[key] = result
		end
	end
	return result
end

--- The type of a function's local, read through its declaration and its writes. A chain of locals
--- longer than the evaluator may nest is settled from its far end, so its length decides neither
--- the answer nor the time.
---@param ws lye.sig.Workspace
---@param file integer
---@param declaring integer
---@param refIndex integer
---@return integer
function soft.localSummaryType(ws, file, declaring, refIndex)
	local key = ((file * 65536) + declaring) * 65536 + refIndex
	local depth, cuts = deep.depth, deep.cuts
	local held = depth > 0 and deep.held[key] or nil
	if held ~= nil then
		nest.limited = (nest.limited or 0) + 1
		deep.cuts = cuts + 1
		return held
	end
	deep.depth = depth + 1
	local result = localSummary(ws, file, declaring, refIndex)
	deep.depth = depth
	if deep.cuts == cuts then return result end
	if depth > 0 then
		deep.held[key] = result
		local count = #deep.pending
		deep.pending[count + 1], deep.pending[count + 2], deep.pending[count + 3] = file, declaring, refIndex
		return result
	end
	local pending = deep.pending
	deep.held, deep.pending = {}, {}
	if #pending == 0 or deep.rounds >= MAX_SETTLE_ROUNDS then return result end
	deep.rounds = deep.rounds + 1
	for index = 1, #pending, 3 do
		cuts = deep.cuts
		soft.localSummaryType(ws, pending[index] --[[@as integer]], pending[index + 1] --[[@as integer]],
			pending[index + 2] --[[@as integer]])
		if deep.cuts ~= cuts then break end
	end
	deep.rounds = deep.rounds - 1
	deep.depth = 1
	result = localSummary(ws, file, declaring, refIndex)
	deep.depth = 0
	deep.held, deep.pending = {}, {}
	return result
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@param guardStart integer?
---@param guardCount integer?
---@param wanted integer?
---@return integer
function soft.evalAt(ws, file, fn, root, guardStart, guardCount, wanted)
	return evalRoot(ws, file, fn, root, guardStart, guardCount, wanted)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param root integer
---@param guardStart integer? 0-based slot in the function's guard columns
---@param guardCount integer?
---@return integer
function soft.eval(ws, file, fn, root, guardStart, guardCount)
	return evalRoot(ws, file, fn, root, guardStart, guardCount, 1)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param position integer
---@return integer
function soft.returnOf(ws, file, fn, position)
	local value = query.get(ws, query.Q_RETURNS, file, fn)
	if value == 0 then
		local entry = query.find(ws, query.Q_RETURNS, file, fn)
		if entry and query.entryState(ws, entry) == 3 then return ws.held[ws.errorUnknown] --[[@as integer]] end
		-- The query answers 0 when the body has no `return` at all, and `sig.returnOf` turns that
		-- into nil. Answering 0 here put the empty id where a type belongs: `pos or fail(...)` for a
		-- `fail` that only raises built a union with it, and the union read the store's zero row.
		return ws.store:nilType()
	end
	return value
end



-- The value of one position of an expression's result list; assigned further down.

--- Whether the skeleton records a member under a module local's name: a method statement, a
--- class block written above the local, or an export. A local whose reset literal has none is
--- not a constructor, and its summary must not pay for building a table shape.
---@param ws lye.sig.Workspace
---@param file integer
---@param index integer
---@param name string
---@return boolean
local function hasNamedMembers(ws, file, index, name)
	local record = ws.files[file]
	if not record then return false end
	local skeleton = record.skeleton
	for member = 1, #skeleton.functions do
		if skeleton.functions[member].className == name then return true end
	end
	for member = 1, #skeleton.classes do
		local class = skeleton.classes[member]
		if class.name == name or class.annotatedLocal == index then return true end
	end
	for member = 1, #(skeleton.exports or {}) do
		if skeleton.exports[member].base == name then return true end
	end
	-- Field writes inside a closure attach to the local's table record, not to an export.
	local tableIndex = columns.fileLocalTable(skeleton, index)
	if tableIndex ~= nil and tableIndex ~= 0 then
		local tableRecord = skeleton.tables[tableIndex]
		if tableRecord and (#tableRecord.fields > 0 or #tableRecord.writes > 0) then return true end
	end
	return false
end

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function computeLocal(ws, file, subKey)
	query.get(ws, query.I_DECLS, file, 0)
	query.get(ws, query.I_MODULE, file, 0)
	query.get(ws, query.I_CLASSFIELDS, 0, 0)
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local index = subKey
	if type(index) ~= "number" or index < 1 or index > columns.fileLocalCount(skeleton) then
		return ws.held[ws.errorUnknown] --[[@as integer]]
	end
	local name = columns.fileLocalName(skeleton, index)
	local castType = localCastType(ws, file, name, 0, columns.fileLocalStart(skeleton, index))
	if castType ~= 0 then return castType end
	local annotation = columns.fileLocalAnnotation(skeleton, index)
	if annotation and annotation ~= "" then
		local start = columns.fileLocalStart(skeleton, index)
		local stop = start
		local sourceText = ws.files[file] and ws.files[file].text or ""
		local at = nil
		local from = 1
		while true do
			local found = sourceText:find(annotation, from, true)
			if not found or found >= start then break end
			at, from = found, found + 1
		end
		if at ~= nil then start, stop = at - 1, at + #annotation - 2 end
		local declared = context.parseFileText(ws, file, annotation, start, stop)
		if declared == nil or ws.store:kindOf(declared) == types.KIND.error then
			-- A declaration naming a type this workspace cannot resolve is still a declaration.
			-- Answering `error` here made every reader of the local an error and let an
			-- unresolved member absorb a union of otherwise useful classes.
			return ws.store:unknownType()
		end
		return declared
	end
	-- A module-scope table local is answered from its table record, which bypasses the
	-- expression evaluator. Honor an inline cast on its initializer first: the cast is the
	-- local's value, and building the table shape can evaluate unrelated fields of the file.
	local castRoot = columns.fileLocalInit(skeleton, index)
	if castRoot and castRoot ~= 0 and kindAt(skeleton, castRoot, 1) == EXPR.cast then
		local written = textAt(skeleton, castRoot, 1) or ""
		local typed = written ~= "" and signatureState.get("init").parseTypeTextQuiet(ws, file, written, 0) or nil
		if typed then return typed end
	end
	local requireName = columns.fileLocalRequireName(skeleton, index)
	if requireName then
		return signatureState.get("module").moduleType(ws, file, requireName)
	end
	local valueKind = columns.fileLocalValueKind(skeleton, index)
	if valueKind == "table" then
		-- The skeleton recorded which declaration the `---@class` block annotates; a class
		-- annotation directly above a table gives the table that class's type.
		local fileRecord = ws.files[file]
		for classIndex = 1, #skeleton.classes do
			if (skeleton.classes[classIndex] --[[@as lye.skeleton.Class]]).annotatedLocal == index then
				local fieldsApi = signatureState.get("fields")
				local binding = fieldsApi.classFieldsFor(ws, file, classIndex)
				if binding ~= 0 then return binding end
				local classId = fileRecord.classId and fileRecord.classId[classIndex]
				if classId then return classId end
			end
		end
	end
	if valueKind == "table" then
		local fileRecord = ws.files[file] --[[@as lye.sig.File]]
		local tableIndex = fileRecord.tableByName[name]
		if tableIndex then
			local tableRecord = skeleton.tables[tableIndex] --[[@as lye.skeleton.Table]]
			local hasField = #tableRecord.fields > 0 or #tableRecord.writes > 0
			if not hasField then
				-- A method declared `function t.f()` carries annotations the table type needs,
				-- even though the skeleton records it as a function rather than a field write.
				for fnIndex = 1, #skeleton.functions do
					if (skeleton.functions[fnIndex] --[[@as lye.skeleton.Function]]).className == name then
						hasField = true
						break
					end
				end
			end
			if hasField then
				local held = signatureState.get("module").tableType(ws, file, name, false)
				return held
			end
		end
	end
	local init = columns.fileLocalInit(skeleton, index)
	local writeCount = columns.fileLocalWriteCount(skeleton, index)
	if init and kindAt(skeleton, init, 1) == EXPR.functionLiteral then
		-- A local bound only to one function literal has exactly one answer: that function's
		-- signature. Reading it through the expression evaluator made the answer depend on the
		-- evaluator's nesting, which a body check can exhaust even though the signature itself
		-- is known.
		local functionIndex = soft.functionIndexOf(ws, file, init)
		local sameFunction = functionIndex ~= 0
		for writeIndex = 1, writeCount do
			local writeExpr = columns.fileLocalWriteExpr(skeleton, index, writeIndex)
			if writeExpr == nil or kindAt(skeleton, writeExpr, 1) ~= EXPR.functionLiteral or soft.functionIndexOf(
				ws,
				file,
				writeExpr
			) ~= functionIndex then
				sameFunction = false
				break
			end
		end
		if sameFunction then return query.get(ws, query.Q_SIG, file, functionIndex) end
	end
	if init and writeCount == 0 then
		-- `local ok, value = f()` shares one initializer call between its targets: the second
		-- local is the call's second result, not the first one again.
		local position = columns.fileLocalResultPosition(skeleton, index)
		if position > 1 then
			local kind = kindAt(skeleton, init, 1)
			if kind == EXPR.call or kind == EXPR.methodCall then
				local held = expressionReturnAt(ws, file, 0, init, position, nil, nil)
				if held ~= 0 then return held end
			end
		end
		return soft.eval(ws, file, 0, init)
	end
	if writeCount == 0 then return ws.store:nilType() end
	local members = {}
	if init then
		-- `local ok, value = f()` shares one initializer call between its targets: the second
		-- local is the call's second result, not the first one again, even once it has writes.
		local initValue = 0
		local position = columns.fileLocalResultPosition(skeleton, index)
		if position > 1 then
			local initKind = kindAt(skeleton, init, 1)
			if initKind == EXPR.call or initKind == EXPR.methodCall then
				initValue = expressionReturnAt(ws, file, 0, init, position, nil, nil)
			end
		end
		if initValue == 0 then initValue = soft.eval(ws, file, 0, init) end
		members[#members + 1] = initValue
	end
	-- A local declared without a table and given one by a write (`local t = nil` then
	-- `t = {}` inside a branch that also writes its fields and methods) is a constructor all
	-- the same. The empty literal alone answers `table`, so its first table-literal write is
	-- replaced by the shape the local's methods and field writes build: `{ go: fn() }?`, not
	-- `table?`. A reset literal after it stays its own value.
	local constructionShape, constructionTried = 0, false
	for writeIndex = 1, writeCount do
		local owner = columns.fileLocalWriteOwner(skeleton, index, writeIndex)
		local writeExpr = columns.fileLocalWriteExpr(skeleton, index, writeIndex)
		local isTable = writeExpr ~= nil and kindAt(skeleton, writeExpr, 1) == EXPR.table
		if isTable and not constructionTried then
			constructionTried = true
			if listLength(skeleton, writeExpr, 1) == 0 and hasNamedMembers(ws, file, index, name) then
				local shape = signatureState.get("module").tableType(ws, file, name, false)
				if shape ~= 0 and ws.store:fieldCount(shape) > 0 then constructionShape = shape end
			end
		end
		if constructionShape ~= 0 and isTable then
			members[#members + 1] = constructionShape
			constructionShape = 0
		else
			-- A write inside a nested function reads that body's own locals, so it is evaluated
			-- in the writing function's context, not the chunk's (where those names do not exist).
			members[#members + 1] = soft.eval(ws, file, owner, writeExpr)
		end
	end
	local held = ws.store:union(members, #(members))
	-- A mutable unannotated local with more than one write loses its literal types.
	if writeCount + (init and 1 or 0) > 1 then
		held = ws.store:widenLiterals(held)
	end
	return held
end

query.register(query.Q_LOCAL, computeLocal, true)

---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@return boolean
local function expressionHasTail(ws, file, root)
	local kind = kindAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, root, 1)
	return kind == EXPR.call or kind == EXPR.vararg
end

--- The result list of a `pcall` call: status, then the callee's first result or an error string.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param expr integer
---@param position integer
---@param guardStart integer? 0-based slot in the function's guard columns
---@param guardCount integer?
---@param successOnly boolean? answer the success row without the failure value
---@param node integer?
---@return integer?
pcallReturnAt = function(ws, file, fn, expr, position, guardStart, guardCount, successOnly, node)
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	node = node or 1
	local args = listLength(skeleton, expr, node)
	if position == 1 then return ws.store:booleanType() end
	if position ~= 2 or args < 1 then return nil end
	-- The protected call's value is the callee's first result, read from the skeleton expression
	-- itself. A callee the evaluator cannot type contributes `any`, which is the honest answer:
	-- guessing from the function's source text read comments and unrelated calls too.
	local first = listAt(skeleton, expr, node, 1)
	-- The callee is the call node's `a`, not this argument list: the skeleton lists only the
	-- protected call's arguments, with the callee value first. `xpcall` puts its handler before
	-- the forwarded arguments, so its value arguments start one position later.
	local callCallee = childAt(skeleton, expr, node, "a")
	local isXpcall = callCallee ~= 0 and kindAt(skeleton, expr, callCallee) == EXPR.name and textAt(
		skeleton,
		expr,
		callCallee
	) == "xpcall"
	local forwardedStart = isXpcall and 3 or 2
	local forwardedCount = args >= forwardedStart and args - forwardedStart + 1 or 0
	-- `pcall(require, "name")` protects a module load. Its value is the module's export, not the
	-- return type of the `require` function value; the error branch is a string only when the
	-- load fails, which a caller that indexes the result has already tested.
	if first ~= 0 and kindAt(skeleton, expr, first) == EXPR.name and textAt(skeleton, expr, first) == "require" and forwardedCount > 0 then
		local nameRoot = listAt(skeleton, expr, node, forwardedStart)
		if nameRoot ~= 0 and kindAt(skeleton, expr, nameRoot) == EXPR.stringLiteral then
			local name = textAt(skeleton, expr, nameRoot) or ""
			-- A module that resolves to no file and is not one of the definitions is not a value
			-- the protected call can give: reading it is the unknown use the caller tested away,
			-- not an `any` that silences the check.
			local known = ws.prelude.modules ~= nil and ws.prelude.modules[name] ~= nil
			if not known then
				local path = ws.files[file] and ws.files[file].path
				-- A file resolution only: the host callback must not run for a guarded load.
				known = require("lye-resolve").moduleFile(ws.config, name, path) ~= nil
			end
			if not known then
				-- The guarded load may resolve at runtime. A captured module value keeps the
				-- unconstrained export (`any`); only the body's own use edge reports unknown.
				return ws.store:anyType()
			end
			return signatureState.get("module").moduleType(ws, file, name)
		end
	end
	local result = ws.store:anyType()
	local typed = false
	local dialect = first ~= 0 and ffiCallNameOf(skeleton, expr, first) or nil
	if dialect ~= nil then
		-- The forwarded call takes the same dialect rule a written `ffi.<call>(...)` does. Its
		-- literal is the first argument after the callee, not the pcall node's first argument.
		local writtenRoot = forwardedCount > 0 and listAt(skeleton, expr, 1, forwardedStart) or 0
		local written = writtenRoot ~= 0 and kindAt(skeleton, expr, writtenRoot) == EXPR.stringLiteral and textAt(
			skeleton,
			expr,
			writtenRoot
		) or nil
		if written then
			result = ffiDialect.callOfLiteral(ws, file, "ffi." .. dialect, written)
			typed = result ~= 0
		elseif dialect == "load" then
			result = ffiDialect.callOfLiteral(ws, file, "ffi.load", "")
			typed = result ~= 0
		end
	end
	if not typed and first ~= 0 then
		-- The arguments after the callee are the forwarded call's arguments, in the same order.
		local forwarded = {}
		for index = forwardedStart, args do
			forwarded[index - forwardedStart + 1] = soft.evalAt(
				ws,
				file,
				fn,
				expr,
				guardStart,
				guardCount,
				listAt(skeleton, expr, 1, index)
			)
		end
		local target = resolveCalleeTarget(ws, file, fn, expr, first)
		if target == fn and target ~= 0 then
			result = ws.store:neverType()
		elseif target ~= 0 then
			local signature = query.get(ws, query.Q_SIG, file, target)
			if ws.store:genericsOf(signature) then
				local bindings = ws.store:bind(signature, forwarded, #forwarded)
				local names = ws.store:genericNamesOf(signature)
				local constraints = ws.store:constraintsOf(signature)
				if names then
					for index = 1, #names do
						local name = ws.store:nameText(names[index])
						if bindings[name] == nil then
							bindings[name] = constraints and constraints[name] or ws.store:unknownType()
						end
					end
				end
				result = firstReturnAt(ws.store, ws.store:instantiate(signature, bindings))
			else
				result = signatureState.get("init").returnOf(ws, file, target, 1)
			end
		else
			local dynamicRequire = kindAt(skeleton, expr, first) == EXPR.name and textAt(skeleton, expr, first) == "require"
			if dynamicRequire then
				result = ws.store:anyType()
			else
				local calleeType = soft.evalAt(ws, file, fn, expr, guardStart, guardCount, first)
				if ws.store:genericsOf(calleeType) then
					local bindings = ws.store:bind(calleeType, forwarded, #forwarded)
					local names = ws.store:genericNamesOf(calleeType)
					local constraints = ws.store:constraintsOf(calleeType)
					if names then
						for index = 1, #names do
							local name = ws.store:nameText(names[index])
							if bindings[name] == nil then
								bindings[name] = constraints and constraints[name] or ws.store:unknownType()
							end
						end
					end
					calleeType = ws.store:instantiate(calleeType, bindings)
				end
				result = firstReturnAt(ws.store, calleeType)
			end
		end
	end
	if successOnly then return result end
	return ws.store:union({ result, ws.store:stringType() }, #({ result, ws.store:stringType() }))
end

--- The type of one value position of a body's `return` statements, without the fixed-row cache:
--- every statement contributes its value at that position, or the later value of its tail call.
--- This is the positional answer the checker's call-result forwarding reads too.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param position integer
---@return integer
function soft.returnAtPosition(ws, file, fn, position)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	if record == nil then return ws.store:nilType() end
	local members = {}
	for statementIndex = 1, columns.returnCount(record) do
		local count = columns.returnValueCount(record, statementIndex)
		local guardStart = columns.returnGuardStart(record, statementIndex)
		local guardCount = columns.returnGuardCount(record, statementIndex)
		if position <= count then
			members[#members + 1] = soft.eval(
				ws,
				file,
				fn,
				columns.returnValueExpr(record, statementIndex, position),
				guardStart,
				guardCount
			)
		else
			local last = count > 0 and columns.returnValueExpr(record, statementIndex, count) or 0
			if last ~= 0 and expressionHasTail(ws, file, last) then
				members[#members + 1] = expressionReturnAt(ws, file, fn, last, position - count + 1, guardStart, guardCount)
			else
				members[#members + 1] = ws.store:nilType()
			end
		end
	end
	if #members == 0 then return ws.store:nilType() end
	return ws.store:union(members, #(members))
end

--- The complete result rows a body's `return` statements give, one row per path. Soft returns
--- otherwise keep only a union per position; a caller that tests one position needs to know which
--- values arrive together.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer[][]
function soft.returnRows(ws, file, fn)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	if not record then return {} end
	-- A wrapper whose whole body is `return callee(...)` carries the callee's answer rows, not
	-- one row of position-wise unions. Same-file tail calls resolve through their source.
	local statementCount = columns.returnCount(record)
	if statementCount == 1 and columns.returnValueCount(record, 1) == 1 then
		local last = columns.returnValueExpr(record, 1, 1)
		if kindAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, last, 1) == EXPR.call then
			local target = resolveCallTarget(ws, file, fn, last, 1)
			if target and target > 0 and target ~= fn then
				local rows = signatureState.get("init").returnRowsFor(ws, file, target)
				if rows ~= nil and #rows > 1 then return rows end
			end
		end
	end
	local rows = {}
	for statementIndex = 1, statementCount do
		local row = {}
		local count = columns.returnValueCount(record, statementIndex)
		local guardStart = columns.returnGuardStart(record, statementIndex)
		local guardCount = columns.returnGuardCount(record, statementIndex)
		for position = 1, count do
			row[position] = soft.eval(
				ws,
				file,
				fn,
				columns.returnValueExpr(record, statementIndex, position),
				guardStart,
				guardCount
			)
		end
		if count > 0 then
			local last = columns.returnValueExpr(record, statementIndex, count)
			if expressionHasTail(ws, file, last) then
				for position = count + 1, count + 8 do
					row[position] = expressionReturnAt(ws, file, fn, last, position - count + 1, guardStart, guardCount)
				end
			end
		end
		rows[#rows + 1] = row
	end
	return rows
end

--- The type of one value of a call expression's result list, for forwarding `return f()`.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param expr integer
---@param position integer
---@param guardStart integer?
---@param guardCount integer?
---@return integer
expressionReturnAt = |ws, file, fn, expr, position, guardStart, guardCount| -> callValueAt(
	ws,
	file,
	fn,
	expr,
	1,
	position,
	guardStart,
	guardCount
)

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param record lye.skeleton.Function
---@param position integer
---@param fixed integer
---@param variadic boolean
---@return integer
local function returnAt(ws, file, fn, record, position, fixed, variadic)
	local members = {}
	local longestTail = nil
	local statementCount = columns.returnCount(record)
	for statementIndex = 1, statementCount do
		local count = columns.returnValueCount(record, statementIndex)
		local guardStart = columns.returnGuardStart(record, statementIndex)
		local guardCount = columns.returnGuardCount(record, statementIndex)
		local last = count > 0 and columns.returnValueExpr(record, statementIndex, count) or 0
		local tail = count > 0 and expressionHasTail(ws, file, last)
		if tail and count > (longestTail and longestTail.count or 0) then
			longestTail = { count = count, root = last }
		end
		if position <= count then
			members[#members + 1] = soft.eval(
				ws,
				file,
				fn,
				columns.returnValueExpr(record, statementIndex, position),
				guardStart,
				guardCount
			)
		elseif tail then
			members[#members + 1] = expressionReturnAt(ws, file, fn, last, position - count + 1, guardStart, guardCount)
		else
			members[#members + 1] = ws.store:nilType()
		end
	end
	if #members == 0 then return ws.store:nilType() end
	return ws.store:union(members, #(members))
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer
local function computeReturns(ws, file, fn)
	query.get(ws, query.I_FN, file, fn)
	query.get(ws, query.I_CLASSFIELDS, 0, 0)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	if not record then return 0 end
	local fixed = 0
	local longestTail, longestTailCount = nil, 0
	local statementCount = columns.returnCount(record)
	for statementIndex = 1, statementCount do
		local count = columns.returnValueCount(record, statementIndex)
		if count > fixed then fixed = count end
		if count > 0 then
			local last = columns.returnValueExpr(record, statementIndex, count)
			if expressionHasTail(ws, file, last) and count >= longestTailCount then
				longestTail, longestTailCount = last, count
			end
		end
	end
	local entry = query.find(ws, query.Q_RETURNS, file, fn)
	local variadic = longestTail ~= nil and longestTailCount == fixed
	if variadic and longestTail and kindAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, longestTail, 1) == EXPR.call then
		local target, moduleName = resolveCallTarget(ws, file, fn, longestTail, 1)
		local callee = childAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, longestTail, 1, "a")
		local name = callee ~= 0 and textAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, longestTail, callee) or nil
		if target == 0 and not moduleName and name ~= "pcall" and name ~= "require" and name ~= "select" then
			variadic = false
		end
	end
	if fixed == 0 then
		if entry then
			local hasBody = record.bodyStop >= record.bodyStart
			if hasBody then
				local held = ws.files[file] --[[@as lye.sig.File]]
				hasBody = held.blankBodies == nil or held.blankBodies[fn] == nil
			end
			-- A body with no `return` that cannot fall off its end only leaves by raising: the
			-- skeleton walked it, so a dependency without text answers this without one. A bare
			-- `return` is a return statement, not a raise: it hands back nothing and is `fn()`.
			if hasBody and statementCount == 0 and record.fallsOffEnd == false then
				query.setEntryExtra(ws, entry, 1, nil)
				query.setEntryFixedCount(ws, entry, 1)
				query.setEntryTail(ws, entry, 0, 0)
				return ws.store:neverType()
			end
			query.setEntryExtra(ws, entry, 0, nil)
			query.setEntryFixedCount(ws, entry, 0)
			query.setEntryTail(ws, entry, 0, 0)
		end
		return 0
	end
	local values = {}
	for position = 1, fixed do
		values[position] = returnAt(ws, file, fn, record, position, fixed, variadic)
	end
	if fixed > 0 and record.fallsOffEnd then
		values[1] = ws.store:union({ values[1] --[[@as integer]], ws.store:nilType() }, #({ values[1], ws.store:nilType() }))
	end
	-- `return pcall(...)` forwards a second result the definitions cannot express: the callee's
	-- first return, or the error string. Detect the protected call in the expression summary,
	-- not by looking for the word in the body.
	if fixed == 1 then
		local skeletonTable = (ws.files[file] --[[@as lye.sig.File]]).skeleton
		for statementIndex = 1, statementCount do
			local count = columns.returnValueCount(record, statementIndex)
			local last = count > 0 and columns.returnValueExpr(record, statementIndex, count) or 0
			if last ~= 0 and kindAt(skeletonTable, last, 1) == EXPR.call then
				local callee = childAt(skeletonTable, last, 1, "a")
				if callee ~= 0 and kindAt(skeletonTable, last, callee) == EXPR.name and (textAt(skeletonTable, last, callee) == "pcall" or textAt(
					skeletonTable,
					last,
					callee
				) == "xpcall") then
					local guardStart = columns.returnGuardStart(record, statementIndex)
					local guardCount = columns.returnGuardCount(record, statementIndex)
					local second = pcallReturnAt(ws, file, fn, last, 2, guardStart, guardCount)
					if second then
						fixed = 2
						values[2] = second
						break
					end
				end
			end
		end
	end
	if entry then
		local tailFn = 0
		if variadic and longestTail then
			if kindAt((ws.files[file] --[[@as lye.sig.File]]).skeleton, longestTail, 1) == EXPR.call then
				tailFn = resolveCallTarget(ws, file, fn, longestTail, 1)
			end
		end
		query.setEntryFixedCount(ws, entry, fixed)
		query.setEntryTail(ws, entry, file, tailFn)
		local extra = {}
		for position = 2, fixed do extra[position - 1] = query.hold(ws, values[position] --[[@as integer]]) end
		query.setEntryExtra(ws, entry, variadic and -1 or fixed, extra)
	end
	return values[1] or ws.store:nilType()
end

query.register(query.Q_RETURNS, computeReturns, true)

return soft
