--[[
	Annotation parsing context: the generic stack `lye-types.parse` resolves names through, and the
	order-independent name resolver for classes and aliases.
]]

local query = require("lye-signature.query")
local columns = require("lye-skeleton.columns")
local fmt = require("lye-types.format")
local typeParse = require("lye-types.parse")
local typeConstruct = require("lye-types.construct")
local signatureState = require("lye-signature.state")

---@class lye.sig.ContextApi
local context = {}

---@class lye.sig.ParseFrame
---@field ws lye.sig.Workspace
---@field file integer
---@field genericNames integer[]
---@field genericIds integer[]
---@field genericCount integer

---@type lye.sig.ParseFrame[]
local frames = {}
local depth = 0
--- Parse calls that only probe a type (a predicate) do not report a name the workspace does
--- not declare: the guard simply proves nothing there.
local quietUnknown = 0
local parseDepth = 0
---@type integer
local currentStart, currentStop = 0, 0
-- The item whose annotation the current parse reads, when a compute parses another item's text.
-- Its findings publish on that item, so a memoized caller can never change where they land.
local parseOwnerKind, parseOwnerSub = 0, 0
-- Depth of alias-body parses. An alias reference inside a body stays a deferred application row:
-- expanding it would ask for the very body being computed.
local aliasBodyDepth = 0

---@return nil
function context.beginAliasBody()
	aliasBodyDepth = aliasBodyDepth + 1
end

---@return nil
function context.endAliasBody()
	aliasBodyDepth = aliasBodyDepth - 1
end

---@param ws lye.sig.Workspace
---@param file integer
---@return nil
function context.pushFrame(ws, file)
	depth = depth + 1
	local frame = frames[depth]
	if not frame then frame = { genericNames = {}, genericIds = {}, genericCount = 0 }; frames[depth] = frame end
	frame.ws, frame.file = ws, file
	frame.genericCount = 0
end

---@return nil
function context.popFrame()
	frames[depth] = nil
	depth = depth - 1
end

---@param nameId integer
---@param id integer
---@return nil
function context.addGeneric(nameId, id)
	local frame = frames[depth]
	assert(frame, "addGeneric outside a parse frame")
	local count = frame.genericCount + 1
	frame.genericCount = count
	frame.genericNames[count] = nameId
	frame.genericIds[count] = id
end



---@param text string
---@return integer?
local function preludeType(text)
	local frame = frames[depth]
	local ws = frame and frame.ws
	if not ws then return nil end
	local id = ws.prelude.decls[text]
	if id then return id end
	return nil
end

---@param text string
---@return integer?
local function requiredClass(text)
	local frame = frames[depth]
	if not frame then return nil end
	local dot = text:find(".", 1, true)
	if not dot then return nil end
	local base, field = text:sub(1, dot - 1), text:sub(dot + 1)
	local ws, fileIndex = frame.ws, frame.file
	local file = ws.files[fileIndex]
	local localIndex = file and file.localByName and file.localByName[base]
	if not localIndex then return nil end
	local skeletonTable = file.skeleton
	if localIndex > columns.fileLocalCount(skeletonTable)
		or columns.fileLocalValueKind(skeletonTable, localIndex) ~= "require" then
		return nil
	end
	local requireName = columns.fileLocalRequireName(skeletonTable, localIndex)
	if not requireName then return nil end
	-- Resolving the require is an input of the finding: a different module file changes which
	-- declaration this annotation names.
	query.get(ws, query.I_RESOLVE, 0, 0)
	local module = signatureState.get("module")
	local target = module.requiredFile(ws, fileIndex, requireName)
	if not target then return nil end
	query.get(ws, query.Q_DECLS, target.index, 0)
	if target.classByName[field] then
		return target.classId[target.classByName[field]]
	end
	if target.declaredAliases[field] then
		return target.aliasId[target.declaredAliases[field]]
	end
	return nil
end

local genericClass

--- Report a type spelling that did not resolve, on the item whose text owns it.
---@param frame lye.sig.ParseFrame
---@param text string
---@return integer?
---@return number?
local function ownedKind(frame, text)
	-- A type parsed lazily for another file's query has no item of its own. Reporting it on
	-- the active entry would publish the finding under whichever reader triggered the parse;
	-- the frame's file is the one whose text wrote the type. When the active/owning item is
	-- this same file, the finding is that item's and must move with it.
	local kind, sub = parseOwnerKind, parseOwnerSub
	if kind == nil or kind == 0 then
		if query.activeFile() == frame.file or query.ownerFile() == frame.file then
			kind, sub = nil, nil
		else
			-- A lazy parse of a written type has no body owner. Bind the finding to the
			-- local or function declaration it annotates, so its span is the one the body
			-- check publishes.
			local columns = require("lye-skeleton.columns")
			local skeleton = (frame.ws.files[frame.file] --[[@as lye.sig.File]]).skeleton
			local found, best
			local bare = text:gsub("%?$", "")
			for localIndex = 1, columns.fileLocalCount(skeleton) do
				local written = columns.fileLocalAnnotation(skeleton, localIndex)
				if written == text or written == bare
					or (written and written:gsub("%?$", "") == bare) then
					local at = columns.fileLocalStart(skeleton, localIndex)
					if at >= currentStart and (best == nil or at < best) then
						found, best = localIndex, at
					end
				end
			end
			if found ~= nil then
				kind, sub = query.Q_LOCAL, found
			else
				local bestFn, bestStart
				for fn = 1, #skeleton.functions do
					local at = skeleton.functions[fn].start
					if at >= currentStart and (bestStart == nil or at < bestStart) then
						bestFn, bestStart = fn, at
					end
				end
				if bestFn ~= nil then
					kind, sub = query.Q_FILE_DIAGS, bestFn
				elseif query.ownerFile() == frame.file then
					kind, sub = nil, nil
				else
					kind, sub = query.Q_FILE_DIAGS, 0
				end
			end
		end
	end
	return kind, sub
end

---@param frame lye.sig.ParseFrame
---@param text string
---@param message string
---@return nil
local function reportUnknown(frame, text, message)
	if quietUnknown ~= 0 then return end
	local kind, sub = ownedKind(frame, text)
	query.report(frame.ws, frame.file, "unknown-type", currentStart, currentStop,
		message, kind, sub)
end

--- The span of a written type in its own source. A caller that has no span for the type passes
--- the declaration's start instead; reporting the finding there puts the same written type at
--- two places. The span the caller gave is kept when it already names the occurrence.
---@param frame lye.sig.ParseFrame
---@param text string
---@return integer start
---@return integer stop
local function writtenTypeSpan(frame, text)
	local record = frame.ws.files[frame.file]
	local source = record and record.text
	if source == nil then return currentStart, currentStop end
	local written = text:gsub("^%s+", ""):gsub("%s+$", "")
	if written == "" then return currentStart, currentStop end
	local at, from = nil, 1
	while true do
		local found = source:find(written, from, true)
		if not found or found - 1 > currentStop then break end
		at, from = found, found + 1
	end
	if at == nil then return currentStart, currentStop end
	local stop = at + #written - 1
	if (currentStart == at and currentStop == stop)
		or (currentStart == at - 1 and currentStop == stop - 1) then
		return currentStart, currentStop
	end
	return at - 1, stop - 1
end

---@param frame lye.sig.ParseFrame
---@param text string
---@return nil
local function reportTotalKeyTexts(frame, text)
	if parseDepth > 1 then return end
	local keys = typeParse.takeInvalidTotalKeys()
	if #keys == 0 or quietUnknown ~= 0 then return end
	local kind, sub = ownedKind(frame, "")
	local start, stop = writtenTypeSpan(frame, text)
	for index = 1, #keys do
		query.report(frame.ws, frame.file, "total-key", start, stop,
			"a total index signature requires an opaque key type, not " .. fmt.code(keys[index]), kind, sub)
	end
end

--- The built-in shape utilities and how many arguments each takes.
local UTILITY_ARITY = { Partial = 1, Required = 1, Pick = 2, Omit = 2 }

---@param text string
---@param argTypes integer[]? argument types the parser already read for `text`
---@return integer?
function context.resolveName(text, argTypes)
	local frame = frames[depth]
	if not frame then return nil end
	if text == "" then
		-- An empty spelling names nothing: it is a split artifact, not a type a file wrote.
		return frame.ws.held[frame.ws.errorUnknown]
	end
	if text:find("<", 1, true) then
		local applied = genericClass(text, argTypes)
		if applied then return applied end
		-- No declaration by this name: a shape utility applies to the arguments already read.
		local utility = text:match("^([%w_]+)%s*<")
		local first = argTypes and argTypes[1]
		if utility and first and UTILITY_ARITY[utility] == #argTypes then
			return frame.ws.store:operation(utility, first, argTypes[2] or 0)
		end
	end
	for index = frame.genericCount, 1, -1 do
		if frame.ws.store:nameText(frame.genericNames[index] --[[@as integer]]) == text then
			return frame.genericIds[index]
		end
	end
	if text == "Self" then
		-- Built-in Self is only in scope inside a class method or a method-shaped class field;
		-- no class or prelude name by that spelling answers it.
		reportUnknown(frame, text, "cannot use " .. fmt.code("Self") .. " outside a class method")
		return frame.ws.held[frame.ws.errorUnknown]
	end
	local required = requiredClass(text)
	if required then return required end
	local fields = signatureState.get("fields")
	local visible = fields.classOf(frame.ws, frame.file, text)
	if visible == 0 and not frame.ws.ffiDisabled
		and signatureState.get("ffi").ensure(frame.ws, frame.file) then
		visible = fields.classOf(frame.ws, frame.file, text)
	end
	if visible ~= 0 then return visible end
	local prelude = preludeType(text)
	if prelude then return prelude end
	local stripped = text:gsub("%*+$", "")
	if stripped ~= text then
		required = requiredClass(stripped)
		if required then return required end
		visible = fields.classOf(frame.ws, frame.file, stripped)
		if visible ~= 0 then return visible end
		prelude = preludeType(stripped)
		if prelude then return prelude end
	end
	reportUnknown(frame, text, "cannot find type " .. fmt.code(text))
	return frame.ws.held[frame.ws.errorUnknown]
end

--- Split text at top-level commas, ignoring `<...>`, `(...)`, `[...]`, `{...}`, quoted text and
--- template literals. The kernel's scanner owns that rule; a written argument may contain a
--- bracket inside a string (`"+++[>++<-]>"`), which is text and not nesting.
---@param text string
---@return string[]
local function splitArguments(text)
	local scan = require("lye-types.scan")
	local pieces = scan.splitTopLevel(text, 44)
	local parts = {}
	for index = 1, #pieces do
		local part = pieces[index]:gsub("^%s+", ""):gsub("%s+$", "")
		if part ~= "" then parts[#parts + 1] = part end
	end
	return parts
end

--- `Box<T>` names a class application: resolve the class, parse its arguments and instantiate.
---@param text string
---@return integer?
--- The generic names an alias declaration writes. The alias id is the one the file's signature
--- bound; scan the workspace's files for it (an alias imported from another file keeps its own
--- record there).
---@param ws lye.sig.Workspace
---@param base integer
---@return string[]? names
---@return string[]? defaults
---@return lye.skeleton.Alias? alias
---@return integer aliasFile
local function aliasGenericNames(ws, base)
	for fileIndex = 1, ws.fileCount do
		local record = ws.files[fileIndex]
		local ids = record and record.aliasId
		if ids then
			for index = 1, #ids do
				if ids[index] == base then
					local alias = record.skeleton.aliases[index] --[[@as lye.skeleton.Alias]]
					if alias then
						local names, defaults = {}, {}
						for generic = 1, #alias.generics do
							names[generic] = alias.generics[generic].name
							defaults[generic] = alias.generics[generic].defaultText
						end
						return names, defaults, alias, fileIndex
					end
				end
			end
		end
	end
	return nil
end

--- Fill a class application's missing arguments from its declaration's defaults, or `unknown`
--- when a parameter has none. The defaults parse in the declaring class's file frame so a later
--- default can name an earlier parameter, just as an alias default does.
---@param ws lye.sig.Workspace
---@param base integer
---@param provided integer[]?
---@param classRecord lye.skeleton.Class
---@param sourceFile integer
---@return integer[] args
local function completeClassArgs(ws, base, provided, classRecord, sourceFile)
	local store = ws.store
	local generics = classRecord.generics
	local providedCount = provided and #provided or 0
	if providedCount >= #generics then return provided or {} end
	local count = #generics > providedCount and #generics or providedCount
	local args = {}
	context.pushFrame(ws, sourceFile)
	for index = 1, count do
		local generic = generics[index]
		local bound = provided and provided[index] or nil
		if bound == nil and generic ~= nil and generic.defaultText ~= nil then
			bound = context.parse(generic.defaultText, classRecord.start, classRecord.stop)
		end
		if bound == nil or bound == 0 then bound = store:unknownType() end
		args[index] = bound
		if generic ~= nil then
			context.addGeneric(store:nameId(generic.name), bound)
		end
	end
	context.popFrame()
	return args
end

--- Whether a written class argument already names a whole pack: a pack variable or a bound pack.
---@param store lye.types.Store
---@param id integer
---@return boolean
local function packShaped(store, id)
	return store:isPackVariable(id) or store:isPack(id)
end

--- Gather a class application's written arguments into its pack parameters. A class with one
--- pack (`Handle<R...>`) takes every argument the other parameters leave as that pack:
--- `Handle<number, string>`, and `Handle<>` for none. An argument that already names a pack
--- (`Handle<R...>`) is that pack.
---@param store lye.types.Store
---@param generics lye.skeleton.Generic[]
---@param provided integer[]
---@return integer[]
local function packClassArgs(store, generics, provided)
	local packCount, packAt = 0, 0
	for index = 1, #generics do
		if generics[index].pack then
			packCount = packCount + 1
			packAt = index
		end
	end
	if packCount == 0 then return provided end
	local providedCount = #provided
	local args = {}
	if packCount > 1 or providedCount == #generics then
		-- One argument per parameter; a lone type at a pack position is a pack of one.
		for index = 1, providedCount do
			local given = provided[index]
			local generic = generics[index]
			if generic ~= nil and generic.pack and not packShaped(store, given) then
				given = store:pack({ given }, 1, false)
			end
			args[index] = given
		end
		return args
	end
	local after = #generics - packAt
	local packStop = providedCount - after
	if packStop < packAt - 1 then return provided end
	for index = 1, packAt - 1 do args[index] = provided[index] end
	local members, count = {}, 0
	for index = packAt, packStop do
		count = count + 1
		members[count] = provided[index]
	end
	local first = members[1]
	if count == 1 and first ~= nil and packShaped(store, first) then
		args[packAt] = first
	else
		args[packAt] = store:pack(members, count, false)
	end
	for index = packStop + 1, providedCount do args[packAt + index - packStop] = provided[index] end
	return args
end

--- Build and intern one class application with its fields and parents substituted.
---@param ws lye.sig.Workspace
---@param base integer
---@param args integer[]
---@param classRecord lye.skeleton.Class?
---@return integer
local function applyClassType(ws, base, args, classRecord)
	local store = ws.store
	local fieldsApi = signatureState.get("fields")
	-- Make sure the declaration's generic definition is bound before an application is interned.
	fieldsApi.bindForId(ws, base, store)
	-- A class whose field writes its own application (`fun(): Element<T>`) asks for that
	-- application while the outer application is still parsing its fields, and the request
	-- recurses through the field's own parse. Intern the application without binding the
	-- declaration: applications share the declaration's definition and substitute it on read,
	-- so binding one application's substituted fields here would overwrite the generic
	-- declaration for every other application (and for every later chunk reading the cache).
	local key = base
	for index = 1, #args do key = (key * 31 + args[index]) % 2 ^ 52 end
	local active = ws.activeGenericApplications
	if active == nil then active = {}; ws.activeGenericApplications = active end
	if active[key] ~= nil then
		return store:classTypeOf(base, args, nil, nil, nil,
			store:hasFlag(base, require("lye-types").FLAG.INTERFACE))
	end
	active[key] = true
	local applied = store:classTypeOf(base, args, nil, nil, nil,
		store:hasFlag(base, require("lye-types").FLAG.INTERFACE))
	active[key] = nil
	local sourceFile, sourceClass = fieldsApi.sourceOf(ws, base, store)
	if sourceFile ~= 0 then
		fieldsApi.addClassSource(ws, applied, sourceFile * 65536 + sourceClass, true)
	end
	return applied
end

---@param text string
---@param argTypes integer[]?
---@return integer?
genericClass = function(text, argTypes)
	-- A generic function signature (`fun<M>(...): App<M>`) starts with the same shape as a
	-- generic class application, but the grammar belongs to the type parser's inline-signature
	-- parser; resolving `fun` as a class name would split the signature into two unknown types.
	if text:match("^%s*fu?n%s*<") then return nil end
	local name, inner = text:match("^([%w_%.]+)%s*<(.*)>$")
	if name == nil then return nil end
	-- A built-in utility name the workspace does not declare is the utility, which the resolver
	-- applies; resolving its head as a class name would report a phantom unknown type.
	if UTILITY_ARITY[name] then
		local frame = frames[depth]
		if not frame or signatureState.get("fields").classOf(frame.ws, frame.file, name) == 0 then return nil end
	end
	-- The match is greedy, so a union that starts with an application and ends with `>`
	-- (`Box<T>|Bag<T>`) would otherwise be read as one application whose argument is the rest
	-- of the union. A top-level bar or ampersand means the type parser, not this resolver,
	-- owns the text; it splits the members and resolves each one.
	local scan = require("lye-types.scan")
	if #scan.splitTopLevel(text, 124) > 1 or #scan.splitTopLevel(text, 38) > 1 then return nil end
	local base = context.resolveName(name)
	if base == nil then return nil end
	local frame = frames[depth]
	local store = frame and frame.ws.store
	if not store then return nil end
	-- The parser handed the argument types it read with the parse's own resolver, which is what
	-- lets an `infer R` bound by a conditional's extends clause name an argument. A direct call
	-- parses the written arguments here.
	local provided = argTypes or {}
	if argTypes == nil then
		for index, part in ipairs(splitArguments(inner)) do
			local held = context.parse(part)
			if not held then return nil end
			provided[index] = held
		end
	end
	if base == 0 and (name == "ffi.ptr" or name == "ffi.array") then
		-- The FFI pseudo-classes are written with arguments but are not declared in the prelude.
		return store:classType(name, provided)
	end
	if base == 0 then return nil end
	local baseKind = store:kindOf(base)
	local KIND = require("lye-types").KIND
	if baseKind == KIND.alias then
		-- `Pair<string, number>` names an application of a written generic alias. The application
		-- stays a row of its own, `Name<arguments>`, until its body is needed: an alias body may
		-- name itself, and expanding that reference now would ask for the body while it is still
		-- being computed.
		local names, defaults, alias, aliasFile = aliasGenericNames(frame.ws, base)
		if not names or not defaults or not alias then return nil end
		if #provided == 0 then return base end
		if #names == 0 then
			local body = store:aliasBody(base)
			return body or base
		end
		-- An omitted argument takes the declaration's default, parsed where the parameter list is
		-- in scope: `D = At + 1` names the earlier parameter, not a type the applying file spells
		-- the same. Parameters that follow see the values bound before them.
		local args = {}
		context.pushFrame(frame.ws, aliasFile)
		for index = 1, #names do
			local bound = provided[index]
			if bound == nil and defaults[index] ~= nil then
				bound = context.parse(defaults[index], alias.start, alias.stop)
			end
			if bound == nil then bound = store:unknownType() end
			args[index] = bound
			context.addGeneric(store:nameId(names[index]), bound)
		end
		context.popFrame()
		local applied = store:aliasApply(base, names, args)
		-- An alias body defers its references; an annotation outside one asks for the result.
		if aliasBodyDepth > 0 then return applied end
		return store:aliasResolve(applied)
	end
	if baseKind ~= KIND.class then return nil end
	local fieldsApi = signatureState.get("fields")
	local ws = frame.ws
	local sourceFile, sourceClass = fieldsApi.sourceOf(ws, base, store)
	local classRecord = (sourceFile ~= 0 and ws.files[sourceFile] and ws.files[sourceFile].skeleton.classes[sourceClass]) or nil
	local args = provided
	if classRecord ~= nil then
		args = completeClassArgs(ws, base, packClassArgs(store, classRecord.generics, provided), classRecord, sourceFile)
	elseif #args == 0 then
		return base
	end
	-- A class application's arguments are checked against the declaration's constraints. This is
	-- what makes `ffi.ptr<string>` and `ffi.array<table>` annotation errors instead of silently
	-- meaningless pointer types. An unresolved/opaque argument (`unknown`, `any`, a generic or an
	-- extern) is exempt: it makes no claim the constraint could contradict.
	if classRecord then
		local KIND_OPEN = { [KIND.any] = true, [KIND.unknown] = true, [KIND.generic] = true,
			[KIND.infer] = true, [KIND.extern] = true }
		local compared = require("lye-types.compare")
		for generic = 1, #classRecord.generics do
			local declared = classRecord.generics[generic]
			local given = args[generic]
			if given ~= nil and declared.constraintText ~= nil and not KIND_OPEN[store:kindOf(given)] then
				local constraint = context.parseQuiet(declared.constraintText, classRecord.start, classRecord.stop)
				if constraint ~= nil and constraint ~= 0 then
					local fits
					if store:kindOf(constraint) == KIND.class and store:textOf(constraint) == "ffi.cdata*" then
						fits = compared.isCData(store, given)
					else
						fits = store:isAssignable(given, constraint)
					end
					if not fits and quietUnknown == 0 then
						local at, stop = currentStart, currentStop
						query.report(frame.ws, frame.file, "type", at, stop,
							"type argument " .. fmt.type(store, given)
								.. " does not satisfy constraint " .. fmt.code(store:display(constraint)),
							parseOwnerKind, parseOwnerSub)
					end
				end
			end
		end
	end
	-- A prelude class has no workspace skeleton record to read its generic constraints from, so
	-- the FFI primitives state them here: every pointee/element is a cdata, and an array length
	-- is an integer. This is the same rule their `---@class` lines write down.
	if name == "ffi.ptr" or name == "ffi.array" then
		local KIND_OPEN = { [KIND.any] = true, [KIND.unknown] = true, [KIND.generic] = true,
			[KIND.infer] = true, [KIND.extern] = true }
		local KIND_NUMERIC = { [KIND.number] = true, [KIND.integer] = true,
			[KIND.numberLiteral] = true }
		local compared = require("lye-types.compare")
		---@param given integer?
		---@param constraint integer
		---@param label string
		---@param allowNumber boolean?
		local function report(given, constraint, label, allowNumber)
			-- A written argument the parse could not resolve is 0, not a type: asking the store
			-- about it is the "type id out of range" that took a whole workspace down.
			if given == nil then return end
			if given <= 0 or KIND_OPEN[store:kindOf(given)] then return end
			local fits
			if label == "ffi.cdata*|number" then
				local kind = store:kindOf(given)
				fits = (allowNumber and KIND_NUMERIC[kind] == true)
					or compared.isCData(store, given)
			elseif label == "ffi.cdata*" then
				fits = compared.isCData(store, given)
			else
				fits = store:isAssignable(given, constraint)
			end
			if not fits and quietUnknown == 0 and currentStart ~= nil and currentStart ~= 0 and currentStop ~= nil and currentStop > currentStart then
				query.report(frame.ws, frame.file, "type", currentStart, currentStop,
					"type argument " .. fmt.type(store, given)
						.. " does not satisfy constraint " .. fmt.code(label),
					parseOwnerKind, parseOwnerSub)
			end
		end
		local cdata = context.resolveName("ffi.cdata*")
		report(args[1], cdata or 0, "ffi.cdata*|number", true)
		if name == "ffi.array" then
			report(args[2], store:integerType(), "integer")
		end
	end
	return applyClassType(ws, base, args, classRecord)
end

--- Parse annotation text in the current frame. Returns nil on a grammar failure; callers turn
--- that into `invalid-annotation`.
---@param text string
---@param start integer?
---@param stop integer?
---@return integer?
local function parseInner(text, start, stop)
	local savedStart, savedStop = currentStart, currentStop
	-- A nested parse (the parts of `fun(...)`, a class parent) belongs to the enclosing written
	-- annotation, so it inherits that span when the caller gives none. Restoring it afterwards
	-- makes a finding independent of which compute happened to run last: resetting to zero left
	-- every later nested parse spanless and dropped its finding.
	if start ~= nil then currentStart = start end
	if stop ~= nil then currentStop = stop end
	if not text or text == "" then
		currentStart, currentStop = savedStart, savedStop
		return nil
	end
	local frame = frames[depth]
	local store = frame and frame.ws.store
	if not store then
		currentStart, currentStop = savedStart, savedStop
		return nil
	end
	local trimmed = text:gsub("^%s+", ""):gsub("%s+$", "")
	-- `table<K, V>` is the map spelling every definition writes. The kernel parser owns its one
	-- canonical row (an object with the key's index signature), so classify it through there
	-- before the generic-class path can read `table` as the prelude's generic class. A field and
	-- a parameter written the same then intern to the same type.
	if trimmed:sub(1, 6) == "table<" and trimmed:sub(-1) == ">" then
		local ok, parsed = query.protect(store.parse, store, trimmed, context.resolveName)
		if ok then
			reportTotalKeyTexts(frame, text)
		elseif parseDepth == 1 then
			typeParse.clearInvalidTotalKeys()
		end
		currentStart, currentStop = savedStart, savedStop
		if ok then return parsed end
		return nil
	end
	local application = genericClass(trimmed)
	if application then
		currentStart, currentStop = savedStart, savedStop
		return application
	end
	---@diagnostic disable-next-line: undefined-field
	local success, result = query.protect(store.parse, store, text, context.resolveName)
	if success then
		reportTotalKeyTexts(frame, text)
	elseif parseDepth == 1 then
		typeParse.clearInvalidTotalKeys()
	end
	currentStart, currentStop = savedStart, savedStop
	if not success then return nil end
	return result
end

--- Parse annotation text in the current frame. Returns nil on a grammar failure; callers turn
--- that into `invalid-annotation`.
---@param text string
---@param start integer?
---@param stop integer?
---@param kind integer? the item whose annotation the text belongs to
---@param subKey number?
---@return integer?
function context.parse(text, start, stop, kind, subKey)
	parseDepth = parseDepth + 1
	if parseDepth == 1 then
		typeParse.clearInvalidTotalKeys()
		-- A limit hit by an evaluation outside this parse is not this annotation's.
		typeConstruct.takeDepthLimit()
	end
	local result
	if kind == nil or kind == 0 then
		result = parseInner(text, start, stop)
	else
		local savedKind, savedSub = parseOwnerKind, parseOwnerSub
		parseOwnerKind, parseOwnerSub = kind, subKey or 0
		result = parseInner(text, start, stop)
		parseOwnerKind, parseOwnerSub = savedKind, savedSub
	end
	parseDepth = parseDepth - 1
	-- An alias evaluation that stopped at its depth limit answered `unknown`; the annotation that
	-- asked for it names where the type became untyped.
	if parseDepth == 0 and typeConstruct.takeDepthLimit() and quietUnknown == 0 then
		local frame = frames[depth]
		if frame then
			local owned = kind ~= nil and kind ~= 0
			query.report(frame.ws, frame.file, "type", start or currentStart, stop or currentStop,
				"type instantiation is too deep: the alias recursion was cut off",
				owned and kind or parseOwnerKind, owned and (subKey or 0) or parseOwnerSub)
		end
	end
	return result
end

--- Parse text in a fresh file-scope frame.
---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@param start integer?
---@param stop integer?
---@return integer?
function context.parseFileText(ws, file, text, start, stop)
	context.pushFrame(ws, file)
	local result = context.parse(text, start, stop)
	context.popFrame()
	return result
end

--- Parse annotation text without reporting an unknown name. A predicate's type is a probe:
--- `x is fn` for an undefined `fn` must leave the subject's own type alone, not add a finding at
--- the annotation. A grammar failure still answers nil.
---@param text string
---@param start integer?
---@param stop integer?
---@param kind integer?
---@param subKey number?
---@return integer?
function context.parseQuiet(text, start, stop, kind, subKey)
	quietUnknown = quietUnknown + 1
	local success, result = query.protect(context.parse, text, start, stop, kind, subKey)
	quietUnknown = quietUnknown - 1
	if not success then return nil end
	return result
end

---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@param start integer
---@param stop integer
---@param kind integer?
---@param subKey number?
---@return nil
function context.reportTotalKey(ws, file, text, start, stop, kind, subKey)
	query.report(ws, file, "total-key", start, stop,
		"a total index signature requires an opaque key type, not " .. fmt.code(text), kind, subKey)
end

return context
