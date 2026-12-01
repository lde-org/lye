--[[
	The lye language server: construction and the protocol's dispatch table.

	Two modes, one entry point. `thin` is the main thread: it routes every request to the frozen
	store or the engine thread and holds no analysis. The full state is what the engine thread and
	the indexer run — today's handlers over a live analysis — and is unchanged.
]]

-- First, so the mark it writes for `initialize` covers everything this server loaded.
require("lye-lsp.timing")
local rpc = require("lye-rpc")
local framework = require("lye-framework")
local Lye = require("lye-lsp.language.context")
local registration = require("lye-lsp.language.registration")
local router = require("lye-lsp.language.router")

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
	"documentColor", "formatting", "formattingRange", "typeFormatting",
}

--- Every request that has a handler, by the method the protocol names it. A method shared by two
--- requests — semantic tokens and their range form — names the same function twice.
---@param method table<string, string>
---@return table<string, fun(server: lye.Server, params: lye.lsp.Params): unknown>
local function dispatcher(method)
	local callHierarchy = require("lye-lsp.language.call_hierarchy")
	local codeActions = require("lye-lsp.language.code_actions")
	local completion = require("lye-lsp.language.completion")
	local definition = require("lye-lsp.language.definition")
	local diagnostics = require("lye-lsp.language.diagnostics")
	local documentSymbols = require("lye-lsp.language.document_symbols")
	local editing = require("lye-lsp.language.editing")
	local formatting = require("lye-lsp.language.formatting")
	local folding = require("lye-lsp.language.folding")
	local hover = require("lye-lsp.language.hover")
	local inlayHints = require("lye-lsp.language.inlay_hints")
	local rename = require("lye-lsp.language.rename")
	local signatureHelp = require("lye-lsp.language.signature_help")
	local symbols = require("lye-lsp.language.symbols")
	local tokens = require("lye-lsp.language.tokens")
	local workspaceSymbols = require("lye-lsp.language.workspace_symbols")

	return {
		[method.documentSymbol] = documentSymbols.onDocumentSymbol,
		[method.diagnostic] = diagnostics.onTextDocumentDiagnostic,
		[method.workspaceDiagnostic] = diagnostics.onWorkspaceDiagnostic,
		[method.hover] = hover.onHover,
		[method.declaration] = definition.onDeclaration,
		[method.definition] = definition.onDefinition,
		[method.typeDefinition] = definition.onTypeDefinition,
		[method.documentLink] = editing.onDocumentLink,
		[method.linkedEditingRange] = editing.onLinkedEditingRange,
		[method.moniker] = editing.onMoniker,
		[method.typeHierarchyPrepare] = editing.onPrepareTypeHierarchy,
		[method.typeHierarchySupertypes] = editing.onTypeHierarchySupertypes,
		[method.typeHierarchySubtypes] = editing.onTypeHierarchySubtypes,
		[method.inlineValue] = inlayHints.onInlineValue,
		-- Resolving a completion item, a code action or an inlay hint changes nothing: the item is
		-- already complete, and the answer is the item itself.
		[method.completionResolve] = inlayHints.onCompletionResolve,
		[method.codeActionResolve] = inlayHints.onCodeActionResolve,
		[method.inlayHintResolve] = inlayHints.onInlayHintResolve,
		[method.semanticTokens] = tokens.onSemanticTokens,
		[method.semanticTokensRange] = tokens.onSemanticTokens,
		[method.semanticTokensDelta] = tokens.onSemanticTokensDelta,
		[method.workspaceExecuteCommand] = editing.onExecuteCommand,
		[method.completion] = completion.onCompletion,
		[method.signatureHelp] = signatureHelp.onSignatureHelp,
		[method.references] = symbols.onReferences,
		[method.documentHighlight] = symbols.onDocumentHighlight,
		[method.prepareRename] = rename.onPrepareRename,
		[method.rename] = rename.onRename,
		[method.workspaceWillRenameFiles] = rename.onWillRenameFiles,
		[method.foldingRange] = folding.onFoldingRange,
		[method.selectionRange] = folding.onSelectionRange,
		[method.inlayHint] = inlayHints.onInlayHint,
		[method.callHierarchyPrepare] = callHierarchy.onCallHierarchyPrepare,
		[method.callHierarchyIncoming] = callHierarchy.onCallHierarchyIncoming,
		[method.callHierarchyOutgoing] = callHierarchy.onCallHierarchyOutgoing,
		[method.workspaceSymbol] = workspaceSymbols.onWorkspaceSymbol,
		[method.implementation] = codeActions.onImplementation,
		[method.codeAction] = codeActions.onCodeAction,
		[method.codeLens] = editing.onCodeLens,
		[method.documentColor] = editing.onDocumentColor,
		[method.formatting] = formatting.onFormatting,
		[method.formattingRange] = formatting.onFormattingRange,
		[method.typeFormatting] = formatting.onTypeFormatting,
	}
end

--- The main thread's table: every request goes through routing, which answers from a record or
--- forwards to the engine.
---@param method table<string, string>
---@return table<string, fun(host: lye.Host, params: lye.lsp.Params): unknown>
local function routed(method)
	---@type table<string, fun(host: lye.Host, params: lye.lsp.Params): unknown>
	local out = {}
	for _, key in ipairs(ROUTED) do
		local name = method[key]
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
--- The full language state, wired with the live handlers.
---@param server lye.framework.Server
---@return lye.Server
function Lye.attachServer(server)
	local full = Lye.newServer(server)
	registration.registerEngine(full, dispatcher(framework.METHOD))
	return full
end

--- The main thread, wired with the router.
---@param server lye.framework.Server
---@return lye.Host
function Lye.attachHost(server)
	local host = Lye.newHost(server)
	registration.registerHost(host, routed(framework.METHOD))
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
	registration.registerHost(host, routed(framework.METHOD))
	server:run()
	return host
end

return Lye
