--[[
	The full language state: session construction and the method-to-handler table.

	This module sits below the language entry point so the engine worker can build its in-thread
	server without loading the entry point (which loads the engine module). `language.lua`
	re-exports `attachServer` for callers that start a server in the main process.
]]

local framework = require("lye-framework")
local Lye = require("lye.language.context")
local registration = require("lye.language.registration")

local session = {}

--- Every request that has a handler, by the method the protocol names it. A method shared by two
--- requests — semantic tokens and their range form — names the same function twice.
---@param method lye.lsp.Methods
---@return table<string, fun(server: lye.Server, params: lye.lsp.Params): unknown>
local function dispatcher(method)
	local callHierarchy = require("lye.language.call_hierarchy")
	local codeActions = require("lye.language.code_actions")
	local completion = require("lye.language.completion")
	local definition = require("lye.language.definition")
	local diagnostics = require("lye.language.diagnostics")
	local documentSymbols = require("lye.language.document_symbols")
	local editing = require("lye.language.editing")
	local formatting = require("lye.language.formatting")
	local folding = require("lye.language.folding")
	local hover = require("lye.language.hover")
	local inlayHints = require("lye.language.inlay_hints")
	local rename = require("lye.language.rename")
	local signatureHelp = require("lye.language.signature_help")
	local symbols = require("lye.language.symbols")
	local tokens = require("lye.language.tokens")
	local workspaceDiagnostics = require("lye.language.workspace_diagnostics")
	local workspaceSymbols = require("lye.language.workspace_symbols")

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
