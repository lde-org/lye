--[[
	Symbol resolution and find-references.
]]

local position = require("lye-framework.position")
local json = require("lye-json")
local analyzer = require("lye-engine")
local types = require("lye-types")
local plugin = require("lye-plugin")
local syntax = require("lye-lsp.language.semantic_map")
local definition = require("lye-lsp.language.definition")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local symbols = {}

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.SymbolTarget? target
function symbols.symbolAt(server, params)
	local uri, text, index, names, offset = positions.resolvePosition(server, params)
	if not uri or not text or not index or not names or not offset then return nil end

	local written, annotation = syntax.nameInAnnotation(names, text, offset)
	if written then
		local at, to = syntax.wordSpan(text, offset)
		if not at or not to then return nil end
		local target = {
			uri = uri, text = text, index = index, names = names, offset = offset,
			name = written, start = at, stop = to, kind = "type", localScope = false,
			declaration = annotation,
		}
		if annotation then
			if annotation.tag == "field" then target.kind = "field"
			elseif annotation.tag == "param" or annotation.tag == "generic" then
				target.kind, target.localScope = "local", true
			end
		end
		return target
	end

	local name, token = syntax.nameAt(names.parser, offset)
	if not name or not token then return nil end
	---@type lye.SymbolTarget
	local target = {
		uri = uri, text = text, index = index, names = names, offset = offset,
		name = name, start = token.start, stop = token.stop, kind = "global", localScope = false,
	}

	local declaration = syntax.declarationFor(names, offset)
	local declarationName = declaration and declaration:name()
	if declarationName and declarationName:match("[%.:]")
	and declarationName:match("([^%.:]+)$") == name then
		-- `function Owner:method` is the method's declaration, and the owner is written in the
		-- same name. This is what lets rename find the other files that call it.
		target.kind = "field"
		target.owner = declarationName:match("^(.+)[%.:][^%.:]+$")
		target.declaration = declaration
		return target
	end

	if syntax.fieldUseAt(names.parser, token, name) then
		target.kind = "field"
		target.declaration = declaration
		local node = syntax.nodeAt(names, offset)
		local tree = names.parser
		if node and tree:field(node) == name and tree:target(node) then
			local base = syntax.typeOfExpression(names, tree:target(node), offset)
			target.owner = base and analyzer.ownerOf(base) or nil
		end
		return target
	end

	local variable = analyzer.lookupAt(names, name, offset)
	if variable then
		target.variable = variable
		target.declaration = variable.declaration
		if variable.declaration:qualifier() == "global" then
			target.kind = "global"
		else
			target.kind, target.localScope = "local", true
		end
		return target
	end

	target.declaration = declaration
	return target
end

--- Forward declaration: the places helper is defined below the target resolvers that use it.
---@type fun(server: lye.Server, text: string, index: lye.framework.LineIndex, variable: lye.engine.Variable): lye.lsp.Range[]
local placesOf

--- Every place a target is written. A local is answered from the analysis of its document; a
--- global, field, method or type is matched across the workspace and filtered by how the name is
--- written there. The lexical index is deliberately generous, so a field is only taken from a
--- file that also names the class it belongs to unless that file is the one the reader is in.
---@param server lye.Server
---@param target lye.SymbolTarget
---@param includeDeclaration boolean
---@return lye.lsp.Reference[]
function symbols.referencesTo(server, target, includeDeclaration)
	local out = {}
	if target.localScope then
		---@type lye.framework.Document?
		local document = server.server.documents:get(target.uri)
		if not document then return out end
		if target.variable then
			local places = placesOf(server, document.text, document.lineIndex, target.variable)
			for index, range in ipairs(places) do
				if includeDeclaration or index > 1 then
					out[#out + 1] = { uri = target.uri, range = range }
				end
			end
			return out
		end
		local workspace = server.workspaceIndex
		if not workspace then return out end
		local info = workspace:file(target.uri)
		if not info then return out end
		local record = workspace:record(info)
		local text = workspace:text(info)
		if not record or not text then return out end
		local lineIndex = position.buildLineIndex(text)
		for _, occurrence in ipairs(record:findName(target.name)) do
			if includeDeclaration or not occurrence.declaration then
				out[#out + 1] = {
					uri = target.uri,
					range = positions.toRange(server, text, lineIndex, occurrence.start, occurrence.stop),
					start = occurrence.start, stop = occurrence.stop,
				}
			end
		end
		return out
	end

	local workspace = server.workspaceIndex
	if not workspace then return out end
	for _, group in ipairs(workspace:occurrences(target.name)) do
		local info = group.file
		local ownerMatches = true
		if target.kind == "field" and target.owner then
			local owner = target.owner
			local last = owner:match("([^%.]+)$")
			ownerMatches = workspace:hasName(info, owner)
				or (last ~= nil and workspace:hasName(info, last))
			-- The document the reader is in is always searched: a method call on a parameter that
			-- was typed in another file need not spell the class name here.
			if info.uri == target.uri then ownerMatches = true end
		end
		if ownerMatches then
			local record = workspace:record(info)
			local text = record and workspace:text(info)
			if record and text then
				local lineIndex
				local seen = {}
				for _, occurrence in ipairs(record:findName(target.name)) do
					local key = occurrence.start .. ":" .. occurrence.stop
					local matches
					if target.kind == "field" then
						matches = occurrence.field or occurrence.fieldTag
					elseif target.kind == "type" then
						matches = occurrence.annotation or not occurrence.field
					else
						matches = not occurrence.field
					end
					if matches and not seen[key] and (includeDeclaration or not occurrence.declaration) then
						seen[key] = true
						lineIndex = lineIndex or position.buildLineIndex(text)
						out[#out + 1] = {
							uri = info.uri,
							range = positions.toRange(server, text, lineIndex, occurrence.start, occurrence.stop),
							start = occurrence.start, stop = occurrence.stop,
						}
					end
				end
			end
		end
	end
	return out
end

--- Every place a name is written: its declaration and each reference. The analyzer records the
--- references while it resolves them, so this is a lookup rather than a search.
---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.engine.Variable?
---@return lye.engine.Result?
---@return lye.Tree?
local function targetAt(server, params)
	local _, _, _, names, offset = positions.resolvePosition(server, params)
	if not names or not offset then return nil, nil, nil end
	local name = syntax.nameAt(names.parser, offset)
	---@type lye.engine.Variable?
	local variable = name and analyzer.lookupAt(names, name, offset)
	return variable, names
end

---@param server lye.Server
---@param text string
---@param index lye.framework.LineIndex
---@param variable lye.engine.Variable
---@return lye.lsp.Range[] ranges
function placesOf(server, text, index, variable)
	local ranges = json.array()
	---@cast ranges lye.lsp.Range[]
	local declaration = variable.declaration
	ranges[#ranges + 1] = positions.toRange(server, text, index, declaration:start(), declaration:stop())
	for _, at in ipairs(variable.references) do
		ranges[#ranges + 1] = positions.toRange(server, text, index, at, at + #variable.name - 1)
	end
	return ranges
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function symbols.onReferences(server, params)
	local uri = params.textDocument?.uri
	local view = uri and packages.view(server, uri)
	local document = uri and server.server.documents:get(uri)
	if uri and view and document and params.position then
		local original = position.toOffset(document.text, document.lineIndex,
		params.position.line, params.position.character, server.server.encoding)
		local context = packages.navigationContext(server, uri, original)
		local answers = context and plugin.references(view.specs, context)
		if answers and #answers > 0 then
			local out = json.array()
			for _, answer in ipairs(answers) do
				local targetUri = answer.uri or uri
				if targetUri ~= uri and not definition.usableLocation({ uri = targetUri, start = 0, stop = 0 }) then
					-- A host-only module without a file cannot be opened; skip it.
				elseif targetUri == uri then
					out[#out + 1] = {
						uri = uri,
						range = positions.toRange(server, view.source, view.sourceIndex, answer.from, answer.to),
					}
				else
					out[#out + 1] = {
						uri = targetUri,
						range = definition.rangeIn(server, {
							uri = targetUri, start = answer.from, stop = answer.to,
						} --[[@as lye.DefinitionLocation]]),
					}
				end
			end
			return out
		end
	end
	local target = symbols.symbolAt(server, params)
	if not target then return json.array() end
	local include = params.context == nil or params.context.includeDeclaration ~= false
	local out = json.array()
	for _, reference in ipairs(symbols.referencesTo(server, target, include)) do
		if definition.usableLocation({ uri = reference.uri, start = 0, stop = 0 }) then
			out[#out + 1] = { uri = server.server.documents:uriFor(reference.uri), range = reference.range }
		end
	end
	return out
end

--- Where a name written in an annotation is written again: the annotation that declares it and
--- every type text that names it. The name is dotted — `jit.funcinfo.c` — so a match counts only
--- where neither side of it runs on into another name.
---@param server lye.Server
---@param text string
---@param lineIndex lye.framework.LineIndex
---@param names lye.engine.Result
---@param written string
---@return lye.lsp.Range[] ranges
function symbols.placesOfType(server, text, lineIndex, names, written)
	local out = {}
	---@param from integer
	---@param to integer
	local function addTypeRange(from, to)
		out[#out + 1] = positions.toRange(server, text, lineIndex, from, to)
	end
	for _, annotation in ipairs((names.doc and names.doc.annotations) or {}) do
		---@type integer?
		local nameStart = annotation.nameStart
		---@type integer?
		local nameStop = annotation.nameStop
		if annotation.name == written and nameStart and nameStop then
			addTypeRange(nameStart, nameStop)
		end
		---@type integer?
		local typeStart = annotation.typeStart
		if annotation.typeText and typeStart then
			local at = 1
			while true do
				local from, to = annotation.typeText:find(written, at, true)
				if not from or not to then break end
				if not annotation.typeText:sub(from - 1, from - 1):match("[%w_%.]")
				and not annotation.typeText:sub(to + 1, to + 1):match("[%w_%.]") then
					addTypeRange(typeStart + from - 1, typeStart + to - 1)
				end
				at = to + 1
			end
		end
	end
	return out
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.Highlight[]
function symbols.onDocumentHighlight(server, params)
	local uri, text, index, names, offset = positions.resolvePosition(server, params)
	-- A type named in an annotation is not a name the parser sees: the annotation is one comment
	-- token. What is highlighted is the name written there, wherever it is written again — a
	-- client that is given nothing falls back to its own idea of a word, and its idea splits on
	-- the dots a type name is made of.
	if text ~= nil and index ~= nil and names ~= nil and offset ~= nil then
		local written = syntax.nameInAnnotation(names, text, offset)
		if written then
			local out = json.array()
			for _, range in ipairs(symbols.placesOfType(server, text, index, names, written)) do
				out[#out + 1] = { range = range, kind = 2 }
			end
			if #out > 0 then return out end
		end
	end

	local variable = targetAt(server, params)
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	if not variable or not document then return json.array() end

	local out = json.array()
	local writes = {}
	for _, assignment in ipairs(variable.assignments) do writes[assignment.at] = true end
	for _, range in ipairs(placesOf(server, document.text, document.lineIndex, variable)) do
		-- A reference that a name is assigned to is a write; everything else is a read.
		local kind = writes[range.start.line + 1] and 3 or 2
		out[#out + 1] = { range = range, kind = kind }
	end
	return out
end

return symbols
