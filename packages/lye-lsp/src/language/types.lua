--[[
	The LuaCATS shapes of the protocol objects and the server context.
]]

---@class lye.lsp.Position
---@field line integer
---@field character integer

---@class lye.lsp.Range
---@field start lye.lsp.Position
---@field ["end"] lye.lsp.Position

--- A completion item's documentation, marked up as the protocol's `MarkupContent`.
---@class lye.lsp.MarkupContent
---@field kind string
---@field value string

--- One edit of a text: what it replaces and what stands there.
---@class lye.lsp.TextEdit
---@field range lye.lsp.Range
---@field newText string

--- A place in a file, as a definition or a reference answers with.
---@class lye.lsp.Location
---@field uri string
---@field range lye.lsp.Range

--- A place a name is written, with the bytes of the occurrence kept for a caller that needs them.
---@class lye.lsp.Reference
---@field uri string
---@field range lye.lsp.Range
---@field start integer?
---@field stop integer?

--- A semantic-token answer: the relative integers the protocol carries, and the id a delta names.
---@class lye.lsp.TokenAnswer
---@field data integer[]
---@field resultId string?

--- One document's token answer, packed as the protocol carries it, and the spans it described
--- when it was worked out.
---@class lye.lsp.TokenCache
---@field text string
---@field resultId string
---@field data string the protocol's words, five per token, as raw bytes
---@field count integer words in `data`
---@field spans ffi.array<lye.lsp.ffi.span>?
---@field spanCount integer? spans in `spans`
---@field spanCapacity integer? spans the `spans` array has room for

--- A symbol the workspace lists: the name a file declares, and where it is written.
---@class lye.lsp.WorkspaceSymbol
---@field name string
---@field kind integer
---@field location lye.lsp.Location

--- A call-hierarchy or type-hierarchy item: what the name is, and where it is declared.
---@class lye.lsp.HierarchyItem
---@field name string
---@field kind integer
---@field uri string
---@field range lye.lsp.Range
---@field selectionRange lye.lsp.Range
---@field data lye.lsp.ItemData

--- A caller of a function, with the places in it that call.
---@class lye.lsp.CallHierarchyIncoming
---@field from lye.lsp.HierarchyItem
---@field fromRanges lye.lsp.Range[]

--- A function a call reaches, with the places in the body that call it.
---@class lye.lsp.CallHierarchyOutgoing
---@field to lye.lsp.HierarchyItem
---@field fromRanges lye.lsp.Range[]

--- A colour as the protocol carries it: four channels from 0 to 1.
---@class lye.lsp.Color
---@field red number
---@field green number
---@field blue number
---@field alpha number

--- A number the editor can show a swatch for.
---@class lye.lsp.ColorInformation
---@field range lye.lsp.Range
---@field color lye.lsp.Color

--- A diagnostic as the protocol sends it, which is not the analysis's own entry: the range is
--- already a pair of positions, and the message and code are what an editor shows.
---@class lye.lsp.Diagnostic
---@field range lye.lsp.Range
---@field severity integer?
---@field code string|integer?
---@field source string?
---@field message string?
---@field tags integer[]?

---@class lye.lsp.TextDocument
---@field uri string
---@field version integer?
---@field text string?

---@class lye.lsp.ItemData
---@field uri string?
---@field name string?
---@field offset integer?

---@class lye.lsp.Item
---@field data lye.lsp.ItemData?
---@field uri string?
---@field name string?
---@field kind integer?
---@field label string?
---@field detail string?
---@field documentation string|lye.lsp.MarkupContent?
---@field textEdit lye.lsp.TextEdit?

---@class lye.lsp.Context
---@field includeDeclaration boolean?
---@field diagnostics lye.lsp.Diagnostic[]?

--- One place a name is written, as a document highlight answers it.
---@class lye.lsp.Highlight
---@field range lye.lsp.Range
---@field kind integer?

---@class lye.lsp.DocumentSymbol
---@field name string
---@field kind integer
---@field range lye.lsp.Range
---@field selectionRange lye.lsp.Range
---@field children lye.lsp.DocumentSymbol[]?

---@class lye.lsp.Params
---@field textDocument lye.lsp.TextDocument?
---@field position lye.lsp.Position?
---@field range lye.lsp.Range?
---@field positions lye.lsp.Position[]?
---@field context lye.lsp.Context?
---@field item lye.lsp.Item?
---@field newName string?
---@field query string?
---@field files { oldUri: string, newUri: string }[]?
---@field event { added: { uri: string }[]?, removed: { uri: string }[]? }?
---@field previousResultId string?
---@field command string?
---@field arguments unknown[]?
---@field changes { uri: string?, path: string? }[]?

--- What a document change carries. The protocol sends the document, and the field is stated as
--- present here: a table whose every field is optional makes a later argument mis-bind.
---@class lye.lsp.ChangeParams: lye.framework.HandlerParams
---@field textDocument lye.lsp.TextDocument
---@field contentChanges lye.framework.Change[]? the edits this notification carried


--- The markdown an editor shows for a hover, and the word it is about.
---@class lye.lsp.Hover
---@field contents lye.lsp.MarkupContent
---@field range lye.lsp.Range?

--- A hint the editor draws beside a name: what the analysis says it holds.
---@class lye.lsp.InlayHint
---@field position lye.lsp.Position
---@field label string
---@field kind integer?
---@field paddingLeft boolean?
---@field paddingRight boolean?

--- One shape a signature may take, as the protocol lists them.
---@class lye.lsp.SignatureInformation
---@field label string
---@field parameters { label: string }[]?
---@field documentation lye.lsp.MarkupContent?

--- The call under the cursor and the parameter it is writing.
---@class lye.lsp.SignatureHelp
---@field signatures lye.lsp.SignatureInformation[]
---@field activeSignature integer?
---@field activeParameter integer?

--- A command a client can run, with whatever the server wants handed back to it.
---@class lye.lsp.Command
---@field title string
---@field command string
---@field arguments unknown[]?
---@field changes { uri: string?, path: string? }[]?

--- A code lens: a command shown above a range.
---@class lye.lsp.CodeLens
---@field range lye.lsp.Range
---@field command lye.lsp.Command?

--- A folding range, by line.
---@class lye.lsp.FoldingRange
---@field startLine integer
---@field endLine integer
---@field kind string?

--- The chain of syntax around a selection, innermost first.
---@class lye.lsp.SelectionRange
---@field range lye.lsp.Range
---@field parent lye.lsp.SelectionRange?

--- A signature-help region: the offsets of a call's argument list that share one answer.
---@class lye.lsp.SignatureRegion
---@field start integer
---@field stop integer
---@field help lye.lsp.SignatureHelp
