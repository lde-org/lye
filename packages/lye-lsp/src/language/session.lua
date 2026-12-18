--[[
	The full language state: session construction and the method-to-handler table.

	This module sits below the language entry point so the engine worker can build its in-thread
	server without loading the entry point (which loads the engine module). `language.lua`
	re-exports `attachServer` for callers that start a server in the main process.
]]

local framework = require("lye-framework")
local Lye = require("lye-lsp.language.context")
local registration = require("lye-lsp.language.registration")

local session = {}

--- Every request that has a handler, by the method the protocol names it. A method shared by two
--- requests — semantic tokens and their range form — names the same function twice.
---@param method lye.lsp.Methods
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
	local workspaceDiagnostics = require("lye-lsp.language.workspace_diagnostics")
	local workspaceSymbols = require("lye-lsp.language.workspace_symbols")

	return {
		[method.documentSymbol] = documentSymbols.onDocumentSymbol,
		[method.diagnostic] = diagnostics.onTextDocumentDiagnostic,
		[method.workspaceDiagnostic] = workspaceDiagnostics.answer,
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
		-- A completion item may carry a declaration name to resolve lazily; code actions and inlay
		-- hints are already complete and answer the item itself.
		[method.completionResolve] = completion.onCompletionResolve,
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
	}
end

--- Build the full language state on a framework server, wired with the live handlers.
---@param server lye.framework.Server
---@return lye.Server
function session.attachServer(server)
	local full = Lye.newServer(server)
	registration.registerEngine(full, dispatcher(framework.METHOD --[[@as lye.lsp.Methods]]))
	return full
end

return session
