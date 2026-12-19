--[[
	The declarations' written types, parsed for their findings alone.

	A type text is resolved once per declaration text when the file's diagnostics are read,
	never as a side effect of whichever query happened to need the class or the signature
	first. The builders parse the same text quietly: their answer must not decide whether the
	finding exists, or a warm run that restores their answers would lose it, and two readers
	would each publish their own copy.
]]

local context = require("lye-signature.context")
local columns = require("lye-skeleton.columns")
local query = require("lye-signature.query")
local selfTypes = require("lye-signature.self_type")
local typeParse = require("lye-types.parse")
local signatureState = require("lye-signature.state")
local doc = require("lye-doc")
local fmt = require("lye-types.format")

---@class lye.sig.WrittenApi
local written = {}

--- The bindings a declaration's type text may name. Constraints are audited as texts of their
--- own, so a generic is registered with no constraint: the scope only has to name it.
---@param ws lye.sig.Workspace
---@param generics lye.skeleton.Generic[]
local function addGenerics(ws, generics)
	if generics == nil then return end
	for index = 1, #generics do
		local generic = generics[index]
		context.addGeneric(ws.store:nameId(generic.name), ws.store:genericParam(generic.name, nil, generic.pack))
	end
end

---@param ws lye.sig.Workspace
---@param text string?
---@param start integer
---@param stop integer
local function parse(ws, text, start, stop)
	if text == nil or text == "" then return end
	-- The finding is the chunk item's: it exists in every run, whether or not any other query
	-- read the declaration, and a warm run reads it back like the cold run wrote it.
	context.parse(text, start, stop, query.Q_FILE_DIAGS, query.CHUNK_OWNER)
end

---@param text string
---@return string
local function withoutDots(text)
	return (text:gsub("^%s*%.%.%.%s*", ""):gsub("%s*%.%.%.%s*$", ""))
end

---@param ws lye.sig.Workspace
---@param file integer
---@param skeleton lye.skeleton.Skeleton
local function auditClasses(ws, file, skeleton)
	local recordFile = ws.files[file]
	for classIndex = 1, #skeleton.classes do
		local class = skeleton.classes[classIndex]
		context.pushFrame(ws, file)
		addGenerics(ws, class.generics)
		local classType = selfTypes.constraintClass(ws, file, nil, classIndex, class)
		if classType == 0 then
			classType = signatureState.get("fields").classOf(ws, file, class.name) or 0
		end
		selfTypes.addScope(ws, classType)
		local classStart = class.start or 0
		local classStop = class.stop or classStart
		for index = 1, #(class.generics or {}) do
			parse(ws, class.generics[index].constraintText, classStart, classStop)
		end
		for index = 1, #class.parents do
			local start = class.parentStarts and class.parentStarts[index] or classStart
			local stop = class.parentStops and class.parentStops[index] or classStop
			parse(ws, class.parents[index], start, stop)
		end
		for index = 1, #class.fields do
			-- A field type carries no span of its own in the skeleton; the declaration it is
			-- written under is the item the finding belongs to.
			parse(ws, class.fields[index].type, classStart, classStart)
		end
		if class.index then
			parse(ws, class.index.keyText, classStart, classStop)
			parse(ws, class.index.valueText, classStart, classStop)
			if class.index.total then
				local keyType = context.parseQuiet(class.index.keyText, classStart, classStop)
				if not typeParse.isOpaqueKey(ws.store, keyType or 0) then
					context.reportTotalKey(ws, file, class.index.keyText,
						class.index.start or classStart, class.index.stop or classStop,
						query.Q_FILE_DIAGS, query.CHUNK_OWNER)
				end
			end
		end
		context.popFrame()
	end
end

---@param ws lye.sig.Workspace
---@param file integer
---@param skeleton lye.skeleton.Skeleton
local function auditAliases(ws, file, skeleton)
	for aliasIndex = 1, #(skeleton.aliases or {}) do
		local alias = skeleton.aliases[aliasIndex]
		context.pushFrame(ws, file)
		addGenerics(ws, alias.generics)
		for index = 1, #(alias.generics or {}) do
			parse(ws, alias.generics[index].constraintText, alias.start, alias.stop)
		end
		parse(ws, alias.typeText, alias.start, alias.stop)
		context.popFrame()
	end
end

---@param ws lye.sig.Workspace
---@param file integer
---@param recordFile lye.sig.File
---@param record lye.skeleton.Function
local function auditFunction(ws, file, recordFile, record)
	-- The scopes a written signature may name, outermost first: each enclosing function's
	-- generics, the method's class, then the function's own. A name is only unknown when no
	-- enclosing scope declares it.
	local skeleton = recordFile.skeleton
	local parents = {}
	local parent = record.parent
	while parent and parent ~= 0 do
		parents[#parents + 1] = parent
		parent = skeleton.functions[parent] and skeleton.functions[parent].parent or 0
	end
	for index = #parents, 1, -1 do
		local ancestor = skeleton.functions[parents[index]] --[[@as lye.skeleton.Function]]
		context.pushFrame(ws, file)
		if ancestor.annotations and ancestor.annotations.generics then addGenerics(ws, ancestor.annotations.generics) end
	end
	context.pushFrame(ws, file)
	if record.className then
		local classIndex = recordFile.classByName[record.className]
			or recordFile.classByName[record.className:match("([^%.]+)$") or ""]
		local class = classIndex and skeleton.classes[classIndex]
		if class then addGenerics(ws, class.generics) end
		local classType = selfTypes.constraintClass(ws, file, record, classIndex, class)
		if classType ~= 0 or class ~= nil then selfTypes.addScope(ws, classType) end
	end
	for index = 1, columns.annotationGenericCount(record) do
		local name, _, _, pack = columns.annotationGeneric(record, index)
		context.addGeneric(ws.store:nameId(name), ws.store:genericParam(name, nil, pack))
	end
	local start, stop = record.start, record.stop
	for index = 1, columns.annotationGenericCount(record) do
		local _, constraintText = columns.annotationGeneric(record, index)
		parse(ws, constraintText, start, stop)
	end
	local paramCount = columns.paramCount(record)
	local annotationParams = columns.annotationParamCount(record)
	for index = 1, paramCount do
		local name, text = columns.paramName(record, index), columns.paramTypeText(record, index)
		if name ~= "..." and text and text ~= "" then
			local at, to
			if index <= annotationParams then at, to = columns.annotationParamTypeSpan(record, index) end
			if at == nil or to == nil then at, to = start, stop end
			parse(ws, text, at, to)
		end
	end
	for index = 1, columns.annotationReturnCount(record) do
		local text = columns.annotationReturn(record, index)
		local at, to = columns.annotationReturnSpan(record, index)
		if at == nil then at, to = start, stop end
		if text:match("^%s*%.%.%.") or text:match("%.%.%.%s*$") then text = withoutDots(text) end
		parse(ws, text, at --[[@as integer]], to --[[@as integer]])
	end
	for index = 1, columns.annotationOverloadCount(record) do
		parse(ws, columns.annotationOverload(record, index), start, stop)
	end
	local varargText = columns.annotationVararg(record)
	if varargText and varargText ~= "" then parse(ws, varargText, start, stop) end
	-- A `---@type` over a statement, a local or a function expression is the body check's
	-- written type: it reports it at the annotation, and the declaration pass must not add a
	-- second copy at the declaration.
	context.popFrame()
	for _ = 1, #parents do context.popFrame() end
end

--- A `---@class` modifier the doc reader kept but lye does not know. The class still declares
--- its name; the unknown word is the annotation's own finding.
---@param ws lye.sig.Workspace
---@param file integer
---@param text string?
---@return nil
local function auditClassModifiers(ws, file, text)
	if text == nil then return end
	if not text:find("@class%s*%(") and not text:find("@interface%s*%(") then return end
	for _, annotation in ipairs(doc.parse(text).annotations) do
		local modifier = annotation.tag == "class" and annotation.classModifier or nil
		if modifier ~= nil and modifier ~= "exact" and modifier ~= "partial" then
			query.report(ws, file, "invalid-annotation", annotation.start, annotation.stop,
				"invalid class modifier " .. fmt.code(modifier), query.Q_FILE_DIAGS, query.CHUNK_OWNER)
		end
	end
end

--- Parse a file's declaration-level written types so their findings exist in every run.
---@param ws lye.sig.Workspace
---@param file integer
---@return nil
function written.audit(ws, file)
	local record = ws.files[file]
	if record == nil then return end
	local skeleton = record.skeleton
	if skeleton == nil then return end
	auditClassModifiers(ws, file, record.text)
	auditClasses(ws, file, skeleton)
	auditAliases(ws, file, skeleton)
	for fn = 1, #skeleton.functions do
		auditFunction(ws, file, record --[[@as lye.sig.File]], skeleton.functions[fn])
	end
end

return written
