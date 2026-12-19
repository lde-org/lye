--[[
	Annotation text to kernel ids for functions, classes and aliases.
]]

local columns = require("lye-skeleton.columns")
local query = require("lye-signature.query")
local context = require("lye-signature.context")
local storeModule = require("lye-types.store")
local selfTypes = require("lye-signature.self_type")
local fmt = require("lye-types.format")
local typeParse = require("lye-types.parse")
local scan = require("lye-types.scan")
local KIND = require("lye-types").KIND
local KIND_ALIAS = KIND.alias
local TYPES_FLAG = require("lye-types").FLAG
local signatureState = require("lye-signature.state")

---@class lye.sig.AnnotateApi
local annotate = {}

---@type table<string, { plain: string, base: string, root: string }>
local ownerNameCache = {}

--- The plain, base and library roots of a class/method owner spelling. Every class build and
--- method scan asks for the same owners, and stripping stars/dots with patterns allocated a
--- fresh string per method each time.
---@param owner string
---@return string plain
---@return string base
---@return string root
local function ownerNames(owner)
	local held = ownerNameCache[owner]
	if held ~= nil then return held.plain, held.base, held.root end
	local plain = owner:gsub("%*+$", "")
	local base = plain:match("([^%.]+)$") or plain
	local root = base:gsub("lib$", "")
	held = { plain = plain, base = base, root = root }
	ownerNameCache[owner] = held
	return plain, base, root
end

--- Paths a workspace could not load for a declaration, so the miss is reported once per path
--- rather than on every classDef read. Weak keys: a dropped workspace leaves nothing behind.
---@type table<lye.sig.Workspace, table<string, boolean>>
local unloadableLogged = setmetatable({}, { __mode = "k" })

--- Query keys whose definition the current walk is building, per workspace, by file then class.
--- A field that names its own class, or a parent fit inside a build, reads the definition being
--- built instead of asking the query for itself. Rows are kept for the workspace's lifetime and
--- reused across class builds; weak workspace keys keep a dropped workspace collectable.
---@type table<lye.sig.Workspace, table<integer, table<number, boolean>>>
local bindingKeys = setmetatable({}, { __mode = "k" })

---@param ws lye.sig.Workspace
---@param file integer
---@param class number
---@return boolean
local function isBinding(ws, file, class)
	local byFile = bindingKeys[ws]
	local row = byFile and byFile[file]
	return row ~= nil and row[class] == true
end

--- Whether a class definition is being built right now. A type that names the class being built
--- must not ask for that definition again; the field answers `unknown` through the cycle instead.
---@param ws lye.sig.Workspace
---@param file integer
---@param class number
---@return boolean
function annotate.isBinding(ws, file, class)
	return isBinding(ws, file, class)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param class number
---@return nil
local function beginBinding(ws, file, class)
	local byFile = bindingKeys[ws]
	if byFile == nil then
		byFile = {}
		bindingKeys[ws] = byFile
	end
	local row = byFile[file]
	if row == nil then
		row = {}
		byFile[file] = row
	end
	row[class] = true
end

---@param ws lye.sig.Workspace
---@param file integer
---@param class number
---@return nil
local function endBinding(ws, file, class)
	local byFile = bindingKeys[ws]
	if byFile == nil then return end
	local row = byFile[file]
	if row == nil then return end
	row[class] = nil
end

---@param text string
---@return boolean
local function isVariadicTail(text)
	return text:match("^%s*%.%.%.") ~= nil or text:match("%.%.%.%s*$") ~= nil
end

---@param text string
---@return string
local function stripDots(text)
	return (text:gsub("^%s*%.%.%.%s*", ""):gsub("%s*%.%.%.%s*$", ""))
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@class lye.sig.OverloadInfo
---@field id integer
---@field names string[]?
---@field nameCount integer
---@field spanStart integer?
---@field spanStop integer?

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param text string
---@param start integer
---@param stop integer
---@return integer
local function parseOrError(ws, file, fn, text, start, stop)
	local parsed = context.parseQuiet(text, start, stop)
	if parsed then return parsed end
	query.report(
		ws,
		file,
		"invalid-annotation",
		start,
		stop,
		"invalid type annotation " .. fmt.code(text),
		query.Q_SIG,
		fn
	)
	return ws.held[ws.errorUnknown] --[[@as integer]]
end

--- Fill `values` with the return shape of a body whose value a cycle cut: one cycle-unknown slot
--- per value the longest `return` hands back.
---@param ws lye.sig.Workspace
---@param record lye.skeleton.Function
---@param values integer[]
---@return integer[]
local function cutReturns(ws, record, values)
	local cut = ws.held[ws.errorUnknown]
	for statementIndex = 1, columns.returnCount(record) do
		for position = #values + 1, columns.returnValueCount(record, statementIndex) do
			values[position] = cut
		end
	end
	return values
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param record lye.skeleton.Function
---@return integer[]
local function returnTypes(ws, file, fn, record)
	local returnCount = columns.annotationReturnCount(record)
		---@type integer[]
	local values = {}
	local spread = false
	if returnCount > 0 then
		for index = 1, returnCount do
			local text = columns.annotationReturn(record, index)
			local start, stop = columns.annotationReturnSpan(record, index)
			if start == nil or stop == nil then start, stop = record.start, record.stop end
			local last = index == returnCount
			if last and isVariadicTail(text) then
				spread = true
				local body = stripDots(text)
				if body ~= "" then
					values[#values + 1] = parseOrError(ws, file, fn, body, start, stop)
				end
			else
				values[#values + 1] = parseOrError(ws, file, fn, text, start, stop)
			end
		end
		return values, spread
	end
	query.get(ws, query.Q_RETURNS, file, fn)
	local entry = query.find(ws, query.Q_RETURNS, file, fn)
	local state = entry and query.entryState(ws, entry) or 0
	if state ~= 2 then
		-- A read cut by a cycle has no settled row of its own: the returns are still being
		-- computed (1), settled as a cut cycle member (3), or answered without computing (0).
		-- During a unit's round the row mirrors the round's answer for the first position, and a
		-- settled cut is the cut. The remaining shape is still the body's: one cycle-unknown slot
		-- per value the longest `return` hands back. Reading it as no returns made `fn()` of a
		-- function that returns a value.
		local first = entry and query.entryValue(ws, entry) or 0
		if first ~= 0 then values[1] = ws.held[first] end
		return cutReturns(ws, record, values), false
	end
	if not entry or query.entryValue(ws, entry) == 0 then return {}, false end
	local held = ws.held
	values[1] = held[query.entryValue(ws, entry)]
	local total = query.entryExtraTotal(ws, entry)
	if total == -1 then
		spread = true
		total = query.entryFixedCount(ws, entry)
	end
	for index = 2, total do
		local heldIndex = query.entryExtraHeld(ws, entry, index - 1)
		values[index] = heldIndex and held[heldIndex] or ws.held[ws.errorUnknown]
	end
	-- A variadic tail `return callee()` forwards the callee's later positions too. The fixed
	-- answer names the first; a call with more targets has to read the tail's next ones, or every
	-- position repeats the first.
	local tailFile, tailFn = query.entryTail(ws, entry)
	if spread and total >= 1 and tailFn ~= 0 then
		local tailEntry = query.find(ws, query.Q_RETURNS, tailFile, tailFn)
		local tailTotal = tailEntry and query.entryExtraTotal(ws, tailEntry) or 0
		if tailTotal == -1 then tailTotal = tailEntry and query.entryFixedCount(ws, tailEntry) or 0 end
		if tailTotal > 1 then
			local sig = signatureState.get("init")
			for position = 2, tailTotal do
				values[total + position - 1] = sig.returnOf(ws, tailFile, tailFn, position)
			end
		end
	end
	return values, spread
end

--- Push the parse frames a function's annotations are read in: one per enclosing function,
--- outermost first, then the function's own frame carrying its class generics and written
--- `---@generic` names. The signature query and a same-component read both parse through this,
--- so an annotation is never read without the scope its text was written in.
---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.skeleton.Function
---@param start integer?
---@param stop integer?
---@return integer parents
---@return integer[] genericIds
---@return integer implicitSelf
---@return table<string, boolean>? consts the generics written `const T`
local function pushSignatureScope(ws, file, record, start, stop)
	local recordFile = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = recordFile.skeleton
	-- Enclosing generic scopes, outermost first.
	local parents = {}
	local parent = record.parent
	while parent and parent ~= 0 do
		parents[#parents + 1] = parent
		parent = skeleton.functions[parent] and skeleton.functions[parent].parent or 0
	end
	for index = #parents, 1, -1 do
		local ancestor = skeleton.functions[parents[index]] --[[@as lye.skeleton.Function]]
		context.pushFrame(ws, file)
		local ancestorGenericCount = columns.annotationGenericCount(ancestor)
		for genericIndex = 1, ancestorGenericCount do
			local name, constraintText, _, pack = columns.annotationGeneric(ancestor, genericIndex)
			local nameId = ws.store:nameId(name)
			local constraint = 0
			if constraintText then
				constraint = context.parseQuiet(constraintText, ancestor.start, ancestor.stop) or 0
			end
			context.addGeneric(nameId, ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack))
		end
	end
	context.pushFrame(ws, file)

	-- A method's annotations read the class's generic parameters (`---@class Box<T>` then
	-- `---@return T` on `function Box:get`). The class scope is outside the method's own
	-- `---@generic` list, which is added next and shadows these by name.
	local implicitSelf = 0
	if record.className then
		local classIndex = recordFile.classByName[record.className] or recordFile.classByName[record.className:match(
			"([^%.]+)$"
		) or ""]
		local class = classIndex and skeleton.classes[classIndex]
		if class then
			for classGeneric = 1, #class.generics do
				local generic = class.generics[classGeneric]
				local constraint = 0
				if generic.constraintText then
					constraint = context.parseQuiet(generic.constraintText, class.start, class.stop) or 0
				end
				context.addGeneric(
					ws.store:nameId(generic.name),
					ws.store:genericParam(generic.name, constraint ~= 0 and constraint or nil, generic.pack)
				)
			end
		end
		if selfTypes.recordUses(record) then
			local classType = selfTypes.constraintClass(ws, file, record, classIndex, class)
			if classType ~= 0 or class ~= nil then
				implicitSelf = selfTypes.addScope(ws, classType)
			end
		end
	end

	local genericIds = {}
	---@type table<string, boolean>?
	local consts = nil
	local writtenGenericCount = columns.annotationGenericCount(record)
	for index = 1, writtenGenericCount do
		local name, constraintText, _, pack, isConst = columns.annotationGeneric(record, index)
		if isConst then
			consts = consts or {}
			consts[name] = true
		end
		local constraint = 0
		if constraintText then
			constraint = context.parseQuiet(constraintText, start, stop) or 0
		end
		local id = ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack)
		genericIds[#genericIds + 1] = id
		context.addGeneric(ws.store:nameId(name), id)
	end
	return #parents, genericIds, implicitSelf, consts
end

--- Pop a function's parse frame and its enclosing frames.
---@param parents integer
---@return nil
local function popSignatureScope(parents)
	context.popFrame()
	for _ = 1, parents do context.popFrame() end
end

--- The written parameter names of an overload callable, aligned with its fixed parameter list.
--- The varargs slot is not part of `fn`'s fixed parameters and is excluded here too.
---@param text string
---@return string[] names
---@return integer count
local function overloadParameterNames(text)
	local body = scan.trim(text or "")
	local openAt, angle = nil, 0
	for index = 1, #body do
		local char = body:sub(index, index)
		if char == "<" then
			angle = angle + 1
		elseif char == ">" then
			if angle > 0 then angle = angle - 1 end
		elseif char == "(" and angle == 0 then
			openAt = index
			break
		end
	end
	if openAt == nil then return {}, 0 end
	local depth, closeAt = 0, nil
	for index = openAt, #body do
		local char = body:sub(index, index)
		if char == "(" then
			depth = depth + 1
		elseif char == ")" then
			depth = depth - 1
			if depth == 0 then
				closeAt = index
				break
			end
		end
	end
	if closeAt == nil then return {}, 0 end
	---@type string[]
	local names = {}
	local count = 0
	for _, partText in ipairs(scan.splitTopLevel(body:sub(openAt + 1, closeAt - 1), 44)) do
		local part = scan.trim(partText)
		if part ~= "" and part:sub(1, 3) ~= "..." then
			local marked = part:match("^noescape%s+(.+)$")
			if marked and marked:match("^[%w_]+%??%s*:") then part = marked end
			count = count + 1
			local name = part:match("^([%w_]+)%??%s*:")
			if name == nil and part == "self" then name = "self" end
			if name ~= nil then names[count] = name end
		end
	end
	return names, count
end

--- The parameter position an overload names, when it names one.
---@param info lye.sig.OverloadInfo
---@param name string?
---@return integer?
local function overloadNamedPosition(info, name)
	if name == nil or name == "..." or info.names == nil then return nil end
	for index = 1, info.nameCount or 0 do
		if info.names[index] == name then return index end
	end
	return nil
end

--- The type an overload supplies at the implementation's parameter position. A named parameter
--- matches by name when the overload names one; otherwise the position decides, and a position
--- the overload leaves out contributes `nil`.
---@param store lye.types.Store
---@param infos lye.sig.OverloadInfo[]
---@param index integer
---@param name string?
---@return integer
local function overloadParamType(store, infos, index, name)
	if #infos == 0 then return 0 end
	local values, count = {}, 0
	for infoIndex = 1, #infos do
		local info = infos[infoIndex]
		local fn = info.id
		local fixed = store:vecCount(1, fn)
		local position = overloadNamedPosition(info, name)
		if position == nil and index <= fixed then position = index end
		local value = nil
		if position ~= nil and position <= fixed then
			value = store:vecAt(1, fn, position)
		elseif position == nil and index > fixed and store:hasFlag(fn, TYPES_FLAG.VARIADIC) then
			value = store:variadicOf(fn)
			if value == 0 then value = store:anyType() end
		end
		if value == nil then value = store:nilType() end
		count = count + 1
		values[count] = value
	end
	if count == 1 then return values[1] --[[@as integer]] end
	return store:union(values, count)
end

--- The union an overload list contributes to an implementation's `...` parameter. An overload
--- without varargs supplies no extra arguments, which is the same as `nil` at the position.
---@param store lye.types.Store
---@param infos lye.sig.OverloadInfo[]
---@return integer
local function overloadVarargType(store, infos)
	if #infos == 0 then return 0 end
	local values, count = {}, 0
	for index = 1, #infos do
		local fn = infos[index].id --[[@as integer]]
		count = count + 1
		if store:hasFlag(fn, TYPES_FLAG.VARIADIC) then
			local value = store:variadicOf(fn)
			values[count] = value ~= 0 and value or store:anyType()
		else
			values[count] = store:nilType()
		end
	end
	if count == 1 then return values[1] --[[@as integer]] end
	return store:union(values, count)
end

--- A declared field's callable shape, unwrapping an optional field (`(fun(...): T)?`).
---@param store lye.types.Store
---@param id integer
---@return integer
local function callableFieldOf(store, id)
	if id == 0 then return 0 end
	local kind = store:kindOf(id)
	if kind == KIND.fn then return id end
	if kind ~= KIND.union then return 0 end
	if store:containsNil(id) then
		local nonNil = store:nonNil(id) or 0
		if nonNil == 0 then return 0 end
		id, kind = nonNil, store:kindOf(nonNil)
		if kind == KIND.fn then return id end
		if kind ~= KIND.union then return 0 end
	end
	local found, functions, others = 0, 0, 0
	for index = 1, store:vecCount(1, id) do
		local member = store:vecAt(1, id, index)
		local memberKind = store:kindOf(member)
		if memberKind == KIND.fn then
			found, functions = member, functions + 1
		elseif memberKind ~= KIND["nil"] then
			others = others + 1
		end
	end
	if functions == 1 and others == 0 then return found end
	return 0
end

--- A field or method that is an instance member: its callable takes a receiver.
--- A dot-defined static function or a plain function-valued field without `self` does not
--- participate in inherited method typing.
---@param store lye.types.Store
---@param id integer
---@return integer
local function instanceCallableOf(store, id)
	local callable = callableFieldOf(store, id)
	if callable ~= 0 and (store:hasFlag(callable, TYPES_FLAG.METHOD) or store:hasFlag(callable, TYPES_FLAG.RECEIVER)) then
		return callable
	end
	return 0
end

--- Bind a class application's generic names in the current parse frame, returning the
--- substitutions for callable types resolved through the declaration.
---@param ws lye.sig.Workspace
---@param classRecord lye.skeleton.Class
---@param classType integer
---@return table<string, integer> bindings
local function addClassGenerics(ws, classRecord, classType)
	local store = ws.store
	local generics = classRecord.generics or {}
	local argumentCount = classType ~= 0 and store:vecCount(1, classType) or 0
	local bindings = {}
	for index = 1, #generics do
		local generic = generics[index]
		local argument = index <= argumentCount and store:vecAt(1, classType, index) or 0
		if argument == 0 and generic.defaultText and generic.defaultText ~= "" then
			argument = context.parseQuiet(generic.defaultText, classRecord.start, classRecord.stop) or 0
		end
		if argument == 0 and generic.constraintText and generic.constraintText ~= "" then
			argument = context.parseQuiet(generic.constraintText, classRecord.start, classRecord.stop) or 0
		end
		if argument ~= 0 then
			context.addGeneric(store:nameId(generic.name), argument)
			bindings[generic.name] = argument
		else
			local constraint = 0
			if generic.constraintText and generic.constraintText ~= "" then
				constraint = context.parseQuiet(generic.constraintText, classRecord.start, classRecord.stop) or 0
			end
			context.addGeneric(
				store:nameId(generic.name),
				store:genericParam(generic.name, constraint ~= 0 and constraint or nil, generic.pack)
			)
		end
	end
	return bindings
end

--- Parse a class's annotations with its generic parameters bound to the application's
--- arguments (or the declaration's default/constraint for a bare application).
---@param ws lye.sig.Workspace
---@param sourceFile integer
---@param classRecord lye.skeleton.Class
---@param classType integer
---@generic R
---@param body fun(bindings: table<string, integer>): R
---@return R
local function withClassScope(ws, sourceFile, classRecord, classType, body)
	context.pushFrame(ws, sourceFile)
	local bindings = addClassGenerics(ws, classRecord, classType)
	local result = body(bindings)
	context.popFrame()
	return result
end

--- The function statement that defines one member on a class declaration.
---@param recordFile lye.sig.File
---@param classRecord lye.skeleton.Class
---@param name string
---@return integer
local function classMethodIndexIn(recordFile, classRecord, name)
	local map
	if classRecord.annotatedLocal then
		map = recordFile.methodsByOwnerLocal and recordFile.methodsByOwnerLocal[classRecord.annotatedLocal]
	elseif classRecord.ownerLocal then
		map = recordFile.methodsByOwnerLocal and recordFile.methodsByOwnerLocal[classRecord.ownerLocal]
	elseif classRecord.annotatedGlobal then
		map = recordFile.methodsByOwnerGlobal and recordFile.methodsByOwnerGlobal[classRecord.annotatedGlobal]
	elseif classRecord.ownerGlobal then
		map = recordFile.methodsByOwnerGlobal and recordFile.methodsByOwnerGlobal[classRecord.ownerGlobal]
	end
	if map == nil then
		map = recordFile.methodsByClassName and recordFile.methodsByClassName[classRecord.name]
	end
	return map and map[name] or 0
end

--- Parse a class declaration's annotations with its own generic parameters in scope as
--- parameters (not supplied arguments), as the declaration itself spells them.
---@param ws lye.sig.Workspace
---@param sourceFile integer
---@param classRecord lye.skeleton.Class
---@generic R
---@param body fun(): R
---@return R
local function withClassGenericScope(ws, sourceFile, classRecord, body)
	local store = ws.store
	context.pushFrame(ws, sourceFile)
	local generics = classRecord.generics or {}
	for index = 1, #generics do
		local generic = generics[index]
		local constraint = 0
		if generic.constraintText and generic.constraintText ~= "" then
			constraint = context.parseQuiet(generic.constraintText, classRecord.start, classRecord.stop) or 0
		end
		context.addGeneric(
			store:nameId(generic.name),
			store:genericParam(generic.name, constraint ~= 0 and constraint or nil, generic.pack)
		)
	end
	local result = body()
	context.popFrame()
	return result
end

--- A field declared directly on one class record, parsed in the class's generic scope.
--- The second answer distinguishes a field that is absent from one that failed to parse.
---@param ws lye.sig.Workspace
---@param sourceFile integer
---@param classRecord lye.skeleton.Class
---@param classType integer? nil reads the enclosing method's frame
---@param name string
---@param fallbackStart integer
---@param fallbackStop integer
---@return boolean found
---@return integer id
local function declaredFieldOfClass(ws, sourceFile, classRecord, classType, name, fallbackStart, fallbackStop)
	local field
	for index = 1, #(classRecord.fields or {}) do
		if classRecord.fields[index].name == name then
			field = classRecord.fields[index]
			break
		end
	end
	if field == nil then return false, 0 end
	local function read()
		local start = classRecord.start or fallbackStart
		local stop = classRecord.stop or fallbackStop
		local id = context.parseQuiet(field.type, start, stop) or 0
		if id ~= 0 and field.optional then
			id = ws.store:union({ id --[[@as integer]], ws.store:nilType() }, 2)
		end
		return id
	end
	if classType ~= nil then
		return true, withClassScope(ws, sourceFile, classRecord, classType, read)
	end
	return true, read()
end

--- The inherited field callable a method implements, resolved through each parent application
--- with its type arguments (or generic default/constraint) substituted.
---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.skeleton.Function
---@param methodName string?
---@param start integer
---@param stop integer
---@return integer callable
local function resolveInheritedCallable(ws, file, record, methodName, start, stop)
	if not record.className or not methodName then return 0 end
	local store = ws.store
	local recordFile = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = recordFile and recordFile.skeleton
	if not skeleton then return 0 end
	local classIndex = recordFile.classByName[record.className] or recordFile.classByName[record.className:match(
		"([^%.]+)$"
	) or ""]
	local class = classIndex and skeleton.classes[classIndex]

	---@param sourceFile integer
---@param classRecord lye.skeleton.Class
---@param classType integer
---@param name string
---@return boolean
---@return integer
local function declaredOnClass(sourceFile, classRecord, classType, name)
		local sourceRecord = ws.files[sourceFile]
		if sourceRecord == nil or sourceRecord.skeleton == nil then return false, 0 end
		local found, id, methodId = false, 0, 0
		withClassScope(ws, sourceFile, classRecord, classType, function(bindings)
			found, id = declaredFieldOfClass(ws, sourceFile, classRecord, nil, name, start, stop)
			if not found then
				local fnIndex = classMethodIndexIn(sourceRecord, classRecord, name)
				local fnRecord = fnIndex ~= 0 and sourceRecord.skeleton.functions[fnIndex] or nil
				if fnRecord ~= nil and fnRecord ~= record then
					local signature = query.get(ws, query.Q_SIG, sourceFile, fnIndex)
					if signature ~= nil and signature ~= 0 then
						if next(bindings) ~= nil then
							signature = store:substitute(signature, bindings)
						end
						methodId = signature or 0
					end
				end
			end
		end)
		if found then return true, id end
		if methodId ~= 0 then return true, methodId end
		return false, 0
	end

	---@param classType integer
---@param name string
---@return boolean
---@return integer
local function declaredOnType(classType, name)
		local fieldsApi = signatureState.get("fields")
		local seen = {}
		local list = fieldsApi.sourcesOf(ws, classType)
		if list then
			for index = 1, #list do
				local packed = list[index]
				local sourceFile = math.floor(packed / 65536)
				local sourceClass = packed - sourceFile * 65536
				local key = sourceFile * 65536 + sourceClass
				if not seen[key] then
					seen[key] = true
					local sourceRecord = ws.files[sourceFile]
					local classRecord = sourceRecord and sourceRecord.skeleton and sourceRecord.skeleton.classes[sourceClass]
					if classRecord then
						local found, id = declaredOnClass(sourceFile, classRecord, classType, name)
						if found then return true, id end
					end
				end
			end
		end
		local sourceFile, sourceClass = fieldsApi.sourceOf(ws, classType, store)
		if sourceFile ~= 0 then
			local key = sourceFile * 65536 + sourceClass
			if not seen[key] then
				local sourceRecord = ws.files[sourceFile]
				local classRecord = sourceRecord and sourceRecord.skeleton and sourceRecord.skeleton.classes[sourceClass]
				if classRecord then
					return declaredOnClass(sourceFile, classRecord, classType, name)
				end
			end
		end
		return false, 0
	end

	---@param classType integer
---@param depth integer
---@param visited table<integer, boolean>
---@return boolean
---@return integer
local function resolveType(classType, depth, visited)
		if classType == 0 or depth > 8 then return false, 0 end
		local key = classType
		if visited[key] then return false, 0 end
		visited[key] = true
		local found, raw = declaredOnType(classType, methodName)
		if found then
			if raw == 0 then return true, 0 end
			return true, instanceCallableOf(store, raw)
		end
		local fieldsApi = signatureState.get("fields")
		local sourceFile, sourceClass = fieldsApi.sourceOf(ws, classType, store)
		if sourceFile == 0 then return false, 0 end
		local sourceRecord = ws.files[sourceFile]
		local classRecord = sourceRecord and sourceRecord.skeleton and sourceRecord.skeleton.classes[sourceClass]
		if not classRecord then return false, 0 end
		local parentTypes = withClassScope(ws, sourceFile, classRecord, classType, function()
			local parents = {}
			for index = 1, #(classRecord.parents or {}) do
				local parent = context.parseQuiet(classRecord.parents[index], classRecord.start or start, classRecord.stop or stop)
				if parent and parent ~= 0 then parents[#parents + 1] = parent end
			end
			return parents
		end) --[[@as integer[] ]]
		for index = 1, #parentTypes do
			local inherited, callable = resolveType(parentTypes[index], depth + 1, visited)
			if inherited then
				if callable ~= 0 then return true, callable end
				return true, 0
			end
		end
		return false, 0
	end

	if class then
		local found, raw = false, 0
		local parentTypes = {}
		withClassGenericScope(ws, file, class, function()
			found, raw = declaredFieldOfClass(ws, file, class, nil, methodName, start, stop)
			if not found then
				for index = 1, #(class.parents or {}) do
					local parent = context.parseQuiet(class.parents[index], start, stop)
					if parent and parent ~= 0 then parentTypes[#parentTypes + 1] = parent end
				end
			end
		end)
		if found then
			if raw == 0 then return 0 end
			return callableFieldOf(store, raw)
		end
		local visited = {}
		for index = 1, #parentTypes do
			local inherited, callable = resolveType(parentTypes[index], 0, visited)
			if inherited then return callable end
		end
		return 0
	end
	local classId = signatureState.get("fields").classOf(ws, file, record.className) or 0
	if classId == 0 then return 0 end
	local inherited, callable = resolveType(classId, 0, {})
	if inherited then return callable end
	return 0
end

annotate.resolveInheritedCallable = resolveInheritedCallable

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function compute(ws, file, subKey)
	query.get(ws, query.I_DECLS, file, 0)
	query.get(ws, query.I_CLASSFIELDS, 0, 0)
	local recordFile = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = recordFile.skeleton
	local record = skeleton.functions[subKey]
	if not record then return ws.held[ws.errorUnknown] --[[@as integer]] end
	local start, stop = record.start, record.stop
	local parentCount, genericIds, implicitSelf, consts = pushSignatureScope(ws, file, record, start, stop)

	local overloads = {}
	local overloadInfos = {}
	local overloadCount = columns.annotationOverloadCount(record)
	for index = 1, overloadCount do
		local text = columns.annotationOverload(record, index)
		local oStart, oStop = columns.annotationOverloadSpan(record, index)
		local parsed = context.parseQuiet(text, start, stop)
		if parsed then
			if implicitSelf ~= 0 then parsed = selfTypes.wrapFn(ws.store, parsed, implicitSelf) end
			overloads[#overloads + 1] = parsed
			local names, nameCount = overloadParameterNames(text)
			overloadInfos[#overloadInfos + 1] = {
				id = parsed,
				names = names,
				nameCount = nameCount,
				spanStart = oStart,
				spanStop = oStop
			}
		else
			query.report(
				ws,
				file,
				"invalid-annotation",
				oStart or start,
				oStop or stop,
				"invalid `@overload` annotation",
				query.Q_SIG,
				subKey
			)
		end
	end

	---@type integer[]
	local params = {}
	if record.isMethod then
		-- An explicit `---@param self T` overrides the class the method implements: a method
		-- added to a value the file declares can name a narrower receiver than the class's field.
		local selfTypeText = columns.paramCount(record) > 0 and columns.paramName(record, 1) == "self" and columns.paramTypeText(
			record,
			1
		) or nil
		if selfTypeText and selfTypeText ~= "" then
			params[1] = parseOrError(ws, file, subKey, selfTypeText, start, stop)
		elseif implicitSelf ~= 0 then
			-- `Self` without a written `@param self` needs the receiver bound to the same
			-- implicit generic, so a call on a subclass infers the subclass.
			params[1] = implicitSelf
		else
			local fields = signatureState.get("fields")
			local receiver = fields.receiverOf(ws, file, record)
			params[1] = receiver ~= 0 and receiver or ws.held[ws.implicitAny]
		end
		if params[1] == ws.held[ws.implicitAny] and #overloadInfos > 0 then
			local derived = overloadParamType(ws.store, overloadInfos, 1, "self")
			if derived ~= 0 then params[1] = derived end
		end
	end
	-- A method implemented without written parameter types takes them from the field it
	-- implements, wherever that field was declared: `function App:start(assets)` inherits
	-- `start(self, assets: string)` from the class `App` derives from.
	local methodName = record.name and (record.name:match("[.:]([^.:]+)$") or record.name) or nil
	local inheritedFn = resolveInheritedCallable(ws, file, record, methodName, start, stop)
	local paramCount = columns.paramCount(record)
	local firstParam = (record.isMethod and paramCount > 0 and columns.paramName(record, 1) == "self") and 2 or 1
	local inheritedCount = inheritedFn ~= 0 and ws.store:vecCount(1, inheritedFn) or 0
	local inheritedHasReceiver = inheritedFn ~= 0 and ws.store:hasFlag(inheritedFn, TYPES_FLAG.METHOD)
	local methodHasWrittenSelf = columns.paramCount(record) > 0 and columns.paramName(record, 1) == "self"
	local paramNames = {}
	local annotationParams = columns.annotationParamCount(record)
	if record.isMethod then paramNames[1] = "self" end
	for index = firstParam, paramCount do
		local name, typeText = columns.paramName(record, index), columns.paramTypeText(record, index)
		local pStart, pStop
		if index <= annotationParams then pStart, pStop = columns.annotationParamTypeSpan(record, index) end
		if pStart == nil or pStop == nil then pStart, pStop = start, stop end
		local id
		if name ~= "..." then
			if typeText and typeText ~= "" then
				id = parseOrError(ws, file, subKey, typeText, pStart, pStop)
			else
				local inheritedIndex = 0
				if record.isMethod then
					local writtenFirst = methodHasWrittenSelf and 2 or 1
					local ordinal = index - writtenFirst + 1
					inheritedIndex = ordinal + (inheritedHasReceiver and 1 or 0)
				elseif methodHasWrittenSelf then
					if index == 1 then
						inheritedIndex = inheritedHasReceiver and 1 or 0
					else
						local ordinal = index - 1
						inheritedIndex = ordinal + (inheritedHasReceiver and 1 or 0)
					end
				else
					inheritedIndex = index + (inheritedHasReceiver and 1 or 0)
				end
				if inheritedFn ~= 0 and inheritedIndex >= 1 and inheritedIndex <= inheritedCount then
					id = ws.store:vecAt(1, inheritedFn, inheritedIndex)
				else
					id = ws.held[ws.implicitAny]
				end
			end
			if id == ws.held[ws.implicitAny] and #overloadInfos > 0 then
				local derived = overloadParamType(ws.store, overloadInfos, #params + 1, name)
				if derived ~= 0 then id = derived end
			end
			if columns.paramOptional(record, index) then
				id = ws.store:union({ id --[[@as integer]], ws.store:nilType() }, #({ id, ws.store:nilType() }))
			end
			if columns.paramNoescape(record, index) then id = ws.store:noescape(id --[[@as integer]]) end
			params[#params + 1] = id
			paramNames[#paramNames + 1] = name
		end
	end
	query.get(ws, query.I_FN, file, subKey)

	-- A method that writes its own annotations must still fit the callable it implements.
	local ownReturnAnnotations = columns.annotationReturnCount(record) > 0
	local hasWrittenSignature = columns.annotationParamCount(record) > 0 or ownReturnAnnotations or (columns.annotationTypeText(
		record
	) or "") ~= "" or overloadCount > 0
	---@type integer[]
	local values
	local spread
	local inheritedReturns = inheritedFn ~= 0 and ws.store:vecCount(2, inheritedFn) or 0
	if inheritedReturns > 0 and not hasWrittenSignature then
		values = {}
		for index = 1, inheritedReturns do
			values[index] = ws.store:vecAt(2, inheritedFn, index)
		end
		spread = ws.store:hasFlag(inheritedFn, TYPES_FLAG.SPREAD)
	else
		values, spread = returnTypes(ws, file, subKey, record)
	end
	if inheritedFn ~= 0 and hasWrittenSignature then
		local store = ws.store
		local mismatch
		local implExplicitStart = (record.isMethod or methodHasWrittenSelf) and 2 or 1
		local inheritedExplicitCount = inheritedCount - (inheritedHasReceiver and 1 or 0)
		for ordinal = 1, inheritedExplicitCount do
			local inheritedParam = store:vecAt(1, inheritedFn, (inheritedHasReceiver and 1 or 0) + ordinal)
			local implIndex = implExplicitStart + ordinal - 1
			if implIndex <= #params then
				local implParam = params[implIndex]
				if not store:isAssignable(inheritedParam, implParam) then
					mismatch = string.format(
						"parameter %s: %s",
						fmt.code(paramNames[implIndex] or tostring(ordinal)),
						fmt.mismatch(fmt.type(store, inheritedParam), fmt.type(store, implParam))
					)
					break
				end
			else
				break
			end
		end
		if mismatch == nil then
			for ordinal = inheritedExplicitCount + 1, #params - (implExplicitStart - 1) do
				local implParam = assert(params[implExplicitStart + ordinal - 1])
				if not store:isAssignable(store:nilType(), implParam) then
					mismatch = string.format(
						"parameter %s is required but the inherited declaration has no such parameter",
						fmt.code(paramNames[implExplicitStart + ordinal - 1] or tostring(ordinal))
					)
					break
				end
			end
		end
		if mismatch == nil and ownReturnAnnotations then
			for position = 1, inheritedReturns do
				local inheritedReturn = store:vecAt(2, inheritedFn, position)
				if store:kindOf(inheritedReturn) ~= KIND.void then
					local implReturn
					if position <= #values then
						implReturn = values[position]
					elseif spread and #values > 0 then
						implReturn = values[#values]
					else
						implReturn = store:nilType()
					end
					if not store:isAssignable(implReturn, inheritedReturn) then
						mismatch = string.format(
							"return %d: %s",
							position,
							fmt.mismatch(fmt.type(store, inheritedReturn), fmt.type(store, implReturn))
						)
						break
					end
				end
			end
		end
		if mismatch ~= nil then
			query.report(
				ws,
				file,
				"override-mismatch",
				start,
				start,
				"method " .. fmt.code(methodName or record.name or "?") .. " does not match the member it implements: " .. mismatch,
				query.Q_SIG,
				subKey
			)
		end
	end
	local predicates
	local predicateName, predicateTypeText, predicateNegated, predicateAsserts = columns.annotationPredicate(record)
	if predicateName then
		local paramIndex = 0
		local paramCount = columns.paramCount(record)
		for index = 1, paramCount do
			if columns.paramName(record, index) == predicateName then
				paramIndex = record.isMethod and index + 1 or index
				break
			end
		end
		if paramIndex ~= 0 then
			local predicateType = context.parseQuiet(predicateTypeText or "", start, stop)
			if predicateType then
				predicates = {
					{ index = paramIndex, type = predicateType, negated = predicateNegated, asserts = predicateAsserts }
				}
			else
				query.report(ws, file, "invalid-annotation", start, stop, "invalid predicate annotation", query.Q_SIG, subKey)
			end
		end
	end
	local vararg
	if record.isVararg then
		local varargTypeText = columns.annotationVararg(record)
		if varargTypeText and varargTypeText ~= "" then
			vararg = parseOrError(ws, file, subKey, varargTypeText, start, stop)
		elseif inheritedFn ~= 0 and ws.store:hasFlag(inheritedFn, TYPES_FLAG.VARIADIC) then
			vararg = ws.store:variadicOf(inheritedFn)
			if vararg == 0 then vararg = ws.held[ws.implicitAny] end
		elseif #overloadInfos > 0 then
			vararg = overloadVarargType(ws.store, overloadInfos)
			if vararg == 0 then vararg = ws.held[ws.implicitAny] end
		else
			vararg = ws.held[ws.implicitAny]
		end
	end
	popSignatureScope(parentCount)
	if implicitSelf ~= 0 then
		local withSelf = { implicitSelf }
		for index = 1, #genericIds do withSelf[#withSelf + 1] = genericIds[index] end
		genericIds = withSelf
	end
	local signature
	signature = ws.store:fn(params, values, {
		method = record.isMethod,
		isVariadic = record.isVararg,
		variadic = vararg,
		generics = genericIds,
		consts = consts,
		overloads = #overloads > 0 and overloads or nil,
		isSpread = spread,
		predicates = predicates,
		deprecated = columns.annotationDeprecated(record),
		nodiscard = columns.annotationNodiscard(record),
		async = columns.annotationAsync(record)
	}, #(params))
	-- A definition file declares every signature and implements none, so its `@overload`s are
	-- alternatives beside the written one, not forms an implementation must accept.
	if #overloadInfos > 0 and skeleton.definition ~= true then
		local store = ws.store
		-- For validation, an implementation generic stands for its constraint (or `unknown`):
		-- no concrete overload argument has to equal the variable itself, only fit what it
		-- promises to accept.
		local genericBindings = {}
		local genericNameIds = store:genericNamesOf(signature)
		local constraints = genericNameIds and store:constraintsOf(signature) or nil
		if genericNameIds then
			for index = 1, #genericNameIds do
				local name = store:nameTextOf(genericNameIds[index])
				if name then
					local constraint = constraints and constraints[name] or 0
					genericBindings[name] = constraint ~= 0 and constraint or store:unknownType()
				end
			end
		end
		---@param id integer
		---@return integer
		local function validateType(id)
			if next(genericBindings) == nil then return id end
			return store:substitute(id, genericBindings)
		end
		---@param info lye.sig.OverloadInfo
		---@param message string
		---@return nil
		local function reportMismatch(info, message)
			local oStart, oStop = info.spanStart, info.spanStop
			if oStart == nil then oStart, oStop = start, stop end
			query.report(ws, file, "overload-mismatch", oStart, oStop or oStart, message, query.Q_SIG, subKey)
		end
		for infoIndex = 1, #overloadInfos do
			local info = overloadInfos[infoIndex]
			local ov = info.id
			local mismatch = nil
			local ovParams = store:vecCount(1, ov)
			local matched = {}
			for ovIndex = 1, ovParams do
				local ovType = store:vecAt(1, ov, ovIndex)
				local ovName = info.names and info.names[ovIndex] or nil
				local implIndex = overloadNamedPosition(info, ovName)
				if implIndex == nil and ovIndex <= #params then implIndex = ovIndex end
				local implType = nil
				local genericImpl = false
				if implIndex ~= nil and implIndex <= #params then
					matched[implIndex] = true
					local written = params[implIndex]
					implType = validateType(written)
					genericImpl = implType ~= written
				elseif record.isVararg and vararg ~= nil then
					local written = vararg
					implType = validateType(written)
					genericImpl = implType ~= written
				else
					mismatch = string.format(
						"overload parameter %s has no implementation parameter",
						ovName and fmt.code(ovName) or tostring(ovIndex)
					)
					break
				end
				-- A generic implementation parameter is represented by its constraint for
				-- type substitution, but an overload may legitimately be wider than that
				-- constraint (`K: keyof Map` beside `name: string`). Do not reject the
				-- overload for not fitting the constraint it was written to generalize.
				if implType ~= nil and not genericImpl and not store:isAssignable(ovType, implType) then
					mismatch = string.format(
						"overload parameter %s: %s",
						ovName and fmt.code(ovName) or tostring(ovIndex),
						fmt.mismatch(fmt.type(store, implType), fmt.type(store, ovType))
					)
					break
				end
			end
			if mismatch == nil then
				for implIndex = 1, #params do
					if not matched[implIndex] and not (record.isMethod and implIndex == 1) then
						local implType = validateType(params[implIndex])
						if not store:isAssignable(store:nilType(), implType) then
							mismatch = string.format(
								"overload omits required parameter %s",
								fmt.code(paramNames[implIndex] or tostring(implIndex))
							)
							break
						end
					end
				end
			end
			if mismatch == nil and store:hasFlag(ov, TYPES_FLAG.VARIADIC) then
				local ovVararg = store:variadicOf(ov)
				if ovVararg == 0 then ovVararg = store:anyType() end
				if record.isVararg and vararg ~= nil then
					local implType = validateType(vararg)
					if not store:isAssignable(ovVararg, implType) then
						mismatch = "overload varargs: " .. fmt.mismatch(fmt.type(store, implType), fmt.type(store, ovVararg))
					end
				else
					mismatch = "overload has varargs the implementation does not accept"
				end
			end
			if mismatch == nil then
				local ovReturns = store:vecCount(2, ov)
				for returnIndex = 1, ovReturns do
					local ovReturn = store:vecAt(2, ov, returnIndex)
					local implReturn
					if returnIndex <= #values then
						implReturn = values[returnIndex]
					elseif spread and #values > 0 then
						implReturn = values[#values]
					else
						implReturn = store:nilType()
					end
					implReturn = validateType(implReturn)
					if store:kindOf(implReturn) ~= KIND.never and not store:isAssignable(ovReturn, implReturn) then
						mismatch = string.format(
							"overload return %d: %s",
							returnIndex,
							fmt.mismatch(fmt.type(store, implReturn), fmt.type(store, ovReturn))
						)
						break
					end
				end
			end
			if mismatch ~= nil then reportMismatch(info, mismatch) end
		end
	end
	local store = ws.store
	local neverCandidate = ownReturnAnnotations and values[1] ~= nil and store:kindOf(values[1]) == KIND.never
	if not neverCandidate then
		for index = 1, #overloads do
			local overloadReturn = store:vecCount(2, overloads[index])
			if overloadReturn > 0 and store:kindOf(store:vecAt(2, overloads[index], 1)) == KIND.never then
				neverCandidate = true
				break
			end
		end
	end
	if neverCandidate then signature = store:withFlag(signature, TYPES_FLAG.NEVER_CANDIDATE) end
	return signature
end

query.register(query.Q_SIG, compute, true)

--- The signature a cycle member settles on: the skeleton's parameters and returns, every slot
--- the cycle's unknown. The cycle cuts the types, not whether the value is a function or how many
--- values it takes and hands back.
---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
function annotate.cutSignature(ws, file, subKey)
	local record = ws.files[file] and (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[subKey]
	if not record then return 0 end
	local cut = ws.held[ws.errorUnknown]
	---@type integer[]
	local params = {}
	local paramCount = columns.paramCount(record)
	if record.isMethod then params[1] = cut end
	local firstParam = (record.isMethod and paramCount > 0 and columns.paramName(record, 1) == "self") and 2 or 1
	for index = firstParam, paramCount do
		if columns.paramName(record, index) ~= "..." then
			-- An unwritten parameter is what the signature query makes it, `implicitAny`; a
			-- written one is cut like the returns. Optionality is the declaration's either way.
			local typeText = columns.paramTypeText(record, index)
			local id = (typeText and typeText ~= "") and cut or ws.held[ws.implicitAny]
			-- A written `T?` is nullable whatever `T` is; the cut keeps that as optionality does.
			if columns.paramOptional(record, index) or (typeText and typeText:find("%?%s*$") ~= nil) then
				id = ws.store:union({ id --[[@as integer]], ws.store:nilType() }, 2)
			end
			params[#params + 1] = id
		end
	end
	---@type integer[]
	local values = {}
	local returnCount = columns.annotationReturnCount(record)
	if returnCount > 0 then
		for index = 1, returnCount do values[index] = cut end
	else
		cutReturns(ws, record, values)
	end
	return ws.store:fn(params, values, {
		method = record.isMethod,
		isVariadic = record.isVararg,
		variadic = record.isVararg and cut or nil
	}, #params)
end

query.registerCut(query.Q_SIG, annotate.cutSignature)

--- The value a table field settles on as a cycle member: a field the summary says holds a
--- function keeps that function's shape; anything else is the cycle's unknown.
---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function cutTableField(ws, file, subKey)
	local record = ws.files[file]
	local tableIndex = math.floor(subKey / 16777216)
	local tableRecord = record and record.skeleton.tables[tableIndex]
	if not tableRecord then return 0 end
	local name = ws.store:nameText(subKey - tableIndex * 16777216)
	local soft = signatureState.get("soft")
	local exprFn = 0
	for index = 1, #tableRecord.fields do
		if tableRecord.fields[index] == name and tableRecord.fieldExprs then
			exprFn = soft.functionIndexOf(ws, file, tableRecord.fieldExprs[index] or 0)
			if exprFn ~= 0 then break end
		end
	end
	if exprFn == 0 then
		for index = 1, #tableRecord.writes do
			if tableRecord.writes[index] == name and tableRecord.writeExprs then
				exprFn = soft.functionIndexOf(ws, file, tableRecord.writeExprs[index] or 0)
				if exprFn ~= 0 then break end
			end
		end
	end
	if exprFn == 0 then return 0 end
	return annotate.cutSignature(ws, file, exprFn)
end

query.registerCut(query.Q_TFIELD, cutTableField)

--- The first declared return type, parsed by the same path the signature query uses. The strata
--- layer answers a same-component read of a fully annotated function with this; a function whose
--- returns are not fully declared answers `unknown` instead.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer
function annotate.declaredReturn(ws, file, fn)
	local record = ws.files[file] and ws.files[file].skeleton.functions[fn]
	if not record then return 0 end
	if columns.annotationReturnCount(record) == 0 then return 0 end
	-- This is an entry point, not a read inside the signature query: strata answers a
	-- same-component read here without any parse frame. Parse in the same scope the query uses,
	-- or a return the query would read (`lye.Type?`, `string?`) is a grammar failure reported on
	-- the file as an invalid annotation, depending on which files happened to be loaded.
	local parentCount = pushSignatureScope(ws, file, record, record.start, record.stop)
	local values = returnTypes(ws, file, fn, record)
	popSignatureScope(parentCount)
	return values[1] or 0
end

---@type fun(ws: lye.sig.Workspace, file: integer, classIndex: integer): integer, boolean
local buildClassDefinition

---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@return integer classId
---@return boolean changed whether the row says something other than when it was last built
function buildClassDefinition(ws, file, classIndex)
	query.get(ws, query.Q_DECLS, file, 0)
	local recordFile = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = recordFile.skeleton
	local class = skeleton.classes[classIndex]
	local classId = recordFile.classId[classIndex]
	if not class or not classId then return ws.held[ws.errorUnknown] --[[@as integer]], true end
	-- The declaration set supplies every member's field names; the caller (Q_CLASSFIELDS) has
	-- already selected the primary file/class this definition is built for.
	local fieldsApi = signatureState.get("fields")
	local classSet = fieldsApi.classSet(ws, class.name)
	-- The names below include each declaring file's self-written fields, which no declaration
	-- promises: the binding reads that file's learned input so a body edit rebinds only this row.
	for index = 1, #classSet do
		query.get(ws, query.I_LEARNED, classSet[index].file, classSet[index].class)
	end
	context.pushFrame(ws, file)
	local genericNames = {}
	local classGenerics = class.generics
	for index = 1, #classGenerics do
		local generic = classGenerics[index]
		local constraint = 0
		if generic.constraintText then constraint = context.parseQuiet(generic.constraintText, class.start, class.stop) or 0 end
		local id = ws.store:genericParam(generic.name, constraint ~= 0 and constraint or nil, generic.pack)
		genericNames[#genericNames + 1] = generic.name
		context.addGeneric(ws.store:nameId(generic.name), id)
	end
	local parents, requirements = {}, {}
	local typesModule = require("lye-types")
	for index = 1, #class.parents do
		-- The parent is a written type of its own: a finding about it belongs on that text, not
		-- over the whole class annotation (or one byte of it when the skeleton had no stop).
		local parentStart = class.parentStarts and class.parentStarts[index] or class.start
		local parentStop = class.parentStops and class.parentStops[index] or class.stop
		local parent = context.parseQuiet(class.parents[index], parentStart, parentStop)
		if parent then
			-- For a class, an interface parent is a requirement, not inherited members: the class
			-- must carry every member itself (or through a class parent). An interface extending
			-- another interface does inherit its members.
			if class.interface or not ws.store:hasFlag(parent, typesModule.FLAG.INTERFACE) then
				parents[#parents + 1] = parent
			end
		end
	end
	local names, seen = {}, {}
	for index = 1, #class.fields do
		local name = class.fields[index].name
		if not seen[name] then
			seen[name] = true
			names[#names + 1] = name
		end
	end
	for index = 1, #class.selfWrites do
		-- A self-write lives in a function body: its edits must invalidate this binding.
		local writeFn = class.selfWrites[index].functionIndex
		if writeFn and writeFn ~= 0 then query.get(ws, query.I_FN, file, writeFn) end
		local name = class.selfWrites[index].field
		if not seen[name] then
			seen[name] = true
			names[#names + 1] = name
		end
	end
	-- A method written `function file:read(...)` is a field of `file`: the class row has to
	-- carry it even though the declaration is a function, not an `---@field`.
	local classPlain, classBase, classRoot = ownerNames(class.name)
	-- A class that is the module's returned table takes the functions of that table too:
	-- `fs = {}` / `function fs.write(...)` / `return fs`.
	local moduleName
	local returned = skeleton.returnExpr
	if returned then
		local soft = signatureState.get("soft")
		if soft.exprKind(ws, file, returned.expr, 1) == require("lye-skeleton.expr").EXPR.name then
			moduleName = soft.exprText(ws, file, returned.expr, 1)
		end
	end
	local moduleClass = moduleName ~= nil and (moduleName == classPlain or moduleName == classBase or moduleName == classRoot or moduleName == class.name)
	-- Methods the class table carries (`function C:m`) are members of the table, not required
	-- on an instance literal: only a `---@field` makes a member required.
	local learnedMethods = {}
	for index = 1, #skeleton.functions do
		local method = skeleton.functions[index]
		local owner = method.className
		if owner then
			local ownerPlain, ownerBase, ownerRoot = ownerNames(owner)
			if ownerPlain == classPlain or ownerBase == classBase or ownerRoot == classRoot or ownerPlain == classRoot then
				local fieldName = method.name and method.name:match("[.:]([^.:]+)$")
				local isLibrary = class.name:find("%*") or classBase:match("lib$")
				local isMethod = method.name and method.name:find(":", 1, true) ~= nil
				if fieldName and (isLibrary or moduleClass or isMethod) then
					learnedMethods[#learnedMethods + 1] = fieldName
					if not seen[fieldName] then
						seen[fieldName] = true
						names[#names + 1] = fieldName
					end
				end
			end
		end
	end
	local sources = classSet
	for index = 2, #sources do
		local other = ws.files[sources[index].file]
		local otherClass = other and other.skeleton.classes[sources[index].class]
		if otherClass then
			for _, field in ipairs(otherClass.fields) do
				if not seen[field.name] then
					seen[field.name] = true
					names[#names + 1] = field.name
				end
			end
			for _, write in ipairs(otherClass.selfWrites) do
				if not seen[write.field] then
					seen[write.field] = true
					names[#names + 1] = write.field
				end
			end
		end
	end
	local localName = class.name:match("([^%.]+)$")
	local tableIndex = recordFile.tableByName[class.name] or recordFile.tableByName[localName]
	local tableRecord = tableIndex and skeleton.tables[tableIndex]
	if tableRecord then
		for _, name in ipairs(tableRecord.fields) do
			if name ~= "__index" and not seen[name] then
				seen[name] = true
				names[#names + 1] = name
			end
		end
		for _, name in ipairs(tableRecord.writes) do
			if name ~= "__index" and not seen[name] then
				seen[name] = true
				names[#names + 1] = name
			end
		end
	end
	-- The metatable's `__index` table supplies instance methods the declaration does not spell
	-- out (`setmetatable(st, { __index = Methods })`). Its own fields and writes are members, and
	-- so are the writes other files make to either table at its export path, plus the members
	-- another file defines under the class's own name (`function C:m`).
	local methodsTable = class.methodTable and skeleton.tables[class.methodTable]
	---@param list string[]?
	local function addNames(list)
		if list == nil then return end
		for index = 1, #list do
			local name = list[index]
			if name ~= "__index" and not seen[name] then
				seen[name] = true
				names[#names + 1] = name
			end
		end
	end
	if methodsTable then
		addNames(methodsTable.fields)
		addNames(methodsTable.writes)
	end
	local methodProviderNames = methodsTable and fieldsApi.tableProviderFields(ws, file, methodsTable) or nil
	local tableProviderNames = tableRecord and fieldsApi.tableProviderFields(ws, file, tableRecord) or nil
	local classProviderNames = fieldsApi.classProviderFields(ws, class)
	addNames(methodProviderNames)
	addNames(tableProviderNames)
	addNames(classProviderNames)
	table.sort(names)
	local fields = {}
	for index = 1, #names do
		-- No value yet: the row is marked lazy below and each field is answered through Q_FIELD
		-- on its first read (fieldOf on the primary consults the whole declaration set).
		fields[names[index]] = 0
	end
	local indexSignature
	if class.index then
		local keyType = context.parseQuiet(class.index.keyText, class.start, class.stop)
		local valueType = context.parseQuiet(class.index.valueText, class.start, class.stop)
		if keyType and valueType then
			local total = class.index.total and typeParse.isOpaqueKey(ws.store, keyType) or false
			indexSignature = { key = class.index.keyText, keyType = keyType, type = valueType, total = total or nil }
		end
	end
	local meta = {}
	local declared = {}
	for index = 1, #class.fields do
		local field = class.fields[index]
		declared[field.name] = true
		if field.deprecated or field.visibility or field.optional or field.const then
			meta[field.name] = {
				deprecated = field.deprecated or nil,
				visibility = field.visibility,
				optional = field.optional or nil,
				const = field.const or nil
			}
		end
	end
	-- Only `---@field` makes a field required. A field the class learns from a write
	-- (`self.x = …`, `C.x = …`) or from a method (`function C.m`) may be absent on an instance.
	for index = 1, #learnedMethods do
		local name = learnedMethods[index]
		if not declared[name] then
			local held = meta[name] or {}
			held.optional = true
			meta[name] = held
		end
	end
	for index = 1, #class.selfWrites do
		local name = class.selfWrites[index].field
		if name and not declared[name] then
			local held = meta[name] or {}
			held.optional = true
			meta[name] = held
		end
	end
	if tableRecord then
		for _, name in ipairs(tableRecord.writes) do
			if name ~= "__index" and not declared[name] then
				local held = meta[name] or {}
				held.optional = true
				meta[name] = held
			end
		end
	end
	-- A member the metatable table or another file supplies is written like a table write: a value
	-- built before that write may not carry it yet, so it is optional, never declared-required.
	local optionalLists = { methodProviderNames, tableProviderNames, classProviderNames }
	if methodsTable then optionalLists[#optionalLists + 1] = methodsTable.writes end
	for listIndex = 1, #optionalLists do
		local list = optionalLists[listIndex]
		if list ~= nil then
			for nameIndex = 1, #list do
				local name = list[nameIndex]
				if name ~= "__index" and not declared[name] then
					local held = meta[name] or {}
					held.optional = true
					meta[name] = held
				end
			end
		end
	end
	for index = 1, #skeleton.functions do
		local method = skeleton.functions[index]
		local owner = method.className
		if owner and method.name then
			local ownerPlain, ownerBase, ownerRoot = ownerNames(owner)
			if ownerPlain == classPlain or ownerBase == classBase or ownerRoot == classRoot then
				local fieldName = method.name:match("[.:]([^.:]+)$")
				if fieldName and columns.annotationDeprecated(method) then
					local held = meta[fieldName] or {}
					held.deprecated = true
					meta[fieldName] = held
				end
			end
		end
	end
	ws.store:defineClass(classId, fields, parents, indexSignature, genericNames, meta, ws.instance)
	ws.store:markLazyFields(classId, ws, file, classIndex)
	context.popFrame()
	-- What the row now says, so a rebuild that says the same thing is not reported as a change:
	-- the member names, their flags, the parents, the index and the generics. Member types are
	-- answered per field (Q_FIELD), each with its own key, so they are not part of this.
	local print = {}
	for index = 1, #names do
		local name = names[index]
		local flags = meta[name]
		print[#print + 1] = name
		if flags ~= nil then
			print[#print + 1] = (flags.deprecated and "d" or "") .. (flags.visibility or "")
				.. (flags.optional and "?" or "") .. (flags.const and "c" or "")
		end
	end
	print[#print + 1] = "|"
	for index = 1, #parents do print[#print + 1] = tostring(ws.store:canonicalKey(parents[index])) end
	print[#print + 1] = "|"
	for index = 1, #genericNames do print[#print + 1] = genericNames[index] end
	if indexSignature ~= nil then
		print[#print + 1] = "|"
		print[#print + 1] = tostring(ws.store:canonicalKey(indexSignature.keyType))
		print[#print + 1] = tostring(ws.store:canonicalKey(indexSignature.type))
		print[#print + 1] = indexSignature.total and "!" or ""
	end
	local text = table.concat(print, "\0")
	local prints = ws.classPrints
	if prints == nil then
		prints = {}
		ws.classPrints = prints
	end
	local changed = prints[classId] ~= text
	prints[classId] = text
	return classId, changed
end

--- The findings a class's interface parents give it. A class requirement is a property of the
--- declaration, so it is recomputed from the current interface every time the file's findings are
--- published: a warm signature cache restores the class row without running its builder, and an
--- interface in another file may have gained a member since the class was bound.
---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@return lye.sig.Diagnostic[]
function annotate.classInterfaceFindings(ws, file, classIndex)
	local typesModule = require("lye-types")
	local record = ws.files[file]
	local class = record and record.skeleton and record.skeleton.classes[classIndex]
	if class == nil or class.interface or class.parents == nil or #class.parents == 0 then return {} end
	local fieldsApi = signatureState.get("fields")
	local classId = fieldsApi.classFieldsFor(ws, file, classIndex)
	if classId == 0 or ws.store:kindOf(classId) ~= typesModule.KIND.class then return {} end
	local context = signatureState.get("context")
	context.pushFrame(ws, file)
	---@type lye.sig.Diagnostic[]
	local findings = {}
	local REASON = typesModule.REASON
	for index = 1, #class.parents do
		local start = class.parentStarts and class.parentStarts[index] or class.start
		local stop = class.parentStops and class.parentStops[index] or class.stop
		local target = context.parseQuiet(class.parents[index], start, stop)
		if target and ws.store:kindOf(target) == typesModule.KIND.class and ws.store:hasFlag(
			target,
			typesModule.FLAG.INTERFACE
		) then
			local reason = ws.store:explainAssignability(classId, target)
			if reason ~= nil then
				local targetName = ws.store:textOf(target) or ws.store:display(target)
				local head = "class " .. fmt.code(class.name)
				local message, notes
					if reason.kind == REASON.missing then
						local names = {}
						local missing = reason.names or {}
						for nameIndex = 1, #missing do
							names[nameIndex] = ws.store:nameText(missing[nameIndex]) or "?"
						end
					message = head .. " is missing fields " .. fmt.names(names) .. " required by interface " .. fmt.code(targetName)
				elseif reason.kind == REASON.mismatch then
					message = head .. " does not implement interface " .. fmt.code(targetName) .. ": field " .. fmt.code(
						ws.store:nameText(reason.field or 0) or "?"
					) .. ": " .. fmt.mismatch(fmt.type(ws.store, reason.want or 0), fmt.type(ws.store, reason.got or 0))
				else
					message = head .. " does not implement interface " .. fmt.code(targetName)
					if reason.field then
						notes = {
							{ kind = "note", text = "field " .. fmt.code(ws.store:nameText(reason.field) or "?") .. " is incompatible" }
						}
					end
				end
				findings[#findings + 1] = { code = "type", start = start, stop = stop, message = message, notes = notes }
			end
		end
	end
	context.popFrame()
	return findings
end

--- The fields a child declaration restates with a wider promise than the one it inherits.
--- A required member stays required, and a field keeps the type its parent declared; a
--- function-typed `---@field` is a member like any other here. Learned methods are not in
--- `class.fields`, so a `function C:m()` never reaches this check.
---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@return lye.sig.Diagnostic[]
function annotate.classOverrideFindings(ws, file, classIndex)
	local typesModule = require("lye-types")
	local record = ws.files[file]
	local class = record and record.skeleton and record.skeleton.classes[classIndex]
	if class == nil or class.parents == nil or #class.parents == 0 or #class.fields == 0 then return {} end
	local fieldsApi = signatureState.get("fields")
	local context = signatureState.get("context")
	local store = ws.store
	---@type lye.sig.Diagnostic[]
	local findings = {}
	local childClass = fieldsApi.classFieldsFor(ws, file, classIndex)
	---@param id integer
	---@param name string
	---@param depth integer
	---@return integer?
	---@return lye.types.FieldMeta?
	local function memberOf(id, name, depth)
		if depth > 16 then return nil end
		local count = store:fieldCount(id)
		for index = 1, count do
			if store:fieldNameAt(id, index) == name then
				return store:fieldTypeAt(id, index), store:fieldMetaOf(id, name)
			end
		end
		local def = store:classDef(id)
		if def ~= nil then
			for index = 1, #def.parentIds do
				local found = memberOf(def.parentIds[index], name, depth + 1)
				if found ~= nil then return found end
			end
		end
		return nil
	end
	context.pushFrame(ws, file)
	for index = 1, #class.parents do
		local start = class.parentStarts and class.parentStarts[index] or class.start
		local stop = class.parentStops and class.parentStops[index] or class.stop
		local parent = context.parseQuiet(class.parents[index], start, stop)
		if parent and store:kindOf(parent) == typesModule.KIND.class -- A class implementing an interface reports its members through the requirement
			 -- check; restating one there is the same finding, not a second override finding.
			and (class.interface or not store:hasFlag(parent, typesModule.FLAG.INTERFACE)) then
			local sourceFile, sourceClass = fieldsApi.sourceOf(ws, parent, store)
			if sourceFile ~= 0 and sourceClass ~= 0 then fieldsApi.classFieldsFor(ws, sourceFile, sourceClass) end
			for fieldIndex = 1, #class.fields do
				local field = class.fields[fieldIndex]
				local inheritedType, inheritedMeta = memberOf(parent, field.name, 0)
				if inheritedType ~= nil then
					local parentOptional = (inheritedMeta ~= nil and inheritedMeta.optional == true) or (inheritedType ~= 0 and store:containsNil(
						inheritedType
					))
					-- The bound child row parses the field in the class's generic scope; the
					-- written text is only the fallback when the row has no such member.
					local childType, childMeta = 0, nil
					if childClass ~= 0 then childType, childMeta = memberOf(childClass, field.name, 0) end
					if childType == 0 then childType = context.parseQuiet(field.type, class.start, class.stop) or 0 end
					-- `(fun())?` and `boolean?` write optionality into the type; `field?` writes it
					-- into the field marker. A required parent member rejects both.
					local childOptional = field.optional == true or (childMeta ~= nil and childMeta.optional == true) or (childType ~= 0 and store:containsNil(childType --[[@as integer]]))
					local incompatible = false
					if childType ~= 0 and store:containsNil(childType --[[@as integer]]) then childType = store:nonNil(childType --[[@as integer]]) or childType end
					if childType ~= 0 and not store:isAssignable(childType --[[@as integer]], inheritedType) then incompatible = true end
					if (parentOptional == false and childOptional) or incompatible then
						local message
						if parentOptional == false and childOptional then
							message = "field " .. fmt.code(field.name) .. " is optional here but required by " .. fmt.code(
								class.parents[index]
							)
						else
							message = "field " .. fmt.code(field.name) .. " is incompatible with " .. fmt.code(class.parents[index]) .. ": " .. fmt.mismatch(
								fmt.type(store, inheritedType),
								fmt.type(store, childType --[[@as integer]])
							)
						end
						findings[#findings + 1] = {
							code = "type",
							start = class.start or start,
							stop = class.stop or stop,
							message = message
						}
					end
				end
			end
		end
	end
	context.popFrame()
	return findings
end

---@param ws lye.sig.Workspace
---@param _file integer
---@param subKey number
---@return integer
local function computeClassId(ws, _file, subKey)
	local name = ws.store:nameText(subKey) or require("lye-types.names").nameText(subKey)
	if name == nil then return ws.held[ws.errorUnknown] end
	local fieldsApi = signatureState.get("fields")
	local set = fieldsApi.classSet(ws, name)
	-- One rule decides whether the name is the prelude's or a workspace declaration's, over the
	-- whole declaration set: a definition source that sorts first must not decide it alone.
	local prelude = fieldsApi.preludeIdentity(ws, name, set)
	if prelude ~= 0 then return prelude end
	local primary = set[1]
	if primary ~= nil then
		query.get(ws, query.Q_DECLS, primary.file, 0)
		local record = ws.files[primary.file]
		local id = record and record.classId and record.classId[primary.class]
		if id ~= nil and id ~= 0 then return id end
	end
	prelude = ws.prelude.decls[name]
	if prelude ~= nil then return prelude end
	return 0
end
query.register(query.Q_CLASSID, computeClassId)

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function buildClassFields(ws, file, subKey)
	-- Synthesized local classes are outside I_CLASSSET: their identity is (file, declaration).
	if file ~= 0 then
		local record = ws.files[file]
		local class = record and record.skeleton.classes[subKey]
		if class ~= nil then
			local classExtra = class --[[@as { classNameKeyed: boolean? }]]
			if classExtra.classNameKeyed == nil then
				local declared = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
				classExtra.classNameKeyed = signatureState.get("fields").classNameKeyed(ws, (record --[[@as lye.sig.File]]).path, class.name, declared)
			end
			if classExtra.classNameKeyed then
			-- A name-keyed declaration redirects to its set's primary. A declaration-keyed one
			-- (a prelude source) builds this declaration directly; it has no name row.
			local fieldsApi = signatureState.get("fields")
			local primary = fieldsApi.classSet(ws, class.name)[1]
			if primary ~= nil and (primary.file ~= file or primary.class ~= subKey) then
				return query.get(ws, query.Q_CLASSFIELDS, 0, ws.store:nameId(class.name))
			end
			end
		end
		query.get(ws, query.Q_DECLS, file, 0)
		return (buildClassDefinition(ws, file, subKey))
	end
	local name = ws.store:nameText(subKey) or require("lye-types.names").nameText(subKey)
	if name == nil then return ws.held[ws.errorUnknown] end
	local fieldsApi = signatureState.get("fields")
	local set = fieldsApi.classSet(ws, name)
	-- A definition source that restates a prelude name extends that declaration. The prelude row
	-- is shared by every workspace and must never be written: the merged definition lives on a
	-- workspace-owned row of the same written name, seeded from the prelude's own definition.
	local prelude = fieldsApi.preludeIdentity(ws, name, set)
	local primary = set[1]
	if prelude ~= 0 then
		-- The prelude declaration is the only identity for the name. A definition source that
		-- restates it cannot add fields (reported by its own declaration pass); a second nominal
		-- row would compare unequal to the prelude's.
		return prelude
	end
	if primary ~= nil then
		for index = 1, #set do query.get(ws, query.Q_DECLS, set[index].file, 0) end
		local binding, changed = buildClassDefinition(ws, primary.file, primary.class)
		-- The class row keeps its type id when a declaring file re-registers: the id is keyed by
		-- the declaration, not by the text that defined it. A definition rebuilt with fewer
		-- fields (an annotation edit removed one) therefore answers the same id, and a reader
		-- that memoized an answer from the previous fields, or a check that recorded that id as
		-- its dependency, would keep it. Stamp the rebuilt binding changed when what it says
		-- moved: readers revalidate on the version, not on the nominal id that stayed the same.
		-- A rebuild that says the same thing (a module local added elsewhere in the file) is not
		-- a change, or every reader in the file would check again.
		if changed then query.markChanged(ws, query.Q_CLASSFIELDS, 0, subKey) end
		return binding
	end
	-- A declaration whose set is not resolvable yet is not "no class": a 0 here is indistinguishable
	-- from an absent answer and would poison every reader that holds the class id.
	return ws.held[ws.errorUnknown] --[[@as integer]]
end

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function computeClassFields(ws, file, subKey)
	beginBinding(ws, file, subKey)
	local ok, value = query.protect(buildClassFields, ws, file, subKey)
	endBinding(ws, file, subKey)
	if not ok then error(value, 0) end
	return value
end

--- Learned/self-written field contents. The class fields set is read first for its dependency;
--- the field answer itself comes from the existing field query for the primary declaration.
---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function computeSelfField(ws, file, subKey)
	local text = ws.store:nameText(subKey) or require("lye-types.names").nameText(subKey)
	if text == nil then return ws.held[ws.errorUnknown] --[[@as integer]] end
	local className, field = text:match("^(.-)\0(.*)$")
	if className == nil then return ws.held[ws.errorUnknown] --[[@as integer]] end
	if file ~= 0 then
		query.get(ws, query.Q_DECLS, file, 0)
		query.get(ws, query.Q_CLASSFIELDS, file, subKey)
		return 0
	end
	local fieldsApi = signatureState.get("fields")
	local set = fieldsApi.classSet(ws, className)
	local primary = set[1]
	if primary == nil then return 0 end
	local binding = query.get(ws, query.Q_CLASSFIELDS, 0, ws.store:nameId(className))
	if binding == 0 then return 0 end
	return query.get(ws, query.Q_FIELD, primary.file, primary.class * 16777216 + ws.store:nameId(field))
end
query.register(query.Q_SELFFIELD, computeSelfField, true)
query.register(query.Q_CLASSFIELDS, computeClassFields, true)

--- The body an alias declaration's text names. This is the only source of an owned alias's
--- body: the store asks for it through `resolveAliasBody` on every read, so nothing about the
--- answer depends on whether some earlier pass happened to compute it.
---@param ws lye.sig.Workspace
---@param file integer
---@param aliasIndex integer
---@return integer
local function computeAlias(ws, file, aliasIndex)
	query.get(ws, query.Q_DECLS, file, 0)
	local recordFile = ws.files[file] --[[@as lye.sig.File]]
	local alias = recordFile.skeleton.aliases[aliasIndex]
	local aliasId = recordFile.aliasId[aliasIndex]
	if not alias or not aliasId then return 0 end
	context.pushFrame(ws, file)
	context.beginAliasBody()
	local aliasGenerics = alias.generics
	for index = 1, #aliasGenerics do
		local generic = aliasGenerics[index]
		local constraint = 0
		if generic.constraintText then constraint = context.parseQuiet(generic.constraintText, alias.start, alias.stop) or 0 end
		context.addGeneric(
			ws.store:nameId(generic.name),
			ws.store:genericParam(generic.name, constraint ~= 0 and constraint or nil, generic.pack)
		)
	end
	local body = context.parseQuiet(alias.typeText, alias.start, alias.stop) or 0
	context.endAliasBody()
	context.popFrame()
	-- What the store derived from the alias (index signatures, field answers) describes the body
	-- it had; a recomputed body starts those again.
	storeModule.clearDeclCaches(ws.store, ws.store:declOf(aliasId))
	return body
end

query.register(query.Q_ALIAS, computeAlias, true)

--- The workspace that declared each class namespace. A declaration names its namespace, and
--- the namespace names one workspace instance, so the store's question "what is this bindings
--- body" has exactly one workspace to ask.
---@type table<string, lye.sig.Workspace>
local declWorkspaces = {}

--- Answer this workspace's declaration bindings from now on.
---@param ws lye.sig.Workspace
---@return nil
function annotate.ownDecls(ws)
	declWorkspaces[ws.classNamespace] = ws
end

--- Stop answering this workspace's declaration bindings: it is being dropped.
---@param ws lye.sig.Workspace
---@return nil
function annotate.releaseDecls(ws)
	if declWorkspaces[ws.classNamespace] == ws then declWorkspaces[ws.classNamespace] = nil end
end

---@param st lye.types.Store
---@param decl integer
---@return lye.sig.Workspace?
local function declWorkspace(st, decl)
	local namespace = storeModule.declFileOf(st, decl)
	if namespace == 0 then return nil end
	local text = st:nameText(namespace)
	if text == nil then return nil end
	local ws = declWorkspaces[text]
	if ws ~= nil then return ws end
	-- A synthesized local class names `<workspace namespace>:<path>`: one workspace owns every
	-- row extending its instance namespace.
	local hash = text:find("#", 1, true)
	if hash == nil then return nil end
	local colon = text:find(":", hash, true)
	if colon == nil then return nil end
	return declWorkspaces[text:sub(1, colon - 1)]
end

---@param st lye.types.Store
---@param decl integer
---@return boolean
local function isOwnedDecl(st, decl)
	return declWorkspace(st, decl) ~= nil
end

--- The file/class query key a class declaration answers through, or nil when the declaring
--- file was removed (a normal state, not an error). A name-keyed declaration names one row
--- whatever file declared it; a synthesized local class belongs to its (file, class). The answer
--- is derived from the declaration itself and cached until compaction renumbers its ids.
---@param ws lye.sig.Workspace
---@param st lye.types.Store
---@param decl integer
---@return integer? file
---@return number? class
local function classQueryKey(ws, st, decl)
	local cached = ws.classQueryKeys
	if cached == nil then
		cached = {}
		ws.classQueryKeys = cached
	end
	local held = cached[decl]
	if held ~= nil then
		if held == false then return nil end
		return held[1], held[2], held
	end
	local namespace = st:nameText(storeModule.declFileOf(st, decl))
	local name = st:nameText(storeModule.declNameOf(st, decl))
	if namespace == nil or name == nil then
		error("lye-signature: a class declaration without a namespace or name has no query key", 0)
	end
	local file, class
	if namespace == ws.classNamespace then
		file, class = 0, ws.store:nameId(name)
	else
		local prefix = ws.classNamespace .. ":"
		if namespace:sub(1, #prefix) ~= prefix then
			error(string.format("lye-signature: class %s names %s, which is no workspace instance", name, namespace), 0)
		end
		local path = signatureState.get("workspace").declFullPath(ws, namespace:sub(#prefix + 1))
		if ws.removedPaths[path] ~= nil then
			cached[decl] = false
			return nil
		end
		local fileIndex = ws.fileByPath[path]
		if fileIndex == nil then
			-- The declaration names this workspace's instance namespace, so the path is this
			-- workspace's own file (a library root, a target link canonicalizing outside the root,
			-- a cached row whose file is not loaded yet). Load it, or the class stays unbound
			-- until some unrelated read happens to register it.
			local loaded = signatureState.get("persist").ensureFile(ws, path)
			fileIndex = loaded and loaded.index or nil
			if fileIndex == nil then
				-- A watched file can vanish or be unreadable before its event: the class is
				-- unbound like a removed file. The miss is reported once; `setFile`/index updates
				-- clear this cache and a returning file is retried.
				local logged = unloadableLogged[ws]
				if logged == nil then
					logged = {}
					unloadableLogged[ws] = logged
				end
				if not logged[path] then
					logged[path] = true
					io.stderr:write(
						string.format("lye-signature: cannot load %s for the declaration of %s; treating it as removed\n", path, name)
					)
				end
				cached[decl] = false
				return nil
			end
		end
		local record = fileIndex and ws.files[fileIndex]
		local classIndex = record and record.classByName and record.classByName[name]
		if fileIndex == nil or classIndex == nil then
			-- A row the signature layer synthesized outside a skeleton declaration (an ffi
			-- cdef namespace, a table's class) carries its definition directly; there is no
			-- declaration item to query, and the read sees the definition already written.
			cached[decl] = false
			return nil
		end
		file, class = fileIndex, classIndex
	end
	held = { file, class } --[[@as { [1]: integer, [2]: number, [3]: integer?, [4]: integer? }]]
	cached[decl] = held
	return file, class, held
end

--- Bind an owned class declaration through its workspace query: the derived query key plus the
--- query's verified-entry read, the same cost as an alias body.
---@param st lye.types.Store
---@param decl integer
---@return nil
local function resolveClassDef(st, decl)
	if storeModule.declKindOf(st, decl) == KIND_ALIAS then return end
	local ws = declWorkspace(st, decl)
	if ws == nil then return end
	local file, class, held = classQueryKey(ws, st, decl)
	if file == nil or class == nil or held == nil then return end
	-- A body check with no active query or retention recording does not need to re-read an
	-- already verified binding: reading it would only add a dependency nobody consumes. Active
	-- queries and editor recordings still read the query entry so retained answers invalidate
	-- with the class fields, and an unverified or absent row (such as one restored from the
	-- packed signature cache) is rebuilt through the query. The row id and memo generation
	-- stay cached on the derived key so repeated class reads skip the memo hash lookup while
	-- the row is still verified; a dropped or reused row bumps the generation and rehashes.
	if not query.hasContext(ws) then
		local entry, generation = held[3], held[4]
		if entry ~= nil and generation ~= nil and query.entryVerified(ws, entry, generation) then return end
		entry, generation = query.verifiedEntry(ws, query.Q_CLASSFIELDS, file, class)
		if entry ~= nil then
			held[3], held[4] = entry, generation
			return
		end
	end
	if isBinding(ws, file, class) then return end
	beginBinding(ws, file, class)
	local ok, value = query.protect(query.get, ws, query.Q_CLASSFIELDS, file, class)
	endBinding(ws, file, class)
	if ok then return end
	error(value, 0)
end

--- Verified alias query entries by workspace and declared name. The name survives compaction;
--- a changed workspace revision drops the entry's verified stamp, and a dropped workspace is
--- collected through the weak key.
---@type table<lye.sig.Workspace, table<string, { [1]: integer, [2]: integer }>>
local aliasBodyQueries = setmetatable({}, { __mode = "k" })

--- The body of an owned alias: the alias query of the declaring file with the smallest path,
--- read through the query system so the reader depends on it and on the workspace's type-name
--- index. A name no loaded file declares any more has no body.
---@param st lye.types.Store
---@param decl integer
---@return integer?
local function resolveAliasBody(st, decl)
	local ws = declWorkspace(st, decl)
	if ws == nil then return nil end
	local name = st:nameText(storeModule.declNameOf(st, decl))
	local cache = aliasBodyQueries[ws]
	if cache == nil then
		cache = {}
		aliasBodyQueries[ws] = cache
	end
	if not query.hasContext(ws) then
		local held = cache[name]
		if held ~= nil and query.entryVerified(ws, held[1], held[2]) then
			local value = query.entryValue(ws, held[1])
			return value ~= 0 and ws.held[value] or 0
		end
	end
	query.get(ws, query.I_TYPENAME, 0, 0)
	local list = ws.typeIndex[name]
	-- The packed reader can have the alias's bound body before its path index is rebuilt. Answering
	-- nil lets the store use that body instead of reporting a missing alias.
	if list == nil then return nil end
	for position = 1, #list do
		local fileIndex = list[position]
		local record = ws.files[fileIndex]
		local aliasIndex = record ~= nil and not record.removed and record.declaredAliases ~= nil and record.declaredAliases[name] or nil
		if aliasIndex ~= nil then
			local value = query.get(ws, query.Q_ALIAS, fileIndex, aliasIndex)
			if not query.hasContext(ws) then
				local entry, generation = query.verifiedEntry(ws, query.Q_ALIAS, fileIndex, aliasIndex)
				if entry ~= nil then cache[name] = { entry, generation } --[[@as { integer, integer }]] end
			end
			return value
		end
	end
	return nil
end

	---@type table<lye.sig.Workspace, table<integer, boolean>>
local classCallResolving = setmetatable({}, { __mode = "k" })

--- Resolve a class's `---@operator call` into the function type a callable class carries.
---@param st lye.types.Store
---@param id integer
---@return integer?
local function resolveClassCall(st, id)
	local decl = storeModule.declOf(st, id)
	if decl == 0 then return nil end
	local ws = declWorkspace(st, decl)
	if ws == nil then return nil end
	local file, class = signatureState.get("fields").sourceOf(ws, id, st)
	if file == 0 then return nil end
	local resolving = classCallResolving[ws]
	if resolving == nil then
		resolving = {}
		classCallResolving[ws] = resolving
	end
	if resolving[decl] then return nil end
	resolving[decl] = true
	local ok, signature = pcall(function()
		return signatureState.get("init").classCallSignatureOf(ws, file, class)
	end)
	resolving[decl] = nil
	if not ok or signature == nil or signature == 0 then return nil end
	if ws.store:kindOf(signature) ~= KIND.fn then return nil end
	return signature
end

storeModule.setDeclResolver({
	aliasBody = resolveAliasBody,
	classDef = resolveClassDef,
	owned = isOwnedDecl,
	classCall = resolveClassCall,
})

return annotate
