--[[
	Capabilities, handlers and dynamic registration.

	Two entry points, one per state: `registerHost` wires the main thread's protocol and router,
	`registerEngine` wires the full language state's handlers and analysis notifications.
]]

local timing = require("lye-lsp.trace")
local framework = require("lye-framework")
local cache = require("lye-lsp.cache")
local config = require("lye-lsp.config")
local features = require("lye-lsp.features")
local tokensLegend = require("lye-lsp.language.tokens_legend")
local router = require("lye-lsp.language.router")
local autosync = require("lye-lsp.autosync")

local registration = {}

---@type lye.lsp.Methods
local METHOD = framework.METHOD

--- Work-done progress for a background `lde sync`, like the editor's own build progress. The
--- token map is per server: two workspace roots that need syncing have two independent bars.
---@type table<string, { token: string }>
local syncProgress = {}
local syncTokenSeq = 0

---@param path string
---@return string
local function trimSlash(path)
	return (path:gsub("[/\\]+$", ""))
end

--- The last path segment, for the workspace root itself.
---@param path string
---@return string
local function baseName(path)
	return path:match("([^/\\]+)$") or path
end

--- A project name for the user: relative to the workspace folder that contains it, the folder
--- name when it is that folder, and `~/...` when it is outside every folder. Progress and the
--- logs name projects this way rather than with an absolute path.
---@param server lye.framework.Server
---@param root string
---@return string
function registration.syncLabel(server, root)
	root = trimSlash(root)
	local best
	for _, folder in ipairs(server.rootPaths or {}) do
		local base = trimSlash(folder)
		if base ~= "" and (root == base or root:sub(1, #base + 1) == base .. "/") then
			if best == nil or #base > #best then best = base end
		end
	end
	if best ~= nil then
		if root == best then return baseName(root) end
		return root:sub(#best + 2)
	end
	local home = os.getenv("HOME")
	if type(home) ~= "string" or home == "" then home = os.getenv("USERPROFILE") end
	if type(home) == "string" and home ~= "" then
		home = trimSlash(home)
		if root == home then return "~" end
		if root:sub(1, #home + 1) == home .. "/" then return "~" .. root:sub(#home + 1) end
	end
	return root
end

---@param server lye.framework.Server
---@return boolean
local function syncProgressSupported(server)
	local capabilities = server.clientCapabilities
	local window = type(capabilities) == "table" and capabilities.window or nil
	return type(window) == "table" and window.workDoneProgress == true
end

--- Strip the terminal control sequences lde uses for its spinner, then trim the line. The full
--- output is kept for the failure log; only the progress message is cleaned.
---@param line string
---@return string
local function cleanOutputLine(line)
	local clean = line:gsub("\27%[[%d;?]*[%a]", ""):gsub("\r", " ")
	return (clean:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param server lye.framework.Server
---@param root string
local function syncStart(server, root)
	if syncProgress[root] ~= nil or not syncProgressSupported(server) then return end
	syncTokenSeq += 1
	local token = "lye-lde-sync-" .. tostring(syncTokenSeq)
	-- The protocol requires the create request before the first notification for a token the
	-- server chose. A client that has not finished `initialize` gets no progress at all.
	local id = server:request(METHOD.workDoneProgressCreate, { token = token })
	if id == nil then return end
	syncProgress[root] = { token = token }
	server:notify(METHOD.progress, {
		token = token,
		value = { kind = "begin", title = "lde sync", message = registration.syncLabel(server, root), cancellable = false },
	})
end

---@param server lye.framework.Server
---@param root string
---@param line string
local function syncReport(server, root, line)
	local held = syncProgress[root]
	if held == nil then return end
	local clean = cleanOutputLine(line)
	if clean == "" then return end
	---@cast held { token: string }
	server:notify(METHOD.progress, {
		token = held.token,
		value = { kind = "report", message = clean, cancellable = false },
	})
end

---@param text string
---@return string?
local function lastOutputLine(text)
	local last
	for line in text:gmatch("[^\n]+") do
		local clean = cleanOutputLine(line)
		if clean ~= "" then last = clean end
	end
	return last
end

---@param server lye.framework.Server
---@param root string
---@param ok boolean
---@param output string
local function syncFinish(server, root, ok, output)
	local held = syncProgress[root]
	syncProgress[root] = nil
	if held ~= nil then
		server:notify(METHOD.progress, {
			token = held.token,
			value = { kind = "end", message = ok and "done" or "failed" },
		})
	end
	if ok then
		server:log("lde sync: " .. registration.syncLabel(server, root) .. " done", framework.LOG.info)
		return
	end
	local reason = lastOutputLine(output) or "lde sync failed"
	if #reason > 240 then reason = reason:sub(1, 237) .. "..." end
	server:notify(METHOD.showMessage, {
		type = framework.LOG.error,
		message = "lde sync failed: " .. registration.syncLabel(server, root) .. ": " .. reason,
	})
	server:log(output ~= "" and output or ("lde sync failed for " .. root .. ": " .. reason), framework.LOG.error)
end

--- Start a project's background sync and, when the client can show one, its work-done progress.
---@param server lye.framework.Server
---@param path string
local function startAutoSync(server, path)
	local started, root = autosync.observe(path)
	if started and root ~= nil then syncStart(server, root) end
end

---@class lye.lsp.ExtensionFeature
---@field id string
---@field method string
---@field provider string
---@field capability string[]

---@type lye.lsp.ExtensionFeature[]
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
---@return nil
function registration.registerExtensionCapabilities(lye)
	local packages = require("lye-lsp.language.packages")
	local frameworkServer = lye.server
	local capabilities = frameworkServer.capabilities
	local client = frameworkServer.clientCapabilities

	---@param path string[]
	---@return boolean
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
	---@return table<string, unknown>?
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
	frameworkServer:request(METHOD.registerCapability, { registrations = registrations })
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
	local supplied = server.clientCapabilities
	local watched = supplied?.workspace?.didChangeWatchedFiles
	if not (watched and watched.dynamicRegistration) then return end
	server:request(METHOD.registerCapability, {
		registrations = {
			{
				id = "lye-watched-files",
				method = method.workspaceDidChangeWatchedFiles,
				registerOptions = { watchers = {
						{ globPattern = "**/*.lua" },
						{ globPattern = "**/lye.json" },
						{ globPattern = "**/lde.json" },
						{ globPattern = "**/lde.lock" },
					} },
			},
		},
	})
end

--- The main thread's notification wiring: the framework keeps the documents, the engine thread
--- analyses them, and this thread publishes what the record or the engine says.
---@param host lye.Host
---@param method lye.lsp.Methods
local function registerRouterNotifications(host, method)
	local server = host.server

	---@param _ unknown
	---@param params lye.lsp.ChangeParams?
	local function onDidOpen(_, params)
		server:onDidOpen(params or {})
		if params then
			router.notify(host, method.didOpen, params)
			local uri = params.textDocument?.uri
			if type(uri) == "string" then startAutoSync(server, uri:gsub("^file://", "")) end
		end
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

	local didSave = method.didSave
	if didSave then
		server:on(didSave, function(_, params)
			---@type lye.lsp.ChangeParams?
			local held = params
			if not held then return end
			router.notify(host, didSave, held)
			local uri = held.textDocument?.uri
		end)
	end

	server:on(method.workspaceDidChangeConfiguration, function(_, params)
		config.clear()
		features.clear()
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
		if roots[1] ~= nil then server.rootPath = roots[1] end
		router.notify(host, method.workspaceDidChangeWorkspaceFolders, held)
	end)

	server:on(method.workspaceDidChangeWatchedFiles, function(_, params)
		---@type lye.lsp.Params
		local held = params or {}
		router.notify(host, method.workspaceDidChangeWatchedFiles, held)
		local changedConfig = false
		local changedFeatures = false
		local changedManifest = false
		local manifestPath = nil
		local changes = held.changes
		for _, change in ipairs(changes or {}) do
			local uri = change.uri or change.path
			if type(uri) == "string" then
				if uri:match("lye%.json$") then changedConfig = true; changedFeatures = true end
				if uri:match("lde%.json$") or uri:match("lde%.lock$") then
					changedFeatures = true
					changedManifest = true
					manifestPath = uri:gsub("^file://", "")
				end
			end
		end
		if changedConfig then
			config.clear()
			autosync.reset()
		end
		if changedFeatures then features.clear() end
		if changedManifest then
			-- A manifest edited after a settled run is a new question; let the observer decide
			-- whether its target is now stale. No document has to reopen.
			autosync.reset()
			if manifestPath and manifestPath ~= "" then startAutoSync(server, manifestPath) end
		end
	end)
end

--- Wire the main thread: capabilities, the router, and the engine's idle tick.
---@param host lye.Host
---@param handlers table<string, fun(host: lye.Host, params: lye.lsp.Params): unknown>
---@return nil
function registration.registerHost(host, handlers)
	local server = host.server
	local method = framework.METHOD --[[@as lye.lsp.Methods]]

	capabilities(server)
	server:on(METHOD.initialized, function()
		registration.registerExtensionCapabilities(host)
		watchFiles(server, method)
		for _, root in ipairs(server.rootPaths or {}) do startAutoSync(server, root) end
		if server.rootPath and server.rootPath ~= "" then startAutoSync(server, server.rootPath) end
		-- The main thread may answer a jump itself; it owns the same generated cache.
		require("lye-lsp.language.packages").useWorkspaceCache(host)
		if cache.named() or (server.rootPath and server.rootPath ~= "") then
			require("lye-lsp.definitions").ensure(require("lye-defs"))
		end
	end)
	server.connection:setIdleHandler(function()
		local delay = router.idle(host)
		autosync.poll(function(root, ok, output)
			syncFinish(server, root, ok, output)
			if not ok then return end
			config.clear()
			features.clear()
			router.notify(host, METHOD.workspaceDidChangeWatchedFiles, {
				changes = autosync.changes(root),
			})
			local capabilities = server.clientCapabilities
			local workspace = type(capabilities) == "table" and capabilities.workspace or nil
			local diagnostics = type(workspace) == "table" and workspace.diagnostics or nil
			if type(diagnostics) == "table" and diagnostics.refreshSupport == true then
				server.connection:request(METHOD.workspaceDiagnosticRefresh, nil)
			end
		end, function(root, line)
			syncReport(server, root, line)
		end)
		-- The idle loop waits for the first of the next deadline or more input. A sync produces
		-- output on its own schedule, so keep the loop asking while one is in flight.
		if autosync.active() and (type(delay) ~= "number" or delay > 50) then delay = 50 end
		return delay
	end)
	server.connection:setBeforeHandler(function(message)
		host.lastMessageAt = timing.now()
		local name = message.method or ""
		if name == METHOD.initialize then timing.fromStart("initialize") end
		-- Ending: the engine's analyses and the diagnostics they publish are drained before the
		-- reply, because there is no later message to deliver them on.
		if name == METHOD.shutdown or name == METHOD.exit then
			router.flush(host)
		end
		-- A close and an ending are where a session has the least left to keep: the collection is
		-- forced there, as the idle tick an editor that never pauses would not reach.
		if name == METHOD.shutdown or name == METHOD.didClose then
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
---@return nil
function registration.registerEngine(lye, handlers)
	local server = lye.server
	local method = framework.METHOD --[[@as lye.lsp.Methods]]
	local document = require("lye-lsp.language.document")
	local diagnostics = require("lye-lsp.language.diagnostics")
	local workspaceDiagnostics = require("lye-lsp.language.workspace_diagnostics")

	capabilities(server)
	server:on(METHOD.initialized, function()
		registration.registerExtensionCapabilities(lye)
		watchFiles(server, method)
		-- Generated definitions are cache, not source: a session starts by making them the ones
		-- this release ships, before any jump can open a previous release's text.
		require("lye-lsp.language.packages").useWorkspaceCache(lye)
		if cache.named() or (server.rootPath and server.rootPath ~= "") then
			require("lye-lsp.definitions").ensure(require("lye-defs"))
		end
	end)
	server.connection:setIdleHandler(function() return document.onIdle(lye) end)
	-- A change may be followed by more of the same burst, which is worth waiting for; anything else
	-- is reading what the burst described and has to find it done. Semantic tokens are the exception:
	-- they are colour, an editor asks for them again, and the lexical walk answers the text it now
	-- holds without waiting for a type pass. Every other feature is a question about types and waits.
	server.connection:setBeforeHandler(function(message)
		local name = message.method or ""
		-- The previous message is answered and nothing is in flight: the one point every message
		-- passes through, busy or quiet, so memory stays bounded however steady the traffic.
		lye:boundMemory()
		lye.lastMessageAt = timing.now()
		-- The first request an editor sends, after the runtime and the definitions are already
		-- loaded: from here on the session is answering rather than starting.
		if name == METHOD.initialize then timing.fromStart("initialize") end
		if name ~= METHOD.didChange and name ~= METHOD.didOpen
		and name ~= METHOD.semanticTokens
		and name ~= METHOD.semanticTokensRange then
			local ending = name == METHOD.shutdown or name == METHOD.exit
			or name == METHOD.didClose
			document.onIdle(lye, true, ending)
		end
	end)

	---@param _ unknown
	---@param params lye.lsp.ChangeParams?
	local function onDidOpen(_, params)
		lye.server:onDidOpen(params or {})
		-- Lay the open text out now; the engine's check cursor owns its bodies, so the next
		-- request can preempt between them instead of queueing behind the whole file.
		-- An open queued ahead of a request is laid out after it: the request pays only for its
		-- own document, and the thread's idle steps lay the others out in order.
		if not params then return end
		local deferred = lye.deferOpenLayout == true
		document.onDocumentChanged(lye, params, not deferred, true)
		local uri = params.textDocument?.uri
		if uri then workspaceDiagnostics.changed(lye, uri, false) end
		if deferred and uri then
			lye.deferredOpens = lye.deferredOpens or {}
			lye.deferredOpens[#lye.deferredOpens + 1] = uri
		end
	end
	server:on(method.didOpen, onDidOpen)

	---@param _ unknown
	---@param params lye.lsp.ChangeParams?
	local function onDidChange(_, params)
		lye.server:onDidChange(params or {})
		if not params then return end
		document.onDocumentChanged(lye, params)
		workspaceDiagnostics.changed(lye, params.textDocument?.uri, false)
	end
	server:on(method.didChange, onDidChange)

	server:on(method.didClose, function(_, params)
		lye.server:onDidClose(params or {})
		if not params then return end
		document.onDocumentClosed(lye, params)
		-- The file is the workspace's again, as it stands on disk.
		workspaceDiagnostics.changed(lye, params.textDocument?.uri, true)
	end)

	local didSave = method.didSave
	if didSave then
		server:on(didSave, function(_, params)
			if not params then return end
			document.onDocumentSaved(lye, params)
			workspaceDiagnostics.changed(lye, params.textDocument?.uri, true)
		end)
	end

	-- A settings change may have edited `lye.json` or been sent by the editor after one. The
	-- analyses stand; only what is reported changes, so every open document is read again under
	-- the policy now in force.
	server:on(method.workspaceDidChangeConfiguration, function()
		config.clear()
		features.clear()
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
		local changedFeatures = false
		local changedDependencies = false
		local changedPaths = {}
		---@type lye.lsp.Params
		local held = params or {}
		for _, change in ipairs(held.changes or {}) do
			local uri = change.uri or change.path
			if type(uri) == "string" and uri:match("lye%.json$") then changedConfig = true; changedFeatures = true end
			if type(uri) == "string" and uri:match("lde%.json$") then changedFeatures = true; changedDependencies = true end
			if type(uri) == "string" and uri:match("/target/") then changedDependencies = true end
			if type(uri) == "string" then
				workspaceDiagnostics.changed(lye, uri, true)
				-- An unopened file the analysis already read is re-registered from its new text
				-- (or dropped when it is gone), so a memoized answer that walked its closure
				-- recomputes against the file now on disk. One notification is one batch: the
				-- name index is patched once for all of its paths.
				local path = uri:sub(1, 7) == "file://" and uri:sub(8) or uri
				if path:sub(1, 1) == "/" then changedPaths[#changedPaths + 1] = path end
			end
		end
		if #changedPaths > 0 then require("lye-engine").invalidatePaths(changedPaths) end
		lye.workspaceIndex:clear()
		if changedConfig then config.clear() end
		if changedFeatures then features.clear() end
		lye.epoch = lye.epoch + 1
		if changedConfig or changedDependencies then diagnostics.republishOpen(lye) end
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
