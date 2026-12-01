--[[
	Language-agnostic LSP server: lifecycle, dispatch and document ownership. Feature
	handlers are registered by method name, so a language package supplies behaviour
	and this module supplies the protocol.
]]

local rpc = require("lye-rpc")
local json = require("lye-json")
local DocumentStore = require("lye-framework.document")
local position = require("lye-framework.position")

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

---@class lye.framework.TextDocument
---@field uri string
---@field text string
---@field version integer?

--- What a client says it can do, as far as this server reads it.
---@class lye.framework.ClientCapabilities
---@field general { positionEncodings: string[]? }?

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
---@field answered table<integer|string, boolean> the requests a handler answered itself
---@field pending table<integer|string, boolean> the outbound requests whose responses are still ignored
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
---@param method string
---@return fun(self: lye.framework.Server, params: unknown, id: unknown): unknown?
function Server:handlerFor(method)
	return self.handlers[method]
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
	self.answered[id] = true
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
		local path = uri:gsub("^file://", ""):gsub("[/\\]+$", "")
		if path == "" or seen[path] then return end
		seen[path] = true
		roots[#roots + 1] = path
	end
	local folders = params.workspaceFolders
	if type(folders) == "table" then
		---@cast folders { uri: string }[]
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
	local path = uri:gsub("^file://", "")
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
		self.answered[message.id] = nil
	else
		-- A raised notification error is discarded by the transport, since there is no id
		-- to answer with. Log it, or a broken handler fails in complete silence.
		local isOk, err = pcall(handler, self, message.params, nil)
		if not isOk then self:log(tostring(err)) end
	end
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
	self.connection:listen()
end

server.Server = Server

return server
