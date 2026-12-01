--[[
	Capabilities, handlers and dynamic registration.

	Two entry points, one per state: `registerHost` wires the main thread's protocol and router,
	`registerEngine` wires the full language state's handlers and analysis notifications.
]]

local timing = require("lye-lsp.timing")
local framework = require("lye-framework")
local config = require("lye-lsp.config")
local tokensLegend = require("lye-lsp.language.tokens_legend")
local router = require("lye-lsp.language.router")

local registration = {}

local EXTENSION_FEATURES = {
	{ id = "hover", method = "textDocument/hover", provider = "hoverProvider",
		capability = { "textDocument", "hover" } },
	{ id = "definition", method = "textDocument/definition", provider = "definitionProvider",
		capability = { "textDocument", "definition" } },
	{ id = "type-definition", method = "textDocument/typeDefinition", provider = "typeDefinitionProvider",
		capability = { "textDocument", "typeDefinition" } },
	{ id = "implementation", method = "textDocument/implementation", provider = "implementationProvider",
		capability = { "textDocument", "implementation" } },
	{ id = "references", method = "textDocument/references", provider = "referencesProvider",
		capability = { "textDocument", "references" } },
	{ id = "document-highlight", method = "textDocument/documentHighlight",
		provider = "documentHighlightProvider", capability = { "textDocument", "documentHighlight" } },
	{ id = "document-symbol", method = "textDocument/documentSymbol", provider = "documentSymbolProvider",
		capability = { "textDocument", "documentSymbol" } },
	{ id = "rename", method = "textDocument/rename", provider = "renameProvider",
		capability = { "textDocument", "rename" } },
	{ id = "folding-range", method = "textDocument/foldingRange", provider = "foldingRangeProvider",
		capability = { "textDocument", "foldingRange" } },
	{ id = "selection-range", method = "textDocument/selectionRange", provider = "selectionRangeProvider",
		capability = { "textDocument", "selectionRange" } },
	{ id = "inlay-hint", method = "textDocument/inlayHint", provider = "inlayHintProvider",
		capability = { "textDocument", "inlayHint" } },
	{ id = "call-hierarchy", method = "textDocument/prepareCallHierarchy", provider = "callHierarchyProvider",
		capability = { "textDocument", "callHierarchy" } },
	{ id = "code-action", method = "textDocument/codeAction", provider = "codeActionProvider",
		capability = { "textDocument", "codeAction" } },
	{ id = "code-lens", method = "textDocument/codeLens", provider = "codeLensProvider",
		capability = { "textDocument", "codeLens" } },
	{ id = "color", method = "textDocument/documentColor", provider = "colorProvider",
		capability = { "textDocument", "colorProvider" } },
	{ id = "formatting", method = "textDocument/formatting", provider = "documentFormattingProvider",
		capability = { "textDocument", "formatting" } },
	{ id = "range-formatting", method = "textDocument/rangeFormatting",
		provider = "documentRangeFormattingProvider", capability = { "textDocument", "rangeFormatting" } },
	{ id = "type-formatting", method = "textDocument/onTypeFormatting",
		provider = "documentOnTypeFormattingProvider", capability = { "textDocument", "onTypeFormatting" } },
	{ id = "completion", method = "textDocument/completion", provider = "completionProvider",
		capability = { "textDocument", "completion" } },
	{ id = "signature-help", method = "textDocument/signatureHelp", provider = "signatureHelpProvider",
		capability = { "textDocument", "signatureHelp" } },
	{ id = "semantic-tokens", method = "textDocument/semanticTokens",
		provider = "semanticTokensProvider", capability = { "textDocument", "semanticTokens" } },
	-- Diagnostics are pushed for every document the sync registration opens. Pulling them too
	-- makes an editor show the same finding from both paths; the extensions get the sync stream.
}

--- Register the plugin extensions with a client that supports dynamic registration. A static
--- `documentSelector` is chosen before the server starts and cannot know which plugins a workspace
--- will load; this is the protocol-level way to add the files those plugins claim.
---@param lye lye.Host|lye.Server
function registration.registerExtensionCapabilities(lye)
	local packages = require("lye-lsp.language.packages")
	local frameworkServer = lye.server
	local capabilities = frameworkServer.capabilities
	local client = frameworkServer.clientCapabilities

	---@param path string[]
	local function supports(path)
		local held = client
		for _, key in ipairs(path) do
			if type(held) ~= "table" then return false end
			held = held[key]
		end
		return held == true or (type(held) == "table" and held.dynamicRegistration == true)
	end

	-- Work out whether the client can use any of this before walking the workspace and loading
	-- plugin code: a client with no dynamic registration gets the static selector only.
	local wanted = supports({ "textDocument", "synchronization", "dynamicRegistration" })
	for _, feature in ipairs(EXTENSION_FEATURES) do
		if not wanted and supports(feature.capability) then wanted = true end
	end
	if not wanted then return end

	local selectors = packages.extensionSelectors(lye)
	if not selectors then return end

	--- The static capability's options, with the extension selector swapped in. A boolean capability
	--- has no options of its own and becomes the selector alone.
	---@param provider string
	local function providerOptions(provider)
		local held = capabilities[provider]
		if held == nil or held == false then return nil end
		local options = {} ---@type table<string, unknown>
		if type(held) == "table" then
			for key, value in pairs(held) do
				---@cast key string
				options[key] = value
			end
		end
		options.documentSelector = selectors
		return options
	end

	local registrations = {}
	---@param id string
	---@param method string
	---@param options table<string, unknown>
	local function addRegistration(id, method, options)
		registrations[#registrations + 1] = {
			id = "lye-extension-" .. id, method = method, registerOptions = options,
		}
	end

	if supports({ "textDocument", "synchronization", "dynamicRegistration" }) then
		local sync = capabilities.textDocumentSync
		local change = type(sync) == "table" and sync.change or 2
		addRegistration("open", "textDocument/didOpen", { documentSelector = selectors })
		addRegistration("change", "textDocument/didChange", { documentSelector = selectors, syncKind = change })
		addRegistration("close", "textDocument/didClose", { documentSelector = selectors })
	end
	for _, feature in ipairs(EXTENSION_FEATURES) do
		if supports(feature.capability) then
			local options = providerOptions(feature.provider)
			if options then addRegistration(feature.id, feature.method, options) end
		end
	end

	if #registrations == 0 then return end
	frameworkServer:request(framework.METHOD.registerCapability, { registrations = registrations })
end

---@param server lye.framework.Server
local function capabilities(server)
	server:capability("hoverProvider", true)
	server:capability("declarationProvider", true)
	server:capability("definitionProvider", true)
	server:capability("typeDefinitionProvider", true)
	server:capability("documentSymbolProvider", true)
	server:capability("documentHighlightProvider", true)
	server:capability("documentLinkProvider", { resolveProvider = false })
	server:capability("linkedEditingRangeProvider", true)
	server:capability("monikerProvider", true)
	server:capability("referencesProvider", true)
	server:capability("renameProvider", { prepareProvider = true })
	server:capability("foldingRangeProvider", true)
	server:capability("selectionRangeProvider", true)
	server:capability("inlayHintProvider", { resolveProvider = true })
	server:capability("inlineValueProvider", true)
	server:capability("callHierarchyProvider", true)
	server:capability("typeHierarchyProvider", true)
	server:capability("workspaceSymbolProvider", true)
	server:capability("implementationProvider", true)
	server:capability("codeActionProvider", {
		codeActionKinds = { "", "quickfix" }, resolveProvider = true,
	})
	server:capability("executeCommandProvider", { commands = { "lye.showReferences" } })
	server:capability("codeLensProvider", { resolveProvider = false })
	server:capability("colorProvider", true)
	server:capability("documentFormattingProvider", true)
	server:capability("documentRangeFormattingProvider", true)
	server:capability("documentOnTypeFormattingProvider", { firstTriggerCharacter = "\n" })
	server:capability("diagnosticProvider", {
		identifier = "lye", interFileDependencies = true, workspaceDiagnostics = true,
	})
	server:capability("workspace", {
		fileOperations = {
			willRename = {
				filters = { { pattern = { glob = "**/*.lua" } } },
			},
		},
	})
	server:capability("semanticTokensProvider", {
		legend = tokensLegend.TOKEN_LEGEND, full = { delta = true }, range = true,
	})
	server:capability("completionProvider", {
		triggerCharacters = { ".", ":", "[", '"', "'" }, resolveProvider = true,
	})
	server:capability("signatureHelpProvider", { triggerCharacters = { "(", "," } })
end

--- Ask for file watching when the handshake ends, which is the first moment a client accepts a
--- request. One that does not support dynamic registration gets no registration and no request.
---@param server lye.framework.Server
---@param method table<string, string>
local function watchFiles(server, method)
	local watched = server.clientCapabilities?.workspace?.didChangeWatchedFiles
	if not (watched and watched.dynamicRegistration) then return end
	server:request(framework.METHOD.registerCapability, {
		registrations = {
			{
				id = "lye-watched-files",
				method = method.workspaceDidChangeWatchedFiles,
				registerOptions = { watchers = {
						{ globPattern = "**/*.lua" },
						{ globPattern = "**/lye.json" },
					} },
			},
		},
	})
end

--- The main thread's notification wiring: the framework keeps the documents, the engine thread
--- analyses them, and this thread publishes what the record or the engine says.
---@param host lye.Host
---@param method table<string, string>
local function registerRouterNotifications(host, method)
	local server = host.server

	---@param _ unknown
	---@param params lye.lsp.ChangeParams?
	local function onDidOpen(_, params)
		server:onDidOpen(params or {})
		if params then router.notify(host, method.didOpen, params) end
	end
	server:on(method.didOpen, onDidOpen)

	---@param _ unknown
	---@param params lye.lsp.ChangeParams?
	local function onDidChange(_, params)
		server:onDidChange(params or {})
		if params then router.notify(host, method.didChange, params) end
	end
	server:on(method.didChange, onDidChange)

	server:on(method.didClose, function(_, params)
		server:onDidClose(params or {})
		if params then router.notify(host, method.didClose, params) end
	end)

	if method.didSave then
		server:on(method.didSave, function(_, params)
			---@type lye.lsp.ChangeParams?
			local held = params
			if not held then return end
			router.notify(host, method.didSave, held)
			local uri = held.textDocument?.uri
			if uri then router.saved(host, uri) end
		end)
	end

	server:on(method.workspaceDidChangeConfiguration, function(_, params)
		config.clear()
		---@type lye.lsp.Params
		local held = params or {}
		router.notify(host, method.workspaceDidChangeConfiguration, held)
	end)
	server:on(method.workspaceDidChangeWorkspaceFolders, function(_, params)
		---@type lye.lsp.Params
		local held = params or {}
		local event = held.event or {}
		local removed = {}
		---@type { uri: string }[]
		for _, folder in ipairs(event.removed or {}) do
			local uri = folder.uri
			if type(uri) == "string" then removed[uri:gsub("^file://", ""):gsub("[/\\]+$", "")] = true end
		end
		local roots = {} ---@type string[]
		for _, root in ipairs(server.rootPaths or {}) do
			if not removed[root] then roots[#roots + 1] = root end
		end
		---@type { uri: string }[]
		for _, folder in ipairs(event.added or {}) do
			local uri = folder.uri
			if type(uri) == "string" then
				local path = uri:gsub("^file://", ""):gsub("[/\\]+$", "")
				if path ~= "" then roots[#roots + 1] = path end
			end
		end
		server.rootPaths = roots
		server.rootPath = roots[1]
		router.notify(host, method.workspaceDidChangeWorkspaceFolders, held)
		router.startIndexer(host)
	end)

	server:on(method.workspaceDidChangeWatchedFiles, function(_, params)
		---@type lye.lsp.Params
		local held = params or {}
		router.notify(host, method.workspaceDidChangeWatchedFiles, held)
		local changedConfig = false
		local changes = held.changes
		for _, change in ipairs(changes or {}) do
			local uri = change.uri or change.path
			if type(uri) == "string" then
				if uri:match("lye%.json$") then changedConfig = true end
				if uri:match("%.lua$") then router.saved(host, uri) end
			end
		end
		if changedConfig then config.clear() end
	end)
end

--- Wire the main thread: capabilities, the router, and the engine's idle tick.
---@param host lye.Host
---@param handlers table<string, fun(host: lye.Host, params: lye.lsp.Params): unknown>
function registration.registerHost(host, handlers)
	local server = host.server
	local method = framework.METHOD

	capabilities(server)
	server:on(framework.METHOD.initialized, function()
		registration.registerExtensionCapabilities(host)
		router.startIndexer(host)
		watchFiles(server, method)
	end)
	server.connection:setIdleHandler(function() return router.idle(host) end)
	server.connection:setBeforeHandler(function(message)
		host.lastMessageAt = timing.now()
		---@cast message { method: string }
		local name = message.method
		if name == framework.METHOD.initialize then timing.fromStart("initialize") end
		-- Ending: the engine's analyses and the diagnostics they publish are drained before the
		-- reply, because there is no later message to deliver them on.
		if name == framework.METHOD.shutdown or name == framework.METHOD.exit then
			router.flush(host)
		end
		-- A close and an ending are where a session has the least left to keep: the collection is
		-- forced there, as the idle tick an editor that never pauses would not reach.
		if name == framework.METHOD.shutdown or name == framework.METHOD.didClose then
			host:checkpoint(true)
		end
	end)

	registerRouterNotifications(host, method)

	for name, handler in pairs(handlers) do
		server:on(name, function(_, params)
			---@type lye.lsp.Params
			local held = params or {}
			return handler(host, held)
		end)
	end
end

--- Wire the full language state: capabilities, the live handlers, and the analysis passes that
--- keep an engine session's documents and diagnostics current.
---@param lye lye.Server
---@param handlers table<string, fun(server: lye.Server, params: lye.lsp.Params): unknown>
function registration.registerEngine(lye, handlers)
	local server = lye.server
	local method = framework.METHOD
	local document = require("lye-lsp.language.document")
	local diagnostics = require("lye-lsp.language.diagnostics")

	capabilities(server)
	server:on(framework.METHOD.initialized, function()
		registration.registerExtensionCapabilities(lye)
		watchFiles(server, method)
	end)
	server.connection:setIdleHandler(function() return document.onIdle(lye) end)
	-- A change may be followed by more of the same burst, which is worth waiting for; anything else
	-- is reading what the burst described and has to find it done. Semantic tokens are the exception:
	-- they are colour, an editor asks for them again, and the lexical walk answers the text it now
	-- holds without waiting for a type pass. Every other feature is a question about types and waits.
	server.connection:setBeforeHandler(function(message)
		---@cast message { method: string }
		-- The previous message is answered and nothing is in flight: the one point every message
		-- passes through, busy or quiet, so memory stays bounded however steady the traffic.
		lye:boundMemory()
		lye.lastMessageAt = timing.now()
		local name = message.method
		-- The first request an editor sends, after the runtime and the definitions are already
		-- loaded: from here on the session is answering rather than starting.
		if name == framework.METHOD.initialize then timing.fromStart("initialize") end
		if name ~= framework.METHOD.didChange and name ~= framework.METHOD.didOpen
		and name ~= framework.METHOD.semanticTokens
		and name ~= framework.METHOD.semanticTokensRange then
			local ending = name == framework.METHOD.shutdown or name == framework.METHOD.exit
			or name == framework.METHOD.didClose
			document.onIdle(lye, true, ending)
		end
	end)

	---@param _ unknown
	---@param params lye.lsp.ChangeParams?
	local function onDidOpen(_, params)
		lye.server:onDidOpen(params or {})
		if params then document.onDocumentChanged(lye, params, true) end
	end
	server:on(method.didOpen, onDidOpen)

	---@param _ unknown
	---@param params lye.lsp.ChangeParams?
	local function onDidChange(_, params)
		lye.server:onDidChange(params or {})
		if params then document.onDocumentChanged(lye, params) end
	end
	server:on(method.didChange, onDidChange)

	server:on(method.didClose, function(_, params)
		lye.server:onDidClose(params or {})
		if params then document.onDocumentClosed(lye, params) end
	end)

	if method.didSave then
		server:on(method.didSave, function(_, params)
			if params then document.onDocumentSaved(lye, params) end
		end)
	end

	-- A settings change may have edited `lye.json` or been sent by the editor after one. The
	-- analyses stand; only what is reported changes, so every open document is read again under
	-- the policy now in force.
	server:on(method.workspaceDidChangeConfiguration, function()
		config.clear()
		diagnostics.republishOpen(lye)
	end)
	server:on(method.workspaceDidChangeWorkspaceFolders, function(_, params)
		---@type lye.lsp.Params
		local held = params or {}
		diagnostics.workspaceFoldersChanged(lye, held)
	end)

	server:on(method.workspaceDidChangeWatchedFiles, function(_, params)
		-- A symbol list is of files as they were, and the event has already moved one of them.
		lye.workspace = nil
		local changedConfig = false
		---@type lye.lsp.Params
		local held = params or {}
		for _, change in ipairs(held.changes or {}) do
			local uri = change.uri or change.path
			if type(uri) == "string" and uri:match("lye%.json$") then changedConfig = true end
		end
		lye.workspaceIndex:clear()
		if changedConfig then config.clear() end
		if lye.declarations:watchedFiles(held) then
			if changedConfig then diagnostics.republishOpen(lye) end
			return
		end
		lye.epoch = lye.epoch + 1
		lye.known = nil
		lye.packageNames = nil
		lye.declarations:invalidate()
		lye.modules:clear()
		if changedConfig then diagnostics.republishOpen(lye) end
	end)

	for name, handler in pairs(handlers) do
		server:on(name, function(_, params)
			---@type lye.lsp.Params
			local held = params or {}
			return handler(lye, held)
		end)
	end
end

return registration
