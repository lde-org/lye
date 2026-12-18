--[[
	Language-agnostic LSP server: lifecycle, dispatch and document ownership. Feature
	handlers are registered by method name, so a language package supplies behaviour
	and this module supplies the protocol.
]]

local rpc = require("lye-rpc")
local json = require("lye-json")
local DocumentStore = require("lye-framework.document")
local position = require("lye-framework.position")
local Uri = require("lye-resolve.uri")

local server = {}

server.METHOD = {
	initialize = "initialize",
	initialized = "initialized",
	shutdown = "shutdown",
	exit = "exit",
	setTrace = "$/setTrace",
	cancelRequest = "$/cancelRequest",
	didOpen = "textDocument/didOpen",
	didChange = "textDocument/didChange",
	didClose = "textDocument/didClose",
	didSave = "textDocument/didSave",
	publishDiagnostics = "textDocument/publishDiagnostics",
	diagnostic = "textDocument/diagnostic",
	workspaceDiagnostic = "workspace/diagnostic",
	workspaceDiagnosticRefresh = "workspace/diagnostic/refresh",
	semanticTokensRefresh = "workspace/semanticTokens/refresh",
	progress = "$/progress",
	workDoneProgressCreate = "window/workDoneProgress/create",
	showMessage = "window/showMessage",
	logMessage = "window/logMessage",
	hover = "textDocument/hover",
	definition = "textDocument/definition",
	declaration = "textDocument/declaration",
	documentLink = "textDocument/documentLink",
	linkedEditingRange = "textDocument/linkedEditingRange",
	moniker = "textDocument/moniker",
	documentSymbol = "textDocument/documentSymbol",
	semanticTokens = "textDocument/semanticTokens/full",
	semanticTokensDelta = "textDocument/semanticTokens/full/delta",
	semanticTokensRange = "textDocument/semanticTokens/range",
	completion = "textDocument/completion",
	signatureHelp = "textDocument/signatureHelp",
	references = "textDocument/references",
	prepareRename = "textDocument/prepareRename",
	rename = "textDocument/rename",
	documentHighlight = "textDocument/documentHighlight",
	typeDefinition = "textDocument/typeDefinition",
	foldingRange = "textDocument/foldingRange",
	selectionRange = "textDocument/selectionRange",
	inlayHint = "textDocument/inlayHint",
	callHierarchyPrepare = "textDocument/prepareCallHierarchy",
	callHierarchyIncoming = "callHierarchy/incomingCalls",
	callHierarchyOutgoing = "callHierarchy/outgoingCalls",
	workspaceSymbol = "workspace/symbol",
	implementation = "textDocument/implementation",
	codeAction = "textDocument/codeAction",
	codeLens = "textDocument/codeLens",
	documentColor = "textDocument/documentColor",
	formatting = "textDocument/formatting",
	formattingRange = "textDocument/rangeFormatting",
	typeFormatting = "textDocument/onTypeFormatting",
	workspaceDidChangeWatchedFiles = "workspace/didChangeWatchedFiles",
	workspaceDidChangeConfiguration = "workspace/didChangeConfiguration",
	workspaceDidChangeWorkspaceFolders = "workspace/didChangeWorkspaceFolders",
	workspaceWillRenameFiles = "workspace/willRenameFiles",
	workspaceExecuteCommand = "workspace/executeCommand",
	typeHierarchyPrepare = "textDocument/prepareTypeHierarchy",
	typeHierarchySupertypes = "typeHierarchy/supertypes",
	typeHierarchySubtypes = "typeHierarchy/subtypes",
	inlineValue = "textDocument/inlineValue",
	completionResolve = "completionItem/resolve",
	codeActionResolve = "codeAction/resolve",
	inlayHintResolve = "inlayHint/resolve",
	registerCapability = "client/registerCapability",
}

server.ERROR = rpc.ERROR

server.LOG = {
	error = 1,
	warning = 2,
	info = 3,
	log = 4,
}

--- The requests whose answer the user is waiting on. A burst written by one edit is reordered so
--- these run before the token, inlay-hint and diagnostic pulls the same edit made: colour can
--- wait, the hover under the cursor cannot.
local INTERACTIVE = {
	[server.METHOD.hover] = true,
	[server.METHOD.completion] = true,
	[server.METHOD.signatureHelp] = true,
	[server.METHOD.definition] = true,
}

--- The requests whose answer describes the document version the client held when it wrote them.
--- A change written later in the same burst means the answer would describe text the client no
--- longer has, and the protocol names that answer `ContentModified`.
local SNAPSHOT = {
	[server.METHOD.semanticTokens] = true,
	[server.METHOD.semanticTokensDelta] = true,
	[server.METHOD.semanticTokensRange] = true,
	[server.METHOD.inlayHint] = true,
	[server.METHOD.diagnostic] = true,
}

--- The requests that start or end a session. They keep their place in a burst: nothing written
--- after `shutdown` may run before it, and nothing may run before `initialize`.
local BARRIER = {
	[server.METHOD.initialize] = true,
	[server.METHOD.shutdown] = true,
}

---@class lye.framework.TextDocument
---@field uri string
---@field text string?
---@field version integer?

--- What a client says it can do, as far as this server reads it.
---@class lye.framework.ClientCapabilities
---@field general { positionEncodings: string[]? }?
---@field window { workDoneProgress: boolean? }?
---@field workspace { semanticTokens: { refreshSupport: boolean? }?, diagnostics: { refreshSupport: boolean? }?, didChangeWatchedFiles: { dynamicRegistration: boolean? }? }?

--- The parameters a notification or request carries. The protocol gives each method its own
--- shape, and a handler is registered by method name rather than by type, so the bag is read here
--- as the fields this server understands and is otherwise opaque.
---@class lye.framework.HandlerParams
---@field textDocument lye.framework.TextDocument?
---@field contentChanges lye.framework.Change[]?
---@field capabilities lye.framework.ClientCapabilities?
---@field workspaceFolders { uri: string }[]?
---@field rootUri string?
---@field [string] unknown

---@param params lye.framework.HandlerParams
local function negotiateEncoding(params)
	local offered = params.capabilities?.general?.positionEncodings
	if type(offered) ~= "table" or #offered == 0 then return position.UTF16 end

	-- Only take utf-8 when the client ranks it first. A client that offers it second
	-- may still reject an encoding it did not rank first.
	if offered[1] == position.UTF8 then return position.UTF8 end
	for _, kind in ipairs(offered) do
		if kind == position.UTF16 then return position.UTF16 end
	end
	return position.UTF16
end

---@class lye.framework.Server
---@field connection lye.rpc.Connection
---@field documents lye.framework.DocumentStore
---@field capabilities table<string, unknown>
---@field encoding string
---@field isInitialized boolean
---@field isShutdown boolean
---@field rootPath string? the first folder the client opened, as a path
---@field rootPaths string[]? every folder the client opened, in the order it sent them
---@field clientCapabilities lye.framework.ClientCapabilities the `capabilities` the client sent with `initialize`
---@field handlers table<string, fun(self: lye.framework.Server, params: unknown, id: unknown): unknown>
---@field answered table<integer|string|lye.json.null, boolean> the requests a handler answered itself
---@field pending table<integer|string|lye.json.null, boolean> the outbound requests whose responses are still ignored
---@field options { name: string?, version: string? }
local Server = {}
Server.__index = Server

---@param connection lye.rpc.Connection
---@param options { name: string?, version: string? }?
function Server.new(connection, options)
	local caps = { textDocumentSync = { openClose = true, change = 2 } }
	return setmetatable({ connection = connection, documents = DocumentStore.new(), capabilities = caps, encoding = position.UTF16, isInitialized = false, isShutdown = false, handlers = {}, answered = {}, pending = {}, clientCapabilities = {}, options = options or {} }, Server)
end

--- The params a handler is written for are its own: the dispatch passes the message's decoded
--- params (a table, or nil for a notification without any), and each handler narrows what it
--- reads. `P` says exactly that, so a handler that declares `HandlerParams?` is not made to
--- accept every value `unknown` stands for.
---@generic P
---@param self lye.framework.Server
---@param method string
---@param handler fun(self: lye.framework.Server, params: P, id: unknown): unknown
function Server:on(method, handler)
	self.handlers[method] = handler
end

---@param self lye.framework.Server
---@param key string
---@param value unknown
function Server:capability(key, value)
	self.capabilities[key] = value
end

---@param message lye.rpc.Message
local function isRequest(message)
	return message.id ~= nil
end

---@param self lye.framework.Server
---@param id integer|string|lye.json.null|nil
---@param result unknown
function Server:respond(id, result)
	if id ~= nil then self.answered[id] = true end
	self.connection:respond(id, result)
end

---@param self lye.framework.Server
---@param id integer|string|lye.json.null|nil
---@param code integer
---@param message string
function Server:respondError(id, code, message)
	self.connection:respondError(id, code, message)
end

---@param self lye.framework.Server
---@param method string
---@param params unknown
function Server:notify(method, params)
	self.connection:notify(method, params)
end

--- Ask the client something — a capability registration is the only such question today. The id
--- is recorded so the response can be recognised and dropped: nothing waits on it, and a request
--- the client answers with an error is no worse than one it never answers.
---@param self lye.framework.Server
---@param method string
---@param params unknown
---@return integer? id the request's id, or nil when the handshake has not finished
function Server:request(method, params)
	if not self.isInitialized then return nil end
	local id = self.connection:request(method, params)
	self.pending[id] = true
	return id
end

--- A failure on the notification path has no response to carry it, so `window/logMessage`
--- is the only channel that can report it.
---@param message string
---@param kind integer?
---@param self lye.framework.Server
function Server:log(message, kind)
	self:notify(server.METHOD.logMessage, { type = kind or server.LOG.error, message = message })
end

---@param self lye.framework.Server
--- The folder the client opened: `workspaceFolders` when it sends them, and `rootUri` otherwise.
--- Both are URIs, and a workspace symbol search needs a path to walk.
---@param self lye.framework.Server
---@param params lye.framework.HandlerParams
local function rememberRoot(self, params)
	local roots, seen = {}, {}
	---@param uri string?
	local function add(uri)
		if type(uri) ~= "string" then return end
		local path = Uri.rootPath(uri)
		if path == "" or seen[path] then return end
		seen[path] = true
		roots[#roots + 1] = path
	end
	local folders = params.workspaceFolders
	if type(folders) == "table" then
		for _, folder in ipairs(folders) do add(folder.uri) end
	end
	add(params.rootUri)
	self.rootPaths = roots
	self.rootPath = roots[1]
end

--- The folder a document belongs to: the longest open root that contains it, or the first when
--- the document is outside every root. A window may open more than one folder, and a document is
--- resolved against its own.
---@param self lye.framework.Server
---@param uri string?
---@return string?
function Server:rootFor(uri)
	local roots = self.rootPaths or (self.rootPath and { self.rootPath } or {})
	if not uri then return roots[1] end
	local path = Uri.toPath(uri)
	local best
	for _, root in ipairs(roots) do
		if path == root or path:sub(1, #root + 1) == root .. "/" then
			if not best or #root > #best then best = root end
		end
	end
	return best or roots[1]
end

---@param self lye.framework.Server
---@param params lye.framework.HandlerParams
function Server:onInitialize(params)
	self.encoding = negotiateEncoding(params)
	-- Omitting this silently selects the utf-16 default, making every position wrong.
	self.capabilities.positionEncoding = self.encoding
	self.clientCapabilities = params.capabilities or {}
	rememberRoot(self, params)

	local result = { capabilities = self.capabilities }
	if self.options.name then
		result.serverInfo = { name = self.options.name, version = self.options.version }
	end
	return result
end

--- Must answer with an explicit null: returning nothing is indistinguishable from
--- "the handler will answer later", and the client waits forever.
---@param self lye.framework.Server
function Server:onShutdown()
	self.isShutdown = true
	return json.null
end

---@param self lye.framework.Server
---@param params lye.framework.HandlerParams
function Server:onDidOpen(params)
	local item = params.textDocument
	if item and item.text then self.documents:open(item.uri, item.text, item.version) end
end

---@param self lye.framework.Server
---@param params lye.framework.HandlerParams
function Server:onDidChange(params)
	local item = params.textDocument
	if not item then return end
	self.documents:change(item.uri, item.version, params.contentChanges or {}, self.encoding)
end

---@param self lye.framework.Server
---@param params lye.framework.HandlerParams
function Server:onDidClose(params)
	local item = params.textDocument
	if item then self.documents:close(item.uri) end
end

---@param self lye.framework.Server
---@param message lye.rpc.Message
function Server:handle(message)
	local method = message.method
	if not method then
		-- A response to a request this server made. Nothing waits on one, and the id is dropped so
		-- the record does not grow with every registration of a long session.
		if message.id ~= nil then self.pending[message.id] = nil end
		return
	end

	if not self.isInitialized and method ~= server.METHOD.initialize and method ~= server.METHOD.exit then
		if isRequest(message) then
			self:respondError(message.id, rpc.ERROR.serverNotInitialized, method)
		end
		return
	end

	if method == server.METHOD.initialize then
		local result = self:onInitialize(message.params or {})
		self.isInitialized = true
		self:respond(message.id, result)
		return
	end

	if method == server.METHOD.exit then
		rpc.exit(self.isShutdown ? 0 : 1)
		return
	end

	local handler = self.handlers[method]
	if not handler then
		if isRequest(message) then
			self:respondError(message.id, rpc.ERROR.methodNotFound, method)
		end
		return
	end

	if isRequest(message) then
		-- A handler that answers for itself later returns nothing, and the id it answered with is
		-- recorded. Every other request is answered, `null` included: a client waits forever for
		-- a response that never comes, which is what a hover over something with no type did.
		local isOk, result = pcall(handler, self, message.params, message.id)
		if not isOk then
			-- A handler that raises is a bug in this server, not in the document. Say so in the
			-- output channel before answering, or the only trace is an error on the wire.
			self:log(string.format("%s: %s", method, tostring(result)))
			-- The error object is not a result: answer `null` only when the handler had not
			-- answered for itself.
			if not self.answered[message.id] then self:respond(message.id, nil) end
		elseif result ~= nil or not self.answered[message.id] then
			self:respond(message.id, result)
		end
		-- The record is only needed while this request is in flight: leaving it behind would grow
		-- a table entry for every hover and completion of a session.
		if message.id ~= nil then self.answered[message.id] = nil end
	else
		-- A raised notification error is discarded by the transport, since there is no id
		-- to answer with. Log it, or a broken handler fails in complete silence.
		local isOk, err = pcall(handler, self, message.params, nil)
		if not isOk then self:log(tostring(err)) end
	end
end

--- The key a request id is compared by. The JSON form is part of it: a client may use numbers or
--- strings, and a cancel for `1` must not name a request whose id is `"1"`.
---@param id unknown
local function idKey(id)
	local kind = type(id)
	if kind == "number" then return "n" .. id end
	if kind == "string" then return "s" .. id end
	return kind .. tostring(id)
end

--- The version each open document holds at the point a message of the burst was written, and the
--- version it holds after the whole burst. `documents` holds the versions before the burst, so
--- the scan replays the changes in it: a request is about the text the client held when it wrote
--- the request, not about the text the burst ends at.
---@param batch lye.rpc.Message[]
---@param documents lye.framework.DocumentStore
---@return table<lye.rpc.Message, integer?> arrival
---@return table<string, integer?> latest
local function versionsAt(batch, documents)
	---@type table<lye.rpc.Message, integer?>
	local arrival = {}
	---@type table<string, integer?>
	local latest = {}
	---@type table<string, boolean>
	local seen = {}
	---@param uri string
	local function versionOf(uri)
		if not seen[uri] then
			seen[uri] = true
			local document = documents:get(uri)
			latest[uri] = document and document.version
		end
		return latest[uri]
	end
	for _, message in ipairs(batch) do
		local params = message.params
		local textDocument = type(params) == "table" and params.textDocument or nil
		local uri = type(textDocument) == "table" and textDocument.uri or nil
		if type(uri) == "string" then
			local method = message.method
			if method == server.METHOD.didOpen or method == server.METHOD.didChange then
				local document = textDocument --[[@as { version: integer? }]]
				latest[uri], seen[uri] = document.version, true
			elseif method == server.METHOD.didClose then
				latest[uri], seen[uri] = nil, true
			end
			if isRequest(message) then arrival[message] = versionOf(uri) end
		end
	end
	return arrival, latest
end

--- The interactive requests first; requests of the same rank keep the order they were written in.
--- `table.sort` is not stable, so arrival is part of the comparison.
---@param run lye.rpc.Message[]
local function sortByPriority(run)
	if #run < 2 then return end
	local arrival = {}
	for index, message in ipairs(run) do arrival[message] = index end
	table.sort(run, function(left, right)
		local leftRank = INTERACTIVE[left.method] and 0 or 1
		local rightRank = INTERACTIVE[right.method] and 0 or 1
		if leftRank ~= rightRank then return leftRank < rightRank end
		return arrival[left] < arrival[right]
	end)
end

--- Order one burst of messages, and report the requests in it that must not run at all.
---
--- The read loop reads everything the client has already written before it handles the first
--- message, because a request blocks the loop for as long as its answer takes. Here the burst is
--- ordered so the answers the user waits on come first; a request the client cancelled in the
--- same burst, or one whose document changed after it was written, is reported instead of run.
--- Nothing is answered here: the caller writes the errors only after this returned, so a failure
--- in the scan cannot leave an id answered twice.
---@param self lye.framework.Server
---@param batch lye.rpc.Message[]
---@return lye.rpc.Message[] order
---@return lye.rpc.Dropped[] dropped
function Server:schedule(batch)
	local arrival, latest = versionsAt(batch, self.documents)
	local cancelled = {}
	for _, message in ipairs(batch) do
		if message.method == server.METHOD.cancelRequest then
			local params = message.params
			local id = type(params) == "table" and params.id or nil
			if id ~= nil then cancelled[idKey(id)] = true end
		end
	end

	local rejected = {}
	local dropped = {}
	---@param message lye.rpc.Message
	---@param code integer
	---@param text string
	local function drop(message, code, text)
		rejected[#rejected + 1] = { id = message.id, code = code, text = text }
		dropped[message] = true
	end
	for _, message in ipairs(batch) do
		if isRequest(message) then
			if cancelled[idKey(message.id)] then
				drop(message, rpc.ERROR.requestCancelled, "request cancelled")
			else
				local params = message.params
				local textDocument = type(params) == "table" and params.textDocument or nil
				local uri = type(textDocument) == "table" and textDocument.uri or nil
				local written = arrival[message]
				local held = latest[uri]
				if SNAPSHOT[message.method] and written ~= nil and held ~= nil and written < held then
					drop(message, rpc.ERROR.contentModified, "content modified")
				end
			end
		end
	end

	local order = {}
	local index, count = 1, #batch
	while index <= count do
		local message = batch[index]
		if message.method == server.METHOD.cancelRequest then
			-- Answered by the scan above; there is no handler for it and no response either way.
			index += 1
		elseif isRequest(message) then
			local run = {}
			while index <= count do
				local held = batch[index]
				if held.method == server.METHOD.cancelRequest or not isRequest(held) then break end
				-- A request that starts or ends the session keeps its place: nothing after it is
				-- reordered ahead of it, and nothing before it is reordered behind it.
				if #run > 0 and BARRIER[held.method] then break end
				if not dropped[held] then run[#run + 1] = held end
				index += 1
				if BARRIER[held.method] then break end
			end
			sortByPriority(run)
			for _, request in ipairs(run) do order[#order + 1] = request end
		else
			order[#order + 1] = message
			index += 1
		end
	end
	return order, rejected
end

--- Install a handler only when the language package has not registered one. A default is
--- a fallback: overwriting an explicit registration replaces the package's behaviour.
---@param method string
---@param handler fun(self: lye.framework.Server, params: unknown, id: unknown): unknown
---@param self lye.framework.Server
function Server:installDefault(method, handler)
	if self.handlers[method] == nil then self:on(method, handler) end
end

---@param self lye.framework.Server
function Server:installDefaults()
	local M = server.METHOD
	self:installDefault(M.initialized, function() end)
	self:installDefault(M.setTrace, function() end)
	self:installDefault(M.cancelRequest, function() end)
	self:installDefault(M.didOpen, function(_, params) self:onDidOpen(params or {}) end)
	self:installDefault(M.didChange, function(_, params) self:onDidChange(params or {}) end)
	self:installDefault(M.didClose, function(_, params) self:onDidClose(params or {}) end)
	self:installDefault(M.didSave, function() end)
	self:installDefault(M.shutdown, Server.onShutdown)
end

---@param self lye.framework.Server
function Server:run()
	self:installDefaults()
	self.connection:setHandler(function(_, message) self:handle(message) end)
	self.connection:setScheduler(function(batch) return self:schedule(batch) end)
	self.connection:listen()
end

server.Server = Server

return server
