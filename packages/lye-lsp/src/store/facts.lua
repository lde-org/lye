--[[
	The record a finished analysis produces.

	The same headless language state an editor runs answers one file at a time: the file is opened,
	analysed, and every question a record holds an answer for is asked of it. The handlers are the
	server's own — `hover.compute`, `definition.compute`, `inlay_hints.compute`,
	`signature_help.compute`, the symbol and folding handlers, the diagnostics items — so a frozen
	answer is the answer the session gives, by construction. Sections whose offsets are byte
	offsets are carried back through the plugin lowering map before they are written.

	A worker state keeps one session for every file it freezes: the definitions, the workspace's
	declarations and the module answers are read once, not once per file. Each file's analysis is
	dropped when its record is written, so a worker's memory is a file's analysis and a session,
	not the whole batch.
]]

local ffi = require("ffi")
local fs = require("fs")
local rapidhash = require("rapidhash")
local serial = require("lye-doc.serial")
local position = require("lye-framework.position")
local rpc = require("lye-rpc")
local framework = require("lye-framework")
local language = require("lye-lsp.language")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")
local hover = require("lye-lsp.language.hover")
local definition = require("lye-lsp.language.definition")
local inlayHints = require("lye-lsp.language.inlay_hints")
local signatureHelp = require("lye-lsp.language.signature_help")
local documentSymbols = require("lye-lsp.language.document_symbols")
local folding = require("lye-lsp.language.folding")
local diagnostics = require("lye-lsp.language.diagnostics")
local tokens = require("lye-lsp.language.tokens")
local occurrences = require("lye-lsp.workspace.occurrences")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local classes = require("lye-doc.class")
local timing = require("lye-lsp.timing")

local facts = {}

--- What a record writer hands the pure feature readers: one file's analysis, the text it read,
--- the document it is about, and the server state that answers what the analysis alone cannot.
---@class lye.ExtractEnv
---@field names lye.analyzer.Result
---@field text string
---@field index lye.framework.LineIndex?
---@field uri string
---@field encoding string?
---@field lye lye.Server?
---@field view lye.View?
---@field lowered boolean?
---@field toPosition fun(offset: integer): integer, integer
---@field toRange fun(start: integer, stop: integer): lye.lsp.Range
---@field moduleFile fun(name: string, from: string?): string?
---@field fieldLocation fun(owner: string, field: string): lye.DefinitionLocation?
---@field typeLocation fun(name: string, from: string?): { location: lye.DefinitionLocation, lines: string }?
---@field typeTarget fun(name: string, from: string?): lye.DefinitionLocation?
---@field targetText fun(target: string): string?
---@field pluginHover fun(offset: integer): unknown
---@field definitionIndex lye.Definitions?


ffi.cdef[[
	typedef struct {
		uint32_t values[6];
	} lye_fact_span;
	typedef struct {
		uint32_t values[2];
	} lye_fact_pair;
]]

--- The file's own text, or the text of a definition a location names.
---@param lye lye.Server
---@param uri string
---@return string? text
local function textAt(lye, uri)
	local document = lye.server.documents:get(uri)
	if document then return document.text end
	local ok, text = pcall(fs.read, uri:gsub("^file://", ""))
	return ok and type(text) == "string" and text or nil
end

--- A session that holds one file's analysis and nothing else between files.
---@class lye.FactsSession
---@field lye lye.Server
---@field root string
---@field encoding string
local Session = {}
Session.__index = Session

--- Build the headless state for a workspace root: a connection that answers nothing, the
--- server's defaults, and the language state attached to it exactly as an editor's session is.
---@param root string
---@return lye.FactsSession
function facts.open(root)
	root = root:gsub("[/\\]+$", "")
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	connection.notify = function() end
	---@param self { nextId: integer }
	connection.request = function(self)
		self.nextId += 1
		return self.nextId
	end
	local server = framework.Server.new(connection, { name = "lye", version = "index" })
	server:installDefaults()
	local lye = language.attachServer(server)
	local rootUri = "file://" .. root
	server:handle({
		jsonrpc = "2.0", id = 1, method = "initialize",
		params = { capabilities = {}, rootUri = rootUri, workspaceFolders = { { uri = rootUri, name = "workspace" } } },
	})
	return setmetatable({ lye = lye, root = root, encoding = server.encoding }, Session)
end

--- Open, analyse and answer about one file. Nil when it cannot be read or parsed.
---@param self lye.FactsSession
---@param path string
---@param text string?
---@return lye.FactsSession
---@return string? uri
---@return lye.analyzer.Result?
---@return lye.View?
function Session:analyze(path, text)
	text = text or fs.read(path)
	if type(text) ~= "string" then return self, nil, nil, nil end
	local uri = "file://" .. path
	local document = self.lye.server.documents:get(uri)
	if document then
		if document.text ~= text then
			self.lye.server.documents:change(uri, (document.version or 0) + 1,
				{ { text = text } }, self.encoding)
		end
	else
		self.lye.server.documents:open(uri, text, 1)
	end
	local tree = views.analyze(self.lye, uri)
	local names = assert(self.lye.names)
	local analysis = names[uri]
	local view = packages.view(self.lye, uri)
	return self, uri, analysis, view, tree
end

--- Drop what the analysis of `uri` held. The declarations it contributed go with it, and a
--- collection gives the arena the rows the next file's analysis wants.
---@param self lye.FactsSession
---@param uri string
function Session:release(uri)
	local lye = self.lye
	local workspaceIndex = assert(lye.workspaceIndex)
	workspaceIndex:invalidate(uri)
	lye.dirty[uri] = nil
	if lye.dirtyAt then lye.dirtyAt[uri] = nil end
	if lye.dirtyEpoch then lye.dirtyEpoch[uri] = nil end
	lye.lastTexts[uri], lye.lastIndexes[uri] = nil, nil
	if lye.views then
		local view = lye.views[uri]
		if view then
			local byIndex = lye.viewByIndex
			if byIndex then
				if byIndex[view.sourceIndex] == view then byIndex[view.sourceIndex] = nil end
				if byIndex[view.index] == view then byIndex[view.index] = nil end
			end
			lye.views[uri] = nil
		end
	end
	if lye.tokens_ then lye.tokens_[uri] = nil end
	if lye.fastTokens_ then lye.fastTokens_[uri] = nil end
	if lye.annotationFingerprints then lye.annotationFingerprints[uri] = nil end
	lye.server.documents:close(uri)
	collectgarbage("collect")
end

--- A span list as the record keeps it: six little-endian words per span, sorted by start.
---@param spans { start: integer, stop: integer, hover: integer, definition: integer, typeDefinition: integer, flags: integer }[]
local function packSpans(spans)
	if #spans == 0 then return "" end
	local values = ffi.new("uint32_t[?]", #spans * 6)
	for index, span in ipairs(spans) do
		local at = (index - 1) * 6
		values[at] = span.start
		values[at + 1] = span.stop
		values[at + 2] = span.hover
		values[at + 3] = span.definition
		values[at + 4] = span.typeDefinition
		values[at + 5] = span.flags
	end
	return ffi.string(values, #spans * 24)
end

--- Ask a handler for its answer, the way the dispatch would: the registered closure takes the
--- framework server and the params.
---@param lye lye.Server
---@param method string
---@param params table<string, unknown>
local function handlerAnswer(lye, method, params)
	local handler = lye.server:handlerFor(method)
	if not handler then return nil end
	local ok, value = pcall(handler, lye.server, params)
	if not ok then return nil end
	return value
end

--- The digest of the interface a file leaves, for the manifest's dependency decision. The
--- serialized module type is exact; an analysis that returns nothing is its own answer.
---@param analysis lye.analyzer.Result
local function interfaceDigest(analysis)
	local ok, bytes = pcall(serial.write, { module = analysis.module or false })
	if not ok or type(bytes) ~= "string" then return "" end
	return rapidhash.hex(bytes)
end

--- The files a file's analysis read: what its `require`s resolve to.
---@param lye lye.Server
---@param uri string
---@param tree lye.Tree
---@return string[]
local function dependenciesOf(lye, uri, tree)
	local deps, seen = {}, {}
	for at = 1, tree:kindCount(AST_KIND.call) do
		local node = tree:kindAt(AST_KIND.call, at)
		if tree:calleeId(node) == AST_STR.require and tree:argCount(node) >= 1 then
			local argument = tree:argAt(node, 1)
			local name = tree:value(argument)
			if type(name) == "string" then
				local path = packages.moduleFile(lye, name, uri)
				if path and not seen[path] then
					seen[path] = true
					deps[#deps + 1] = path
				end
			end
		end
	end
	return deps
end

--- The facts section: every span the file answers a position question about, the strings and
--- locations those spans index, the whole file's inlay hints and call regions, the call-hierarchy
--- edges, the node boundaries and the classes it declares.
---@param lye lye.Server
---@param uri string
---@param analysis lye.analyzer.Result
---@param view lye.View
---@param encoding string
---@return table<string, unknown>
local function factsSection(lye, uri, analysis, view, encoding)
	local tree = analysis.parser
	local text = view.text
	local source = view.source
	local sourceIndex = view.sourceIndex
	local lowered = view.map and not view.map:isEmpty()
	---@param start integer
	---@param stop integer
	local function original(start, stop)
		if lowered then return view.map:toOriginalRange(start, stop) end
		return start, stop
	end
	---@param offset integer
	local function toPosition(offset)
		local moved = original(offset, offset)
		return position.toPosition(source, sourceIndex, moved, encoding)
	end

	local declarations = assert(lye.declarations)
	---@type lye.ExtractEnv
	local env = {
		names = analysis, text = text, index = view.index, uri = uri, encoding = encoding,
		lye = lye, view = view, lowered = lowered,
		toPosition = toPosition,
		toRange = function(start, stop)
			local from, to = original(start, stop)
			return positions.plainRange(source, sourceIndex, from, to, encoding)
		end,
		moduleFile = function(name, from) return packages.moduleFile(lye, name, from or uri) end,
		fieldLocation = function(owner, field)
			return declarations:fieldLocation(owner, field, uri)
		end,
		typeLocation = function(name, from) return declarations:typeLocation(name, from or uri) end,
		typeTarget = function(name, from) return declarations:targetOfType(name, from or uri) end,
		targetText = function(target) return textAt(lye, target) end,
	}

	local strings, stringIds = {}, {}
	local locations, locationIds = {}, {}
	---@param value string?
	local function stringId(value)
		if not value then return 0 end
		local held = stringIds[value]
		if held then return held end
		strings[#strings + 1] = value
		stringIds[value] = #strings
		return #strings
	end
	local function hoverValue(answer)
		if type(answer) ~= "table" then return nil end
		local contents = answer.contents
		if type(contents) == "table" then
			local value = contents.value
			return type(value) == "string" and value or nil
		end
		return type(contents) == "string" and contents or nil
	end

	--- The LSP position a lowered offset names, in the reader's text.
	---@param loweredOffset integer
	---@return table<string, unknown>
	local function paramsAt(loweredOffset)
		local moved = original(loweredOffset, loweredOffset)
		local line, character = position.toPosition(source, sourceIndex, moved, encoding)
		return { textDocument = { uri = uri }, position = { line = line, character = character } }
	end
	---@param range lye.lsp.Range
	---@return integer
	---@return integer
	local function offsetsOfRange(range)
		local from = position.toOffset(source, sourceIndex, range.start.line, range.start.character, encoding)
		local last = position.toOffset(source, sourceIndex, range["end"].line, range["end"].character, encoding)
		return from or 0, math.max((last or from or 0) - 1, from or 0)
	end
	--- The location a handler answered with, kept as the protocol carries it.
	---@param answer unknown
	local function locationAnswerId(answer)
		if type(answer) ~= "table" then return 0 end
		local target = answer --[[@as lye.lsp.Location ]]
		if type(target.range) ~= "table" or type(target.uri) ~= "string" then return 0 end
		local range = target.range
		local key = target.uri .. "\0" .. range.start.line .. ":" .. range.start.character
			.. "-" .. range["end"].line .. ":" .. range["end"].character
		local held = locationIds[key]
		if held then return held end
		locations[#locations + 1] = { uri = target.uri, range = range }
		locationIds[key] = #locations
		return #locations
	end

	local spans = {} ---@type { start: integer, stop: integer, hover: integer, definition: integer, typeDefinition: integer, flags: integer }[]
	local hoverRanges = {} ---@type table<integer, { integer, integer }>
	local seen = {} ---@type table<integer, boolean>
	---@param start integer
	---@param stop integer
	---@param flags integer
	local function addSpan(start, stop, flags)
		local from, to = original(start, stop)
		local params = paramsAt(start)
		local hovered = hover.onHover(lye, params)
		local hoverFrom, hoverTo
		if type(hovered) == "table" and type(hovered.range) == "table" then
			hoverFrom, hoverTo = offsetsOfRange(hovered.range)
		end
		-- One span per byte. The live answer changes from byte to byte (an annotation's tag, a
		-- name, the punctuation after it may each name a different declaration), so the record
		-- keeps the answer the analysis gives at that byte and the range that answer reported.
		if hoverFrom then hoverRanges[from] = { hoverFrom, hoverTo } end
		if seen[from] then return end
		seen[from] = true
		local hoverId = stringId(hoverValue(hovered))
		local definitionId = locationAnswerId(definition.onDefinition(lye, params))
		local typeId = locationAnswerId(definition.onTypeDefinition(lye, params))
		if hoverId == 0 and definitionId == 0 and typeId == 0 then return end
		spans[#spans + 1] = {
			start = from, stop = to, hover = hoverId,
			definition = definitionId, typeDefinition = typeId, flags = flags,
		}
	end

	-- Every byte of the analysis text, in order. The live readers answer at positions that are
	-- not name tokens at all (a call's punctuation still reaches its callee), so a span per
	-- identifier would not be the same answer the editor gets from a dirty buffer.
	local annotations = analysis.doc and analysis.doc.annotations or {}
	---@param offset integer
	---@return boolean
	local function isAnnotationByte(offset)
		for _, annotation in ipairs(annotations) do
			if offset >= annotation.start and offset <= annotation.stop then return true end
		end
		return false
	end
	local started = timing.now()
	local budget = tonumber(os.getenv("LYE_INDEX_FACTS_MS") or "") or 5000
	for offset = 0, #text - 1 do
		if offset % 64 == 0 and timing.now() - started > budget then break end
		addSpan(offset, offset, isAnnotationByte(offset) and 2 or 0)
	end

	table.sort(spans, function(left, right) return left.start < right.start end)

	-- The signature reader walks AST nodes on the value it is handed; the analysis reaches them
	-- through its tree, so it is read through a view that answers both.
	local signatureNames = setmetatable({ parser = tree }, {
		__index = function(_, key)
			local held = analysis[key]
			if held ~= nil then return held end
			return tree[key]
		end,
	}) --[[@as lye.analyzer.Result]]
	local signatures = {}
	---@type lye.ExtractEnv
	local signatureEnv = { names = signatureNames, text = text, index = view.index, uri = uri,
		encoding = encoding, lye = lye, view = view }
	for _, entry in ipairs(signatureHelp.compute(signatureEnv) or {}) do
		local from, to = original(entry.start, entry.stop)
		signatures[#signatures + 1] = { start = from, stop = to, help = entry.help }
	end

	local classList = {}
	local namespace = analysis.doc and classes.read(analysis.doc) or nil
	for _, annotation in ipairs(analysis.doc and analysis.doc.annotations or {}) do
		if (annotation.tag == "class" or annotation.tag == "alias") and annotation.name then
			local from, to = original(annotation.start, annotation.stop)
			local nameFrom, nameTo = annotation.nameStart and original(annotation.nameStart, annotation.nameStop or annotation.nameStart) or from, to
			local held = namespace and namespace.classes and namespace.classes[annotation.name] or nil
			classList[#classList + 1] = {
				name = annotation.name,
				parent = type(held) == "table" and held.parent or nil,
				start = from, stop = to, nameStart = nameFrom, nameStop = nameTo,
			}
		end
	end

	local lenses = {}
	local computeLenses = require("lye-lsp.language.editing").computeLenses
	if type(computeLenses) == "function" then
		local ok, value = pcall(computeLenses, env)
		if ok and type(value) == "table" then lenses = value end
	else
		local value = handlerAnswer(lye, "textDocument/codeLens", { textDocument = { uri = uri } })
		if type(value) == "table" then lenses = value end
	end

	local calls = {}
	local callHierarchy = require("lye-lsp.language.call_hierarchy")
	if type(callHierarchy.compute) == "function" then
		local ok, value = pcall(callHierarchy.compute, env)
		if ok and type(value) == "table" then calls = value end
	end

	local nodeCount = tree:nodeCount()
	local nodes = ""
	if nodeCount > 0 then
		local words = ffi.new("uint32_t[?]", nodeCount * 2)
		for id = 1, nodeCount do
			local start, stop = original(tree:start(id), tree:stop(id))
			local at = (id - 1) * 2
			words[at], words[at + 1] = math.floor(start), math.floor(stop)
		end
		nodes = ffi.string(words, nodeCount * 8)
	end

	return {
		spans = packSpans(spans),
		strings = strings,
		locations = locations,
		inlay = inlayHints.onInlayHint(lye, { textDocument = { uri = uri } }) or {},
		signatures = signatures,
		lenses = lenses,
		calls = calls,
		nodes = nodes,
		classes = classList,
		hoverRanges = hoverRanges,
	}
end

--- Every section a record holds for one analysed file. The file must be open in `env.lye` and
--- its analysis in `env.names`; the session's own `analyze` is what puts them there.
---@param env lye.ExtractEnv
---@return table<string, unknown>
function facts.build(env)
	local lye = assert(env.lye, "a record writer needs the state the analysis ran in")
	local uri = assert(env.uri, "a record writer needs the document's uri")
	local names = lye.names
	local analysis = env.names or (names and names[uri])
	assert(analysis, "a record writer needs an analysis: " .. uri)
	local view = env.view or packages.view(lye, uri)
	assert(view, "a record writer needs the document's view: " .. uri)
	local tree = analysis.parser
	local encoding = env.encoding or lye.server.encoding
	local sections = {}
	sections.diagnostics = diagnostics.diagnosticItems(lye, uri, tree) or {}
	sections.tokens = tokens.encode(lye, uri, tree, view)
	sections.occurrences = select(1, occurrences.encode(tree.tokens,
		analysis.doc and analysis.doc.annotations or {}))

	sections.symbols = documentSymbols.onDocumentSymbol(lye, { textDocument = { uri = uri } }) or {}
	sections.folding = folding.onFoldingRange(lye, { textDocument = { uri = uri } }) or {}
	sections.facts = factsSection(lye, uri, analysis, view, encoding)
	return sections
end

--- The session to use: the one a worker already has, or a new state for this root.
---@param root string
---@param session lye.FactsSession?
local function languageSession(root, session)
	if session then return session end
	return facts.open(root)
end

--- Freeze one file of a workspace into `root`'s store: open it, answer every question, write the
--- record. Answers its manifest entry, or nil when the file could not be analysed.
---@param root string
---@param path string
---@param session lye.FactsSession?
---@param text string?
---@return { key: string, hash: string, interface: string, deps: string[] }?
---@return string? err
function facts.writeFile(root, path, session, text)
	local ok, held = pcall(languageSession, root, session)
	if not ok then return nil, tostring(held) end
	local analyzed, realUri, analysis, view = held:analyze(path, text)
	if not analysis or not realUri or not view then
		if realUri then analyzed:release(realUri) end
		return nil, "not analysable: " .. path
	end
	local isOk, sections = pcall(facts.build, {
		lye = held.lye, uri = realUri, names = analysis, view = view,
		text = view.text, index = view.index, encoding = held.encoding,
	})
	local entries
	if isOk and type(sections) == "table" then
		-- The manifest's dependency answer is about the analysis, not a section a query reads.
		sections.interface = interfaceDigest(analysis)
		sections.deps = dependenciesOf(held.lye, realUri, analysis.parser)
		local files = require("lye-lsp.store.files")
		entries = files.writeRecord(root, path, view.source, sections)
	end
	analyzed:release(realUri)
	if not entries then return nil, isOk and ("could not write the record: " .. path) or tostring(sections) end
	return entries
end

return facts
