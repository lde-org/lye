--[[
	The main thread's router.

	Nothing here analyses anything. A clean file is answered from its frozen record, read for the
	duration of the request; everything a record cannot answer — a dirty buffer, a file the
	indexer has not written yet, a method whose answer is not stored — is forwarded to the engine
	thread, which holds today's language state and answers with the same handlers it always did.

	The main thread keeps the documents' text and versions (the framework's store), the manifest
	each store exposes, and nothing else.
]]

local ffi = require("ffi")
local json = require("lye-json")
local fs = require("fs")
local framework = require("lye-framework")
local position = require("lye-framework.position")
local query = require("lye-lsp.language.query")
local records = require("lye-lsp.language.records")
local positions = require("lye-lsp.language.positions")
local occurrencesModule = require("lye-lsp.workspace.occurrences")
local engine = require("lye-lsp.engine")

local router = {}

--- A clean record and the text its offsets are written in.
---@class lye.RouterDocument
---@field server lye.framework.Server
---@field uri string
---@field path string
---@field text string
---@field index lye.framework.LineIndex
---@field record lye.store.Record
---@field encoding string
---@field version integer?

--- The symbol the cursor is on, as the record answers it.
---@class lye.RouterTarget
---@field uri string
---@field name string
---@field kind "global"|"field"|"type"|"local"
---@field start integer
---@field stop integer
---@field owner string?

---@param host lye.Host
---@param uri string
function router.dirty(host, uri)
	return engine.isDirty(uri) == true
end

--- Forward a request to the engine thread and return its result.
---@param host lye.Host
---@param method string
---@param params lye.lsp.Params
---@return unknown
function router.forward(host, method, params)
	return engine.request(method, params)
end

--- A clean document's record and text, or nil when the editor has edited it or the indexer has
--- not written it.
---@param host lye.Host
---@param uri string
---@return lye.RouterDocument?
local function clean(host, uri)
	if router.dirty(host, uri) then return nil end
	local path = query.pathOf(uri)
	local store = query.storeFor(host, uri)
	local record = store and store:read(path) or nil
	if not record then return nil end
	local text, index = query.textOf(host, uri, path)
	if not text or not index then return nil end
	local document = query.document(host, uri)
	---@type lye.RouterDocument
	local opened = {
		server = host.server, uri = uri, path = path, text = text, index = index, record = record,
		encoding = host.server.encoding, version = document and document.version,
	}
	return opened
end

--- The facts section of a record.
---@param opened lye.RouterDocument
---@return lye.RecordFacts?
local function factsOf(opened)
	local value ---@type lye.RecordFacts?
	local raw = opened.record:section("facts")
	if type(raw) ~= "table" then return nil end
	value = raw
	return value
end

--- Forward a notification to the engine, or answer it from the record.
---
--- A clean document whose record answers its requests needs no engine: starting the thread would
--- analyse the file the record already froze, spend its memory, and publish the same diagnostics.
--- The record's diagnostics are published here instead, and the open is replayed to the engine the
--- moment a message actually needs it.
---@param host lye.Host
---@param method string
---@param params lye.lsp.Params
function router.notify(host, method, params)
	if method == framework.METHOD.didOpen then
		engine.observe(method, params)
		local uri = params.textDocument?.uri
		if type(uri) == "string" and not router.dirty(host, uri) then
			local opened = clean(host, uri)
			if opened then
				local items = opened.record:section("diagnostics")
				if type(items) == "table" then
					opened.server:notify(framework.METHOD.publishDiagnostics, {
						uri = opened.uri, diagnostics = items, version = opened.version,
					})
				end
				engine.defer(method, params)
				return
			end
		end
	end
	engine.notify(method, params)
end

---@param opened lye.RouterDocument
---@param start integer
---@param stop integer
local function rangeOf(opened, start, stop)
	return positions.plainRange(opened.text, opened.index, start, stop, opened.encoding)
end

---@param opened lye.RouterDocument
---@param line integer
---@param character integer
---@return integer?
local function offsetOf(opened, line, character)
	return position.toOffset(opened.text, opened.index, line, character, opened.encoding)
end

--- The facts section and the span at a position.
---@param opened lye.RouterDocument
---@param where lye.lsp.Position?
---@return lye.RecordFacts? facts
---@return lye.RecordSpan? span
local function spanAt(opened, where)
	if not where then return nil, nil end
	local offset = offsetOf(opened, where.line, where.character)
	if not offset then return nil, nil end
	local facts = factsOf(opened)
	if not facts then return nil, nil end
	local spans = records.spans(facts.spans)
	local span = spans and spans:find(offset)
	if not span then return facts, nil end
	return facts, span
end

---@param kind "hover" | "definition" | "typeDefinition"
---@return fun(opened: lye.RouterDocument, params: lye.lsp.Params): unknown
local function positionAnswer(kind)
	return function(opened, params)
		local facts, span = spanAt(opened, params.position)
		if not facts or not span then return nil end
		if kind == "hover" then
			local value = records.hover(facts, span.hover)
			if not value then return nil end
			local start, stop = span.start, span.stop
			local ranges = facts.hoverRanges
			local held = ranges and ranges[start]
			if type(held) == "table" then start, stop = held[1], held[2] end
			return {
				contents = { kind = "markdown", value = value },
				range = rangeOf(opened, start, stop),
			}
		end
		local id = kind == "definition" and span.definition or span.typeDefinition
		local location = records.location(facts, id)
		if not location then return nil end
		return { uri = location.uri, range = location.range }
	end
end

--- A symbol rebuilt in the order the live handler writes its fields: a decoded record is a hash
--- table, and its key order is not the writer's.
---@param symbol lye.lsp.DocumentSymbol
---@return lye.lsp.DocumentSymbol
local function canonicalSymbol(symbol)
	local out = {
		name = symbol.name, kind = symbol.kind, range = symbol.range,
		selectionRange = symbol.selectionRange,
	}
	if type(symbol.children) == "table" then
		local children = json.array() ---@type lye.lsp.DocumentSymbol[]
		for _, child in ipairs(symbol.children) do children[#children + 1] = canonicalSymbol(child) end
		out.children = children
	end
	return out
end

---@param opened lye.RouterDocument
local function documentSymbol(opened)
	local raw = opened.record:section("symbols")
	if type(raw) ~= "table" then return nil end
	local value = json.array() ---@type lye.lsp.DocumentSymbol[]
	for _, entry in ipairs(raw --[[@as lye.lsp.DocumentSymbol[] ]]) do
		local symbol = entry --[[@as lye.lsp.DocumentSymbol]]
		value[#value + 1] = canonicalSymbol(symbol)
	end
	return value
end

---@param opened lye.RouterDocument
---@param params lye.lsp.Params
---@return lye.lsp.InlayHint[]
local function inlayHint(opened, params)
	local facts = factsOf(opened)
	if not facts then return json.array() end
	local from, to
	if params.range then
		from = offsetOf(opened, params.range.start.line, params.range.start.character)
		to = offsetOf(opened, params.range["end"].line, params.range["end"].character)
	end
	local hints = records.inlayIn(facts, from, to, function(line, character)
		return offsetOf(opened, line, character)
	end)
	local out = json.array() ---@type lye.lsp.InlayHint[]
	for _, hint in ipairs(hints) do
		out[#out + 1] = {
			position = hint.position, label = hint.label, kind = hint.kind,
			paddingLeft = hint.paddingLeft,
		}
	end
	return out
end

---@param opened lye.RouterDocument
---@param params lye.lsp.Params
local function signatureHelp(opened, params)
	local where = params.position
	if not where then return nil end
	local offset = offsetOf(opened, where.line, where.character)
	local facts = factsOf(opened)
	if not offset or not facts then return nil end
	return records.signatureAt(facts, offset)
end

---@param opened lye.RouterDocument
local function foldingRange(opened)
	local raw = opened.record:section("folding")
	local out = json.array() ---@type lye.lsp.FoldingRange[]
	if type(raw) == "table" then
		for _, range in ipairs(raw --[[@as lye.lsp.FoldingRange[] ]]) do
			out[#out + 1] = { startLine = range.startLine, endLine = range.endLine, kind = range.kind }
		end
	end
	return out
end

---@param opened lye.RouterDocument
---@return lye.lsp.CodeLens[]
local function codeLens(opened)
	local facts = factsOf(opened)
	if not facts then return json.array() end
	---@type lye.lsp.CodeLens[]
	local lenses = json.array(facts.lenses or {})
	return lenses
end

---@param opened lye.RouterDocument
---@param params lye.lsp.Params
local function implementation(opened, params)
	local facts, span = spanAt(opened, params.position)
	if not facts or not span then return json.array() end
	for _, entry in ipairs(facts.implementations or {}) do
		if entry.start == span.start and entry.stop == span.stop then
			return json.array(entry.locations)
		end
	end
	return json.array()
end

--- The selection ranges of each position, from the record's node spans.
---@param opened lye.RouterDocument
---@param params lye.lsp.Params
local function selectionRange(opened, params)
	local facts = factsOf(opened)
	local nodes = facts and facts.nodes
	local out = json.array() ---@type lye.lsp.SelectionRange[]
	if type(nodes) ~= "string" or #nodes < 8 then
		for _, where in ipairs(params.positions or {}) do
			local offset = offsetOf(opened, where.line, where.character) or 0
			out[#out + 1] = { range = rangeOf(opened, offset, offset) }
		end
		return out
	end
	local count = math.floor(#nodes / 8)
	local words = ffi.cast("const uint32_t*", nodes)
	for _, where in ipairs(params.positions or {}) do
		local offset = offsetOf(opened, where.line, where.character)
		if not offset then return out end
		local held = {} ---@type integer[]
		for index = 0, count - 1 do
			local start, stop = tonumber(words[index * 2]), tonumber(words[index * 2 + 1])
			if start <= offset and offset <= stop then held[#held + 1] = index end
		end
		table.sort(held, function(left, right)
			local leftStart, leftStop = tonumber(words[left * 2]), tonumber(words[left * 2 + 1])
			local rightStart, rightStop = tonumber(words[right * 2]), tonumber(words[right * 2 + 1])
			if leftStart ~= rightStart then return leftStart < rightStart end
			return leftStop > rightStop
		end)
		local range ---@type lye.lsp.SelectionRange?
		for _, index in ipairs(held) do
			local start, stop = tonumber(words[index * 2]), tonumber(words[index * 2 + 1])
			range = { range = rangeOf(opened, start, stop), parent = range }
		end
		out[#out + 1] = range or { range = rangeOf(opened, offset, offset) }
	end
	return out
end

--- The run of name characters around an offset.
---@param text string
---@param offset integer
---@return string? name
---@return integer from
---@return integer to
local function writtenAround(text, offset)
	---@param char string
		local function part(char) return char:match("[%w_%.]") ~= nil end
	local from = offset
	while from > 1 and part(text:sub(from - 1, from - 1)) do from -= 1 end
	local to = offset
	while to < #text and part(text:sub(to + 1, to + 1)) do to += 1 end
	local name = text:sub(from, to)
	if name == "" then return nil, from, to end
	return name, from, to
end

--- The owner a field's definition spells: `function CrossPoint:move` gives `CrossPoint`.
---@param opened lye.RouterDocument
---@param facts lye.RecordFacts
---@param span lye.RecordSpan
local function ownerOf(opened, facts, span)
	local location = records.location(facts, span.definition)
	if location then
		local text = opened.text
		if location.uri ~= opened.uri then
			text = fs.read(location.uri:gsub("^file://", "")) or ""
		end
		local at = 1
		for _ = 1, location.range.start.line do
			local newline = text:find("\n", at, true)
			if not newline then break end
			at = newline + 1
		end
		at = at + location.range.start.character
		local written = writtenAround(text, at)
		if written then
			local owner = written:match("^(.+)[%.:][^%.:]+$")
			if owner then return owner end
		end
	end
	local before = opened.text:sub(1, span.start - 1)
	return before:match("([%a_][%w_%.]*)[%.:]%s*$")
end

--- The symbol the cursor is on, read from the record's spans and occurrences.
---@param opened lye.RouterDocument
---@param params lye.lsp.Params
---@return lye.RouterTarget?
local function targetAt(opened, params)
	local facts, span = spanAt(opened, params.position)
	if not facts or not span then return nil end
	local name = opened.text:sub(span.start, span.stop)
	if name == "" then return nil end
	local flags = span.flags
	local bytes = opened.record:section("occurrences")
	if type(bytes) == "string" then
		local occurrences = occurrencesModule.open(bytes)
		if occurrences then
			for _, held in ipairs(occurrences:findName(name)) do
				if held.start == span.start then
					if held.field or held.fieldTag then flags = 1 end
					if held.annotation then flags += 2 end
					if held.declaration then flags += 4 end
					break
				end
			end
		end
	end
	local target ---@type lye.RouterTarget
	target = { uri = opened.uri, name = name, kind = "global", start = span.start, stop = span.stop }
	if flags >= 2 and flags % 2 == 0 then
		target.kind = "type"
		local where = params.position
		local offset = where and offsetOf(opened, where.line, where.character)
		local written = offset and writtenAround(opened.text, offset)
		if written then target.name = written end
	elseif flags % 2 == 1 then
		target.kind = "field"
		target.owner = ownerOf(opened, facts, span)
	elseif flags >= 4 then
		target.kind = "local"
	end
	return target
end

--- Every place a name is written, one record at a time.
---@param host lye.Host
---@param target lye.RouterTarget
---@param includeDeclaration boolean
local function namePlaces(host, target, includeDeclaration)
	local out = json.array() ---@type lye.lsp.Location[]
	local encoding = host.server.encoding
	query.eachRecord(host, function(uri, path, record)
		local text, index = query.textOf(host, uri, path)
		if not text or not index then return end
		local bytes = record:section("occurrences")
		if type(bytes) ~= "string" then return end
		local occurrences = occurrencesModule.open(bytes)
		if not occurrences then return end
		local list = occurrences:findName(target.name)
		if #list == 0 then return end
		if target.kind ~= "local" and target.owner then
			local last = target.owner:match("([^%%.]+)$")
			local matches = uri == target.uri or occurrences:has(target.owner)
				or (last ~= nil and occurrences:has(last))
			if not matches then return end
		end
		for _, occurrence in ipairs(list) do
			local keep
			if target.kind == "local" then keep = uri == target.uri
			elseif target.kind == "field" then keep = occurrence.field or occurrence.fieldTag
			else keep = not occurrence.field end
			if keep and (includeDeclaration or not occurrence.declaration) then
				out[#out + 1] = {
					uri = uri,
					range = positions.plainRange(text, index, occurrence.start, occurrence.stop, encoding),
				}
			end
		end
	end)
	return out
end

--- The places a dotted type name is written. Occurrence sections keep the words of an annotation,
--- not the dotted name, so the text is searched with name boundaries.
---@param host lye.Host
---@param name string
local function typePlaces(host, name)
	local out = json.array() ---@type lye.lsp.Location[]
	local encoding = host.server.encoding
	query.eachRecord(host, function(uri, path)
		local text, index = query.textOf(host, uri, path)
		if not text or not index then return end
		local at = 1
		while true do
			local from, to = text:find(name, at, true)
			if not from or not to then break end
			local before = from > 1 and text:sub(from - 1, from - 1) or ""
			local after = text:sub(to + 1, to + 1)
			if before:match("[%w_%.]") == nil and after:match("[%w_%.]") == nil then
				out[#out + 1] = { uri = uri, range = positions.plainRange(text, index, from, to, encoding) }
			end
			at = to + 1
		end
	end)
	return out
end

---@param host lye.Host
---@param opened lye.RouterDocument
---@param params lye.lsp.Params
local function references(host, opened, params)
	local target = targetAt(opened, params)
	if not target then return json.array() end
	local include = params.context == nil or params.context.includeDeclaration ~= false
	if target.kind == "type" then return typePlaces(host, target.name) end
	return namePlaces(host, target, include)
end

---@param opened lye.RouterDocument
---@param params lye.lsp.Params
---@return lye.lsp.Highlight[]
local function documentHighlight(opened, params)
	local target = targetAt(opened, params)
	if not target then return json.array() end
	local out = json.array() ---@type lye.lsp.Highlight[]
	if target.kind == "type" then
		local at = 1
		while true do
			local from, to = opened.text:find(target.name, at, true)
			if not from or not to then break end
			local before = from > 1 and opened.text:sub(from - 1, from - 1) or ""
			local after = opened.text:sub(to + 1, to + 1)
			if before:match("[%w_%.]") == nil and after:match("[%w_%.]") == nil then
				out[#out + 1] = { range = rangeOf(opened, from, to), kind = 2 }
			end
			at = to + 1
		end
		return out
	end
	local bytes = opened.record:section("occurrences")
	if type(bytes) ~= "string" then
		return { { range = rangeOf(opened, target.start, target.stop), kind = 2 } }
	end
	local occurrences = occurrencesModule.open(bytes)
	if not occurrences then
		return { { range = rangeOf(opened, target.start, target.stop), kind = 2 } }
	end
	for _, occurrence in ipairs(occurrences:findName(target.name)) do
		out[#out + 1] = { range = rangeOf(opened, occurrence.start, occurrence.stop), kind = 2 }
	end
	return out
end

---@param opened lye.RouterDocument
---@param params lye.lsp.Params
---@return unknown
local function prepareRename(opened, params)
	local _, span = spanAt(opened, params.position)
	if not span then return nil end
	return {
		range = rangeOf(opened, span.start, span.stop),
		placeholder = opened.text:sub(span.start, span.stop),
	}
end

---@param opened lye.RouterDocument
---@return unknown
local function diagnostic(opened)
	local value ---@type lye.lsp.Diagnostic[]?
	local raw = opened.record:section("diagnostics")
	if type(raw) == "table" then value = raw end
	-- A record read back from disk has no `json.array` tag: an empty list would be written `{}`.
	return {
		kind = "full",
		resultId = opened.uri .. ":" .. tostring(opened.version or 0),
		items = json.array(value or {}),
	}
end

---@param opened lye.RouterDocument
---@return lye.lsp.TokenAnswer
local function tokens(opened)
	local value ---@type lye.lsp.TokenAnswer
	local noData = {} ---@type integer[]
	value = { data = json.array(noData) }
	local bytes = opened.record:section("tokens")
	if type(bytes) == "string" and #bytes >= 20 then
		local count = math.floor(#bytes / 20)
		local words = ffi.cast("const uint32_t*", bytes)
		local data = {} ---@type integer[]
		for index = 0, count - 1 do
			for part = 0, 4 do data[#data + 1] = tonumber(words[index * 5 + part]) end
		end
		value = { data = data, resultId = opened.uri .. ":" .. tostring(opened.version or 0) }
	end
	return value
end

--- The record-backed methods. A method not here is forwarded to the engine.
---@param method table<string, string>
---@return table<string, fun(host: lye.Host, opened: lye.RouterDocument, params: lye.lsp.Params): unknown>
local function stored(method)
	---@type table<string, string>
	local M = method
	local hoverAnswer = positionAnswer("hover")
	local definitionAnswer = positionAnswer("definition")
	local typeAnswer = positionAnswer("typeDefinition")

	---@param fn fun(opened: lye.RouterDocument, params: lye.lsp.Params): unknown
	---@return fun(host: lye.Host, opened: lye.RouterDocument, params: lye.lsp.Params): unknown
	local function withParams(fn)
		return function(_, opened, params) return fn(opened, params) end
	end
	---@param fn fun(opened: lye.RouterDocument): unknown
	---@return fun(host: lye.Host, opened: lye.RouterDocument, params: lye.lsp.Params): unknown
	local function withOpened(fn)
		return function(_, opened) return fn(opened) end
	end

	---@type table<string, fun(host: lye.Host, opened: lye.RouterDocument, params: lye.lsp.Params): unknown>
	local out = {
		[M["hover"]] = withParams(hoverAnswer),
		[M["definition"]] = withParams(definitionAnswer),
		[M["declaration"]] = withParams(definitionAnswer),
		[M["typeDefinition"]] = withParams(typeAnswer),
		[M["implementation"]] = withParams(implementation),
		[M["documentSymbol"]] = withOpened(documentSymbol),
		[M["documentHighlight"]] = withParams(documentHighlight),
		[M["references"]] = references,
		[M["prepareRename"]] = withParams(prepareRename),
		[M["inlayHint"]] = withParams(inlayHint),
		[M["signatureHelp"]] = withParams(signatureHelp),
		[M["foldingRange"]] = withOpened(foldingRange),
		[M["selectionRange"]] = withParams(selectionRange),
		[M["codeLens"]] = withOpened(codeLens),
		[M["diagnostic"]] = withOpened(diagnostic),
		[M["semanticTokens"]] = withOpened(tokens),
		[M["semanticTokensRange"]] = withOpened(tokens),
		[M["semanticTokensDelta"]] = withOpened(tokens),
	}
	return out
end

--- The workspace symbols the manifest's records declare. Nil when there is no index to read.
---@param host lye.Host
---@param params lye.lsp.Params
local function workspaceSymbols(host, params)
	local wanted = (params.query or ""):lower()
	local out = json.array() ---@type lye.lsp.WorkspaceSymbol[]
	local any = false
	query.eachRecord(host, function(uri, _, record)
		any = true
		local value ---@type lye.lsp.DocumentSymbol[]?
		local raw = record:section("symbols")
		if type(raw) == "table" then value = raw end
		for _, symbol in ipairs(value or {}) do
			if wanted == "" or symbol.name:lower():find(wanted, 1, true) then
				out[#out + 1] = {
					name = symbol.name, kind = symbol.kind,
					location = { uri = uri, range = symbol.selectionRange or symbol.range },
				}
			end
		end
	end)
	if not any then return nil end
	return out
end

--- The workspace diagnostics the manifest's records hold. Nil when there is no index to read.
---@param host lye.Host
local function workspaceDiagnostics(host)
	local items = {} ---@type unknown[]
	local any = false
	query.eachRecord(host, function(uri, _, record)
		any = true
		local value ---@type lye.lsp.Diagnostic[]?
		local raw = record:section("diagnostics")
		if type(raw) == "table" then value = raw end
		items[#items + 1] = {
			uri = uri, version = nil, kind = "full", resultId = uri, items = json.array(value or {}),
		}
	end)
	if not any then return nil end
	return { items = items }
end

--- Answer one request: from the record when the file is clean and the answer is stored, from the
--- engine otherwise.
---@param host lye.Host
---@param method table<string, string>
---@param name string
---@param params lye.lsp.Params
---@return unknown
function router.request(host, method, name, params)
	local uri = params.textDocument?.uri
	if type(uri) == "string" then
		local opened = clean(host, uri)
		if opened then
			local handler = stored(method)[name]
			if handler then return handler(host, opened, params) end
		end
		return router.forward(host, name, params)
	end
	if name == method["workspaceSymbol"] then
		local answer = workspaceSymbols(host, params)
		if answer ~= nil then return answer end
	end
	if name == method["workspaceDiagnostic"] then
		local answer = workspaceDiagnostics(host)
		if answer ~= nil then return answer end
	end
	return router.forward(host, name, params)
end

--- Make sure the engine has finished the work the messages before this one described, and that its
--- notifications — the diagnostics of every open document — have been delivered.
---@param host lye.Host
function router.flush(host)
	engine.flush()
end

--- The idle tick: the engine may close its thread, and the answer says when to ask again.
---@param host lye.Host
---@return number? milliseconds until this should run again
function router.idle(host)
	local delay = engine.idle()
	host:checkpoint()
	return delay
end

--- Start the indexer for every workspace root, when one is configured.
---@param host lye.Host
function router.startIndexer(host)
	-- A measurement or a client that only wants live answers can say so; the index is an
	-- optimisation for records, and everything falls back to the engine without one.
	local setting = os.getenv("LYE_INDEX")
	if setting == "off" or setting == "0" then return end
	local indexer = require("lye-lsp.store.indexer")
	local roots = host.server.rootPaths or { host.server.rootPath }
	for _, root in ipairs(roots) do
		if root then indexer.start(host, root) end
	end
end

--- A workspace file changed on disk: the indexer rebuilds its record.
---@param host lye.Host
---@param uri string
function router.saved(host, uri)
	require("lye-lsp.store.indexer").saved(host, uri)
end

return router
