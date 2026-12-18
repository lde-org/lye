--[[
	The lye language server: construction and the protocol's dispatch table.

	Two modes, one entry point. `thin` is the main thread: it routes every request to the frozen
	store or the engine thread and holds no analysis. The full state is what the engine thread and
	the indexer run — today's handlers over a live analysis — and is unchanged.
]]

-- First, so the mark it writes for `initialize` covers everything this server loaded.
require("lye-lsp.trace")
local rpc = require("lye-rpc")
local framework = require("lye-framework")
local engine = require("lye-lsp.engine")
local engineState = require("lye-lsp.language.state")
local Lye = require("lye-lsp.language.context")
local registration = require("lye-lsp.language.registration")
local router = require("lye-lsp.language.router")
local session = require("lye-lsp.language.session")

-- The host router and the engine worker read these hooks instead of requiring each other.
engineState.setEngine(engine)

--- The request methods the router registers. A method whose answer is not stored is forwarded to
--- the engine; having one entry per method means the protocol never falls through to "unknown".
---@type string[]
local ROUTED = {
	"documentSymbol", "diagnostic", "workspaceDiagnostic", "hover", "declaration", "definition",
	"typeDefinition", "documentLink", "linkedEditingRange", "moniker", "typeHierarchyPrepare",
	"typeHierarchySupertypes", "typeHierarchySubtypes", "inlineValue", "completionResolve",
	"codeActionResolve", "inlayHintResolve", "semanticTokens", "semanticTokensRange",
	"semanticTokensDelta", "workspaceExecuteCommand", "completion", "signatureHelp", "references",
	"documentHighlight", "prepareRename", "rename", "workspaceWillRenameFiles", "foldingRange",
	"selectionRange", "inlayHint", "callHierarchyPrepare", "callHierarchyIncoming",
	"callHierarchyOutgoing", "workspaceSymbol", "implementation", "codeAction", "codeLens",
	"documentColor", "formatting", "formattingRange",
}

--- The main thread's table: every request goes through routing, which answers from a record or
--- forwards to the engine.
---@param method lye.lsp.Methods
---@return table<string, fun(host: lye.Host, params: lye.lsp.Params): unknown>
local function routed(method)
	---@type table<string, fun(host: lye.Host, params: lye.lsp.Params): unknown>
	local out = {}
	---@type table<string, string>
	local methods = method
	for _, key in ipairs(ROUTED) do
		local name = methods[key]
		if type(name) == "string" then
			local held = name
			---@param host lye.Host
			---@param params lye.lsp.Params
			---@return unknown
			local function handler(host, params)
				return router.request(host, method, held, params)
			end
			out[held] = handler
		end
	end
	return out
end

--- Build the features on a framework server: the session state, then every handler the protocol
--- names. `start` hands it a stdio connection; a test harness hands it a connection of its own, so
--- a session can be driven in-process without a subprocess and its bytes.
---
--- A caller that wants the main thread's routing passes `{ thin = true }`. Everything else — the
--- engine thread and the indexer's headless state — gets the full language state by default.
---@param server lye.framework.Server
---@return lye.Server
function Lye.attachServer(server)
	return session.attachServer(server)
end

--- The main thread, wired with the router.
---@param server lye.framework.Server
---@return lye.Host
function Lye.attachHost(server)
	local host = Lye.newHost(server)
	registration.registerHost(host, routed(framework.METHOD --[[@as lye.lsp.Methods]]))
	return host
end

--- Either state, by the option a caller passes.
---@param server lye.framework.Server
---@param options { thin: boolean? }?
---@return lye.Host|lye.Server
function Lye.attach(server, options)
	if options ~= nil and options.thin == true then return Lye.attachHost(server) end
	return Lye.attachServer(server)
end

---@return lye.Host
function Lye.start()
	-- A server runs for hours, and every analysis leaves a tree, its scopes and its facts for the
	-- collector to find later. LuaJIT waits until the heap has *doubled*, which puts the resident set
	-- above the size of any file the editor asked about. Waiting for it to grow by half instead
	-- keeps that peak down; measured at about a fifth more wall time over forty documents.
	collectgarbage("setpause", 100)
	local connection = rpc.Connection.new()
	local server = framework.Server.new(connection, { name = "lye", version = "0.1.0" })
	local host = Lye.newHost(server)
	registration.registerHost(host, routed(framework.METHOD --[[@as lye.lsp.Methods]]))
	server:run()

	return host
end

return Lye
