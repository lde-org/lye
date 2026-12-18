--[[
	The parser-only item tree of one document: the skeleton Phase 2 is built on.

	Nothing here types a value. The tree is read linearly over the parser's node arena; every
	name, span and hash is plain data so it can be persisted, compared and handed to a later
	phase. IDs are structural (a dotted function name, `local:helper`, `anon@<parent>#<n>`), never
	parser node numbers.

	The module hash covers signatures, exports and classes only, so a body-only edit leaves it
	unchanged and only the one function's `bodyHash` moves. Return values, `self.x` writes and
	exports carry flat expression roots into one pool, so soft inference can evaluate them without
	the source or the parse.

	`update` patches the skeleton after one contiguous edit inside a function body. It indexes
	only the edited function's declarations and scopes, scans only its node range, and mutates
	the old records in place: `old` is consumed. A rebuild happens only when the edit crosses a
	function boundary, a declaration, a signature or a doc annotation.
]]

local ffi = require("ffi")
local parser = require("lye-parser")
local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")
local doc = require("lye-doc")
local shared = require("lye-skeleton.shared")
local columns = require("lye-skeleton.columns")
local bit = require("bit")
local hash = require("lye-skeleton.hash")
local expr = require("lye-skeleton.expr")

local serialize = require("lye-skeleton.serialize")
local offset = require("lye-skeleton.offset")
local annotationText = require("lye-skeleton.annotations")
local enums = require("lye-skeleton.enums")

local KIND, FLAG, QUALIFIER = ast.KIND, ast.FLAG, ast.QUALIFIER
local COLUMN, STRIDE = ast.COLUMN, ast.STRIDE
local C_KIND, C_FLAGS, C_START, C_STOP = COLUMN.kind, COLUMN.flags, COLUMN.start, COLUMN.stop
local C_A, C_B, C_C, C_D, C_E, C_H, C_CHILD =
	COLUMN.a, COLUMN.b, COLUMN.c, COLUMN.d, COLUMN.e, COLUMN.h, COLUMN.child

local EXPR = expr.EXPR
local REF = expr.REF
local skeleton = {}

skeleton.EXPR = EXPR
skeleton.EXPR_MAX = expr.MAX_NODES
skeleton.REF = REF

---@class lye.skeleton.Generic
---@field name string
---@field constraintText string?
---@field defaultText string? the type an omitted argument takes

---@class lye.skeleton.Param
---@field name string
---@field typeText string?
---@field optional boolean
---@field noescape boolean? the callee invokes this parameter before returning
---@field typeStart integer? the annotation type's own start
---@field typeStop integer?

---@class lye.skeleton.Cast
---@field name string
---@field offset integer
---@field spec string

---@class lye.skeleton.InlineCast
---@field node integer? the expression node the cast wraps
---@field exprStart integer
---@field exprStop integer
---@field typeText string

---@class lye.skeleton.Operator
---@field op string
---@field paramText string the operand list written inside the parentheses
---@field typeText string

---@class lye.skeleton.Predicate
---@field name string
---@field typeText string
---@field negated boolean
---@field asserts boolean

---@class lye.skeleton.Forward
---@field callee integer the callee parameter's 1-based call argument position
---@field first integer? the first forwarded parameter's 1-based call argument position
---@field status boolean? whether the forwarded results follow a boolean status

---@class lye.skeleton.Annotations
---@field params lye.skeleton.Param[]
---@field returns string[]
---@field generics lye.skeleton.Generic[]
---@field overloads string[]
---@field returnSpans { start: integer, stop: integer }[]?
---@field overloadSpans { start: integer, stop: integer }[]?
---@field varargTypeText string?
---@field deprecated boolean
---@field nodiscard boolean
---@field async boolean
---@field typeText string? # a `---@type fun(...)` written above the function
---@field operators lye.skeleton.Operator[]
---@field predicate lye.skeleton.Predicate?
---@field guardParam string? parameter named by `---@guard <name> <truth>`
---@field guardTruth boolean? whether the callback runs when the parameter is truthy
---@field forward string? raw `---@forward <callee> [skips...] [...]` text
---@field moduleLoad string? parameter named by `---@module-load <name>`
---@field nonnil string? parameter named by `---@nonnil <name>`

---@alias lye.skeleton.ReturnKind "literal"|"function"|"table"|"call"|"name"|"field"|"other"
---@alias lye.skeleton.ModuleReturnKind lye.skeleton.ReturnKind

---@class lye.skeleton.ReturnValue
---@field kind lye.skeleton.ReturnKind
---@field expr integer a root in the skeleton's expression pool

--- A fact that holds where a `return` is written: the condition of an enclosing `if` branch
--- (positive) or the condition of a branch that did not reach it (negative). The soft
--- evaluator narrows a returned reference by these facts; it never sees the condition AST.
---@class lye.skeleton.Guard
---@field expr integer a root in the skeleton's expression pool
---@field positive boolean the condition evaluated true at this return

---@class lye.skeleton.ReturnStatement
---@field values lye.skeleton.ReturnValue[]
---@field guards lye.skeleton.Guard[]

---@class lye.skeleton.LocalSummary
---@field name string
---@field annotationType string?
---@field writes integer
---@field init integer?
---@field writeExprs integer[]
---@field carried boolean?
---@field tableIndex integer?
---@field resultPosition integer?
---@field filled boolean?

---@class lye.skeleton.Return
---@field kind lye.skeleton.ModuleReturnKind
---@field expr integer

---@class lye.skeleton.Function
---@field name string?
---@field start integer
---@field stop integer
---@field isMethod boolean
---@field isVararg boolean
---@field paramStart integer first slot in the skeleton's parameter columns, 0-based
---@field paramCount integer parameter slice length
---@field id string
---@field parent integer
---@field bodyStart integer
---@field bodyStop integer
---@field bodyHash number
---@field annotationHash number? digest of the annotation comments directly in the body
---@field sigHash number
---@field returnsHash number
---@field fallsOffEnd boolean # a path reaches the end of the body without returning
---@field hasReturn boolean # the body writes a return statement, so it can come back
---@field summaryStart integer first slot in the skeleton's local-summary columns, 0-based
---@field summaryCount integer local-summary slice length
---@field className string?
---@field declaration integer?
---@field ownerExecution integer? declaration id of the owner base (`function t.f`)
---@field ownerLocal integer? module-local index of that declaration
---@field ownerGlobal string? global spelling for an unbound owner base
---@field returnStart integer first slot in the skeleton's return-statement columns, 0-based
---@field returnCount integer return-statement slice length
---@field index integer 1-based position in the skeleton's function array
---@field skeleton lye.skeleton.Skeleton the owner, stamped by `offset.stampSkeleton`
---@field fieldWriteStart integer first slot in the skeleton's field-write columns, 0-based
---@field fieldWriteCount integer field-write slice length
---@field fieldWritesHash number content hash of the function's candidate field writes
---@field fieldWrites lye.skeleton.FieldWrite[]? the list a build or an update packs, nil after
---@field locals lye.skeleton.LocalSummary[]?
---@field annotations lye.skeleton.Annotations?
---@field node integer?

---@class lye.skeleton.FunctionBuild: lye.skeleton.Function
---@field returns lye.skeleton.ReturnStatement[]
---@field node integer
---@field declaration integer
---@field targetName string?
---@field rawParams string[]
---@field paramDeclarations integer[]
---@field params lye.skeleton.Param[]
---@field annotations lye.skeleton.Annotations
---@field classNode integer
---@field locals lye.skeleton.LocalSummary[]

---@class lye.skeleton.Local
---@field name string
---@field start integer
---@field valueKind lye.skeleton.ValueKind
---@field requireName string?
---@field annotationType string?
---@field oneAssignment boolean
---@field writes integer syntactic writes, the declaration's initializer included
---@field init integer?
---@field writeExprs integer[]
---@field writeOwners integer[]
---@field functionIndex integer?
---@field tableIndex integer? the table record the initializer builds, or the table an alias shares
---@field resultPosition integer? 1-based target position in `local a, b = f()`, when the initializer is shared

---@alias lye.skeleton.ValueKind "function"|"table"|"call"|"require"|"other"

---@class lye.skeleton.Export
---@field base string
---@field field string
---@field valueKind lye.skeleton.ValueKind
---@field functionIndex integer?
---@field expr integer

---@class lye.skeleton.Table
---@field name string
---@field start integer
---@field fields string[]
---@field fieldExprs integer[]
---@field writes string[]
---@field writeExprs integer[]
---@field writeTypes (string?)[]?
---@field writeLearned (boolean?)[]? # true for a write made through an alias of the table
---@field writeConditional (boolean?)[]? # true for a write inside a branch or loop
---@field writeNil (boolean?)[]? # true for a field whose later write was nil
---@field dynamicWrites boolean? # a string-key write whose key is not a literal: the field set is not known
---@field metatable boolean? # passed to setmetatable, so its metatable may answer more fields
---@field functionIndex integer? # function whose environment types the table's expressions
---@field definite boolean? # every recorded write runs on the path that returns the table
---@field exportPath string? # field path inside the module return value, when exported
---@field functionFieldsAdded boolean? # the function-statement fields are in `writes`
---@field enumWriteFields table<string, table<string, string>>?
---@field enum string? # field name an `---@enum` table is attached to

---@class lye.skeleton.ClassField
---@field name string
---@field type string
---@field optional boolean
---@field visibility string?
---@field ["const"] boolean?
---@field deprecated boolean

---@class lye.skeleton.ClassIndex
---@field keyText string
---@field valueText string
---@field total boolean?
---@field start integer?
---@field stop integer?

---@class lye.skeleton.SelfWrite
---@field field string
---@field functionIndex integer
---@field expr integer

---@class lye.skeleton.Class
---@field name string
---@field declaredBy string?
---@field interface boolean? a `---@interface`: class-shaped but fitted structurally
---@field annotatedLocal integer? the module local declaration its `---@class` block annotates
---@field annotatedStart integer? byte offset of a local declaration inside a function that its
---`---@class` block annotates
---@field annotatedGlobal string? the global table assignment its `---@class` block annotates
---@field ownerLocal integer? module-local identity of a synthesized table class
---@field ownerGlobal string? global identity of a synthesized table class
---@field methodTable integer? the table its metatable's `__index` names, for instance methods
---@field start integer? byte offset of the `---@class` comment that named it
---@field stop integer? byte offset of that comment's end, so a written type reports on its text
---@field parents string[]
---@field parentStarts integer[] each parent's first byte in the source, parallel to `parents`
---@field parentStops integer[] each parent's last byte, parallel to `parents`
---@field fields lye.skeleton.ClassField[]
---@field selfWrites lye.skeleton.SelfWrite[]
---@field learnedHash number? hash of the self-written field names, refreshed by every build
---@field generics lye.skeleton.Generic[]
---@field index lye.skeleton.ClassIndex?
---@field operators lye.skeleton.Operator[]
---@field constructorIndex integer[]
---@field classNameKeyed boolean? # whether the class's identity is its workspace name
---@field tableIndex integer? the table record this class annotation backs

---@class lye.skeleton.Require
---@field name string
---@field start integer
---@field guarded boolean?

---@class lye.skeleton.Global
---@field name string
---@field start integer

---@class lye.skeleton.Cdef
---@field start integer
---@field stop integer

---@class lye.skeleton.Capture
---@field name string
---@field declStart integer
---@field owners integer[] the function each write occurs in
---@field writes integer[] expression roots

---@class lye.skeleton.Alias
---@field name string
---@field generics lye.skeleton.Generic[]
---@field typeText string
---@field opaque boolean? a `---@opaque` nominal alias like NodeId integer
---@field start integer
---@field stop integer

--- A field write whose base is a value imported through `require`: `Methods.union = union`
--- where `Methods` resolves to another module's export (or a field path of it). The exporting
--- module and path are the key a workspace uses to merge the write, so the write has no
--- dependency on where the importing file sits.
---@class lye.skeleton.ImportWrite
---@field module string the name written in `require`
---@field path string field path inside that module, joined with NUL; empty for the export itself
---@field field string the written field
---@field expr integer a root in the skeleton's expression pool
---@field owner integer the function the write is in, or 0 at module scope

---@class lye.skeleton.MethodOwnerIndex
---@field byOwner table<string, table<string, integer>>
---@field byBase table<string, table<string, integer>>

---@class lye.skeleton.Skeleton
---@field functions lye.skeleton.Function[]
---@field indexById table<string, integer>? function id to index, rebuilt with the records
---@field columns lye.skeleton.Columns
---@field returnExpr lye.skeleton.Return?
---@field exports lye.skeleton.Export[]
---@field tables lye.skeleton.Table[]
---@field classes lye.skeleton.Class[]
---@field requires lye.skeleton.Require[]
---@field globals lye.skeleton.Global[]
---@field cdefs lye.skeleton.Cdef[]
---@field captures lye.skeleton.Capture[]
---@field aliases lye.skeleton.Alias[]
---@field importWrites lye.skeleton.ImportWrite[]
---@field casts lye.skeleton.Cast[]
---@field inlineCasts lye.skeleton.InlineCast[]
---@field strings string[]
---@field stringIndex table<string, integer>?
---@field localByName table<string, lye.skeleton.Table|integer>?
---@field locals lye.skeleton.Local[]?
---@field stringHashes integer[]
---@field pool lye.skeleton.ExprPool
---@field textLength integer
---@field hash number
---@field declHash number
---@field learnedHash number self-written class fields, which are not declarations
---@field revision integer bumped whenever a skeleton is replaced or patched in place
---@field moduleHash number
---@field offsetLog { position: integer, delta: integer }[]
---@field offsetCount integer
---@field editCount integer?
---@field definition boolean? a `---@meta` or `.d.lua` source: the declarations in it describe a
--- library, not a document that introduces a new type
---@field methodOwnerIndex lye.skeleton.MethodOwnerIndex? # cached method lookups attached by fields.lua

--- A candidate field write through a function-local base, as built before it is packed into
--- its function's slice. Whether the base holds a class is a signature-layer question.
---@class lye.skeleton.FieldWrite
---@field name integer field name, an id in the skeleton's string table
---@field base integer base expression root
---@field value integer value expression root
---@field typeText string? `---@type` written on the assignment

---@class lye.skeleton.ChildSpan
---@field bodyStart integer
---@field bodyStop integer
---@field sigHash number

---@class lye.skeleton.AnnotationBlock
---@field first integer
---@field last integer
---@field trailing boolean?

---@class lye.skeleton.State
---@field text string
---@field tree lye.Tree
---@field tokens lye.lexer.Tokens
---@field annotations lye.doc.Annotation[]
---@field blocks lye.skeleton.AnnotationBlock[]
---@field columns ffi.array<ffi.int32_t>
---@field ids ffi.array<ffi.uint32_t>
---@field sliceHeads ffi.array<ffi.uint32_t>
---@field sliceLengths ffi.array<ffi.uint32_t>
---@field treeStrings string[]
---@field mapEntries ffi.array<lye_ast_map_entry>
---@field fields ffi.array<lye_ast_field>
---@field spans ffi.array<lye_ast_span>
---@field ownerOf ffi.array<ffi.int32_t>
---@field ownerCapacity integer?
---@field position ffi.array<ffi.int32_t>
---@field positionCapacity integer?
---@field declOf ffi.array<ffi.int32_t> the parser's binding column
---@field declarations ffi.array<lye_ast_decl> declaration rows
---@field sortKeys integer[]
---@field pool lye.skeleton.ExprPool
---@field strings string[]
---@field stringIndex table<string, integer>
---@field stringHashes integer[]
---@field context lye.skeleton.ExprContext?
---@field functionNodes integer[]
---@field functionCount integer
---@field assignmentNodes integer[]
---@field assignmentCount integer
---@field callNodes integer[]
---@field callCount integer
---@field returnNodes integer[]
---@field returnCount integer
---@field declarationAt table<integer, integer>
---@field functionFieldsByTable table<integer, { field: string, node: integer, context: lye.skeleton.ExprContext, conditional: boolean }[]>?
---@field localTypeAt (fun(state: lye.skeleton.State, declaration: integer): string?)?
---@field moduleIndex table<integer, integer>
---@field moduleIndexByName table<string, integer>?
---@field localByName table<string, lye.skeleton.Table|integer>?
---@field tableByDeclaration table<integer, integer>
---@field tableIndexByName table<string, integer>
---@field loopVarTypes table<integer, string>?
---@field localByDeclaration table<integer, lye.skeleton.Local>
---@field writesByDeclaration table<integer, integer>
---@field writeNodesByDeclaration table<integer, { node: integer, start: integer }[]>
---@field writeExprsByDeclaration table<integer, { owner: integer, start: integer, expr: integer }[]>
---@field captureByDeclaration table<integer, lye.skeleton.CaptureBuild>
---@field paramPosition table<integer, integer>
---@field functions lye.skeleton.FunctionBuild[]
---@field locals lye.skeleton.Local[]
---@field oldSkeleton lye.skeleton.Skeleton? the packed skeleton an update patches, for name lookups
---@field tables lye.skeleton.Table[]
---@field exports lye.skeleton.Export[]
---@field importWrites lye.skeleton.ImportWrite[]
---@field classes lye.skeleton.Class[]
---@field classMap table<string, lye.skeleton.Class>
---@field captures lye.skeleton.Capture[]
---@field aliases lye.skeleton.Alias[]
---@field casts lye.skeleton.Cast[]
---@field inlineCasts lye.skeleton.InlineCast[]
---@field inlineCastByNode table<integer, string>?
---@field requires lye.skeleton.Require[]
---@field globals lye.skeleton.Global[]
---@field cdefs lye.skeleton.Cdef[]
---@field contexts lye.skeleton.ExprContext[]
---@field moduleContext lye.skeleton.ExprContext
---@field returnExpr lye.skeleton.Return?
---@field returnGroups { roots: integer[][], functions: integer[], count: integer }?
---@field neverFns table<string, boolean>?
---@field moduleReturnNode integer?
---@field moduleReturnDone boolean
---@field binding ffi.array<ffi.int32_t>?

---@class lye.skeleton.CaptureBuild
---@field owners integer[]
---@field writes integer[]
---@field starts integer[]

---@type lye.skeleton.Guard[]
local EMPTY_GUARDS = {}
---@type lye.doc.Annotation[]
local EMPTY_ANNOTATIONS = {}
---@type { start: integer, write: lye.skeleton.SelfWrite }[]
local EMPTY_SELF_WRITES = {}
local CONDITIONAL_KINDS = { KIND["if"], KIND["while"], KIND["repeat"], KIND.forLoop }
local state = {
	functionNodes = {}, assignmentNodes = {}, callNodes = {}, returnNodes = {},
	sortKeys = {}, casts = {}, inlineCasts = {},
} --[[@as lye.skeleton.State]]
local singlePositionKeys = { "start" }
local cdefPositionKeys = { "start", "stop" }

---@param tree lye.Tree
---@param slice integer
---@return integer
local function sliceLength(tree, slice)
	if slice == 0 then return 0 end
	return tree.sliceLengths[slice]
end


---@param tree lye.Tree
---@param id integer
---@return integer
local function rawTarget(tree, id)
	local targets = tree:columnAt(id, C_C)
	if targets ~= 0 and tree.sliceLengths[targets] > 0 then
		return tree.ids[tree.sliceHeads[targets]]
	end
	return tree:columnAt(id, C_A)
end

---@param tree lye.Tree
---@param id integer
---@return integer
local function rawTargetCount(tree, id)
	local targets = tree:columnAt(id, C_C)
	return targets == 0 and 0 or tree.sliceLengths[targets]
end

---@param tree lye.Tree
---@param id integer
---@param index integer
---@return integer
local function rawTargetAt(tree, id, index)
	return tree.ids[tree.sliceHeads[tree:columnAt(id, C_C)] + index - 1]
end

---@param tree lye.Tree
---@param id integer
---@return integer
local function rawValue(tree, id)
	local values = tree:columnAt(id, C_D)
	if values ~= 0 and tree.sliceLengths[values] > 0 then
		return tree.ids[tree.sliceHeads[values]]
	end
	local index = tree:columnAt(id, C_B)
	return index ~= 0 and index or 0
end

---@param tree lye.Tree
---@param id integer
---@return integer
local function rawValueCount(tree, id)
	local values = tree:columnAt(id, C_D)
	return values == 0 and 0 or tree.sliceLengths[values]
end

---@param tree lye.Tree
---@param id integer
---@param index integer
---@return integer
local function rawValueAt(tree, id, index)
	return tree.ids[tree.sliceHeads[tree:columnAt(id, C_D)] + index - 1]
end



-- ---------------------------------------------------------------------------
-- Node helpers (raw columns only)

---@param id integer
---@return lye.skeleton.ValueKind
local function valueKind(id)
	if id == 0 then return "other" end
	local kind = state.tree:columnAt(id, C_KIND)
	if kind == KIND["function"] then return "function" end
	if kind == KIND.table then return "table" end
	if kind == KIND.call then
		if state.tree:columnAt(id, C_B) == ast.STR.require then return "require" end
		return "call"
	end
	return "other"
end

---@param id integer
---@return lye.skeleton.ReturnKind
local function returnKind(id)
	local kind = state.tree:columnAt(id, C_KIND)
	if kind == KIND.literal or kind == KIND.number or kind == KIND.string then return "literal" end
	if kind == KIND["function"] then return "function" end
	if kind == KIND.table then return "table" end
	if kind == KIND.call then return "call" end
	if kind == KIND.prefix then return "name" end
	if kind == KIND.index then return "field" end
	return "other"
end

---@param id integer
---@return boolean
local function isRequireCall(id)
	return state.tree:columnAt(id, C_B) == ast.STR.require
end

---@param id integer
---@return boolean
local function isSetmetatableCall(id)
	return state.tree:columnAt(id, C_B) == ast.STR.setmetatable
end

---@param target integer
---@return boolean
local function isFfiCdefTarget(target)
	if target == 0 then return false end
	if state.tree:columnAt(target, C_KIND) ~= KIND.index then return false end
	if state.tree:columnAt(target, C_B) ~= ast.STR.cdef then return false end
	local base = state.tree:columnAt(target, C_A)
	return base ~= 0 and state.tree:columnAt(base, C_KIND) == KIND.prefix
		and state.tree:columnAt(base, C_A) == ast.STR.ffi
end

---@param id integer
---@return boolean
local function isCdefCall(id)
	if state.tree:columnAt(id, C_B) ~= 0 then return false end
	return isFfiCdefTarget(state.tree:columnAt(id, C_A))
end

--- `ffi.metatype(ct, { __index = Methods })` binds a C type to the methods table it names.
---@param id integer
---@return boolean
local function isMetatypeCall(id)
	local tree = state.tree
	if tree:columnAt(id, C_B) ~= 0 then return false end
	local target = tree:columnAt(id, C_A)
	if target == 0 or tree:columnAt(target, C_KIND) ~= KIND.index then return false end
	if state.treeStrings[tree:columnAt(target, C_B)] ~= "metatype" then return false end
	local base = tree:columnAt(target, C_A)
	return base ~= 0 and tree:columnAt(base, C_KIND) == KIND.prefix
		and tree:columnAt(base, C_A) == ast.STR.ffi
end

--- `pcall(ffi.cdef, [[...]])` declares through a wrapper call rather than as the callee. The
--- declarations still belong to the file, which is how a Windows probe writes them. The
--- argument is any expression: a literal block, a name bound to a table of blocks, or the loop
--- variable of one (`for _, d in ipairs(defs) do pcall(ffi.cdef, d) end`).
---@param id integer
---@return integer the declaration argument node, or 0
local function pcallCdefArgument(id)
	if state.tree:columnAt(id, C_B) ~= ast.STR.pcall then return 0 end
	local args = state.tree:columnAt(id, C_D)
	if args == 0 or state.sliceLengths[args] < 2 then return 0 end
	local first = state.ids[state.sliceHeads[args]]
	if not isFfiCdefTarget(first) then return 0 end
	return state.ids[state.sliceHeads[args] + 1]
end

--- The table literal node a name holds before `before`, or 0. The latest declaration wins, so a
--- name redeclared in a narrower scope resolves to that scope's table.
---@param name string?
---@param before integer
---@return integer
local function tableLiteralNamed(name, before)
	if name == nil or name == "" then return 0 end
	local found, foundAt = 0, -1
	local tree, declarations = state.tree, state.declarations
	for declaration = 1, tree:declarationCount() do
		local row = declarations[declaration]
		if row ~= nil and row.value ~= 0 and row.start < before
			and state.treeStrings[row.name] == name
			and tree:columnAt(row.value, C_KIND) == KIND.table
			and row.start > foundAt then
			found, foundAt = row.value, row.start
		end
	end
	return found
end

--- The text an expression node is written with, whitespace removed.
---@param node integer
---@return string
local function writtenName(node)
	local tree = state.tree
	if node == 0 then return "" end
	return state.text:sub(tree:start(node), tree:stop(node)):gsub("%s+", "")
end

--- The table literal a cdef argument names: directly, through `table.concat(<table>)`, or
--- through the control variable of a generic `for` over `ipairs(<table>)`/`pairs(<table>)`
--- that encloses the call.
---@param argument integer
---@param callNode integer
---@return integer
local function cdefTableLiteral(argument, callNode)
	if argument == 0 then return 0 end
	local tree = state.tree
	local kind = tree:columnAt(argument, C_KIND)
	local callStart = tree:start(callNode)
	if kind == KIND.table then return argument end
	if kind == KIND.call then
		-- `ffi.cdef(table.concat({ ... }))` (or a named table of blocks).
		if writtenName(tree:columnAt(argument, C_A)) ~= "table.concat" then return 0 end
		local args = tree:columnAt(argument, C_D)
		if args == 0 or state.sliceLengths[args] < 1 then return 0 end
		local first = state.ids[state.sliceHeads[args]]
		if tree:columnAt(first, C_KIND) == KIND.table then return first end
		return tableLiteralNamed(writtenName(first), callStart)
	end
	if kind ~= KIND.prefix then return 0 end
	local name = writtenName(argument)
	local direct = tableLiteralNamed(name, callStart)
	if direct ~= 0 then return direct end
	-- The argument is a loop variable: find the innermost generic `for` around the call whose
	-- control names include it, then the table its iterator call walks.
	local callStop = tree:stop(callNode)
	local best, bestSpan = 0, nil
	local loops = tree:kindCount(KIND.forLoop)
	for index = 1, loops do
		local loop = tree:kindAt(KIND.forLoop, index)
		if tree:start(loop) <= callStart and tree:stop(loop) >= callStop then
			local span = tree:stop(loop) - tree:start(loop)
			if bestSpan == nil or span < bestSpan then
				local isControl = false
				local controlCount = tree:controlNameCount(loop)
				for control = 1, controlCount do
					if tree:controlName(loop, control) == name then isControl = true; break end
				end
				if isControl then
					local iterators = tree:columnAt(loop, C_D)
					local tableNode = 0
					if iterators ~= 0 and state.sliceLengths[iterators] > 0 then
						local first = state.ids[state.sliceHeads[iterators]]
						if tree:columnAt(first, C_KIND) == KIND.call then
							local callee = writtenName(tree:columnAt(first, C_A))
							if callee == "ipairs" or callee == "pairs" then
								local args = tree:columnAt(first, C_D)
								if args ~= 0 and state.sliceLengths[args] > 0 then
									local target = state.ids[state.sliceHeads[args]]
									if tree:columnAt(target, C_KIND) == KIND.table then
										tableNode = target
									else
										tableNode = tableLiteralNamed(writtenName(target), callStart)
									end
								end
							end
						else
							tableNode = tableLiteralNamed(writtenName(first), callStart)
						end
					end
					if tableNode ~= 0 then best, bestSpan = tableNode, span end
				end
			end
		end
	end
	return best
end

--- Record every string a table literal holds as a cdef block. A declaration kept in a table of
--- strings (`{ "int close(int fd);", ... }`) is a header the file writes, so it belongs to the
--- file's C namespace whether one block or a loop declares it.
---@param node integer
---@return nil
local function addCdefTable(node)
	if node == 0 or state.tree:columnAt(node, C_KIND) ~= KIND.table then return end
	local tree = state.tree
	local slice = tree:columnAt(node, C_A)
	if slice == 0 then return end
	local head = state.sliceHeads[slice]
	for index = 1, state.sliceLengths[slice] do
		local field = state.fields[state.ids[head + index - 1]]
		local value = field and field.value or 0
		if value ~= 0 and tree:columnAt(value, C_KIND) == KIND.string then
			state.cdefs[#state.cdefs + 1] = {
				start = tree:columnAt(value, C_START),
				stop = tree:columnAt(value, C_STOP),
			}
		end
	end
end

---@param id integer
---@return string?
local function stringArgument(id)
	local args = state.tree:columnAt(id, C_D)
	if args == 0 or state.sliceLengths[args] < 1 then return nil end
	local argument = state.ids[state.sliceHeads[args]]
	if state.tree:columnAt(argument, C_KIND) ~= KIND.string then return nil end
	return state.treeStrings[state.tree:columnAt(argument, C_A)]
end

--- One step up a target chain, appending the segment it names.
---@param at integer
---@param segments string[]
---@return integer
local function targetStep(at, segments)
	local columns = state.columns
	local kind = state.tree:columnAt(at, C_KIND)
	if kind == KIND.prefix then
		segments[#segments + 1] = state.treeStrings[state.tree:columnAt(at, C_A)] or ""
		return 0
	elseif kind == KIND.index then
		local field = state.tree:columnAt(at, C_B)
		local key = state.tree:columnAt(at, C_C)
		if field ~= 0 then
			segments[#segments + 1] = state.treeStrings[field]
		elseif key ~= 0 and state.tree:columnAt(key, C_KIND) == KIND.string then
			segments[#segments + 1] = state.treeStrings[state.tree:columnAt(key, C_A)]
		else
			segments[#segments + 1] = "[]"
		end
		return state.tree:columnAt(at, C_A)
	elseif kind == KIND.call then
		local base = state.tree:columnAt(at, C_A)
		if base == 0 then
			segments[#segments + 1] = state.treeStrings[state.tree:columnAt(at, C_B)] or ""
			return 0
		end
		return base
	end
	return 0
end

---@param id integer
---@return string
local function targetPath(id)
	local segments = {}
	local at = id
	at = targetStep(at, segments)
	if at ~= 0 then at = targetStep(at, segments) end
	if at ~= 0 then at = targetStep(at, segments) end
	if at ~= 0 then at = targetStep(at, segments) end
	while at ~= 0 do at = targetStep(at, segments) end
	local count = #segments
	local ordered = {}
	if count == 1 then
		ordered[1] = segments[1]
	elseif count > 1 then
		ordered[1] = segments[count]
		ordered[2] = segments[count - 1]
		if count > 2 then ordered[3] = segments[count - 2] end
		if count > 3 then ordered[4] = segments[count - 3] end
		if count > 4 then
			for index = count - 4, 1, -1 do ordered[#ordered + 1] = segments[index] end
		end
	end
	local text = table.concat(ordered, ".")
	return text
end

-- ---------------------------------------------------------------------------
-- Scan

--- One linear scan with a per-kind branch. Records the roots every later builder needs and
--- sorts the name sites by source position for the binder's sweep.
---@param from integer first node id
---@param to integer last node id
local function scanNodes(from, to)
	local columns = state.columns
	local functionNodes, assignmentNodes = state.functionNodes, state.assignmentNodes
	local callNodes, returnNodes = state.callNodes, state.returnNodes
	local functionCount, assignmentCount, callCount, returnCount = 0, 0, 0, 0
	for id = from, to do
		local kind = state.tree:columnAt(id, C_KIND)
		if kind == KIND["function"] then
			functionCount = functionCount + 1
			functionNodes[functionCount] = id
		elseif kind == KIND.assignment then
			assignmentCount = assignmentCount + 1
			assignmentNodes[assignmentCount] = id
		elseif kind == KIND.call then
			callCount = callCount + 1
			callNodes[callCount] = id
		elseif kind == KIND.returnStmt then
			returnCount = returnCount + 1
			returnNodes[returnCount] = id
		end
	end
	state.functionCount, state.assignmentCount = functionCount, assignmentCount
	state.callCount, state.returnCount = callCount, returnCount
end

--- Fill `ownerOf` for a node range. A function's subtree is the contiguous id run ending at
--- its node whose starts are inside the function; processing functions in source order lets an
--- inner function overwrite its own run afterwards.
---@param rangeFrom integer
---@param rangeTo integer
local function fillOwners(rangeFrom, rangeTo)
	local owner, columns = state.ownerOf, state.columns
	for id = rangeFrom, rangeTo do owner[id] = 0 end
	local functions = state.functions
	for index = 1, #functions do
		local record = functions[index]
		local node = record.node
		if node >= rangeFrom and node <= rangeTo then
			local first = node
			local start = record.start
			while first > rangeFrom and state.tree:columnAt((first - 1), C_START) >= start do
				first = first - 1
			end
			for id = first, node do owner[id] = index end
		end
	end
end


-- ---------------------------------------------------------------------------
-- Builders

---@param left lye.skeleton.FunctionBuild
---@param right lye.skeleton.FunctionBuild
---@return boolean
local function compareFunctionOrder(left, right)
	if left.start ~= right.start then return left.start < right.start end
	return left.stop > right.stop
end

---@param left lye.skeleton.ChildSpan
---@param right lye.skeleton.ChildSpan
---@return boolean
local function compareChildSpan(left, right)
	return left.bodyStart < right.bodyStart
end

---@generic T: { start: integer }
---@param left T
---@param right T
---@return boolean
local function compareStart(left, right)
	return left.start < right.start
end

---@param left { start: integer, statement: lye.skeleton.ReturnStatement }
---@param right { start: integer, statement: lye.skeleton.ReturnStatement }
---@return boolean
local function compareReturnOrder(left, right)
	return left.start < right.start
end

---@param left { start: integer, write: lye.skeleton.SelfWrite }
---@param right { start: integer, write: lye.skeleton.SelfWrite }
---@return boolean
local function compareSelfWriteOrder(left, right)
	if left.write.functionIndex ~= right.write.functionIndex then
		return left.write.functionIndex < right.write.functionIndex
	end
	return left.start < right.start
end

---@param left { owner: integer, start: integer, expr: integer, functionIndex: integer? }
---@param right { owner: integer, start: integer, expr: integer, functionIndex: integer? }
---@return boolean
local function compareCaptureOrder(left, right)
	if left.owner ~= right.owner then return left.owner < right.owner end
	return left.start < right.start
end

---@param left lye.skeleton.Export
---@param right lye.skeleton.Export
---@return boolean
local function compareExports(left, right)
	if left.base ~= right.base then return left.base < right.base end
	if left.field ~= right.field then return left.field < right.field end
	return left.valueKind < right.valueKind
end

---@param left lye.skeleton.Class
---@param right lye.skeleton.Class
---@return boolean
local function compareClassName(left, right)
	return left.name < right.name
end

---@param left lye.skeleton.ClassField
---@param right lye.skeleton.ClassField
---@return boolean
local function compareFieldName(left, right)
	return left.name < right.name
end

local putSignature, stableFunction = hash.putSignature, hash.stableFunction

local mixLow, mixHigh, foldHash, mixText = hash.mixLow, hash.mixHigh, hash.fold, hash.mixText

local learnedHashOfClass, learnedHashOfClasses = hash.learnedHashOfClass, hash.learnedHashOfClasses

---@param classes lye.skeleton.Class[]
---@return number
local function learnedHashOfClasses(classes)
	local lo, hi = 0, 0
	for index = 1, #classes do
		local class = classes[index]
		local value = class.learnedHash or learnedHashOfClass(class)
		lo = bit.bxor(bit.rol(lo, 5), bit.tobit(value % 4294967296))
		hi = bit.bxor(bit.rol(hi, 7), bit.tobit(math.floor(value / 4294967296)))
	end
	return foldHash(lo, hi)
end



---@param position ffi.array<ffi.int32_t>
---@param functionIndex integer
---@param params table<integer, integer>
---@param locals lye.skeleton.LocalSummary[]?
---@param moduleIndex table<integer, integer>
---@param writes table<integer, integer>
---@param writeNodes table<integer, { node: integer, start: integer }[]>
---@return lye.skeleton.ExprContext
local function newContext(position, functionIndex, params, locals, moduleIndex, writes, writeNodes)
	return {
		state = state, position = position, functionIndex = functionIndex, params = params,
		locals = locals, localIndex = {}, pending = {}, pendingCount = 0, writes = writes,
		writeNodes = writeNodes, fieldWrites = {},
	}
end

---@param node integer
---@return string[]
local function functionParameters(node)
	local names = {}
	local params = state.tree:columnAt(node, C_B)
	local count = params == 0 and 0 or state.sliceLengths[params]
	local declarations = state.declarations
	local ids = state.ids
	local head = state.sliceHeads[params]
	local treeStrings = state.treeStrings
	if count > 0 then names[1] = treeStrings[declarations[ids[head]].name] --[[@as string ]] end
	if count > 1 then names[2] = treeStrings[declarations[ids[head + 1]].name] --[[@as string ]] end
	if count > 2 then names[3] = treeStrings[declarations[ids[head + 2]].name] --[[@as string ]] end
	if count > 3 then names[4] = treeStrings[declarations[ids[head + 3]].name] --[[@as string ]] end
	if count > 4 then
		for index = 5, count do
			local declaration = ids[head + index - 1]
			names[index] = treeStrings[declarations[declaration].name] --[[@as string ]]
		end
	end
	local inline = state.tree:columnAt(node, C_H)
	if inline ~= 0 or bit.band(state.tree:columnAt(node, C_FLAGS), FLAG.VARIADIC) ~= 0 then
		names[#names + 1] = "..."
	end
	return names
end

--- Pop every function that ended before `start`; the overflow of the fixed unwind.
---@param functions lye.skeleton.FunctionBuild[]
---@param stack integer[]
---@param top integer
---@param start integer
---@return integer
local function unwindParents(functions, stack, top, start)
	while top > 0 and (functions[stack[top]] --[[@as lye.skeleton.FunctionBuild]]).stop < start do
		top = top - 1
	end
	return top
end

--- The dotted target of an assignment, when only its third or later value is a function.
---@param id integer
---@param valueCount integer
---@param from integer
---@return string?
local function functionTargetPath(id, valueCount, from)
	local columns = state.columns
	for index = from, valueCount do
		local value = rawValueAt(state.tree, id, index)
		if state.tree:columnAt(value, C_KIND) == KIND["function"] then
			local target = rawTarget(state.tree, id)
			return target ~= 0 and targetPath(target) or nil
		end
	end
	return nil
end

--- Name the third and later function values of an assignment after its target.
---@param functions lye.skeleton.FunctionBuild[]
---@param position ffi.array<ffi.int32_t>
---@param id integer
---@param path string
---@param from integer
---@param to integer
local function assignTargetNames(functions, position, id, path, from, to)
	for index = from, to do
		local value = rawValueAt(state.tree, id, index)
		local functionIndex = position[value]
		if functionIndex ~= 0 then (functions[functionIndex] --[[@as lye.skeleton.FunctionBuild]]).targetName = path end
	end
end

--- Split the generic parameter list a definition file writes inline into its records.
---@param text string
---@return lye.skeleton.Generic[]
local function inlineGenerics(text)
	local source = text:match("^%s*<(.*)>%s*$") or text
	local result, depth, from = {}, 0, 1
	for at = 1, #source + 1 do
		local char = source:sub(at, at)
		if char == "<" or char == "{" or char == "(" then depth = depth + 1
		elseif char == ">" or char == "}" or char == ")" then depth = depth - 1
		elseif (char == "," or char == "") and depth == 0 then
			local part = source:sub(from, at - 1):gsub("^%s+", ""):gsub("%s+$", "")
			if part ~= "" then
				local name, constraint = part:match("^([%w_%.%-]+)%s*:%s*(.*)$")
				result[#result + 1] = { name = name or part, constraintText = constraint or nil }
			end
			from = at + 1
		end
	end
	return result
end

--- Copy the parameter and return types written inline in a function declaration onto the
--- function record, exactly as `---@param`/`---@return` would have set them.
---@param tree lye.Tree
---@param record lye.skeleton.FunctionBuild
---@return nil
local function applyInlineTypes(tree, record)
	local params, declarations = record.params, record.paramDeclarations
	local count = math.min(#params, #declarations)
	for index = 1, count do
		local declaration = tree:declaration(declarations[index] --[[@as integer ]])
		local targetParam = params[index] --[[@as lye.skeleton.Param]]
		local typeText = declaration:inlineType()
		if typeText and typeText ~= "" then targetParam.typeText = typeText end
		if declaration:isOptional() then targetParam.optional = true end
	end
	local variadic = tree:inlineVariadic(record.node)
	if variadic and #params > 0 then
		(params[#params] --[[@as lye.skeleton.Param]]).typeText = variadic
		record.annotations.varargTypeText = variadic
	end
	local returns = tree:inlineReturns(record.node)
	if returns and returns ~= "" and #record.annotations.returns == 0 then
		record.annotations.returns = { returns }
	end
	local generics = tree:inlineGenerics(record.node)
	if generics and generics ~= "" and #record.annotations.generics == 0 then
		record.annotations.generics = inlineGenerics(generics)
	end
end


local function buildFunctions()
	local columns, functions = state.columns, state.functions
	local count = state.functionCount
	local declarationAt = state.declarationAt
	local ids = state.ids
	for index = 1, count do
		local node = state.functionNodes[index] --[[@as integer ]]
		local declaration = declarationAt[node] or 0
		local record = {
			node = node, name = state.treeStrings[state.tree:columnAt(node, C_E)],
			start = state.tree:columnAt(node, C_START), stop = state.tree:columnAt(node, C_STOP),
			isMethod = bit.band(state.tree:columnAt(node, C_FLAGS), FLAG.METHOD) ~= 0,
			isVararg = bit.band(state.tree:columnAt(node, C_FLAGS), FLAG.VARIADIC) ~= 0
				or state.tree:columnAt(node, C_H) ~= 0,
			rawParams = functionParameters(node), params = {}, returns = {},
			paramDeclarations = {},
			annotations = nil, declaration = declaration, targetName = nil,
			id = "", parent = 0, bodyStart = 0, bodyStop = 0, bodyHash = 0, annotationHash = 0,
			sigHash = 0,
			returnsHash = 0, locals = {}, className = nil, classNode = 0,
			ownerExecution = nil, ownerLocal = nil, ownerGlobal = nil,
		} --[[@as lye.skeleton.FunctionBuild]]
		local params = state.tree:columnAt(node, C_B)
		local paramCount = params == 0 and 0 or state.sliceLengths[params]
		local head = state.sliceHeads[params]
		local declarations = record.paramDeclarations
		if paramCount > 0 then declarations[1] = ids[head] end
		if paramCount > 1 then declarations[2] = ids[head + 1] end
		if paramCount > 2 then declarations[3] = ids[head + 2] end
		if paramCount > 3 then declarations[4] = ids[head + 3] end
		if paramCount > 4 then
			for paramIndex = 5, paramCount do
				declarations[paramIndex] = ids[head + paramIndex - 1]
			end
		end
		functions[index] = record
	end
	table.sort(functions, compareFunctionOrder)
	local position = state.position
	for index = 1, count do position[(functions[index] --[[@as lye.skeleton.FunctionBuild]]).node] = index end
	-- Parents: a stack of functions that have not ended yet.
	local stack = state.sortKeys
	local stackCount = 0
	for index = 1, count do
		local record = functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local start = record.start
		local top = stackCount
		if top > 0 and (functions[stack[top]] --[[@as lye.skeleton.FunctionBuild]]).stop < start then top = top - 1 end
		if top > 0 and (functions[stack[top]] --[[@as lye.skeleton.FunctionBuild]]).stop < start then top = top - 1 end
		if top > 0 and (functions[stack[top]] --[[@as lye.skeleton.FunctionBuild]]).stop < start then top = top - 1 end
		if top > 0 and (functions[stack[top]] --[[@as lye.skeleton.FunctionBuild]]).stop < start then
			top = unwindParents(functions, stack, top, start)
		end
		if top > 0 and (functions[stack[top]] --[[@as lye.skeleton.FunctionBuild]]).stop >= record.stop then
			record.parent = stack[top]
		end
		top = top + 1
		stack[top] = index
		stackCount = top
	end
	-- A function written as an assignment value takes the target's dotted name.
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local valueCount = rawValueCount(state.tree, id)
		if valueCount > 0 then
			local first = rawValueAt(state.tree, id, 1)
			local path = nil
			if state.tree:columnAt(first, C_KIND) == KIND["function"] then
				local target = rawTarget(state.tree, id)
				path = target ~= 0 and targetPath(target) or nil
			elseif valueCount > 1 then
				local second = rawValueAt(state.tree, id, 2)
				if state.tree:columnAt(second, C_KIND) == KIND["function"] then
					local target = rawTarget(state.tree, id)
					path = target ~= 0 and targetPath(target) or nil
				end
			end
			if not path and valueCount > 2 then path = functionTargetPath(id, valueCount, 3) end
			if path then
				if state.tree:columnAt(first, C_KIND) == KIND["function"] then
					local functionIndex = position[first] --[[@as integer ]]
					if functionIndex ~= 0 then (functions[functionIndex] --[[@as lye.skeleton.FunctionBuild]]).targetName = path end
				end
				if valueCount > 1 then
					local second = rawValueAt(state.tree, id, 2)
					if state.tree:columnAt(second, C_KIND) == KIND["function"] then
						local functionIndex = position[second] --[[@as integer ]]
						if functionIndex ~= 0 then (functions[functionIndex] --[[@as lye.skeleton.FunctionBuild]]).targetName = path end
					end
				end
				if valueCount > 2 then
					assignTargetNames(functions, position, id, path, 3, valueCount)
				end
			end
		end
	end
	---@type table<string, boolean>
	local uniqueIds = {}
	---@type table<string, integer>
	local anonymous = {}
	for index = 1, count do
		local record = functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local base = record.targetName
		local name = record.name and record.name:gsub(":", ".") or nil --[[@as string? ]]
		record.name = record.targetName or name
		if not base and record.declaration ~= 0 then
			local declaration = state.declarations[record.declaration]
			local qualifier = declaration.qualifier
			local declaredName = state.treeStrings[declaration.name] or record.name or ""
			if qualifier == QUALIFIER.localName then
				base = "local:" .. declaredName
			elseif qualifier == QUALIFIER.field then
				base = declaredName:gsub(":", ".")
			end
		end
		if not base and record.name then base = record.name end
		if not base then
			local parentId = (record.parent ~= 0 and (functions[record.parent] --[[@as lye.skeleton.FunctionBuild]]).id or "module") --[[@as string ]]
			local ordinal = (anonymous[parentId] or 0) + 1
			anonymous[parentId] = ordinal
			base = "anon@" .. parentId .. "#" .. ordinal
		elseif record.parent ~= 0 then
			base = (functions[record.parent] --[[@as lye.skeleton.FunctionBuild]]).id .. "/" .. base
		end
		local unique, ordinal = base, 1
		while uniqueIds[unique] do
			ordinal = ordinal + 1
			unique = base .. "#" .. ordinal
		end
		uniqueIds[unique] = true
		record.id = unique
	end
	local list, blocks, source = state.annotations, state.blocks, state.text
	local signature = hash.scratch()
	signature:reset()
	for index = 1, count do
		local record = functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local first, last = annotationText.blockAbove(blocks, list, source, record.start)
		if first == 0 then
			-- `t.f = function(...)` writes its annotations above the assignment, not directly
			-- above the `function` keyword, so the assignment's statement start finds them.
			local parent = state.tree:parent(record.node) --[[@as integer ]]
			-- The annotation above a `local y = function(...)` or `local y = |x| -> ...` names
			-- the function the declaration initializes; the declaration row holds its value.
			local declaration = (state.declarationAt[record.node] or 0) --[[@as integer ]]
			if parent ~= 0 and declaration ~= 0
				and (state.tree:kind(parent) == KIND.localName
					or state.tree:kind(parent) == KIND.const) then
				first, last = annotationText.blockAbove(blocks, list, source, state.tree:start(parent))
			elseif declaration ~= 0 then
				local declarationRow = state.declarations[declaration]
				first, last = annotationText.blockAbove(blocks, list, source, declarationRow.start)
			elseif parent ~= 0 and state.tree:kind(parent) == KIND.assignment
				and rawValue(state.tree, parent) == record.node then
				first, last = annotationText.blockAbove(blocks, list, source, state.tree:start(parent))
			elseif parent ~= 0 and state.tree:kind(parent) == KIND.returnStmt then
				-- A doc block above `return function(...)` documents that literal: it is the
				-- value the module hands back, so its `---@return`/`---@param` lines are the
				-- exported signature (lde's CLI test helper writes its contract this way).
				first, last = annotationText.blockAbove(blocks, list, source, state.tree:start(parent))
			elseif parent ~= 0 and state.tree:kind(parent) == KIND.call then
				-- A doc block above `f(function(...) ... end)` documents the function argument
				-- written on that line; the annotation is above the call's statement start, not
				-- directly above the `function` keyword.
				first, last = annotationText.blockAbove(blocks, list, source, state.tree:start(parent))
			elseif parent ~= 0 and state.tree:kind(parent) == KIND.table then
				-- A function written as a table field (`__add = function(...)`) also takes the
				-- annotations above its key, not above the `function` keyword.
				local slice = state.tree:columnAt(parent, C_A)
				local count = slice == 0 and 0 or state.sliceLengths[slice]
				for at = 1, count do
					local fieldRecord = state.fields[state.ids[state.sliceHeads[slice] + at - 1]]
					if fieldRecord and fieldRecord.value == record.node then
						local fieldStart = fieldRecord.nameStart
						if fieldStart == 0 then
							-- `["covers:find"] = function(...)`: a key that is not a Lua name has no name
							-- span; the block above it sits on the `[` its map entry is anchored to.
							for entry = 1, state.tree:mapCount(parent) do
								if state.tree:mapValue(parent, entry) == record.node then
									local anchor = state.tree:mapAnchor(parent, entry)
									if anchor then fieldStart = state.tokens.arena[anchor].start end
									break
								end
							end
						end
						if fieldStart ~= 0 then
							first, last = annotationText.blockAbove(blocks, list, source, fieldStart)
						end
						break
					end
				end
			end
		end
		record.annotations = annotationText.functionAnnotations(list, first, last, source)
		local types = {}
		local writtenParams = record.annotations.params
		local writtenCount = #writtenParams
		if writtenCount > 0 then local param = writtenParams[1] --[[@as lye.skeleton.Param]]; types[param.name] = param end
		if writtenCount > 1 then local param = writtenParams[2] --[[@as lye.skeleton.Param]]; types[param.name] = param end
		if writtenCount > 2 then local param = writtenParams[3] --[[@as lye.skeleton.Param]]; types[param.name] = param end
		if writtenCount > 3 then local param = writtenParams[4] --[[@as lye.skeleton.Param]]; types[param.name] = param end
		if writtenCount > 4 then
			for paramIndex = 5, writtenCount do
				local param = writtenParams[paramIndex] --[[@as lye.skeleton.Param]]
				types[param.name] = param
			end
		end
		local rawParams = record.rawParams
		local paramCount = #rawParams
		local params = {}
		if paramCount > 0 then
			local param = rawParams[1] --[[@as string ]]
			local written = types[param]
			params[1] = {
				name = param, typeText = written and written.typeText or nil,
				optional = written and written.optional or false,
				noescape = written and written.noescape or false,
			}
		end
		if paramCount > 1 then
			local param = rawParams[2] --[[@as string ]]
			local written = types[param]
			params[2] = {
				name = param, typeText = written and written.typeText or nil,
				optional = written and written.optional or false,
				noescape = written and written.noescape or false,
			}
		end
		if paramCount > 2 then
			local param = rawParams[3] --[[@as string ]]
			local written = types[param]
			params[3] = {
				name = param, typeText = written and written.typeText or nil,
				optional = written and written.optional or false,
				noescape = written and written.noescape or false,
			}
		end
		if paramCount > 3 then
			local param = rawParams[4] --[[@as string ]]
			local written = types[param]
			params[4] = {
				name = param, typeText = written and written.typeText or nil,
				optional = written and written.optional or false,
				noescape = written and written.noescape or false,
			}
		end
		if paramCount > 4 then
			for paramIndex = 5, paramCount do
				local param = rawParams[paramIndex] --[[@as string ]]
				local written = types[param]
				params[paramIndex] = {
					name = param, typeText = written and written.typeText or nil,
					optional = written and written.optional or false,
					noescape = written and written.noescape or false,
				}
			end
		end
		record.params = params
		applyInlineTypes(state.tree, record)
		record.classNode = state.tree:functionBase(record.node) or 0
		if record.classNode == 0 then
			-- `M.f = function(...)` has no dotted function statement to read a base from; the
			-- assignment's target base is the class table the field belongs to.
			local parent = state.tree:parent(record.node) --[[@as integer ]]
			if parent ~= 0 and state.tree:kind(parent) == KIND.assignment
				and rawValue(state.tree, parent) == record.node then
				local target = state.tree:columnAt(parent, C_A) --[[@as integer ]]
				if target ~= 0 and state.tree:columnAt(target, C_KIND) == KIND.index then
					record.classNode = state.tree:columnAt(target, C_A)
				end
			end
		end
		record.bodyStart, record.bodyStop = state.tree:functionInterior(record.node)
		if record.bodyStart == nil then record.bodyStart, record.bodyStop = record.start, record.start - 1 end
		local offset = hash.length()
		putSignature(signature, record)
		record.sigHash = hash.slice(offset, hash.length() - offset)
	end
	---@type table<integer, lye.skeleton.ChildSpan[]>
	local childrenOf = {}
	for index = 1, count do
		local record = functions[index] --[[@as lye.skeleton.FunctionBuild]]
		if record.parent ~= 0 then
			local held = childrenOf[record.parent]
			if not held then held = {}; childrenOf[record.parent] = held end
			local heldList = held --[[@as lye.skeleton.ChildSpan[] ]]
			heldList[#heldList + 1] = {
				bodyStart = record.bodyStart, bodyStop = record.bodyStop, sigHash = record.sigHash,
			}
		end
	end
	for index = 1, count do
		local record = functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local children = childrenOf[index]
		if children then table.sort(children, compareChildSpan) end
		record.bodyHash = hash.tokenDigest(state.tokens, record.bodyStart, record.bodyStop,
			children or {}, children and #children or 0)
		record.annotationHash = hash.annotationDigest(state.tokens, record.bodyStart,
			record.bodyStop, children or {}, children and #children or 0)
	end
	for index = 1, count do
		local record = functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local declarations = record.paramDeclarations
		local paramCount = #declarations
		if paramCount > 0 then state.paramPosition[declarations[1]] = 1 end
		if paramCount > 1 then state.paramPosition[declarations[2]] = 2 end
		if paramCount > 2 then state.paramPosition[declarations[3]] = 3 end
		if paramCount > 3 then state.paramPosition[declarations[4]] = 4 end
		if paramCount > 4 then
			for paramIndex = 5, paramCount do
				state.paramPosition[declarations[paramIndex]] = paramIndex
			end
		end
	end
end

--- The type every `for` control variable has. A control variable has no written annotation and
--- no initializer, so a function-local summary would otherwise answer nil. Lua's numeric `for`
--- hands out numbers; a generic `for` hands out values an iterator produces, which the summary
--- cannot see, so they are unknown (never nil: an iterator may yield a truthy value).
---@return nil
local function buildLoopControlTypes()
	local tree = state.tree
	local map = {}
	local count = tree:kindCount(KIND.forLoop)
	for index = 1, count do
		local loop = tree:kindAt(KIND.forLoop, index)
		local numeric = bit.band(tree:columnAt(loop, C_FLAGS), FLAG.NUMERIC) ~= 0
		local controlType = numeric and "number" or "unknown"
		local controls = tree:controlDeclarationCount(loop)
		for control = 1, controls do
			local declaration = tree:controlDeclarationIdAt(loop, control)
			if declaration ~= 0 then map[declaration] = controlType end
		end
	end
	state.loopVarTypes = map
end

--- Build the module-level local records and the table literals they bind.
local function buildLocals()
	local tree, columns = state.tree, state.columns
	local declarations = state.declarations
	local declarationCount = tree:declarationCount()
	local list, blocks, source = state.annotations, state.blocks, state.text
	local moduleIndex, localByDeclaration = state.moduleIndex, state.localByDeclaration
	local tableByDeclaration, tableIndexByName = state.tableByDeclaration, state.tableIndexByName
	local writes = state.writesByDeclaration
	local locals, tables = state.locals, state.tables
	local localCount, tableCount = 0, 0
	---@type table<string, lye.skeleton.Table>
	local tableByName = {}
	-- Names on one `local a, b` statement share the statement's anchor; their order in it is
	-- what a comma-separated `---@type` list is read against.
	local anchorPositions = {}
	for declaration = 1, declarationCount do
		local row = declarations[declaration]
		if row.depth == 0 and row.qualifier == QUALIFIER.localName then
			local name = state.treeStrings[row.name] --[[@as string ]]
			local value = row.value
			local kind = valueKind(value)
			local requireName = kind == "require" and stringArgument(value) or nil
			local anchor = row.anchor
			local anchorStart = anchor ~= 0 and state.tokens.arena[anchor].start or row.start
			local first, last = annotationText.blockAbove(blocks, list, source, anchorStart)
			local writtenType = annotationText.trailingType(list, source, row.start)
				or annotationText.declarationType(list, first, last)
			local position = row.valuePosition or 0
			if position == 0 and row.anchor ~= 0 then
				position = (anchorPositions[row.anchor] or 0) + 1
				anchorPositions[row.anchor] = position
			end
			if writtenType ~= nil and position > 0 then
				local parts = annotationText.typeParts(writtenType)
				if #parts > 1 and parts[position] ~= nil then writtenType = parts[position] end
			end
			local record = {
				name = name, start = row.start, valueKind = kind,
				requireName = requireName,
				resultPosition = row.valuePosition,
				annotationType = writtenType,
				oneAssignment = false, writes = 0, init = nil, writeExprs = {}, writeOwners = {},
				tableIndex = nil,
				functionIndex = value ~= 0 and state.tree:columnAt(value, C_KIND) == KIND["function"]
					and state.position[value] or nil,
			} --[[@as lye.skeleton.Local]]
			localCount = localCount + 1
			locals[localCount] = record
			moduleIndex[declaration] = localCount
			localByDeclaration[declaration] = record
			writes[declaration] = value ~= 0 and 1 or 0
			if kind == "table" and value ~= 0 then
				local fields = {}
				local fieldSlice = state.tree:columnAt(value, C_A)
				local fieldCount = fieldSlice == 0 and 0 or tree.sliceLengths[fieldSlice]
				for fieldIndex = 1, fieldCount do
					local fieldRecord = tree.ids[tree.sliceHeads[fieldSlice] + fieldIndex - 1]
					local fieldName = state.treeStrings[state.fields[fieldRecord].name]
					if fieldName then fields[#fields + 1] = fieldName end
				end
				-- `{ ["end"] = v }` names a field the same way `{ end = v }` would; the map
				-- entry keeps it for reads, and the module shape has to carry it too.
				for mapIndex = 1, tree:mapCount(value) do
					local mapName = tree:mapName(value, mapIndex)
					if mapName then fields[#fields + 1] = mapName end
				end
				local seen, unique = {}, {}
				for fieldIndex = 1, #fields do
					local fieldName = fields[fieldIndex]
					if not seen[fieldName] then seen[fieldName] = true; unique[#unique + 1] = fieldName end
				end
				fields = unique
				tableCount = tableCount + 1
				local tableRecord = {
					name = name, start = row.start, fields = fields,
					fieldExprs = {}, writes = {}, writeExprs = {}, writeTypes = {},
				}
				tables[tableCount] = tableRecord
				tableByName[name] = tableRecord
				tableIndexByName[name] = tableCount
				tableByDeclaration[declaration] = tableCount
				record.tableIndex = tableCount
			end
			-- A local initialised from a table local is that table: a field write through the
			-- alias (`local one = Point`, `one.x = 1`) is a write on Point's table record, so
			-- the class's field query sees it.
			if kind ~= "table" and value ~= 0
				and state.tree:columnAt(value, C_KIND) == KIND.prefix then
				local baseName = state.treeStrings[state.tree:columnAt(value, C_A)] --[[@as string? ]]
				local aliased = baseName and tableByName[baseName]
				if aliased then
					tableByName[name] = aliased
					local baseIndex = baseName and tableIndexByName[baseName]
					if baseIndex then
						tableIndexByName[name] = baseIndex
						tableByDeclaration[declaration] = baseIndex
						record.tableIndex = baseIndex
					end
				end
			end
		end
	end
	-- A module local may be given its value after the declaration: `local Value` then
	-- `---@class M.Value` above `Value = {}`. The class block makes that assignment the local's
	-- value, so the table gets the record a declaration's initializer would have, and the
	-- class's own writes (`Value.__index = Value`) are collected into it.
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		if (state.ownerOf[id] or 0) == 0 then
			local target = rawTarget(tree, id)
			local value = rawValue(tree, id)
			if target ~= 0 and value ~= 0
				and tree:columnAt(target, C_KIND) == KIND.prefix
				and tree:columnAt(value, C_KIND) == KIND.table then
				local declaration = state.declOf[target]
				local index = declaration ~= 0 and moduleIndex[declaration] or nil
				local record = index and locals[index] or nil
				if record and record.tableIndex == nil then
					-- The annotation run written directly above the assignment: nearest last,
					-- with only whitespace and comment prose between it and the statement.
					local anchorStart = tree:columnAt(target, C_START)
					local low, high, last = 1, #list, 0
					while low <= high do
						local mid = bit.rshift(low + high, 1)
						local item = list[mid]
						if item ~= nil and item.start < anchorStart then last = mid; low = mid + 1
						else high = mid - 1 end
					end
					local carriesClass, cursor = false, anchorStart
					for pos = last, 1, -1 do
						local annotation = list[pos]
						if annotation == nil or annotation.stop >= cursor then break end
						local gap = source:sub(annotation.stop + 1, cursor - 1)
						local commentsOnly = true
						for line in gap:gmatch("([^\n]*)\n?") do
							if line:find("%S") and not line:match("^%s*%-%-") then
								commentsOnly = false
								break
							end
						end
						if not commentsOnly then break end
						if annotation.tag == "alias" then break end
						if annotation.tag == "class" then carriesClass = true; break end
						cursor = annotation.start
					end
					if carriesClass then
						local fields, seen = {}, {}
						local fieldSlice = tree:columnAt(value, C_A)
						local fieldCount = fieldSlice == 0 and 0 or tree.sliceLengths[fieldSlice]
						for fieldIndex = 1, fieldCount do
							local fieldRecord = tree.ids[tree.sliceHeads[fieldSlice] + fieldIndex - 1]
							local fieldName = state.treeStrings[state.fields[fieldRecord].name]
							if fieldName and not seen[fieldName] then
								seen[fieldName] = true
								fields[#fields + 1] = fieldName
							end
						end
						for mapIndex = 1, tree:mapCount(value) do
							local mapName = tree:mapName(value, mapIndex)
							if mapName and not seen[mapName] then
								seen[mapName] = true
								fields[#fields + 1] = mapName
							end
						end
						tableCount = tableCount + 1
						local tableRecord = {
							name = record.name, start = tree:columnAt(target, C_START),
							fields = fields, fieldExprs = {}, writes = {}, writeExprs = {}, writeTypes = {},
						}
						tables[tableCount] = tableRecord
						tableByName[record.name] = tableRecord
						tableIndexByName[record.name] = tableCount
						tableByDeclaration[declaration] = tableCount
						record.tableIndex = tableCount
					end
				end
			end
		end
	end
	-- A local may be declared bare and given its table by an assignment: `local T` then
	-- `if c then T = {}; T.x = 1; function T.go() end end`. The first such literal is the
	-- constructor. Recording it here lets the chunk's field writes and the function statements
	-- attach to the table, and the local's summary answers the built shape instead of `table?`.
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local target = rawTarget(tree, id)
		local value = rawValue(tree, id)
		if target ~= 0 and value ~= 0
			and tree:columnAt(target, C_KIND) == KIND.prefix
			and tree:columnAt(value, C_KIND) == KIND.table then
			local declaration = state.declOf[target]
			if declaration ~= 0 and tableByDeclaration[declaration] == nil then
				local row = declarations[declaration]
				local declaredTable = row and row.value ~= 0 and valueKind(row.value) == "table"
				if row and row.qualifier == QUALIFIER.localName and not declaredTable then
					local localRecord = row.depth == 0 and locals[moduleIndex[declaration]]
						or nil
					local name = localRecord and localRecord.name
						or ("$local:" .. declaration)
					local fields, seen = {}, {}
					local fieldSlice = tree:columnAt(value, C_A)
					local fieldCount = fieldSlice == 0 and 0 or tree.sliceLengths[fieldSlice]
					for fieldIndex = 1, fieldCount do
						local fieldRecord = tree.ids[tree.sliceHeads[fieldSlice] + fieldIndex - 1]
						local fieldName = state.treeStrings[state.fields[fieldRecord].name]
						if fieldName and not seen[fieldName] then
							seen[fieldName] = true
							fields[#fields + 1] = fieldName
						end
					end
					for mapIndex = 1, tree:mapCount(value) do
						local mapName = tree:mapName(value, mapIndex)
						if mapName and not seen[mapName] then
							seen[mapName] = true
							fields[#fields + 1] = mapName
						end
					end
					tableCount = tableCount + 1
					local tableRecord = {
						name = name, start = tree:columnAt(target, C_START),
						fields = fields, fieldExprs = {}, writes = {}, writeExprs = {}, writeTypes = {},
					}
					tables[tableCount] = tableRecord
					tableByDeclaration[declaration] = tableCount
					if localRecord then
						tableByName[name] = tableRecord
						tableIndexByName[name] = tableCount
						localRecord.tableIndex = tableCount
					end
				end
			end
		end
	end
	state.localByName = tableByName
	-- A table a function-local declaration builds has no module name of its own, so it is not a
	-- module table: alias writes and the class fallback do not see it. Its record exists so the
	-- summaries of locals in that function can carry the literal fields and the writes made
	-- before the table is returned (Decision 6).
	for declaration = 1, declarationCount do
		local row = declarations[declaration]
		if row.depth ~= 0
			and row.qualifier == QUALIFIER.localName and row.value ~= 0
			and valueKind(row.value) == "table" then
			local fields = {}
			local fieldSlice = tree:columnAt(row.value, C_A)
			local fieldCount = fieldSlice == 0 and 0 or tree.sliceLengths[fieldSlice]
			for fieldIndex = 1, fieldCount do
				local fieldRecord = tree.ids[tree.sliceHeads[fieldSlice] + fieldIndex - 1]
				local fieldName = state.treeStrings[state.fields[fieldRecord].name]
				if fieldName then fields[#fields + 1] = fieldName end
			end
			for mapIndex = 1, tree:mapCount(row.value) do
				local mapName = tree:mapName(row.value, mapIndex)
				if mapName then fields[#fields + 1] = mapName end
			end
			local seen, unique = {}, {}
			for fieldIndex = 1, #fields do
				local fieldName = fields[fieldIndex]
				if not seen[fieldName] then seen[fieldName] = true; unique[#unique + 1] = fieldName end
			end
			fields = unique
			tableCount = tableCount + 1
			tables[tableCount] = {
				name = "$local:" .. declaration, start = row.start, fields = fields,
				fieldExprs = {}, writes = {}, writeExprs = {}, writeTypes = {},
			}
			tableByDeclaration[declaration] = tableCount
		end
	end
end

--- Encode the module locals' initializers and table fields, now that name refs are known.
local function encodeModuleInits()
	local tree, columns = state.tree, state.columns
	local declarations = state.declarations
	local moduleContext = state.moduleContext
	for declaration = 1, tree:declarationCount() do
		local row = declarations[declaration]
		if row.depth == 0 and row.qualifier == QUALIFIER.localName then
			local value = row.value
			if value ~= 0 then
				local record = state.localByDeclaration[declaration] --[[@as lye.skeleton.Local]]
				expr.defer(value, moduleContext, record, "init")
				local localByName = state.localByName --[[@as table<string, lye.skeleton.Table> ]]
				local tableRecord = localByName[record.name]
				if tableRecord and state.tree:columnAt(value, C_KIND) == KIND.table then
					local fieldSlice = state.tree:columnAt(value, C_A)
					local fieldCount = fieldSlice == 0 and 0 or tree.sliceLengths[fieldSlice]
					local exprs = {}
					local written = 0
					local seen = {}
					for fieldIndex = 1, fieldCount do
						local fieldRecord = tree.ids[tree.sliceHeads[fieldSlice] + fieldIndex - 1]
						local fieldName = state.treeStrings[state.fields[fieldRecord].name]
						if fieldName then
							seen[fieldName] = true
							local fieldValue = state.fields[fieldRecord].value
							written = written + 1
							if fieldValue ~= 0 then
								exprs[written] = 0
								expr.defer(fieldValue, moduleContext, exprs, written)
							else
								exprs[written] = expr.empty(state.pool)
							end
						end
					end
					-- A named field is also a map entry; the record lists each field once, in the
					-- source's order, so the map pass only adds the spellings the slice lacks.
					for mapIndex = 1, tree:mapCount(value) do
						local mapName = tree:mapName(value, mapIndex)
						if mapName and not seen[mapName] then
							seen[mapName] = true
							local mapValue = tree:mapValue(value, mapIndex) or 0
							written = written + 1
							if mapValue ~= 0 then
								exprs[written] = 0
								expr.defer(mapValue, moduleContext, exprs, written)
							else
								exprs[written] = expr.empty(state.pool)
							end
						end
					end
					tableRecord.fieldExprs = exprs
				end
			end
		end
	end
end

--- Create one context per function, now that module locals and parameters are known.
local function buildContexts()
	local contexts = state.contexts
	local functions = state.functions
	state.moduleContext = newContext(state.position, 0, {}, nil, state.moduleIndex,
		state.writesByDeclaration, state.writeNodesByDeclaration)
	for index = 1, #functions do
		local record = functions[index]
		local params = {}
		local declarations = record.paramDeclarations
		local paramCount = #declarations
		if paramCount > 0 then params[declarations[1]] = 1 end
		if paramCount > 1 then params[declarations[2]] = 2 end
		if paramCount > 2 then params[declarations[3]] = 3 end
		if paramCount > 3 then params[declarations[4]] = 4 end
		if paramCount > 4 then
			for paramIndex = 5, paramCount do
				params[declarations[paramIndex]] = paramIndex
			end
		end
		contexts[index] = newContext(state.position, index, params, record.locals,
			state.moduleIndex, state.writesByDeclaration, state.writeNodesByDeclaration)
	end
end

---@param declaration integer
---@return boolean
local function isLocal(declaration)
	local qualifier = state.declarations[declaration].qualifier
	return qualifier == QUALIFIER.localName or qualifier == QUALIFIER.param
		or qualifier == QUALIFIER.loop
end

--- Record the global write one assignment target makes, if it is one. Both the full build and
--- the body patch use this rule, so a patched `globals` list always equals a cold build's.
---@param state lye.skeleton.State
---@param tree lye.Tree
---@param target integer
---@param value integer
---@param out lye.skeleton.Global[]
---@return nil
local function addGlobal(state, tree, target, value, out)
	if target == 0 or tree:columnAt(target, C_KIND) ~= KIND.prefix then return end
	local nameId = tree:columnAt(target, C_A)
	local name = nameId ~= 0 and state.treeStrings[nameId] or nil
	if not name then return end
	local declaration = state.declOf[target]
	if declaration ~= 0 and isLocal(declaration) then return end
	local isStatement = value ~= 0
		and tree:columnAt(value, C_KIND) == KIND["function"]
		and bit.band(tree:columnAt(value, C_FLAGS), FLAG.FUNCTION_STATEMENT) ~= 0
	local targetStart = tree:columnAt(target, C_START)
	local earlier = state.localByName --[[@as table<string, lye.skeleton.Table> ]][name]
	if not isStatement and not (earlier and earlier.start and earlier.start < targetStart) then
		out[#out + 1] = { name = name, start = targetStart }
	end
end

--- The global writes one assignment statement makes, over every target it names.
---@param state lye.skeleton.State
---@param tree lye.Tree
---@param id integer
---@param out lye.skeleton.Global[]
---@return nil
local function assignmentGlobals(state, tree, id, out)
	local value = rawValue(tree, id)
	local count = rawTargetCount(tree, id)
	if count == 0 then
		addGlobal(state, tree, rawTarget(tree, id), value, out)
		return
	end
	for index = 1, count do
		addGlobal(state, tree, rawTargetAt(tree, id, index), value, out)
	end
end

--- The `---@type` annotation written on the same line as, or directly above, a statement.
--- Only that statement owns it: a block above a later statement or a `---@type` after the
--- statement is not a candidate, so a nearby annotation cannot leak onto unrelated writes.
---@param statementStart integer
---@return string?
local function writeAnnotationType(statementStart)
	local trailing = annotationText.trailingType(state.annotations, state.text, statementStart)
	if trailing then return trailing end
	local first, last = annotationText.blockAbove(state.blocks, state.annotations, state.text, statementStart)
	return annotationText.declarationType(state.annotations, first, last)
end

--- The `---@type` a local declaration owns, module or function scoped. The soft evaluator reads
--- it from a function-local summary, so a local annotated on its own statement is not typed by
--- its initializer alone (`---@type process.Child` above `local child = {...}`).
---@param current lye.skeleton.State
---@param declaration integer
---@return string?
local function localAnnotationType(current, declaration)
	local row = current.declarations and current.declarations[declaration]
	if not row then return nil end
	local written = annotationText.trailingType(current.annotations, current.text, row.start)
	if not written then
		local anchor = row.anchor
		local anchorStart = anchor ~= 0 and current.tokens.arena[anchor].start or row.start
		local first, last = annotationText.blockAbove(current.blocks, current.annotations, current.text, anchorStart)
		written = annotationText.declarationType(current.annotations, first, last)
	end
	-- `---@type A, B` gives each name of `local a, b` its own type. The first name needs the
	-- split too: reading the whole list as one type made `A[]` in `---@type A[], B[]?` an
	-- unresolved name shaped like the list.
	local position = row.valuePosition or 0
	if position == 0 and row.anchor ~= 0 then
		-- One `local a, b` statement shares its anchor across the names, in source order, so a
		-- declaration without a recorded value position still knows which list entry it is.
		local list = current.declarations
		for id = 1, declaration do
			local held = list[id]
			if held and held.anchor == row.anchor then position = position + 1 end
		end
	end
	if written ~= nil and position > 0 then
		local parts = annotationText.typeParts(written)
		if #parts > 1 and parts[position] ~= nil then written = parts[position] end
	end
	return written
end
state.localTypeAt = localAnnotationType

--- Whether an assignment runs inside a branch or loop relative to its function body.
--- @param id integer assignment node
--- @param owner integer function index, 0 for the module body
--- @return boolean
local function isConditionalWrite(id, owner)
	local writeStart = state.tree:start(id)
	local ownerNode = owner ~= 0 and (state.functions[owner] --[[@as lye.skeleton.FunctionBuild]]).node or 0
	local conditionalKinds = CONDITIONAL_KINDS
	for kindIndex = 1, #conditionalKinds do
		local nodeKind = conditionalKinds[kindIndex]
		for at = 1, state.tree:kindCount(nodeKind) do
			local container = state.tree:kindAt(nodeKind, at)
			local containerStart = state.tree:start(container)
			local containerStop = state.tree:stop(container)
			if writeStart > containerStart and writeStart <= containerStop
				and not (ownerNode ~= 0 and ownerNode > containerStart
					and ownerNode <= containerStop) then
				return true
			end
		end
	end
	return false
end

--- Record one candidate field write (`base.name = value`, `base` a function-local) in its
--- function's list. The base and value roots are encoded by the next `expr.flush`.
---@param record lye.skeleton.FunctionBuild|lye.skeleton.Function the owning function
---@param context lye.skeleton.ExprContext the owning function's encode context
---@param fieldName string
---@param base integer base prefix node
---@param value integer value node
---@param statementStart integer the assignment's start, where a `---@type` on it is read
---@return nil
local function addFieldWrite(record, context, fieldName, base, value, statementStart)
	local list = record.fieldWrites
	if not list then
		list = {}
		record.fieldWrites = list
	end
	local write = {
		name = expr.noteText(state, fieldName), base = 0, value = 0,
		typeText = writeAnnotationType(statementStart),
	}
	list[#list + 1] = write
	expr.defer(base, context, write, "base")
	expr.defer(value, context, write, "value")
end

-- Scratch roots for `fieldWritesHash`; reset by count, never shrunk.
local hashRootScratch = {}

--- The content hash of one function's candidate field writes: names, base and value roots and
--- written types. A signature input moves when it does.
---@param store lye.skeleton.Columns
---@param index integer function index
---@return number
local function fieldWritesHash(store, index)
	local count = store.fieldWriteCount[index - 1]
	if count == 0 then return 0 end
	local start = store.fieldWriteStart[index - 1]
	local roots = hashRootScratch
	local lo, hi = 0, 0
	local stringHashes = state.stringHashes
	for at = 0, count - 1 do
		local slot = start + at
		roots[at * 2 + 1] = store.fieldWriteBase[slot]
		roots[at * 2 + 2] = store.fieldWriteValue[slot]
		lo = mixLow(stringHashes[store.fieldWriteName[slot]] --[[@as integer ]], lo)
		local typeText = store.fieldWriteType[slot + 1]
		hi = mixHigh(typeText and hash.textHash(typeText) or 0, hi)
	end
	local rootHash = expr.hashRoots(state, state.pool, roots, count * 2)
	return (rootHash + (lo % 67108864) * 67108864 + hi % 67108864) % 2 ^ 52
end

--- The candidate field-write builders, one upvalue for `skeleton.update`.
local fieldWriteBuild = { add = addFieldWrite, hash = fieldWritesHash }

--- Assignments: writes, exports, globals and captured module locals.
local function buildAssignments()
	local tree = state.tree
	local declarations = state.declarations
	local contexts = state.contexts
	local moduleContext = state.moduleContext
	local tableByDeclaration = state.tableByDeclaration
	local capturedDeclarations = {}
	local readCaptured = {}
	--- The function body a declaration belongs to, as a position in `state.functions`.
	---@param declaration integer
	---@return integer
	local function declarationOwner(declaration)
		local row = declarations[declaration]
		if not row then return 0 end
		local functionNode = row.functionNode or 0
		return functionNode ~= 0 and (state.position[functionNode] or 0) or 0
	end
	-- A read from a nested function captures the declaration just as a write does, but the
	-- assignment walk below sees only writes. A chunk-body block local is no module local, so a
	-- read-only capture had no record at all: the signature layer could not type the child's
	-- upvalue and answered `any`. Mark those declarations and record their initializer as the
	-- capture's first write, which is the value a nested function reads. Files whose chunk has
	-- no such declaration skip both walks.
	local hasBlockInitializer = false
	for declaration = 1, tree:declarationCount() do
		local row = declarations[declaration]
		if row and (row.functionNode or 0) == 0 and row.depth ~= 0
			and isLocal(declaration) and state.localByDeclaration[declaration] == nil
			and (row.value or 0) ~= 0 then
			hasBlockInitializer = true
			break
		end
	end
	if hasBlockInitializer then
		for at = 1, tree:kindCount(KIND.prefix) do
			local node = tree:kindAt(KIND.prefix, at)
			local declaration = tree.binding[node]
			if declaration ~= 0 and isLocal(declaration)
				and state.localByDeclaration[declaration] == nil then
				local row = declarations[declaration]
				if row and (row.functionNode or 0) == 0 then
					local owner = state.ownerOf[node]
					if owner ~= declarationOwner(declaration) then capturedDeclarations[declaration] = true end
				end
			end
		end
		for declaration = 1, tree:declarationCount() do
			if capturedDeclarations[declaration] and state.localByDeclaration[declaration] == nil
				and state.captureByDeclaration[declaration] == nil then
				local row = declarations[declaration]
				if row and (row.functionNode or 0) == 0 and (row.value or 0) ~= 0 then
					local capture = { owners = {}, writes = {}, starts = {} }
					capture.writes[1] = 0
					capture.owners[1] = 0
					capture.starts[1] = row.start
					expr.defer(row.value, moduleContext, capture.writes, 1)
					state.captureByDeclaration[declaration] = capture
				end
			end
		end
	end
	-- A read from a nested function captures a function-local declaration just as a write
	-- from one does. Mark only those declarations: module locals already resolve through the
	-- file-local summary, and adding captures for every read would duplicate that table.
	for _, readKind in ipairs({ KIND.prefix }) do
		for at = 1, state.tree:kindCount(readKind) do
			local node = state.tree:kindAt(readKind, at)
			-- A declaration or assignment target is a write and the assignment walk records it;
			-- only a plain read is what this loop adds.
			local declaration = state.declOf[node] or 0
			if declaration == 0 then declaration = state.tree.binding[node] end
			if declaration ~= 0 and isLocal(declaration) then
				local row = declarations[declaration]
				if row and state.localByDeclaration[declaration] == nil
					and (row.functionNode or 0) ~= 0
					and state.ownerOf[node] ~= declarationOwner(declaration) then
					capturedDeclarations[declaration] = true
					readCaptured[declaration] = true
				end
			end
		end
	end
	for declaration = 1, tree:declarationCount() do
		if readCaptured[declaration] and state.captureByDeclaration[declaration] == nil then
			local row = declarations[declaration]
			if row and state.localByDeclaration[declaration] == nil
				and (row.functionNode or 0) ~= 0 and (row.value or 0) ~= 0 then
				local owner = declarationOwner(declaration)
				local initOwner = row.functionNode or 0
				local initContext = initOwner ~= 0 and contexts[initOwner] or moduleContext
				local capture = { owners = {}, writes = {}, starts = {} }
				capture.writes[1] = 0
				capture.owners[1] = owner
				capture.starts[1] = row.start
				expr.defer(row.value, initContext, capture.writes, 1)
				state.captureByDeclaration[declaration] = capture
			end
		end
	end
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local target = rawTarget(state.tree, id)
		if target ~= 0 and state.tree:columnAt(target, C_KIND) == KIND.prefix then
			local declaration = state.declOf[target]
			if declaration ~= 0 and isLocal(declaration) then
				local owner = state.ownerOf[id] --[[@as integer ]]
				if owner ~= declarationOwner(declaration) then capturedDeclarations[declaration] = true end
			end
		end
	end
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local target = rawTarget(state.tree, id)
		local value = rawValue(state.tree, id)
		if target ~= 0 then
			local targetKind = state.tree:columnAt(target, C_KIND)
			local owner = state.ownerOf[id] --[[@as integer ]]
			local context = (owner ~= 0 and contexts[owner] or moduleContext) --[[@as lye.skeleton.ExprContext ]]
			if targetKind == KIND.prefix then
				local nameId = state.tree:columnAt(target, C_A)
				if nameId ~= 0 then
					local name = state.treeStrings[nameId]
					local declaration = state.declOf[target]
					if declaration ~= 0 and isLocal(declaration) then
						state.writesByDeclaration[declaration] =
							(state.writesByDeclaration[declaration] or 0) + 1
						if value ~= 0 then
							local nodes = state.writeNodesByDeclaration[declaration]
							if not nodes then
								nodes = {}
								state.writeNodesByDeclaration[declaration] = nodes
							end
							nodes[#nodes + 1] = { node = value, start = state.tree:columnAt(target, C_START) }
						end
						local localRecord = state.localByDeclaration[declaration]
						if localRecord and localRecord.functionIndex == nil and value ~= 0
							and state.tree:columnAt(value, C_KIND) == KIND["function"] then
							-- `f = function(...)` gives the local the same function link
							-- `local function f` has, so a body check reads its declared callable.
							localRecord.functionIndex = state.position[value] or nil
						end
						if value ~= 0 and localRecord then
							local list = state.writeExprsByDeclaration[declaration]
							if not list then
								list = {}
								state.writeExprsByDeclaration[declaration] = list
							end
							local item = {
								owner = owner, start = state.tree:columnAt(target, C_START),
							}
							list[#list + 1] = item
							expr.defer(value, context, item, "expr")
						end
						if value ~= 0 and capturedDeclarations[declaration] then
							local capture = state.captureByDeclaration[declaration]
							if not capture then
								capture = { owners = {}, writes = {}, starts = {} }
								state.captureByDeclaration[declaration] = capture
								-- A declaration inside a function is not a module local: its
								-- initializer is one of the values the name can hold (decision 8),
								-- and a closure's self-referential write alone would be a cycle.
								local initRow = state.declarations[declaration]
								if initRow and initRow.depth ~= 0 then
									local init = initRow.value or 0
									if init ~= 0 then
										local initOwner = initRow.functionNode or 0
										local initContext = initOwner ~= 0
											and contexts[initOwner] or moduleContext
										capture.writes[1] = 0
										capture.owners[1] = declarationOwner(declaration)
										capture.starts[1] = initRow.start
										expr.defer(init, initContext, capture.writes, 1)
									end
								end
							end
							local slot = #capture.writes + 1
							capture.writes[slot] = 0
							capture.owners[slot] = owner
							capture.starts[slot] = state.tree:columnAt(target, C_START)
							expr.defer(value, context, capture.writes, slot)
						end
					else
						addGlobal(state, state.tree, target, value, state.globals)
					end
				end
			elseif targetKind == KIND.index and owner ~= 0 and value ~= 0 then
				local field = state.tree:columnAt(target, C_B)
				local key = field == 0 and state.tree:columnAt(target, C_C) or 0
				local base = state.tree:columnAt(target, C_A)
				if (field ~= 0 or key ~= 0) and base ~= 0
					and state.tree:columnAt(base, C_KIND) == KIND.prefix then
					local baseName = state.treeStrings[state.tree:columnAt(base, C_A)]
					local baseDeclaration = state.declOf[base]
					local declaration = baseDeclaration ~= 0 and state.declarations[baseDeclaration]
					if baseName and declaration then
						local fieldName = field ~= 0 and state.treeStrings[field] or nil
						local index = tableByDeclaration[baseDeclaration]
						local tableRecord = index and state.tables[index]
						if not fieldName then
							-- `t[key] = value` names no field: the table's key set is runtime data.
							if tableRecord then tableRecord.dynamicWrites = true end
						elseif declaration.depth ~= 0 then
						-- A write through a function-local base is a candidate class field whatever
						-- the local's initializer is; the signature layer soft-evaluates the base to
						-- decide whether it holds the class. The candidate lives in its function's
						-- slice so an update rebuilds only the dirty function's writes.
						addFieldWrite(state.functions[owner] --[[@as lye.skeleton.FunctionBuild]], context, fieldName, base, value,
							state.tree:columnAt(id, C_START) --[[@as integer ]])
						if tableRecord then
						local fieldWrites = context.fieldWrites --[[@as table<integer, { field: string, node: integer, learned: boolean?, typeText: string?, conditional: boolean? }[]> ]]
						local list = fieldWrites[baseDeclaration]
						if not list then
							list = {}
							fieldWrites[baseDeclaration] = list
						end
						-- A write inside a branch or loop is not a field every constructed value
						-- carries, so the constructor's shape stays a union of the init and these
						-- values instead of a definite object. Statements are not nested by tree
						-- parent, so containment is decided by the conditional node's span; a
						-- function declared inside that span keeps its own body straight-line.
						local conditional = isConditionalWrite(id, owner)
						local entry = {
							field = fieldName, node = value,
							learned = baseName ~= state.treeStrings[declaration.name],
							typeText = writeAnnotationType(state.tree:columnAt(id, C_START)),
							conditional = conditional,
						}
						list[#list + 1] = entry
						end
						else
							-- A module-local table written from a closure: the closure may never
							-- run, so the write is a learned field of the table, optional like any
							-- other value-learning write. The candidate also tells the body
							-- checker what the call teaches the caller.
							addFieldWrite(state.functions[owner] --[[@as lye.skeleton.FunctionBuild]], context, fieldName, base, value,
								state.tree:columnAt(id, C_START) --[[@as integer ]])
							if tableRecord then
								-- A field the literal already declares (or a definite write already
								-- gave) is present whatever the closure does: the write joins its
								-- value but does not make the read optional. A field only this
								-- closure writes is a learned, optional one.
								local present = false
								for fieldIndex = 1, #tableRecord.fields do
									if tableRecord.fields[fieldIndex] == fieldName then present = true; break end
								end
								if not present then
									for writeIndex = 1, #tableRecord.writes do
										if tableRecord.writes[writeIndex] == fieldName
											and not (tableRecord.writeLearned and tableRecord.writeLearned[writeIndex])
											and not (tableRecord.writeConditional and tableRecord.writeConditional[writeIndex]) then
											present = true
											break
										end
									end
								end
								local slot = #tableRecord.writes + 1
								tableRecord.writes[slot] = fieldName
								tableRecord.writeExprs[slot] = 0
								expr.defer(value, context, tableRecord.writeExprs, slot)
								if not tableRecord.writeTypes then tableRecord.writeTypes = {} end
								tableRecord.writeTypes[slot] =
									writeAnnotationType(state.tree:columnAt(id, C_START))
								if not present then
									if not tableRecord.writeLearned then tableRecord.writeLearned = {} end
									tableRecord.writeLearned[slot] = true
								end
							end
						end
					end
				end
			elseif targetKind == KIND.index and owner == 0 and value ~= 0 then
				local field = state.tree:columnAt(target, C_B)
				local key = field == 0 and state.tree:columnAt(target, C_C) or 0
				local base = state.tree:columnAt(target, C_A)
				if (field ~= 0 or key ~= 0) and base ~= 0
					and state.tree:columnAt(base, C_KIND) == KIND.prefix then
					local baseName = state.treeStrings[state.tree:columnAt(base, C_A)]
					local localByName = state.localByName --[[@as table<string, lye.skeleton.Table> ]]
					local tableRecord = baseName and localByName[baseName]
					if tableRecord then
						local fieldName = field ~= 0 and state.treeStrings[field] or nil
						if not fieldName then
							-- A computed key writes a field no name records; the module table's
							-- shape is then open rather than missing the members it holds.
							tableRecord.dynamicWrites = true
						else
						local export = {
							base = baseName, field = fieldName,
							valueKind = valueKind(value),
							functionIndex = state.tree:columnAt(value, C_KIND) == KIND["function"]
								and state.position[value] or nil,
						}
						state.exports[#state.exports + 1] = export
						expr.defer(value, context, export, "expr")
						local seen = false
						local seenIndex = 0 --[[@as integer ]]
						for writtenIndex, written in ipairs(tableRecord.writes) do
							if written == export.field then seen, seenIndex = true, writtenIndex; break end
						end
						if seen and state.tree:columnAt(value, C_KIND) == KIND.literal
							and state.treeStrings[state.tree:columnAt(value, C_A)] == "nil" then
							if not tableRecord.writeNil then tableRecord.writeNil = {} end
							tableRecord.writeNil[seenIndex] = true
						end
						if not seen then
							tableRecord.writes[#tableRecord.writes + 1] = export.field
							tableRecord.writeExprs[#tableRecord.writeExprs + 1] = 0
							expr.deferAlias(tableRecord.writeExprs, #tableRecord.writeExprs)
							if not tableRecord.writeTypes then tableRecord.writeTypes = {} end
							tableRecord.writeTypes[#tableRecord.writes] =
								writeAnnotationType(state.tree:columnAt(id, C_START))
							if isConditionalWrite(id, owner) then
								if not tableRecord.writeConditional then tableRecord.writeConditional = {} end
								tableRecord.writeConditional[#tableRecord.writes] = true
							end
						end
						do
							-- A write through an alias (`local one = Point`, `one.x = 1`) is a value
							-- learning a field, not the class table's own statement: its read is
							-- optional. A direct write on the table stays definite.
							if baseName ~= tableRecord.name then
								if not tableRecord.writeLearned then tableRecord.writeLearned = {} end
								tableRecord.writeLearned[#tableRecord.writes] = true
							end
						end
						end
						end
					end
				end
			end
			-- A multiple assignment writes every target it names, not only the first: a global
			-- written as `x, y = f()` is a global write of both names.
			local targetCount = rawTargetCount(state.tree, id)
			if targetCount > 1 then
				for targetIndex = 2, targetCount do
					addGlobal(state, state.tree, rawTargetAt(state.tree, id, targetIndex), value,
						state.globals)
				end
			end
		end
	-- A multiple assignment writes every target it names: `module.a, module.b = 1, 2` exports
	-- both fields, not only the first. The paired list is what the parser stores for the names
	-- past the written values (`module.a, module.b = f()` shares f's results by position).
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		if state.ownerOf[id] == 0 and rawTargetCount(state.tree, id) > 1 then
			for targetIndex = 2, rawTargetCount(state.tree, id) do
				local target = rawTargetAt(state.tree, id, targetIndex)
				local value = state.tree:targetValueAt(id, targetIndex) or 0
				if target ~= 0 and value ~= 0
					and state.tree:columnAt(target, C_KIND) == KIND.index then
					local field = state.tree:columnAt(target, C_B)
					local base = state.tree:columnAt(target, C_A)
					if field ~= 0 and base ~= 0
						and state.tree:columnAt(base, C_KIND) == KIND.prefix then
						local baseName = state.treeStrings[state.tree:columnAt(base, C_A)]
						local localByName = state.localByName --[[@as table<string, lye.skeleton.Table> ]]
						local tableRecord = baseName and localByName[baseName]
						if tableRecord then
							local fieldName = state.treeStrings[field]
							local export = {
								base = baseName, field = fieldName, valueKind = valueKind(value),
								functionIndex = state.tree:columnAt(value, C_KIND) == KIND["function"]
									and state.position[value] or nil,
							}
							state.exports[#state.exports + 1] = export
							expr.defer(value, moduleContext, export, "expr")
							local seen = false
							for _, written in ipairs(tableRecord.writes) do
								if written == fieldName then seen = true; break end
							end
							if not seen then
								tableRecord.writes[#tableRecord.writes + 1] = fieldName
								tableRecord.writeExprs[#tableRecord.writeExprs + 1] = 0
								expr.deferAlias(tableRecord.writeExprs, #tableRecord.writeExprs)
								if not tableRecord.writeTypes then tableRecord.writeTypes = {} end
								tableRecord.writeTypes[#tableRecord.writes] =
									writeAnnotationType(state.tree:columnAt(id, C_START))
							end
						end
					end
				end
			end
		end
	end
	-- A plain function statement (`function f(...)`) is the write half of a forward declaration
	-- (`local f; function f() end`): the parser resolved its name to that declaration, but it is a
	-- function node, not an assignment node, so the walk above never records it.
	-- `functionNodes` is reused across builds and only its first `functionCount` entries belong
	-- to this tree: the table keeps the previous, possibly longer build's tail, and a stale node
	-- id indexes this tree's columns out of range.
	local functionNodes = state.functionNodes
	for at = 1, state.functionCount do
		local node = functionNodes[at] --[[@as integer ]]
		if bit.band(state.tree:columnAt(node, C_FLAGS), FLAG.FUNCTION_STATEMENT) ~= 0 then
			local declaration = state.tree.binding[node]
			if declaration ~= 0 and isLocal(declaration)
				and state.localByDeclaration[declaration] then
				local owner = state.ownerOf[node]
				if owner ~= declarationOwner(declaration) then capturedDeclarations[declaration] = true end
				state.writesByDeclaration[declaration] =
					(state.writesByDeclaration[declaration] or 0) + 1
				local statementLocal = state.localByDeclaration[declaration]
				if statementLocal and statementLocal.functionIndex == nil
					and state.writesByDeclaration[declaration] == 1 then
					statementLocal.functionIndex = state.position[node]
				end
				local context = (owner ~= 0 and contexts[owner] or moduleContext) --[[@as lye.skeleton.ExprContext ]]
				local start = state.tree:columnAt(node, C_START)
				local list = state.writeExprsByDeclaration[declaration]
				if not list then
					list = {}
					state.writeExprsByDeclaration[declaration] = list
				end
				local item = { owner = owner, start = start }
				list[#list + 1] = item
				expr.defer(node, context, item, "expr")
				if capturedDeclarations[declaration] then
					local capture = state.captureByDeclaration[declaration]
					if not capture then
						capture = { owners = {}, writes = {}, starts = {} }
						state.captureByDeclaration[declaration] = capture
					end
					local slot = #capture.writes + 1
					capture.writes[slot] = 0
					capture.owners[slot] = owner
					capture.starts[slot] = start
					expr.defer(node, context, capture.writes, slot)
				end
			end
		end
	end
	table.sort(state.exports, compareExports)
end


--- The value node of a module-level local declaration.

--- The `(module, field path)` a value is imported from through `require`, or nil.
---@param node integer
---@param depth integer
---@return string?
---@return string[]?
local function requireImportOf(node, depth)
	if node == 0 or depth > 8 then return nil end
	local columns = state.columns
	local kind = state.tree:columnAt(node, C_KIND)
	if kind == KIND.call then
		if state.tree:columnAt(node, C_B) == ast.STR.require then
			local args = state.tree:columnAt(node, C_D)
			if args ~= 0 and state.sliceLengths[args] >= 1 then
				local argument = state.ids[state.sliceHeads[args]]
				if state.tree:columnAt(argument, C_KIND) == KIND.string then
					local name = state.treeStrings[state.tree:columnAt(argument, C_A)]
					if name then return name, {} end
				end
			end
		end
		return nil
	elseif kind == KIND.index then
		local base = state.tree:columnAt(node, C_A)
		local module, path = requireImportOf(base, depth + 1)
		if not module then return nil end
		local field
		local direct = state.tree:columnAt(node, C_B)
		if direct ~= 0 then
			field = state.treeStrings[direct]
		else
			local key = state.tree:columnAt(node, C_C)
			if key ~= 0 and state.tree:columnAt(key, C_KIND) == KIND.string then
				field = state.treeStrings[state.tree:columnAt(key, C_A)]
			end
		end
		if not field then return nil end
		local nextPath = {}
		for index = 1, #path do nextPath[index] = path[index] end
		nextPath[#nextPath + 1] = field
		return module, nextPath
	elseif kind == KIND.prefix then
		local declaration = state.declOf[node]
		if declaration == 0 then return nil end
		local row = state.declarations[declaration]
		if row and row.value ~= 0 then return requireImportOf(row.value, depth + 1) end
	end
	return nil
end

--- Field names of a written index target, or nil for a computed key.
---@param target integer
---@return string?
local function writtenFieldOf(target)
	local columns = state.columns
	local direct = state.tree:columnAt(target, C_B)
	if direct ~= 0 then return state.treeStrings[direct] end
	local key = state.tree:columnAt(target, C_C)
	if key ~= 0 and state.tree:columnAt(key, C_KIND) == KIND.string then
		return state.treeStrings[state.tree:columnAt(key, C_A)]
	end
	return nil
end

--- Writes to fields of a value imported through `require`: `Methods.union = union` where
--- `Methods` came from another module. Keyed by the exporting module and the field path to the
--- table, so the signature workspace can merge the writes from every file that extends it.
local function buildImportWrites()
	local tree, columns = state.tree, state.columns
	---@type lye.skeleton.ImportWrite[]
	local imports = {}
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local target = rawTarget(tree, id)
		if target ~= 0 and state.tree:columnAt(target, C_KIND) == KIND.index then
			local module, path = requireImportOf(state.tree:columnAt(target, C_A), 0)
			if module then
				local field = writtenFieldOf(target)
				local value = rawValue(tree, id)
				if field and value ~= 0 then
					local owner = state.ownerOf[id] or 0
					local record = {
						module = module, path = table.concat(path, "\0"), field = field, owner = owner,
					}
					local context = owner ~= 0 and state.contexts[owner] or state.moduleContext
					expr.defer(value, context, record, "expr")
					imports[#imports + 1] = record
				end
			end
		end
	end
	-- Function statements on an imported table extend it exactly like the assignment form:
	-- `function M.m()` / `function M:m()` is `M.m = function ... end`. The assignment loop above
	-- never sees them, so a module's methods were invisible to the exporting module's class.
	for index = 1, state.functionCount do
		local record = state.functions[index] --[[@as lye.skeleton.FunctionBuild]]
		-- Only a function statement has a base in its own name; the assignment form's function
		-- literal gets one from its target and was already recorded above.
		local base = state.tree:functionBase(record.node) or 0
		if base ~= 0 then
			local module, path = requireImportOf(base, 0)
			local field = record.name and record.name:match("([^%.:]+)$")
			if module and field then
				local parent = record.parent or 0
				local write = {
					module = module, path = table.concat(path, "\0"), field = field, owner = parent,
				}
				local context = parent ~= 0 and state.contexts[parent] or state.moduleContext
				expr.defer(record.node, context, write, "expr")
				imports[#imports + 1] = write
			end
		end
	end
	state.importWrites = imports
end

--- Classes: annotations, `setmetatable`, `__index`, `self.x` writes and constructors.
local function buildClasses()
	local tree, columns = state.tree, state.columns
	---@type table<string, lye.skeleton.Class>
	local classMap = {}
	---@type lye.skeleton.Class[]
	local classOrder = {}
	---@param name string
	---@return lye.skeleton.Class
	local function classRecord(name)
		local record = classMap[name]
		if not record then
			record = {
				name = name, declaredBy = nil, interface = nil, fields = {}, selfWrites = {},
				generics = {}, parents = {}, parentStarts = {}, parentStops = {},
				index = nil, operators = {}, constructorIndex = {},
			} --[[@as lye.skeleton.Class]]
			classMap[name] = record
			classOrder[#classOrder + 1] = record
		end
		return record
	end
	local pendingDeprecated = false
	---@param annotation lye.doc.Annotation
	---@param fallback string
	---@return string
	local function writtenClassName(annotation, fallback)
		local raw = state.text:sub(annotation.start, annotation.stop)
		return raw:match("@class%s+([%w_%._%-%*]+)") or fallback
	end
	for _, annotation in ipairs(state.annotations) do
		if annotation.tag == "class" and annotation.name then
			local className = annotation.name
			local class = classRecord(writtenClassName(annotation, className))
			class.start = annotation.start
			class.stop = annotation.stop
			class.declaredBy = "annotation"
			if annotation.interface then class.interface = true end
			class.generics, class.parents, class.parentStarts, class.parentStops =
				annotationText.classShape(annotation, state.text)
		elseif annotation.tag == "operator" then
			local class = classOrder[#classOrder]
			if class and class.declaredBy == "annotation" then
				local written = annotationText.trimText(annotation.typeText or annotation.type or annotation.text or "")
				local op, params, result = written:match("^([%w_]+)%s*%((.-)%)%s*:%s*(.+)$")
				if op then
					class.operators[#class.operators + 1] = {
						op = op, paramText = annotationText.trimText(params or ""), typeText = annotationText.trimText(result),
					}
				else
					local bare, value = written:match("^([%w_]+)%s*:%s*(.+)$")
					if bare then
						class.operators[#class.operators + 1] = {
							op = bare, paramText = "", typeText = annotationText.trimText(value),
						}
					end
				end
			end
		elseif annotation.tag == "deprecated" then
			pendingDeprecated = true
		elseif annotation.tag == "field" and annotation.name then
			local class = classOrder[#classOrder]
			if class and class.declaredBy == "annotation" then
				local name = annotation.name
				local typeText = annotation.typeText or annotation.type or ""
				local optional = annotationText.annotationOptional(annotation)
				-- The doc reader splits `x? T` into its name and leaves the marker on the type
				-- text; the field's type is T, with the optionality recorded separately.
				if typeText:sub(1, 1) == "?" then
					typeText = typeText:sub(2):gsub("^%s+", "")
					optional = true
				end
				local bracketed = name:sub(1, 1) == "[" and name:sub(-1) == "]"
				local quoted
				if bracketed then
					local inside = name:sub(2, -2)
					quoted = inside:match('^%s*"(.*)"%s*$') or inside:match("^%s*'(.*)'%s*$")
				end
				if bracketed and quoted == nil then
					class.index = {
						keyText = name:sub(2, -2), valueText = typeText,
						total = annotation.total or nil,
						start = annotation.start, stop = annotation.stop,
					}
				else
					if quoted ~= nil then name = quoted end
					class.fields[#class.fields + 1] = {
						name = name, type = typeText, optional = optional,
						visibility = annotation.visibility, const = annotation.const or false,
						deprecated = pendingDeprecated,
					}
					pendingDeprecated = false
				end
			end
		end
	end
	-- The annotations written directly above an offset: the parser's own test, nearest last, with
	-- only whitespace allowed between them and the offset. A blank line or code ends the run, so
	-- a block separated from every declaration binds to nothing.
	-- Whether a run of lines holds only whitespace or doc-comment prose: the description lines a
	-- writer puts between the tags of one block. Code or a blank line ends the run.
	---@param source string
	---@param from integer
	---@param to integer
	---@return boolean
	local function gapIsComments(source, from, to)
		if from > to then return true end
		local at = from
		while at <= to do
			local newline = source:find("\n", at, true)
			local lineEnd = newline and newline <= to and newline or (to + 1)
			local line = source:sub(at, lineEnd - 1)
			if line:find("%S") and not line:match("^%s*%-%-") then return false end
			if newline and newline <= to then at = newline + 1 else break end
		end
		return true
	end
	---@param list lye.doc.Annotation[]
	---@param source string
	---@param offset integer
	---@return integer first
	---@return integer last
	local function annotationsAbove(list, source, offset)
		local low, high, last = 1, #list, 0
		while low <= high do
			local mid = bit.rshift(low + high, 1)
			local middle = list[mid] --[[@as lye.doc.Annotation]]
			if middle.start < offset then
				last = mid
				low = mid + 1
			else
				high = mid - 1
			end
		end
		if last == 0 then return 0, -1 end
		local first, cursor = last + 1, offset
		for index = last, 1, -1 do
			local annotation = list[index] --[[@as lye.doc.Annotation]]
			if annotation.stop >= cursor then break end
			if not gapIsComments(source, annotation.stop + 1, cursor - 1) then break end
			first = index
			cursor = annotation.start
		end
		if first > last then return 0, -1 end
		return first, last
	end
	-- Link each `---@class` to the declaration whose anchor immediately follows the annotation
	-- run. The nearest `---@class` in the run is the one the declaration carries, so two classes
	-- ending in `.Arena` stay apart and a block separated from every declaration binds to nothing.
	-- A block directly above `local Y = <expr>` declares Y as the class whatever the initializer
	-- is (LuaLS reads it the same way): the class is the local's type, and the initializer is
	-- checked against it. The binding is name-independent: methods on Y take the class as their
	-- receiver because the declaration, not the local's spelling, names the class.
	local classByDecl = {}
	for declaration = 1, state.tree:declarationCount() do
		local row = state.declarations[declaration]
		local index = state.moduleIndex[declaration]
		local localRecord = index and state.locals[index] or nil
		-- A local inside a function is not one of the file's module locals, but its declaration
		-- carries the same anchor and initializer, so a class block written above it binds there
		-- too. The class is still named in the file's type namespace; only its table, and the
		-- methods written on that table, are owned by the function.
		local functionLocal = index == nil and row ~= nil and row.depth > 0
			and row.qualifier == QUALIFIER.localName
		if index or functionLocal then
			-- A `local function f` is a function declaration, not a value a class block names;
			-- every other initializer is the local's value and the block declares its type.
			local skipFunction = localRecord ~= nil and localRecord.valueKind == "function"
			if not localRecord and row ~= nil then
				local value = row.value
				skipFunction = value ~= 0 and state.tree:columnAt(value, C_KIND) == KIND["function"]
			end
			if (localRecord ~= nil or functionLocal) and not skipFunction then
				local anchor = row.anchor
				local anchorStart = anchor ~= 0 and state.tokens.arena[anchor].start or row.start
				local first, last = annotationsAbove(state.annotations, state.text, anchorStart)
				if first ~= 0 then
					for at = last, first, -1 do
						local annotation = state.annotations[at] --[[@as lye.doc.Annotation]]
						-- An alias declares a name of its own: the class block above it has ended,
						-- and its class annotates nothing below the alias.
						if annotation.tag == "alias" then break end
						if annotation.tag == "class" and annotation.name then
							-- A blank line separates a bare class block from the local: the class is
							-- declared for other code, not carried by this declaration. It still
							-- binds when the declaration's own `---@type` names the class, which is
							-- how `---@class S ... <blank> ---@type S local s = {}` reads.
							local between = state.text:sub(annotation.stop + 1, anchorStart - 1)
							if between:match("\n%s*\n") then
								local named = nil
								for otherAt = at, last do
									local other = state.annotations[otherAt] --[[@as lye.doc.Annotation]]
									if other.tag == "type" then
										named = (other.typeText or other.type or ""):match("^%s*([%w_%.:%-%*]+)")
										if named ~= nil then break end
									end
								end
								if named == nil then break end
								local wanted = writtenClassName(annotation, annotation.name or "")
								local namedBase = named:match("([^%.]+)$") or named
								local wantedBase = wanted:match("([^%.]+)$") or wanted
							if named ~= wanted and namedBase ~= wantedBase then break end
						end
						local class = classMap[writtenClassName(annotation, annotation.name or "")]
						if class and not class.annotatedLocal and not class.annotatedStart then
								if index then class.annotatedLocal = index end
								class.annotatedStart = row.start
								classByDecl[declaration] = class
							end
							break
						end
					end
				end
			end
		end
	end
	-- A `---@class` block above `math = {}` binds that global table, the way LuaLS meta files
	--- write their library tables. Only an annotation run directly above the assignment links:
	--- code between them makes the class annotate nothing.
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local target = rawTarget(tree, id)
		if target ~= 0 and tree:columnAt(target, C_KIND) == KIND.prefix then
			local declaration = state.declOf[target]
			local value = rawValue(tree, id)
			if value ~= 0 and tree:columnAt(value, C_KIND) == KIND.table then
				local first, last = annotationsAbove(state.annotations, state.text,
					tree:columnAt(target, C_START))
				if declaration == 0 or not isLocal(declaration) then
					local name = state.treeStrings[tree:columnAt(target, C_A)]
					if name and first ~= 0 then
						for pos = last, first, -1 do
							local annotation = state.annotations[pos] --[[@as lye.doc.Annotation]]
							if annotation.tag == "alias" then break end
							if annotation.tag == "class" and annotation.name then
								local class = classMap[writtenClassName(annotation, annotation.name or "")]
								if class and not class.annotatedGlobal then class.annotatedGlobal = name end
								break
							end
						end
					end
				else
					-- `local Value` then `---@class M.Value` above `Value = {}`: the class block
					-- annotates the local the assignment writes, not a global. The local was
					-- declared earlier, so the declaration loop above had no initializer to
					-- bind; link it here, through the local the declaration names.
					local localIndex = state.moduleIndex[declaration]
					local declarationRow = state.declarations[declaration]
					local functionLocal = localIndex == nil and declarationRow ~= nil
						and declarationRow.depth > 0
						and declarationRow.qualifier == QUALIFIER.localName
					if (localIndex or functionLocal) and first ~= 0 then
						for pos = last, first, -1 do
							local annotation = state.annotations[pos] --[[@as lye.doc.Annotation]]
							if annotation.tag == "alias" then break end
							if annotation.tag == "class" and annotation.name then
								local class = classMap[writtenClassName(annotation, annotation.name or "")]
								if class and not class.annotatedLocal and not class.annotatedStart then
									if localIndex then class.annotatedLocal = localIndex end
									class.annotatedStart = declarationRow.start
									classByDecl[declaration] = class
								end
								break
							end
						end
					end
				end
			end
		end
	end
	-- The class a name node's declaration stands for. Uses reach their class through the parser's
	-- binding, never through the name text: the declaration links to an annotated class, or names
	-- the table record that makes a plain table class-like.
	---@param declaration integer
	---@return lye.skeleton.Class?
	local function classForDeclaration(declaration)
		if declaration == 0 then return nil end
		local class = classByDecl[declaration]
		if class then return class end
		local row = state.declarations[declaration]
		local name = row and state.treeStrings[row.name]
		if not name then return nil end
		class = classRecord(name)
		classByDecl[declaration] = class
		return class
	end
	---@param node integer
	---@return lye.skeleton.Class?
	local function classForNode(node)
		if node == 0 then return nil end
		return classForDeclaration(state.declOf[node])
	end
	-- The table literal a declaration initialises, following `local one = Point` aliases.
	---@param declaration integer
	---@param depth integer
	---@return integer
	local function tableLiteralOfDeclaration(declaration, depth)
		local row = state.declarations[declaration]
		local value = row and row.value or 0
		if value == 0 then return 0 end
		local kind = state.tree:columnAt(value, C_KIND)
		if kind == KIND.table then return value end
		if kind == KIND.prefix and depth < 8 then
			local other = state.declOf[value]
			if other ~= 0 and other ~= declaration then
				return tableLiteralOfDeclaration(other, depth + 1)
			end
		end
		return 0
	end
	-- The value node of a metatable literal's `__index = Methods` field, through the parse.
	---@param literal integer
	---@return integer
	local function indexValueOfLiteral(literal)
		-- The second argument of `ffi.metatype` is usually a table literal, but it may be a name
		-- bound to one (`local methods = {} ... ffi.metatype("T", methods)`). Only a table node
		-- has a field slice; reading one off a name is an out-of-bounds AST column read.
		if literal == 0 or state.tree:kind(literal) ~= KIND.table then return 0 end
		local fieldSlice = state.tree:columnAt(literal, C_A)
		if fieldSlice == 0 then return 0 end
		local fields, head = state.fields, state.sliceHeads[fieldSlice]
		for index = 1, state.sliceLengths[fieldSlice] do
			local field = fields[state.ids[head + index - 1]]
			if field and state.treeStrings[field.name] == "__index" then return field.value end
		end
		return 0
	end
	-- The table a metatable literal's `__index` field names, through the binding of the value.
	---@param literal integer
	---@return integer
	local function methodTableOfLiteral(literal)
		local value = indexValueOfLiteral(literal)
		if value == 0 then return 0 end
		local declaration = state.declOf[value]
		if declaration == 0 then return 0 end
		return state.tableByDeclaration[declaration] or 0
	end
	-- The fields a `setmetatable({ x = value }, C)` constructor literal gives values of C.
	-- They are reads the class's own code makes through the constructed table, the same field
	-- source `self.x = value` contributes.
	---@param class lye.skeleton.Class
	---@param literal integer
	---@param owner integer
	---@return nil
	local function addLiteralSelfWrites(class, literal, owner)
		if literal == 0 or owner == 0
			or state.tree:columnAt(literal, C_KIND) ~= KIND.table then return end
		---@param name integer|string?
		---@param value integer
		local function add(name, value)
			-- A field record keeps its written name as a projected string or as a tree-string id.
			-- Resolve the id; an entry with no name (an array item, or a computed key the shape
			-- keeps by value) resolves to nothing and is not a named self-write. Fold only the
			-- written name into the learned hash.
			local fieldName = name
			if type(fieldName) ~= "string" then fieldName = state.treeStrings[fieldName] end
			if type(fieldName) ~= "string" or fieldName == "" or value == 0 then return end
			-- The value is an AST node; the class record stores an expression pool root. Deferring
			-- it is what the `self.x = value` path does, and it is what `strata`/`soft` index the
			-- pool with: storing the node id here made a walk read slot 738 of a 332-slot pool.
			local write = {
				field = fieldName,
				functionIndex = owner, expr = 0,
			}
			class.selfWrites[#class.selfWrites + 1] = write
			local context = state.contexts[owner]
			if context ~= nil then
				expr.defer(value, context, write, "expr")
			end
		end
		local fieldSlice = state.tree:columnAt(literal, C_A)
		if fieldSlice ~= 0 then
			local head = state.sliceHeads[fieldSlice]
			for index = 1, state.sliceLengths[fieldSlice] do
				local field = state.fields[state.ids[head + index - 1]]
				add(field and field.name or 0, field and field.value or 0)
			end
		end
		local mapSlice = state.tree:columnAt(literal, C_B)
		if mapSlice ~= 0 then
			local head = state.sliceHeads[mapSlice]
			for index = 1, state.sliceLengths[mapSlice] do
				local record = state.mapEntries[state.ids[head + index - 1]]
				add(record and record.name or 0, record and record.value or 0)
			end
		end
	end
	-- The table a local's `__index` write names, when it is written outside the literal:
	-- `local methods = {}` followed by `methods.__index = methods`.
	---@param declaration integer
	---@return integer
	local function writtenIndexTable(declaration)
		for at = 1, state.assignmentCount do
			local id = state.assignmentNodes[at] --[[@as integer ]]
			local target = rawTarget(tree, id)
			if target ~= 0 and tree:columnAt(target, C_KIND) == KIND.index then
				local field = tree:columnAt(target, C_B)
				local base = tree:columnAt(target, C_A)
				if field ~= 0 and state.treeStrings[field] == "__index" and base ~= 0
					and state.declOf[base] == declaration then
					local value = rawValue(tree, id)
					if value ~= 0 then
						local valueDeclaration = state.declOf[value]
						if valueDeclaration ~= 0 then
							local index = state.tableByDeclaration[valueDeclaration]
							if index ~= nil then return index end
						end
						if tree:columnAt(value, C_KIND) == KIND.table then
							local index = methodTableOfLiteral(value)
							if index ~= 0 then return index end
						end
					end
				end
			end
		end
		return 0
	end

	-- The table a `setmetatable(st, MT)` metatable's `__index` field names.
	---@param node integer
	---@return integer
	local function methodTableOfNode(node)
		local declaration = node ~= 0 and state.declOf[node] or 0
		if declaration == 0 then return 0 end
		local literal = tableLiteralOfDeclaration(declaration, 0)
		local found = literal ~= 0 and methodTableOfLiteral(literal) or 0
		if found ~= 0 then return found end
		return writtenIndexTable(declaration)
	end
	-- The class table a function statement's base names, recorded on every function record.
	for index = 1, state.functionCount do
		local record = state.functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local class = record.classNode ~= 0 and classForNode(record.classNode) or nil
		if class == nil and record.classNode ~= 0 and state.declOf[record.classNode] == 0 then
			-- A dotted function on a global (`function string.byte`) has no declaration binding:
			-- the global's own spelling is its identity, as it is for every unbound global name.
			local node = record.classNode
			local name = state.treeStrings[state.tree:columnAt(node, C_A)]
			if name then class = classRecord(name) end
		end
		record.className = class and class.name or nil
		-- A method's receiver is part of its signature: a class-block edit that moves the
		-- receiver must recheck the body even when the method's text and its annotations did not
		-- move. Folded into `sigHash`, which every registrar compares.
		if record.className ~= nil then
			record.sigHash = ((record.sigHash or 0) * 2 + hash.hash52(record.className)) % 2 ^ 52
		end
		local ownerDeclaration = record.classNode ~= 0 and state.declOf[record.classNode] or 0
		record.ownerExecution = ownerDeclaration ~= 0 and ownerDeclaration or nil
		record.ownerLocal = ownerDeclaration ~= 0 and state.moduleIndex[ownerDeclaration] or nil
		record.ownerGlobal = nil
		if ownerDeclaration == 0 and record.classNode ~= 0 then
			record.ownerGlobal = state.treeStrings[state.tree:columnAt(record.classNode, C_A)]
		end
		if class and class.ownerLocal == nil and record.ownerLocal ~= nil then
			class.ownerLocal = record.ownerLocal
		end
		if class and class.ownerGlobal == nil and record.ownerGlobal ~= nil then
			class.ownerGlobal = record.ownerGlobal
		end
	end
	-- A `function t.f` statement is a field of `t`, not only a class method: a table a
	-- constructor builds collects the fields it returns this way (`local busted = {}` followed
	-- by `function busted.publish`), and the constructor's return value must carry them. The
	-- list is filled into the table record by `fillLocalsAll`, once per table, beside the
	-- assignment writes.
	---@type table<integer, { field: string, node: integer, context: lye.skeleton.ExprContext, conditional: boolean }[]>
	local functionFields = {}
	for at = 1, #state.functions do
		local record = state.functions[at]
		local node = record.node
		local name = record.name and record.name:match("[.:]([^.:]+)$")
		local declaration = record.classNode ~= 0 and state.declOf[record.classNode] or 0
		local tableIndex = declaration ~= 0 and state.tableByDeclaration[declaration] or nil
		if name and tableIndex and state.tables[tableIndex] then
			local owner = state.ownerOf[node] or 0
			local list = functionFields[tableIndex]
			if not list then
				list = {}
				functionFields[tableIndex] = list
			end
			local listRef = list --[[@as { field: string, node: integer, context: lye.skeleton.ExprContext, conditional: boolean }[] ]]
			listRef[#listRef + 1] = {
				field = name,
				node = node,
				context = owner ~= 0 and state.contexts[owner] or state.moduleContext,
				conditional = isConditionalWrite(node, owner),
			}
		end
	end
	state.functionFieldsByTable = functionFields
	for at = 1, state.callCount do
		local id = state.callNodes[at] --[[@as integer ]]
		if isSetmetatableCall(id) then
			local args = state.tree:columnAt(id, C_D)
			if args ~= 0 and tree.sliceLengths[args] >= 2 then
				local second = tree.ids[tree.sliceHeads[args] + 1]
				-- The first argument is the value the call answers. A table local it names
				-- gains a metatable: reads may go through `__index`, so its inferred shape is
				-- open (`MiddleClass4:subclass` builds a class this way).
				local firstNode = tree.ids[tree.sliceHeads[args]]
				local firstDeclaration = state.declOf[firstNode]
				local firstTable = firstDeclaration ~= 0
					and state.tableByDeclaration[firstDeclaration] or 0
				if firstTable ~= 0 and state.tables[firstTable] then
					state.tables[firstTable].metatable = true
				end
				local class = classForNode(second)
				if class then
					if not class.declaredBy then class.declaredBy = "setmetatable" end
					local owner = state.ownerOf[id] --[[@as integer ]]
					if owner ~= 0 then
						local held = class.constructorIndex
						if #held == 0 or held[#held] ~= owner then held[#held + 1] = owner end
						addLiteralSelfWrites(class, firstNode, owner)
					end
					-- `setmetatable(st, MT)` where `st` is declared with a class and MT's
					-- `__index` is a table: that table's functions are the instance's methods.
					local first = tree.ids[tree.sliceHeads[args]]
					local declaration = state.declOf[first]
					if declaration ~= 0 then
						local row = state.declarations[declaration]
						local anchor = row.anchor
						local anchorStart = anchor ~= 0 and state.tokens.arena[anchor].start or row.start
						local firstBlock, lastBlock = annotationText.blockAbove(state.blocks, state.annotations,
							state.text, anchorStart)
						local typeText = firstBlock ~= 0
							and annotationText.declarationType(state.annotations, firstBlock, lastBlock) or nil
						typeText = typeText or annotationText.trailingType(state.annotations, state.text, row.start)
						local written = typeText and typeText:match("^%s*([%w_%._%-%*]+)")
						local instanceClass = written and classMap[written]
						if instanceClass and not instanceClass.methodTable then
							local methods = methodTableOfNode(second)
							if methods ~= 0 then instanceClass.methodTable = methods end
						end
					end
					-- `return setmetatable({ ... }, methods)` in a constructor has the return
					-- annotation as the instance declaration: link `methods` to that class so
					-- `Self` in the method table names the instance, not the methods table.
					if tree:columnAt(firstNode, C_KIND) == KIND.table and owner ~= 0 then
						local ownerRecord = state.functions[owner]
						local returns = ownerRecord and ownerRecord.annotations
							and ownerRecord.annotations.returns
						local written = returns and returns[1]
							and returns[1]:match("^%s*([%w_%._%-%*]+)")
						local instanceClass = written and classMap[written]
						if instanceClass and not instanceClass.methodTable then
							local methods = methodTableOfNode(second)
							if methods ~= 0 then instanceClass.methodTable = methods end
						end
					end
				end
			end
		end
	end
	-- `ffi.metatype(ct, { __index = Methods })`: the instance reads through Methods, so the
	-- class the `---@class` above Methods declares carries that table as its methods. Recorded
	-- in the skeleton, so field queries do not depend on whether the call was checked first.
	for at = 1, state.callCount do
		local id = state.callNodes[at] --[[@as integer ]]
		if isMetatypeCall(id) then
			local args = state.tree:columnAt(id, C_D)
			if args ~= 0 and tree.sliceLengths[args] >= 2 then
				local literal = tree.ids[tree.sliceHeads[args] + 1]
				local value = indexValueOfLiteral(literal)
				local methods = methodTableOfLiteral(literal)
				if value ~= 0 and methods ~= 0 then
					local class = classForNode(value)
					if class and not class.methodTable then class.methodTable = methods end
				end
			end
		end
	end
	for index = 1, state.functionCount do
		local record = state.functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local class = record.classNode ~= 0 and classForNode(record.classNode) or nil
		if class then
			if not class.declaredBy then class.declaredBy = "__index" end
			local last = record.name and record.name:match("[.:]([^.:]+)$")
			if last == "new" or last == "init" then
				local held = class.constructorIndex
				if #held == 0 or held[#held] ~= index then held[#held + 1] = index end
			end
		end
	end
	for _, class in ipairs(classOrder) do
		table.sort(class.constructorIndex)
		local unique, last = {}, 0
		for _, index in ipairs(class.constructorIndex) do
			if index ~= last then unique[#unique + 1] = index; last = index end
		end
		class.constructorIndex = unique
	end
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local target = rawTarget(tree, id)
		if target ~= 0 and state.tree:columnAt(target, C_KIND) == KIND.index
			and state.treeStrings[state.tree:columnAt(target, C_B)] == "__index" then
			local base = state.tree:columnAt(target, C_A)
			local class = classForNode(base)
			if class and not class.declaredBy then class.declaredBy = "__index" end
		end
	end
	---@type table<string, { start: integer, write: lye.skeleton.SelfWrite }[]>
	local selfWriteBuild = {}
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		local target = rawTarget(tree, id)
		if target ~= 0 and state.tree:columnAt(target, C_KIND) == KIND.index then
			local field = state.tree:columnAt(target, C_B)
			local base = state.tree:columnAt(target, C_A)
			if field ~= 0 and base ~= 0 and state.tree:columnAt(base, C_KIND) == KIND.prefix
				and state.tree:columnAt(base, C_A) == ast.STR.self then
				local owner = state.ownerOf[id] --[[@as integer ]]
				if owner ~= 0 then
					local value = rawValue(tree, id)
					if value ~= 0 then
						local className = state.functions[owner].className
						local class = className and classMap[className]
						if class then
							local writes = selfWriteBuild[className]
							if not writes then writes = {}; selfWriteBuild[className] = writes end
							local list = writes --[[@as { start: integer, write: lye.skeleton.SelfWrite }[] ]]
							local write = {
								field = state.treeStrings[field], functionIndex = owner, expr = 0,
							} --[[@as lye.skeleton.SelfWrite]]
							list[#list + 1] = {
								start = state.tree:columnAt(target, C_START),
								write = write,
							}
							expr.defer(value, state.contexts[owner] --[[@as lye.skeleton.ExprContext]], write, "expr")
						end
					end
				end
			end
		end
	end
	for _, class in ipairs(classOrder) do
		local writes = selfWriteBuild[class.name]
		if writes then
			table.sort(writes, compareSelfWriteOrder)
			local stable = {}
			for index = 1, #writes do stable[index] = writes[index].write end
			class.selfWrites = stable
		end
	end
	-- The `__call` a metatable expression gives: a literal's field, a local table's literal
	-- field, or an assignment `mt.__call = f` on the local's declaration.
	---@param node integer
	---@param depth integer
	---@return integer
	local function metatableCallField(node, depth)
		if node == 0 or depth > 4 then return 0 end
		local kind = tree:columnAt(node, C_KIND)
		if kind == KIND.table then
			local slice = tree:columnAt(node, C_A)
			if slice ~= 0 then
				for index = 1, state.sliceLengths[slice] do
					local field = state.fields[state.ids[state.sliceHeads[slice] + index - 1]]
					if field and state.treeStrings[field.name] == "__call" then return field.value end
				end
			end
			local mapSlice = tree:columnAt(node, C_B)
			if mapSlice ~= 0 then
				for index = 1, state.sliceLengths[mapSlice] do
					local record = state.mapEntries[state.ids[state.sliceHeads[mapSlice] + index - 1]]
					if record and state.treeStrings[record.name] == "__call" then return record.value end
				end
			end
			return 0
		end
		if kind ~= KIND.prefix then return 0 end
		local declaration = state.declOf[node]
		if declaration == 0 then return 0 end
		local row = state.declarations[declaration]
		if row and row.value ~= 0 then
			local found = metatableCallField(row.value, depth + 1)
			if found ~= 0 then return found end
		end
		for at = 1, state.assignmentCount do
			local id = state.assignmentNodes[at] --[[@as integer ]]
			local target = rawTarget(tree, id)
			if target ~= 0 and tree:columnAt(target, C_KIND) == KIND.index
				and tree:columnAt(target, C_B) ~= 0
				and state.treeStrings[tree:columnAt(target, C_B)] == "__call" then
				local base = tree:columnAt(target, C_A)
				if base ~= 0 and state.declOf[base] == declaration then
					return rawValue(tree, id)
				end
			end
		end
		return 0
	end
	-- A class table its module builds with `setmetatable(t, mt)` is callable when `mt` gives
	-- `__call`: the metamethod is a member of the class, so the module export stays a class and a
	-- call through it reads the metamethod's signature with the receiver removed. Only a function
	-- value is kept: an overloaded `__call` (an intersection of functions) is dropped.
	for declaration = 1, tree:declarationCount() do
		local row = state.declarations[declaration]
		if row.depth == 0 and row.qualifier == QUALIFIER.localName then
			local class = classByDecl[declaration]
			if class then
				local value = row.value
				if value == 0 then
					local writes = state.writeNodesByDeclaration[declaration]
					if writes and #writes == 1 then value = writes[1].node end
				end
				if value ~= 0 and tree:columnAt(value, C_KIND) == KIND.call
					and isSetmetatableCall(value) then
					local args = tree:columnAt(value, C_D)
					if args ~= 0 and tree.sliceLengths[args] >= 2 then
						local metatable = tree.ids[tree.sliceHeads[args] + 1]
						local call = metatableCallField(metatable, 0)
						if call ~= 0 then
							local owner = state.ownerOf[value] or 0
							local write = { field = "__call", functionIndex = 0, expr = 0 }
							class.selfWrites[#class.selfWrites + 1] = write
							expr.defer(call, owner ~= 0 and state.contexts[owner] or state.moduleContext,
								write, "expr")
						end
					end
				end
			end
		end
	end
	table.sort(classOrder, compareClassName)
	state.classes = classOrder
end

--- Requires and `ffi.cdef` blocks, at any depth.
--- The cast a `---@cast name spec` annotation writes, at the annotation's name.
---@param annotation lye.doc.Annotation
---@return lye.skeleton.Cast?
local function castOfAnnotation(annotation)
	if annotation.tag ~= "cast" then return nil end
	local name, spec = (annotation.typeText or annotation.type or ""):match("^%s*([%w_%.]+)%s*(.*)$")
	if not name or not spec or spec == "" then return nil end
	return { name = name, offset = annotation.nameStart or annotation.start, spec = spec }
end

--- The inline cast an `--[["@as T"]]` annotation writes, at the expression it follows.
--- `exprStart`/`exprStop` name the widest node ending before the annotation (the checker pins
--- its flow cast to that node), while `node` is the innermost node ending at the same offset:
--- the expression the skeleton wraps in `EXPR.cast`.
---@param annotation lye.doc.Annotation
---@param tree lye.Tree
---@param text string
---@return lye.skeleton.InlineCast?
local function inlineCastOfAnnotation(annotation, tree, text)
	if annotation.tag ~= "as" or text:sub(annotation.start, annotation.start + 3) ~= "--[[" then return nil end
	local lineStart = annotation.start
	while lineStart > 1 and text:byte(lineStart - 1) ~= 10 do lineStart = lineStart - 1 end
	---@type integer?
	local best, bestStart, bestStop
	for node = 1, tree.count do
		local stop = tree:columnAt(node, C_STOP)
		if stop <= annotation.start and stop >= lineStart then
			local nodeStart = tree:columnAt(node, C_START)
			if not best or stop > bestStop or (stop == bestStop and nodeStart < bestStart) then
				best, bestStart, bestStop = node, nodeStart, stop
			end
		end
	end
	if best == nil or bestStart == nil or bestStop == nil then return nil end
	-- The innermost node that ends where the widest one does is the expression the cast is
	-- written on: `return f()` gives the call, not the return statement.
	local castNode = best
	local castStart = bestStart
	for node = 1, tree.count do
		if tree:columnAt(node, C_STOP) == bestStop then
			local nodeStart = tree:columnAt(node, C_START)
			if nodeStart > castStart then
				castNode, castStart = node, nodeStart
			end
		end
	end
	-- An initializer cast must span the declaration the signature layer matches it against
	-- (`row.start .. valueStop`), while a cast in an expression list spans only its own value.
	local spanStart = castStart --[[@as integer ]]
	local spanStop = bestStop --[[@as integer ]]
	local parent = tree:parent(castNode) --[[@as integer ]]
	if parent ~= 0 and tree:columnAt(parent, C_STOP) == bestStop then
		local parentKind = tree:columnAt(parent, C_KIND)
		if parentKind == KIND.localName or parentKind == KIND.const then
			spanStart = tree:columnAt(parent, C_START) --[[@as integer ]]
		end
	end
	return {
		node = castNode,
		-- The span is the innermost node's, except that a declaration initializer cast uses the
		-- declaration span the signature layer checks (`local y = x --[[@as T]]`).
		exprStart = spanStart, exprStop = spanStop,
		typeText = annotation.typeText or annotation.type or "",
	}
end

local function buildRequires()
	local tree, columns = state.tree, state.columns
	local requires, cdefs = state.requires, state.cdefs
	-- The `pcall` calls whose first argument runs under them: a `require` there is a load the
	-- writer already caught, so a missing module is not a fault. Collected once, because asking
	-- every call for every require would make a file of many both quadratic.
	local protected = {}
	for at = 1, state.callCount do
		local id = state.callNodes[at] --[[@as integer ]]
		local callee = tree:columnAt(id, C_B)
		if callee == ast.STR.pcall or callee == ast.STR.xpcall then
			local argument = tree:argAt(id, 1)
			if argument ~= 0 then
				protected[#protected + 1] = {
					argument = argument,
					start = tree:start(argument),
					stop = tree:stop(argument),
					isFunction = tree:kind(argument) == ast.KIND["function"],
				}
			end
		end
	end
	---@param id integer
	---@return boolean
	local function isProtected(id)
		for index = 1, #protected do
			local held = protected[index]
			if held.argument == id then return true end
			if held.isFunction then
				local offset = tree:start(id)
				if held.start <= offset and offset <= held.stop then return true end
			end
		end
		return false
	end
	for at = 1, state.callCount do
		local id = state.callNodes[at] --[[@as integer ]]
		if isRequireCall(id) then
			local name = stringArgument(id)
			if name then
				requires[#requires + 1] = {
					name = name, start = state.tree:columnAt(id, C_START), guarded = isProtected(id),
				}
			end
		elseif isCdefCall(id) or pcallCdefArgument(id) ~= 0 then
			-- The declaration argument: a literal block, or an expression naming a table of
			-- blocks. `pcall(ffi.cdef, ...)` writes the same declaration through a wrapper.
			local argument = 0
			if isCdefCall(id) then
				local args = tree:columnAt(id, C_D)
				if args ~= 0 and tree.sliceLengths[args] >= 1 then
					argument = tree.ids[tree.sliceHeads[args]] --[[@as integer ]]
				end
			else
				argument = pcallCdefArgument(id)
			end
			if argument ~= 0 then
				if state.tree:columnAt(argument, C_KIND) == KIND.string then
					cdefs[#cdefs + 1] = {
						start = state.tree:columnAt(argument, C_START),
						stop = state.tree:columnAt(argument, C_STOP),
					}
				else
					addCdefTable(cdefTableLiteral(argument, id))
				end
			end
		end
	end
	table.sort(requires, compareStart)
	table.sort(cdefs, compareStart)
	-- A loop over a table of blocks records each string once per cdef call; a table walked from
	-- two places would otherwise declare twice.
	local kept = 0
	for index = 1, #cdefs do
		local record = cdefs[index]
		local previous = kept > 0 and cdefs[kept] or nil
		if previous == nil or previous.start ~= record.start or previous.stop ~= record.stop then
			kept = kept + 1
			cdefs[kept] = record
		end
	end
	for index = #cdefs, kept + 1, -1 do cdefs[index] = nil end
end

-- ---------------------------------------------------------------------------
-- Return guards

-- The facts in effect while walking one function body, as a stack: entering an `if` branch
-- pushes the conditions it asserts and leaving the statement pops back to its base. Every
-- hoisted statement that a branch can reach contributes the facts common to the paths that
-- reach it, so an early-return guard leaves its negated condition on the following statements.
-- All scratch is module-level and reset by count, as in every other builder here.
---@type integer[]
local guardNode = {}
---@type boolean[]
local guardPositive = {}
local guardCount = 0
---@type table<integer, integer[]>
local mergeNode = {}
---@type table<integer, boolean[]>
local mergePositive = {}
---@type table<integer, integer>
local mergeCount = {}
---@type table<integer, boolean>
local mergeSeen = {}
---@type integer[]
local chainNode = {}
local chainCount = 0
local walkDepth = 0
---@type table<integer, lye.skeleton.ReturnStatement>
local returnStatementOf = {}
---@type integer[]
local returnStatementNodes = {}
local returnStatementCount = 0

local function resetReturnStatements()
	for index = 1, returnStatementCount do
		local node = returnStatementNodes[index] --[[@as integer ]]
		returnStatementOf[node] = nil
	end
	returnStatementCount = 0
end

---@param node integer
---@param statement lye.skeleton.ReturnStatement
local function mapReturnStatement(node, statement)
	returnStatementCount = returnStatementCount + 1
	returnStatementNodes[returnStatementCount] = node
	returnStatementOf[node] = statement
end

---@param node integer
---@param positive boolean
local function pushGuard(node, positive)
	guardCount = guardCount + 1
	guardNode[guardCount] = node
	guardPositive[guardCount] = positive
end

---@param base integer
---@param stop integer
local function pushChainFacts(base, stop)
	for index = base + 1, stop do
		local node = chainNode[index] --[[@as integer ]]
		pushGuard(node, false)
	end
end

--- Attach the facts in effect at a return to its statement record, encoding each condition
--- through the owner's expression context. The expression pool is flushed once after the walk.
---@param node integer
---@param context lye.skeleton.ExprContext
local function attachGuards(node, context)
	local statement = returnStatementOf[node]
	if not statement or guardCount == 0 then return end
	---@type lye.skeleton.Guard[]
	local guards = {}
	for index = 1, guardCount do
		local positive = guardPositive[index] --[[@as boolean ]]
		local guard = { positive = positive, expr = 0 } --[[@as lye.skeleton.Guard]]
		local guardExpr = guardNode[index] --[[@as integer ]]
		expr.defer(guardExpr, context, guard, "expr")
		guards[index] = guard
	end
	statement.guards = guards
end

--- Keep the facts common to every branch that can reach the code after one `if`. The first
--- branch's extra facts are copied; each later one shortens the common prefix.
---@param level integer
---@param base integer
local function mergeBranch(level, base)
	local extra = guardCount - base
	if not mergeSeen[level] then
		mergeSeen[level] = true
		local nodes, positives = mergeNode[level], mergePositive[level]
		if not nodes then
			nodes, positives = {}, {}
			mergeNode[level], mergePositive[level] = nodes, positives
		end
		for index = 1, extra do
			nodes[index] = guardNode[base + index]
			positives[index] = guardPositive[base + index]
		end
		mergeCount[level] = extra
		return
	end
	local nodes = mergeNode[level] --[[@as integer[] ]]
	local positives = mergePositive[level] --[[@as boolean[] ]]
	local held = mergeCount[level] or 0
	local limit = held < extra and held or extra
	local common = 0
	for index = 1, limit do
		if nodes[index] == guardNode[base + index] and positives[index] == guardPositive[base + index] then
			common = common + 1
		else
			break
		end
	end
	mergeCount[level] = common
end

local walkIf

--- Whether a statement list contains a `break` that leaves the loop whose body it is in.
--- Loops nested in the list are searched too; a `break` matches only the innermost loop, which
--- is the conservative answer for an enclosing `while true` (it may keep running).
---@param slice integer
---@return boolean
local function sliceHasBreak(slice)
	local length = slice == 0 and 0 or sliceLength(state.tree, slice)
	if length == 0 then return false end
	local columns, ids = state.columns, state.ids
	local head = state.sliceHeads[slice]
	for index = 1, length do
		local node = ids[head + index - 1]
		local kind = state.tree:columnAt(node, C_KIND)
		if kind == KIND.breakStmt then return true end
		if kind == KIND["if"] then
			if sliceHasBreak(state.tree:columnAt(node, C_B)) then return true end
			local elseIfs = state.tree:columnAt(node, C_D)
			local elseIfCount = elseIfs == 0 and 0 or sliceLength(state.tree, elseIfs)
			local elseIfHead = elseIfs == 0 and 0 or state.sliceHeads[elseIfs]
			for elseIf = 1, elseIfCount do
				local record = state.tree.elseIfs[ids[elseIfHead + elseIf - 1]]
				if sliceHasBreak(record.body) then return true end
			end
			if sliceHasBreak(state.tree:columnAt(node, C_E)) then return true end
		elseif kind == KIND.doBlock then
			if sliceHasBreak(state.tree:columnAt(node, C_A)) then return true end
		elseif kind == KIND["while"] or kind == KIND["repeat"] then
			if sliceHasBreak(state.tree:columnAt(node, C_B)) then return true end
		elseif kind == KIND.forLoop then
			if sliceHasBreak(state.tree:columnAt(node, C_E)) then return true end
		end
	end
	return false
end

--- Whether a call statement can never come back: `error(...)` and `assert(false, ...)`.
---@param node integer
---@return boolean
local function callNeverReturns(node)
	local columns = state.columns
	if bit.band(state.tree:columnAt(node, C_FLAGS), FLAG.METHOD) ~= 0 then return false end
	local callee = state.tree:columnAt(node, C_B)
	if callee == ast.STR.error then return true end
	-- A statement-tail call to a local function already proven never to return is also a raise.
	local name = state.treeStrings[callee]
	if name ~= nil and state.neverFns ~= nil and state.neverFns[name] then return true end
	if callee ~= ast.STR.assert then return false end
	local arguments = state.tree:columnAt(node, C_D)
	if arguments == 0 or state.sliceLengths[arguments] < 1 then return false end
	local first = state.ids[state.sliceHeads[arguments]]
	if state.tree:columnAt(first, C_KIND) ~= KIND.literal then return false end
	local written = state.tree:columnAt(first, C_A)
	return written == ast.STR["false"] or written == ast.STR["nil"]
end

--- Walk one statement list. Answers whether it cannot fall through its end.
---@param slice integer
---@param context lye.skeleton.ExprContext
---@return boolean exits
local function walkStatements(slice, context)
	local length = slice == 0 and 0 or sliceLength(state.tree, slice)
	if length == 0 then return false end
	local columns, ids = state.columns, state.ids
	local head = state.sliceHeads[slice]
	for index = 1, length do
		local node = ids[head + index - 1]
		local kind = state.tree:columnAt(node, C_KIND)
		if kind == KIND.returnStmt then
			attachGuards(node, context)
			return true
		elseif kind == KIND.call then
			if callNeverReturns(node) then return true end
		elseif kind == KIND["if"] then
			if walkIf(node, context) then return true end
		elseif kind == KIND.doBlock then
			if walkStatements(state.tree:columnAt(node, C_A), context) then return true end
		elseif kind == KIND["repeat"] then
			local base = guardCount
			local bodyExits = walkStatements(state.tree:columnAt(node, C_B), context)
			guardCount = base
			-- `repeat` runs its body once, so a body that cannot fall through ends the statement.
			if bodyExits then return true end
		elseif kind == KIND["while"] then
			local body = state.tree:columnAt(node, C_B)
			local base = guardCount
			walkStatements(body, context)
			guardCount = base
			local condition = state.tree:columnAt(node, C_A)
			if condition ~= 0 and state.tree:columnAt(condition, C_KIND) == KIND.literal
				and state.tree:columnAt(condition, C_A) == ast.STR["true"]
				and not sliceHasBreak(body) then
				return true
			end
		elseif kind == KIND.forLoop then
			local base = guardCount
			walkStatements(state.tree:columnAt(node, C_E), context)
			guardCount = base
		end
	end
	return false
end

--- Walk one `if`/`elseif`/`else` chain: each branch records the path facts it asserts, and the
--- statement's continuation keeps only the facts common to the branches that can fall through.
---@param node integer
---@param context lye.skeleton.ExprContext
---@return boolean exits
function walkIf(node, context)
	local columns, ids = state.columns, state.ids
	local base = guardCount
	local chainBase = chainCount
	local level = walkDepth + 1
	walkDepth = level
	mergeSeen[level] = false
	mergeCount[level] = 0
	local condition = state.tree:columnAt(node, C_A)
	chainCount = chainBase + 1
	chainNode[chainCount] = condition
	pushGuard(condition, true)
	local exits = walkStatements(state.tree:columnAt(node, C_B), context)
	if not exits then mergeBranch(level, base) end
	local elseIfs = state.tree:columnAt(node, C_D)
	local elseIfCount = elseIfs == 0 and 0 or sliceLength(state.tree, elseIfs)
	local head = elseIfs == 0 and 0 or state.sliceHeads[elseIfs]
	for index = 1, elseIfCount do
		local record = state.tree.elseIfs[ids[head + index - 1]]
		guardCount = base
		pushChainFacts(chainBase, chainCount)
		chainCount = chainCount + 1
		chainNode[chainCount] = record.condition
		pushGuard(record.condition, true)
		exits = walkStatements(record.body, context)
		if not exits then mergeBranch(level, base) end
	end
	guardCount = base
	pushChainFacts(chainBase, chainCount)
	local elseBody = state.tree:columnAt(node, C_E)
	if elseBody == 0 then
		mergeBranch(level, base)
	else
		exits = walkStatements(elseBody, context)
		if not exits then mergeBranch(level, base) end
	end
	guardCount = base
	local seen = mergeSeen[level]
	if seen then
		local nodes, positives = mergeNode[level], mergePositive[level]
		for index = 1, mergeCount[level] do pushGuard(nodes[index], positives[index]) end
	end
	chainCount = chainBase
	walkDepth = level - 1
	return not seen
end

--- Record the guard facts of every `return` in one function body, and answer whether a path
--- reaches the end of it without returning. The answer replaces the text scan soft inference
--- used to make: words in comments and string literals are not statements, and a dependency
--- file has no text to scan at all.
---@param body integer
---@param context lye.skeleton.ExprContext
---@return boolean fallsOffEnd
local function collectGuards(body, context)
	if body == 0 then return true end
	guardCount, chainCount, walkDepth = 0, 0, 0
	local exits = walkStatements(body, context)
	guardCount = 0
	return not exits
end

--- The never-returning names `callNeverReturns` reads while walking one function's body. The
--- full build learns them in source order, so a body is walked with only the names established by
--- the functions before it. A name in this map belongs to a local-function declaration, which is
--- never the inline table-literal value the table-tail propagation clears, so the record's
--- `fallsOffEnd` is already the value the walk saw.
---@param functions lye.skeleton.Function[]
---@param before integer
---@return table<string, boolean>
local function neverFnsBefore(functions, before)
	local neverFns = {}
	for index = 1, before - 1 do
		local record = functions[index] --[[@as lye.skeleton.Function]]
		-- A body that returns somewhere can come back, however its last statement ends: only a
		-- body with no return at all is a call nothing can follow.
		if not record.fallsOffEnd and not record.hasReturn and record.name ~= nil then
			neverFns[record.name] = true
		end
	end
	return neverFns
end

--- The one falls-off-end rule both paths use: an arrow returns its body expression, and any other
--- body falls through exactly when the walk says a path reaches its end without returning.
---@param node integer the function node in the tree being built
---@param body integer
---@param context lye.skeleton.ExprContext
---@param neverFns table<string, boolean>
---@return boolean
local function fallsOffEnd(node, body, context, neverFns)
	if node ~= nil and node ~= 0
		and bit.band(state.tree:columnAt(node, C_FLAGS), FLAG.ARROW) ~= 0 then
		return false
	end
	state.neverFns = neverFns
	local value = collectGuards(body, context)
	state.neverFns = nil
	return value
end


--- Record the field path each module-level table local occupies inside the module's return
--- value (`return { Methods = Methods }` gives Methods path "Methods"). Imported writes are
--- keyed by that path, so the recording must come from the AST: the expression summary caps a
--- large module table at 32 nodes and would drop the fields past the cap.
--- The initializer node of a module-local declaration with this name.
---@param name string
---@return integer
local function tableValueNode(name)
	local declarations = state.declarations
	for declaration = 1, state.tree:declarationCount() do
		local row = declarations[declaration]
		if row.depth == 0 and row.qualifier == QUALIFIER.localName and row.value ~= 0
			and state.treeStrings[row.name] == name then
			return row.value
		end
	end
	return 0
end

-- The record a nested constructor's table is, keyed by the export path it sits at. A record for
-- every constructor reachable from the module's return value by constant string keys, so writes
-- from another file can be keyed by the same path `buildImportWrites` uses.
---@param path string
---@param node integer
---@param depth integer
---@param registry table<string, lye.skeleton.Table>
local function visitExportValue(node, path, depth, registry)
	if node == 0 or depth > 4 then return end
	local tree, columns = state.tree, state.columns
	local kind = tree:columnAt(node, C_KIND)
	if kind == KIND.prefix then
		local name = state.treeStrings[tree:columnAt(node, C_A)]
		local localByName = state.localByName --[[@as table<string, lye.skeleton.Table> ]]
		local tableRecord = name and localByName[name]
		if not tableRecord then return end
		for index = 1, #state.tables do
			if state.tables[index] == tableRecord then
				if not tableRecord.exportPath then tableRecord.exportPath = path end
				registry[path] = tableRecord
				break
			end
		end
		local value = tableValueNode(name)
		if value ~= 0 then visitExportValue(value, path, depth + 1, registry) end
		return
	end
	if kind ~= KIND.table then return end
	local record = registry[path]
	if record == nil then
		record = {
			name = path, start = tree:columnAt(node, C_START), fields = {},
			fieldExprs = {}, writes = {}, writeExprs = {}, writeTypes = {},
			exportPath = path,
		}
		registry[path] = record
		state.tables[#state.tables + 1] = record
	end
	---@param name string?
	---@param value integer
	---@param fieldIndex integer?
	local function add(name, value, fieldIndex)
		if not name or name == "" or value == 0 then return end
		local slot = fieldIndex
		if slot == nil then
			record.fields[#record.fields + 1] = name
			slot = #record.fields
		end
		local childPath = path == "" and name or (path .. "\0" .. name)
		record.fieldExprs[slot] = 0
		expr.defer(value, state.moduleContext, record.fieldExprs, slot)
		visitExportValue(value, childPath, depth + 1, registry)
	end
	local fieldSlice = tree:columnAt(node, C_A)
	if fieldSlice ~= 0 then
		local head = state.sliceHeads[fieldSlice]
		for index = 1, state.sliceLengths[fieldSlice] do
			local field = state.fields[state.ids[head + index - 1]]
			if field then add(state.treeStrings[field.name], field.value, nil) end
		end
	end
	local mapSlice = tree:columnAt(node, C_B)
	if mapSlice ~= 0 then
		local head = state.sliceHeads[mapSlice]
		for index = 1, state.sliceLengths[mapSlice] do
			local entry = state.mapEntries[state.ids[head + index - 1]]
			if entry then add(state.treeStrings[entry.name], entry.value, nil) end
		end
	end
end


--- Record the fields a module's returned table literal holds, without the expression summary's
--- 32-node cap: a `return { a = …, … }` with more fields than that still exports them all.
local function recordModuleReturnFields()
	local node = state.moduleReturnNode or 0
	if node == 0 or state.tree:columnAt(node, C_KIND) ~= KIND.table then return end
	local tree, columns = state.tree, state.columns
	local exports = state.exports
	---@param name string?
	---@param value integer
	---@param name string?
	---@param value integer
	local function add(name, value)
		if not name or value == 0 then return end
		local export = { base = "", field = name, valueKind = "other" }
		expr.defer(value, state.moduleContext, export, "expr")
		exports[#exports + 1] = export
	end
	local fieldSlice = columns[node * STRIDE + C_A]
	if fieldSlice ~= 0 then
		local head = state.sliceHeads[fieldSlice]
		for index = 1, state.sliceLengths[fieldSlice] do
			local field = state.fields[state.ids[head + index - 1]]
			add(field and field.name and state.treeStrings[field.name], field and field.value or 0)
		end
	end
	local mapSlice = columns[node * STRIDE + C_B]
	if mapSlice ~= 0 then
		local head = state.sliceHeads[mapSlice]
		for index = 1, state.sliceLengths[mapSlice] do
			local record = state.mapEntries[state.ids[head + index - 1]]
			add(record and record.name and state.treeStrings[record.name], record and record.value or 0)
		end
	end
end

--- The text a function body's final statement calls, whitespace removed, or nil when the body
--- does not end with a call.
---@param tree lye.Tree
---@param body integer
---@return string?
local function tailCallText(tree, body)
	local slice = tree:columnAt(body, C_C)
	local length = slice ~= 0 and tree.sliceLengths[slice] or 0
	if length == 0 then return nil end
	local node = tree.ids[tree.sliceHeads[slice] + length - 1]
	if tree:columnAt(node, C_KIND) ~= KIND.call then return nil end
	local target = tree:columnAt(node, C_A)
	if target == 0 then return nil end
	return state.text:sub(tree:start(target), tree:stop(target)):gsub("%s+", "")
end

--- The function index each `Table.field` names when the table holds a function literal, keyed by
--- the dotted path a tail call spells. The indices are in the table's expression pool roots.
---@param tables lye.skeleton.Table[]
---@param pool lye.skeleton.ExprPool
---@return table<string, integer>?
local function tableTailTargets(tables, pool)
	---@type table<string, integer>?
	local byName = nil
	for index = 1, #tables do
		local record = tables[index]
		local name = record.name
		if name ~= nil then
			for _, list in ipairs({ { record.fields, record.fieldExprs }, { record.writes, record.writeExprs } }) do
				local fields, exprs = list[1], list[2]
				if fields ~= nil and exprs ~= nil then
					for position = 1, math.min(#fields, #exprs) do
						local root = exprs[position] --[[@as integer? ]]
						local fieldName = fields[position] --[[@as string? ]]
						if root ~= nil and root ~= 0 and fieldName ~= nil and pool.kind[root] == EXPR.functionLiteral then
							local map = byName or {}
							byName = map
							map[name .. "." .. fieldName] = pool.a[root]
						end
					end
				end
			end
		end
	end
	return byName
end

--- Whether a body that falls through is still held by its final statement: a call whose target
--- is a table field function that never returns. `index` is the caller's own index, which is
--- skipped as in the propagation.
---@param functions lye.skeleton.Function[]
---@param byName table<string, integer>
---@param tree lye.Tree
---@param body integer
---@param index integer
---@return boolean
local function tailCallsNever(functions, byName, tree, body, index)
	local text = tailCallText(tree, body)
	local callee = text ~= nil and byName[text] or nil
	return callee ~= nil and callee ~= index and functions[callee] ~= nil
		and not functions[callee].fallsOffEnd and not functions[callee].hasReturn
end

--- A body's final statement calling a table field function that never returns is itself a body
--- that cannot fall through. The flag only clears, and a caller can clear after its callee, so a
--- few passes settle it. Both the full build and the patch use this rule.
---@param functions lye.skeleton.FunctionBuild[]
---@param tree lye.Tree
---@param byName table<string, integer>
local function propagateTableTails(functions, tree, byName)
	for _ = 1, 4 do
		local changed = false
		for index = 1, #functions do
			local record = functions[index]
			if record.fallsOffEnd and record.node ~= nil and record.node ~= 0
				and tailCallsNever(functions, byName, tree, record.node, index) then
				record.fallsOffEnd = false
				changed = true
			end
		end
		if not changed then break end
	end
end

--- A body's final statement calling a table field function that never returns is itself a
--- body that cannot fall through. The function index is in the table write's expression pool.
local function resolveTableTailRaises()
	local tables, functions = state.tables, state.functions
	if tables == nil or functions == nil or state.pool == nil then return end
	local byName = tableTailTargets(tables, state.pool)
	if byName == nil then return end
	propagateTableTails(functions, state.tree, byName)
end


---@return nil
local function buildExportPaths()
	local node = state.moduleReturnNode or 0
	---@type table<string, lye.skeleton.Table>
	local registry = {}
	-- The export path a module-level base expression names: a table local is "", and each
	-- constant string field adds a component. nil when the base is not rooted at a module table.
	---@param baseNode integer
	---@param depth integer
	---@return string?
	local function exportPathOf(baseNode, depth)
	if baseNode == 0 or depth > 4 then return nil end
	local tree = state.tree
	local kind = tree:columnAt(baseNode, C_KIND)
	if kind == KIND.prefix then
		local name = state.treeStrings[tree:columnAt(baseNode, C_A)]
		local localByName = state.localByName --[[@as table<string, lye.skeleton.Table|integer>? ]]
		return name and localByName and localByName[name] and "" or nil
	end
	if kind ~= KIND.index then return nil end
	local parent = exportPathOf(tree:columnAt(baseNode, C_A), depth + 1)
	if parent == nil then return nil end
	local field = tree:columnAt(baseNode, C_B)
	local name = field ~= 0 and state.treeStrings[field] or nil
	if not name then
		local key = tree:columnAt(baseNode, C_C)
		if key ~= 0 and tree:columnAt(key, C_KIND) == KIND.string then
			name = state.treeStrings[tree:columnAt(key, C_A)]
		end
	end
	if not name then return nil end
	return parent == "" and name or (parent .. "\0" .. name)
end

	if node ~= 0 then visitExportValue(node, "", 0, registry) end
	-- A constructor assigned to a constant field path (`utils.stdmt = { … }`,
	-- `utils.Set = { … }`) is a table at that path too, not just a structural literal.
	local tree = state.tree
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		if (state.ownerOf[id] or 0) == 0 then
			local target = rawTarget(tree, id)
			local value = rawValue(tree, id)
			if target ~= 0 and value ~= 0 and tree:columnAt(target, C_KIND) == KIND.index
				and tree:columnAt(value, C_KIND) == KIND.table then
				local field = writtenFieldOf(target)
				local parent = field and exportPathOf(tree:columnAt(target, C_A), 0) or nil
				if parent ~= nil then
					local fieldName = field --[[@as string ]]
					local path = parent == "" and fieldName or (parent .. "\0" .. fieldName)
					visitExportValue(value, path, 0, registry)
				end
			end
		end
	end
	-- The module's own writes on a nested table (`utils.stdmt.Set.values = …`) belong to that
	-- table's record, exactly as a write on a top-level module table belongs to its record.
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		if (state.ownerOf[id] or 0) == 0 then
			local target = rawTarget(tree, id)
			local value = rawValue(tree, id)
			if target ~= 0 and value ~= 0 and tree:columnAt(target, C_KIND) == KIND.index then
				local field = writtenFieldOf(target)
				local parent = field and exportPathOf(tree:columnAt(target, C_A), 0) or nil
				-- A top-level module table's writes, including those through an alias, are already
				-- collected by the assignment walk; only a nested path is new here.
				local record = parent ~= nil and parent ~= "" and registry[parent] or nil
				if record then
					local fieldName = field --[[@as string ]]
					record.writes[#record.writes + 1] = fieldName
					record.writeExprs[#record.writeExprs + 1] = 0
					expr.defer(value, state.moduleContext, record.writeExprs,
						#record.writeExprs)
					local writeTypes = record.writeTypes
					if writeTypes == nil then writeTypes = {}; record.writeTypes = writeTypes end
					writeTypes[#record.writes] =
						writeAnnotationType(tree:columnAt(id, C_START))
				end
			end
		end
	end
	recordModuleReturnFields()
end

--- Returns, and the expression summaries they reference.
local function buildReturns()
	local tree, columns = state.tree, state.columns
	local contexts = state.contexts
	for index = 1, #contexts do contexts[index].trackLocals = true end
	state.moduleContext.trackLocals = true
	---@type table<integer, { start: integer, statement: lye.skeleton.ReturnStatement }[]>
	local returnBuild = {}
	---@type table<integer, integer[]>
	local returnRoots = {}
	local returnExpr = nil
	resetReturnStatements()
	for at = 1, state.returnCount do
		local id = state.returnNodes[at] --[[@as integer ]]
		local start = state.tree:columnAt(id, C_START)
		local owner = state.ownerOf[id] --[[@as integer ]]
		local children = state.tree:columnAt(id, C_CHILD) --[[@as integer ]]
		local childCount = children == 0 and 0 or tree.sliceLengths[children]
		if owner ~= 0 then
			local ownerContext = contexts[owner] --[[@as lye.skeleton.ExprContext]]
			local statement = { values = {}, guards = EMPTY_GUARDS }
			mapReturnStatement(id, statement)
			local values = statement.values
			local head = tree.sliceHeads[children]
			local roots = returnRoots[owner]
			if not roots then roots = {}; returnRoots[owner] = roots end
			if childCount > 0 then
				local value = tree.ids[head] --[[@as integer ]]
				local valueRecord = { kind = returnKind(value) }
				values[1] = valueRecord
				expr.defer(value, ownerContext, valueRecord, "expr")
				expr.deferAlias(roots, 0)
			end
			if childCount > 1 then
				local value = tree.ids[head + 1] --[[@as integer ]]
				local valueRecord = { kind = returnKind(value) }
				values[2] = valueRecord
				expr.defer(value, ownerContext, valueRecord, "expr")
				expr.deferAlias(roots, 0)
			end
			if childCount > 2 then
				local value = tree.ids[head + 2] --[[@as integer ]]
				local valueRecord = { kind = returnKind(value) }
				values[3] = valueRecord
				expr.defer(value, ownerContext, valueRecord, "expr")
				expr.deferAlias(roots, 0)
			end
			if childCount > 3 then
				for index = 4, childCount do
					local value = tree.ids[head + index - 1] --[[@as integer ]]
					local valueRecord = { kind = returnKind(value) }
					values[index] = valueRecord
					expr.defer(value, ownerContext, valueRecord, "expr")
					expr.deferAlias(roots, 0)
				end
			end
			local held = returnBuild[owner]
			if not held then held = {}; returnBuild[owner] = held end
			held[#held + 1] = { start = start, statement = statement }
		elseif childCount > 0 then
			local value = tree.ids[tree.sliceHeads[children]] --[[@as integer ]]
			local moduleReturn = { kind = returnKind(value), expr = 0 } --[[@as lye.skeleton.Return]]
			returnExpr = moduleReturn
			state.moduleReturnNode = value
			expr.defer(value, state.moduleContext, moduleReturn, "expr")
		end
	end
	-- An arrow's body is the expression it returns; the parser writes it as the function's child
	-- rather than a `return` statement, so it is recorded here or the function claims no result.
	for index = 1, #state.functions do
		local node = (state.functions[index] ).node
		if node and node ~= 0
			and bit.band(state.tree:columnAt(node, C_FLAGS), FLAG.ARROW) ~= 0 then
			local body = state.tree:columnAt(node, C_A)
			if body ~= 0 then
				local statement = { values = {}, guards = EMPTY_GUARDS }
				local roots = returnRoots[index]
				if not roots then roots = {}; returnRoots[index] = roots end
				local valueRecord = { kind = returnKind(body) } --[[@as lye.skeleton.ReturnValue]]
				statement.values[1] = valueRecord
				expr.defer(body, contexts[index] --[[@as lye.skeleton.ExprContext]], valueRecord, "expr")
				expr.deferAlias(roots, 0)
				local held = returnBuild[index]
				if not held then held = {}; returnBuild[index] = held end
				held[#held + 1] = {
					start = state.tree:columnAt(body, C_START), statement = statement,
				}
			end
		end
	end
	-- Which bodies write a `return` of their own. A body whose last statement raises but that
	-- returns early can still come back, so folding it into `neverFns` (or into a table-tail
	-- call) would mark live code after its call as dead.
	local hasReturn = {}
	for at = 1, state.returnCount do
		local returnNode = state.returnNodes[at] --[[@as integer ]]
		local owner = state.ownerOf[returnNode] or 0
		if owner ~= 0 then hasReturn[owner] = true end
	end
	local neverFns = {}
	for index = 1, #state.functions do
		local record = state.functions[index]
		local node = record.node
		if node and node ~= 0 then
			record.hasReturn = hasReturn[index] == true
			record.fallsOffEnd = fallsOffEnd(node, state.tree:columnAt(node, C_C), contexts[index] --[[@as lye.skeleton.ExprContext]], neverFns)
			if not record.fallsOffEnd and not record.hasReturn and record.name ~= nil then
				neverFns[record.name] = true
			end
		end
	end
	state.neverFns = nil
	expr.flush(state)
	for index = 1, #contexts do contexts[index].trackLocals = false end
	state.moduleContext.trackLocals = false
	local functions = state.functions
	for index = 1, #functions do
		local held = returnBuild[index]
		if held then
			table.sort(held, compareReturnOrder)
			local values = {}
			local heldCount = #held
			if heldCount > 0 then values[1] = (held[1] --[[@as { start: integer, statement: lye.skeleton.ReturnStatement }]]).statement end
			if heldCount > 1 then values[2] = (held[2] --[[@as { start: integer, statement: lye.skeleton.ReturnStatement }]]).statement end
			if heldCount > 2 then
				for at = 3, heldCount do values[at] = (held[at] --[[@as { start: integer, statement: lye.skeleton.ReturnStatement }]]).statement end
			end
			(functions[index] ).returns = values
		end
		(functions[index] ).returnsHash = 0
	end
	-- A guard condition is part of what a caller could see changed, so it enters the return
	-- hash. Its polarity is a sentinel root, since the hash streams roots and has no separate
	-- place for a flag. The return records must already be attached above for the guard loop to
	-- see their guards; attaching them after this loop silently left every guard out of the hash.
	local positiveMark = expr.guardMark(state.pool, true)
	local negativeMark = expr.guardMark(state.pool, false)
	for index = 1, #functions do
		local roots = returnRoots[index]
		if roots then
			local statements = (functions[index] ).returns
			for statementIndex = 1, #statements do
				local statementRecord = statements[statementIndex] --[[@as lye.skeleton.ReturnStatement]]
				local guards = statementRecord.guards
				for guardIndex = 1, #guards do
					local guard = guards[guardIndex]
					roots[#roots + 1] = guard.positive and positiveMark or negativeMark
					roots[#roots + 1] = guard.expr
				end
			end
		end
	end
	local groupsRoots, groupsFunctions = {}, {}
	local groupCount = 0
	for index = 1, #functions do
		local roots = returnRoots[index]
		if roots and #roots > 0 then
			groupCount = groupCount + 1
			groupsRoots[groupCount] = roots --[[@as integer[] ]]
			groupsFunctions[groupCount] = index
		end
	end
	state.returnGroups = { roots = groupsRoots, functions = groupsFunctions, count = groupCount }
	state.returnExpr = returnExpr
end


local function buildCaptures()
	local captures = state.captures
	for declaration = 1, state.tree:declarationCount() do
		local localRecord = state.localByDeclaration[declaration]
		local declarationRecord = state.declarations[declaration]
		local capture = state.captureByDeclaration[declaration]
		local capturedAway = false
		if capture and not localRecord and declarationRecord then
			local declOwner, bestSpan = 0, nil
			for fnIndex = 1, #state.functions do
				local fn = state.functions[fnIndex]
				if fn.start and fn.stop and declarationRecord.start >= fn.start
					and declarationRecord.start <= fn.stop then
					local span = fn.stop - fn.start
					if not bestSpan or span < bestSpan then declOwner, bestSpan = fnIndex, span end
				end
			end
			for index = 1, #capture.owners do
				if capture.owners[index] ~= declOwner then capturedAway = true; break end
			end
		end
		-- A function-local captured and written again needs the same record: when a write can
		-- reach the closure the snapshot is refused, and the signature layer's only fallback is
		-- the union of the declaration's writes. Without an entry that fallback is `any`.
		local functionDeclarationWrites = capture ~= nil and localRecord == nil
			and declarationRecord ~= nil and (declarationRecord.functionNode or 0) ~= 0
			and #capture.writes > 0
		if capture and (capturedAway or functionDeclarationWrites
			or (localRecord and localRecord.functionIndex == nil)
			or (not localRecord and declarationRecord and (declarationRecord.functionNode or 0) == 0))
			and (localRecord or declarationRecord) then
			local ordered = {}
			for index = 1, #capture.writes do
				ordered[index] = {
					owner = assert(capture.owners[index]), start = assert(capture.starts[index]),
					expr = capture.writes[index],
				}
			end
			table.sort(ordered, compareCaptureOrder)
			local owners, writes = {}, {}
			for index = 1, #ordered do
				owners[index] = ordered[index].owner
				writes[index] = ordered[index].expr
			end
			local name = localRecord and localRecord.name
			if not name and declarationRecord then
				name = state.treeStrings[declarationRecord.name]
			end
			local start = localRecord and localRecord.start
				or (declarationRecord and declarationRecord.start) or 0
			if name then
				captures[#captures + 1] = {
					name = name, declStart = start, owners = owners, writes = writes,
				}
			end
		end
		if localRecord then
			localRecord.writes = state.writesByDeclaration[declaration] or 0
			localRecord.oneAssignment = localRecord.writes == 1
			local heldWrites = state.writeExprsByDeclaration[declaration]
			if heldWrites then
				table.sort(heldWrites, compareCaptureOrder)
				local exprs, owners = {}, {}
				for writeIndex = 1, #heldWrites do
					exprs[writeIndex] = heldWrites[writeIndex].expr
					owners[writeIndex] = heldWrites[writeIndex].owner
				end
				localRecord.writeExprs = exprs
				localRecord.writeOwners = owners
			end
		end
	end
end

--- The declaration-hash fold over a module's records. The caller supplies the local records in
--- packed order; `update` rebuilds that view from the previous skeleton's columns after a body
--- edit, so a global write that appears mid-typing re-hashes without a full rebuild.
---@param functions lye.skeleton.Function[]
---@param locals { name: string, valueKind: string, requireName: string?, annotationType: string? }[]
---@param requires lye.skeleton.Require[]
---@param globals lye.skeleton.Global[]
---@param aliases lye.skeleton.Alias[]
---@param classes lye.skeleton.Class[]
---@return number declarationHash
local function declarationFold(functions, locals, requires, globals, aliases, classes)
	local declLo, declHi = 0, 0
	for _, record in ipairs(functions) do
		local functionRecord = record --[[@as lye.skeleton.FunctionBuild]]
		declLo, declHi = mixText(declLo, declHi, record.id)
		declLo, declHi = mixText(declLo, declHi, record.name)
		declLo, declHi = mixText(declLo, declHi, record.isMethod and "m" or "f")
		-- The receiver class a method is bound to is part of its declaration: a `---@class`
		-- block edit moves `self`'s fields even when the method's text does not move.
		declLo, declHi = mixText(declLo, declHi, record.className)
		local params = functionRecord.params
		if params ~= nil then
			for paramIndex = 1, #params do
				local param = params[paramIndex]
				declLo, declHi = mixText(declLo, declHi, param.name)
				declLo, declHi = mixText(declLo, declHi, param.typeText)
			end
		else
			for paramIndex = 1, columns.paramCount(record) do
				declLo, declHi = mixText(declLo, declHi, columns.paramName(record, paramIndex))
				declLo, declHi = mixText(declLo, declHi, columns.paramTypeText(record, paramIndex))
			end
		end
		local annotations = functionRecord.annotations
		local generics = annotations and annotations.generics
		if generics ~= nil then
			for genericIndex = 1, #generics do
				local generic = generics[genericIndex]
				declLo, declHi = mixText(declLo, declHi, generic.name)
				declLo, declHi = mixText(declLo, declHi, generic.constraintText)
				declLo, declHi = mixText(declLo, declHi, generic.defaultText)
			end
		else
			for genericIndex = 1, columns.annotationGenericCount(record) do
				local name, constraint, default = columns.annotationGeneric(record, genericIndex)
				declLo, declHi = mixText(declLo, declHi, name)
				declLo, declHi = mixText(declLo, declHi, constraint)
				declLo, declHi = mixText(declLo, declHi, default)
			end
		end
	end
	local classOfLocal = {}
	for _, class in ipairs(classes) do
		if class.annotatedLocal ~= nil then classOfLocal[class.annotatedLocal] = class.name end
	end
	for index, record in ipairs(locals) do
		declLo, declHi = mixText(declLo, declHi, record.name)
		declLo, declHi = mixText(declLo, declHi, record.valueKind)
		declLo, declHi = mixText(declLo, declHi, record.requireName)
		declLo, declHi = mixText(declLo, declHi, record.annotationType)
		-- The class an annotated local carries is a declaration too: renaming it or moving the
		-- block changes what `Y` and every `function Y:m` receiver answer.
		declLo, declHi = mixText(declLo, declHi, classOfLocal[index])
	end
	for _, record in ipairs(requires) do declLo, declHi = mixText(declLo, declHi, record.name) end
	for _, record in ipairs(globals) do declLo, declHi = mixText(declLo, declHi, record.name) end
	for _, record in ipairs(aliases) do
		declLo, declHi = mixText(declLo, declHi, record.name)
		declLo, declHi = mixText(declLo, declHi, record.typeText)
		if record.opaque then declLo, declHi = mixText(declLo, declHi, "opaque") end
	end
	-- A class's fields are declarations: removing one from the text changes what every reader of
	-- the class may write, and a file whose declaration hash does not move is treated as a body
	-- edit by its registrars (the class row and the findings cached against it are reused).
	for _, class in ipairs(classes) do
		declLo, declHi = mixText(declLo, declHi, class.name)
		declLo, declHi = mixText(declLo, declHi, class.declaredBy or "")
		if class.interface then declLo, declHi = mixText(declLo, declHi, "interface") end
		-- The local the block binds (its name, not its index): the binding is declaration state,
		-- and a block that moves to another local is a different declaration.
		local annotated = class.annotatedLocal
		declLo, declHi = mixText(declLo, declHi,
			annotated ~= nil and locals[annotated] and locals[annotated].name or "")
		for _, field in ipairs(class.fields) do
			declLo, declHi = mixText(declLo, declHi, field.name)
			declLo, declHi = mixText(declLo, declHi, field.type or "")
			declLo, declHi = mixText(declLo, declHi, field.optional and "?" or "")
			declLo, declHi = mixText(declLo, declHi, field.visibility or "")
			declLo, declHi = mixText(declLo, declHi, field.const and "const" or "")
			declLo, declHi = mixText(declLo, declHi, field.deprecated and "deprecated" or "")
		end
		for _, generic in ipairs(class.generics) do
			declLo, declHi = mixText(declLo, declHi, generic.name)
			declLo, declHi = mixText(declLo, declHi, generic.constraintText or "")
		end
		for _, parent in ipairs(class.parents) do declLo, declHi = mixText(declLo, declHi, parent) end
		if class.index then
			declLo, declHi = mixText(declLo, declHi, class.index.keyText)
			declLo, declHi = mixText(declLo, declHi, class.index.valueText)
			if class.index.total then declLo, declHi = mixText(declLo, declHi, "!") end
		end
	end
	return foldHash(declLo, declHi)
end
--- Recompute a patched skeleton's declaration hash after a body edit added or removed a global
--- write. The local view is read back from the packed columns, so no record is rebuilt.
---@param old lye.skeleton.Skeleton
---@param functions lye.skeleton.Function[]
local function rehashDeclarations(old, functions)
	local locals = {}
	for index = 1, columns.fileLocalCount(old) do
		locals[index] = {
			name = columns.fileLocalName(old, index),
			valueKind = columns.fileLocalValueKind(old, index),
			requireName = columns.fileLocalRequireName(old, index),
			annotationType = columns.fileLocalAnnotation(old, index),
		}
	end
	old.declHash = declarationFold(functions, locals, old.requires, old.globals, old.aliases,
		old.classes)
end
hash.rehashDeclarations = rehashDeclarations

--- Declaration and module hashes.
---@return number declarationHash
---@return integer learnedHash
---@return integer moduleHash
local function hashModule()
	local declarationHash = declarationFold(state.functions, state.locals, state.requires,
		state.globals, state.aliases, state.classes)
	for _, class in ipairs(state.classes) do class.learnedHash = learnedHashOfClass(class) end
	local learnedHash = learnedHashOfClasses(state.classes)
	local buffer = hash.scratch()
	for _, export in ipairs(state.exports) do
		buffer:put(export.base, "\0", export.field, "\0", export.valueKind, "\0")
	end
	for _, class in ipairs(state.classes) do
		buffer:put(class.name, "\0", class.declaredBy or "", "\0")
		for _, generic in ipairs(class.generics) do
			buffer:put(generic.name, "\0", generic.constraintText or "", "\0")
		end
		for _, parent in ipairs(class.parents) do buffer:put(parent, "\0") end
		if class.index then
			buffer:put(class.index.keyText, "\0", class.index.valueText, "\0")
			if class.index.total then buffer:put("!\0") end
		end
		if #class.fields > 1 then
			local fields = {}
			for index = 1, #class.fields do fields[index] = class.fields[index] end
			table.sort(fields, compareFieldName)
			for _, field in ipairs(fields) do
				buffer:put(field.name, "\0", field.type, "\0", field.optional and "?" or "", "\0")
				buffer:put(field.visibility or "", "\0", field.const and "const\0" or "",
					field.deprecated and "deprecated\0" or "")
			end
		elseif #class.fields > 0 then
			for _, field in ipairs(class.fields) do
				buffer:put(field.name, "\0", field.type, "\0", field.optional and "?" or "", "\0")
				buffer:put(field.visibility or "", "\0", field.const and "const\0" or "",
					field.deprecated and "deprecated\0" or "")
			end
		end
	end
	for _, alias in ipairs(state.aliases) do
		buffer:put(alias.name, "\0", alias.typeText, "\0")
		if alias.opaque then buffer:put("opaque\0") end
		for _, generic in ipairs(alias.generics) do
			buffer:put(generic.name, "\0", generic.constraintText or "", "\0")
		end
	end
	for _, cast in ipairs(state.casts) do
		buffer:put(cast.name, "\0", cast.spec, "\0")
	end
	for _, cast in ipairs(state.inlineCasts) do
		buffer:put(cast.typeText, "\0")
	end
	return declarationHash, learnedHash, hash.buffer(buffer)
end

--- Collect aliases from the annotation list.
local function buildAliases()
	local aliases = state.aliases
	local tables = state.tables or {}
	for _, annotation in ipairs(state.annotations) do
		if (annotation.tag == "alias" or annotation.tag == "opaque") and annotation.name then
			-- The doc reader splits the name before the marker, so `---@alias ffi.ct* ...`
			-- leaves the star in front of the body. It belongs to the alias name.
			local name, written = annotation.name, annotation.type
			if written then
				local marker, rest = written:match("^%s*(%*+)%s*(.*)$")
				if marker then name = name .. marker; written = rest end
			end
			local generics, body = {}, ""
			if written then generics, body = annotationText.parseGenerics(written) end
			aliases[#aliases + 1] = {
				name = name, generics = generics, typeText = annotationText.trimText(body),
				opaque = annotation.tag == "opaque" or nil,
				start = annotation.start, stop = annotation.stop,
			}
		elseif annotation.tag == "enum" then
			-- `---@enum Name` names the following table's literal values: the annotation's
			-- value type is the union of those values, not the table's widened number fields.
			local name = annotationText.trimText((annotation.text or ""):match("^%s*([%w_%.:%-%*]+)") or "")
			local source = state.text
			local open = source and source:find("{", annotation.stop, true)
			local body, enumFields = nil, nil
			if open ~= nil then body, enumFields = enums.parse(source, open) end
			if name ~= "" and body ~= nil then
				local openPos = open --[[@as integer ]]
				aliases[#aliases + 1] = {
					name = name, generics = {}, typeText = body,
					start = annotation.start, stop = annotation.stop,
				}
				-- Mark the table (local or the assigned field) whose members are the enum values:
				-- their types stay literals, so the enum's union covers the table's keys.
				local target = source:sub(annotation.stop + 1, openPos - 1):match("([%w_%.:]+)%s*=%s*$")
				local ownerName, field = nil, nil
				if target then ownerName, field = target:match("^(.*)%.([^%.]+)$") end
				for index = 1, #tables do
					local tableRecord = tables[index]
					if (target ~= nil and tableRecord.name == target)
						or (ownerName ~= nil and tableRecord.name == ownerName) then
						if field ~= nil then
							for writeIndex = 1, #tableRecord.writes do
								if tableRecord.writes[writeIndex] == field then
									tableRecord.enumWriteFields = tableRecord.enumWriteFields or {}
									tableRecord.enumWriteFields[field] = enumFields
									break
								end
							end
						end
						tableRecord.enum = name
						break
					end
				end
			end
		end
	end
end

---@param tree lye.Tree
---@return ffi.array<ffi.int32_t>
local function ownerColumn(tree)
	local needed = tree.count + 1
	if state.ownerOf and state.ownerCapacity >= needed then return state.ownerOf end
	local capacity = state.ownerCapacity or 256
	while capacity < needed do capacity = capacity * 2 end
	state.ownerOf = ffi.new("int32_t[?]", capacity)
	state.ownerCapacity = capacity
	return state.ownerOf
end

---@param tree lye.Tree
---@return ffi.array<ffi.int32_t>
local function positionColumn(tree)
	local needed = tree.count + 1
	if state.position and state.positionCapacity >= needed then return state.position end
	local capacity = state.positionCapacity or 256
	while capacity < needed do capacity = capacity * 2 end
	state.position = ffi.new("int32_t[?]", capacity)
	state.positionCapacity = capacity
	return state.position
end

--- Reset the module scratch so it never pins the skeleton it just returned.
local function release()
	local cleared = state --[[@as table<string, unknown> ]]
	cleared.text = nil
	cleared.tree = nil
	cleared.tokens = nil
	cleared.annotations = nil
	cleared.blocks = nil
	cleared.columns = nil
	cleared.ids = nil
	cleared.sliceHeads = nil
	cleared.sliceLengths = nil
	cleared.treeStrings = nil
	cleared.mapEntries = nil
	cleared.fields = nil
	cleared.spans = nil
	cleared.binding = nil
	cleared.pool = nil
	cleared.strings = nil
	cleared.stringIndex = nil
	cleared.stringHashes = nil
	cleared.context = nil
	cleared.functions = nil
	cleared.locals = nil
	cleared.oldSkeleton = nil
	cleared.tables = nil
	cleared.exports = nil
	cleared.importWrites = nil
	cleared.classes = nil
	cleared.captures = nil
	cleared.casts = nil
	cleared.inlineCasts = nil
	cleared.inlineCastByNode = nil
	cleared.aliases = nil
	cleared.requires = nil
	cleared.globals = nil
	cleared.cdefs = nil
	cleared.contexts = nil
	cleared.moduleContext = nil
	cleared.returnExpr = nil
	cleared.declarations = nil
	cleared.declarationAt = nil
	cleared.moduleIndex = nil
	cleared.localByDeclaration = nil
	cleared.tableByDeclaration = nil
	cleared.tableIndexByName = nil
	cleared.writesByDeclaration = nil
	cleared.writeNodesByDeclaration = nil
	cleared.writeExprsByDeclaration = nil
	cleared.captureByDeclaration = nil
	cleared.paramPosition = nil
	cleared.localByName = nil
	cleared.moduleIndexByName = nil
	cleared.classMap = nil
end
-- The kernel's explicit check option, read the same way `lye-types.store` reads it: a test or a
-- guard-page run turns it on, a production bench never pays for it.
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"] --[[@as { checkIds?: boolean }? ]]
local CHECK_STATE = TEST_SETUP ~= nil and TEST_SETUP.checkIds == true

--- Empty a reused counted scratch past `count`, so `#list` can never disagree with the number of
--- entries the build wrote. The check mode asserts the invariant the crash class broke: a loop
--- bounded by `#scratch` must not see the previous build's tail.
---@param list integer[]
---@param count integer
---@return nil
local function trimCounted(list, count)
	local length = #list
	if length > count then
		for index = length, count + 1, -1 do list[index] = nil end
	end
	if CHECK_STATE then
		assert(#list == count, "lye-skeleton: counted scratch kept " .. #list ..
			" entries for a build that wrote " .. count)
	end
end

--- One full build's module state. Every per-build field is reset here, at the single entry; a
--- field the previous tree left behind is a node id for that tree and reads a foreign row here.
---@param text string
---@param tree lye.Tree
---@param annotations lye.doc.File
---@return nil
local function resetState(text, tree, annotations)
	local list = annotations.annotations
	state.text = text
	state.tree = tree
	state.tokens = tree.tokens
	state.annotations = list
	state.blocks = annotationText.annotationBlocks(list, text)
	state.columns = tree.columns
	state.ids = tree.ids
	state.sliceHeads = tree.sliceHeads
	state.sliceLengths = tree.sliceLengths
	state.treeStrings = tree.strings
	state.mapEntries = tree.mapEntries
	state.fields = tree.fields
	state.spans = tree.spans
	state.pool = expr.newPool()
	state.strings = {}
	state.stringIndex = {}
	state.stringHashes = {}
	state.declOf = tree.binding
	state.declarations = tree.declarations
	state.ownerOf = ownerColumn(tree)
	state.position = positionColumn(tree)
	trimCounted(state.functionNodes, state.functionCount or 0)
	state.functionCount = 0
	trimCounted(state.assignmentNodes, state.assignmentCount or 0)
	state.assignmentCount = 0
	trimCounted(state.callNodes, state.callCount or 0)
	state.callCount = 0
	trimCounted(state.returnNodes, state.returnCount or 0)
	state.returnCount = 0
	state.moduleReturnNode = 0
	state.moduleReturnDone = false
	state.declarationAt = {}
	state.moduleIndex = {}
	state.localByDeclaration = {}
	state.tableByDeclaration = {}
	state.tableIndexByName = {}
	state.writesByDeclaration = {}
	state.writeNodesByDeclaration = {}
	state.writeExprsByDeclaration = {}
	state.captureByDeclaration = {}
	state.paramPosition = {}
	state.functions, state.locals, state.tables = {}, {}, {}
	state.oldSkeleton = nil
	state.exports, state.classes, state.captures, state.aliases = {}, {}, {}, {}
	state.importWrites = {}
	state.requires, state.globals, state.cdefs = {}, {}, {}
	state.contexts = {}
	state.context = nil
	state.moduleContext = nil --[[@as lye.skeleton.ExprContext ]]
	state.returnExpr = nil
	state.returnGroups = nil
	state.casts = nil --[[@as lye.skeleton.Cast[] ]]
	state.inlineCasts = nil --[[@as lye.skeleton.InlineCast[] ]]
	state.inlineCastByNode = nil
	state.functionFieldsByTable = nil
end

---@param text string
---@param tree lye.Tree?
---@param annotations lye.doc.File?
---@return lye.skeleton.Skeleton
local function buildInternal(text, tree, annotations)
	assert(type(text) == "string", "skeleton.build expects a string")
	local definition = (tree ~= nil and tree.definition == true)
		or text:match("^%s*%-%-%-@meta") ~= nil
	if definition then
		tree = parser.new(text, nil, true):parse()
	else
		tree = tree or parser.new(text):parse()
	end
	if not annotations then
		if text:find("@", 1, true) then
			annotations = doc.parse(text, tree.tokens)
		else
			annotations = { annotations = {} }
		end
	end
	resetState(text, tree, annotations)
	scanNodes(1, tree.count)
	-- Inline casts are read before any expression flush: every builder that encodes a root
	-- (module inits, assignments, returns) then wraps the node the cast is written on.
	local casts, inlineCasts = {}, {}
	for _, annotation in ipairs(state.annotations) do
		local cast = castOfAnnotation(annotation)
		if cast ~= nil then
			casts[#casts + 1] = cast
		else
			local inline = inlineCastOfAnnotation(annotation, tree, state.text)
			if inline ~= nil then inlineCasts[#inlineCasts + 1] = inline end
		end
	end
	state.casts, state.inlineCasts = casts, inlineCasts
	expr.noteInlineCasts(state, inlineCasts)
	local declarations = state.declarations
	for declaration = 1, tree:declarationCount() do
		local value = declarations[declaration].value
		if value ~= 0 and not state.declarationAt[value] then
			state.declarationAt[value] = declaration
		end
	end
	buildFunctions()
	fillOwners(1, tree.count)
	buildLoopControlTypes()
	buildLocals()
	buildContexts()
	encodeModuleInits()
	buildAssignments()
	buildImportWrites()
	buildClasses()
	buildRequires()
	buildAliases()
	buildReturns()
	buildExportPaths()
	expr.flush(state)
	-- Encoding a root can reference a function-local summary the first flush created; its
	-- initializer is then deferred, and may reference yet another one. Join every local the
	-- flushed roots reach, not only the ones present before the first flush.
	for index = 1, #state.functions do
		local owner = state.functions[index].ownerExecution
		if owner and owner ~= 0 then expr.ensureLocalSummary(state, owner) end
	end
	for _ = 1, 8 do
		expr.fillLocalsAll(state, state.contexts, state.moduleContext)
		expr.flush(state)
		local pending = state.moduleContext.pendingCount > 0
		for index = 1, #state.contexts do
			if state.contexts[index].pendingCount > 0 then pending = true break end
		end
		if not pending then break end
	end
	resolveTableTailRaises()
	local returnGroups = state.returnGroups
	if returnGroups then
		local returnsHashes = {}
		expr.hashGroups(state, state.pool, returnGroups.roots, returnGroups.functions,
			returnsHashes, returnGroups.count)
		local functions = state.functions
		-- Whether the body can fall off its end is part of the inferred return (it adds nil),
		-- so a change to it must invalidate the same dependents as a changed return expression.
		for index = 1, #functions do
			local value = returnsHashes[index] or 0
			functions[index].returnsHash =
				(value * 2 + (functions[index].fallsOffEnd and 1 or 0)) % 2 ^ 52
		end
	end
	buildCaptures()
	-- A local-function declaration's body is the declaration's function value. The statement
	-- node carries the binding; attach that body to its summary when it is the only value.
	for at = 1, state.functionCount do
		local node = state.functionNodes[at]
		local declaration = state.tree.binding[node]
		local localRecord = declaration ~= 0 and state.localByDeclaration[declaration] or nil
		if localRecord and #(localRecord.writeExprs or {}) <= 1 and localRecord.functionIndex == nil then
			localRecord.functionIndex = at
		end
	end
	local declarationHash, learnedHash, moduleHash = hashModule()
	local stable = {}
	for index = 1, #state.functions do stable[index] = stableFunction(state.functions[index]) end
	local store = columns.packReturns(state.functions, stable)
	columns.packParams(store, state.functions, stable)
	columns.packLocals(store, state.functions, stable)
	columns.packAnnotations(store, state.functions, stable)
	columns.packOwners(store, state.functions)
	columns.packFieldWrites(store, state.functions, stable)
	for index = 1, #stable do stable[index].fieldWritesHash = fieldWritesHash(store, index) end
	columns.packFileLocals(store, state.locals)
	-- Hand the geometric expression pool directly to the skeleton; copying it down to an exact
	-- size at finish paid a full arena allocation and copy only to grow it again on the next edit.
	---@param record table<string, unknown>
	local function shareRecordArrays(record)
		local fields = record
		for _, name in ipairs({
			"parents", "parentStarts", "parentStops", "fields", "selfWrites", "generics",
			"operators", "constructorIndex", "fieldExprs", "writes", "writeExprs", "writeTypes",
			"writeLearned", "writeConditional", "writeNil", "owners", "writeOwners", "exports",
			"localWrites",
		}) do
			local value = fields[name]
			if type(value) == "table" then
				local map = value --[[@as table<unknown, unknown>]]
				if next(map) == nil then fields[name] = EMPTY_GUARDS end
			end
		end
	end
	for index = 1, #state.tables do shareRecordArrays(state.tables[index]) end
	for index = 1, #state.classes do shareRecordArrays(state.classes[index]) end
	for index = 1, #state.captures do shareRecordArrays(state.captures[index]) end
	for index = 1, #state.aliases do shareRecordArrays(state.aliases[index]) end
	local result = {
		functions = stable, columns = store, returnExpr = state.returnExpr,
		exports = state.exports, tables = state.tables, classes = state.classes,
		requires = state.requires, globals = state.globals, cdefs = state.cdefs,
		captures = state.captures, aliases = state.aliases, importWrites = state.importWrites,
		casts = casts, inlineCasts = inlineCasts,
		strings = state.strings, stringHashes = state.stringHashes, pool = state.pool,
		stringIndex = state.stringIndex, localByName = state.localByName,
		textLength = #text, hash = moduleHash, moduleHash = moduleHash,
		declHash = declarationHash, learnedHash = learnedHash, definition = definition, revision = 1,
		offsetLog = {}, offsetCount = 0, editCount = 0,
	} --[[@as lye.skeleton.Skeleton]]
	for _, name in ipairs({ "exports", "tables", "classes", "requires", "globals", "cdefs",
		"captures", "aliases", "importWrites", "casts", "inlineCasts" }) do
		local fields = result --[[@as table<string, unknown>]]
		local value = fields[name]
		if type(value) == "table" then
			local map = value --[[@as table<unknown, unknown>]]
			if next(map) == nil then fields[name] = EMPTY_GUARDS end
		end
	end
	local indexById = {}
	for index = 1, #stable do indexById[stable[index].id] = index end
	result.indexById = indexById
	offset.stampSkeleton(result)
	release()
	return result
end

--- A table view of one expression root, for consumers that prefer columns to pool offsets.
--- The returned `a`, `b` and `c` are root-local node ids and `text`/`names` are strings.
---@param value lye.skeleton.Skeleton
---@param root integer
---@return { kind: integer[], a: (integer?)[], b: (integer?)[], c: (integer?)[], text: (string?)[], ref: (integer?)[], refIndex: integer[], list: table<integer, integer[]>?, names: table<integer, string[]>?, safe: boolean[], count: integer }
function skeleton.exprColumns(value, root)
	local pool = value.pool
	local base = root - 1
	local count = pool.rootCount[root]
	local kind, a, b, c, ref, refIndex = {}, {}, {}, {}, {}, {}
	local text, names, list, safe = {}, {}, {}, {}
	for index = 1, count do
		local slot = base + index
		kind[index] = pool.kind[slot]
		local operand = pool.a[slot]
		if pool.kind[slot] == expr.EXPR.functionLiteral then
			a[index] = operand ~= 0 and operand or nil
		else
			a[index] = operand == 0 and nil or operand - base
		end
		operand = pool.b[slot]
		b[index] = operand == 0 and nil or operand - base
		operand = pool.c[slot]
		c[index] = operand == 0 and nil or operand - base
		local textId = pool.text[slot]
		if textId ~= 0 then text[index] = value.strings[textId] end
		ref[index] = pool.ref[slot] ~= 0 and pool.ref[slot] or nil
		refIndex[index] = pool.refIndex[slot]
		safe[index] = pool.safe[slot] ~= 0
		local length = pool.listLen[slot]
		if length > 0 then
			local start = pool.listStart[slot]
			local values = {}
			for at = 1, length do
				local index = start + at - 1
				values[at] = pool.listValues[index] - base
			end
			list[index] = values
		end
		local nameLength = pool.namesLen[slot]
		if nameLength > 0 then
			local start = pool.namesStart[slot]
			local values = {}
			for at = 1, nameLength do
				local id = pool.listNames[start + at - 1]
				values[at] = id ~= 0 and value.strings[id] or ""
			end
			names[index] = values
		end
	end
	return { kind = kind, a = a, b = b, c = c, text = text, ref = ref, refIndex = refIndex,
		list = list, names = names, safe = safe, count = count }
end

---@param value lye.skeleton.Skeleton
---@return string
function skeleton.encode(value)
	return serialize.encode(value)
end

---@param text string
---@return lye.skeleton.Skeleton
function skeleton.decode(text)
	return serialize.decode(text)
end

---@param text string
---@param tree lye.Tree?
---@param annotations lye.doc.File?
---@return lye.skeleton.Skeleton
--- Fold the expression arms the target cannot run into a tree the skeleton and the lowerer may
--- read. The retained parse tree is never written into: the incremental parser resumes from it,
--- so a folded shape there would corrupt the next resume. A file with no platform-decided arm
--- keeps its tree (and pays no second parse).
---@param text string
---@param tree lye.Tree the retained, unfolded parse
---@param target lye.Target?
---@param definition boolean?
---@return lye.Tree
function skeleton.foldTree(text, tree, target, definition)
	-- A platform comparison always spells `jit.os`/`jit.arch` (or `ffi.`), so a tree that never
	-- interned either identifier has nothing to fold. The scope walk below costs 4-6 ms of every
	-- edit on a 4.4k-line file and returns no folds for a file without platform checks.
	if tree.stringIds["os"] == nil and tree.stringIds["arch"] == nil then return tree end
	local platform = require("lye-doc.platform")
	local _, folded = platform.inactiveForTree(tree, target)
	if next(folded) == nil then return tree end
	local copy = parser.new(text, nil, definition == true):parse()
	platform.prepareTree(copy, target)
	-- The skeleton's body patch reuses the nodes the parse kept; a copy has none, but the edit
	-- offsets and declaration prefix still describe the same text.
	copy.binderFrom = tree.binderFrom
	copy.binderDeclPrefix = tree.binderDeclPrefix
	copy.binderTokenIndex = tree.binderTokenIndex
	return copy
end

--- Build a file's skeleton from the tree the checker and soft evaluation will use. This is the
--- one build path: an editor open and the canonical corpus tool both fold through it.
---@param text string
---@param tree lye.Tree
---@param annotations lye.doc.File?
---@param target lye.Target?
---@param definition boolean?
---@return lye.skeleton.Skeleton built
---@return lye.Tree checkTree
function skeleton.buildFile(text, tree, annotations, target, definition)
	local checkTree = skeleton.foldTree(text, tree, target, definition)
	return skeleton.build(text, checkTree, annotations), checkTree
end

---@param text string
---@param tree lye.Tree?
---@param annotations lye.doc.File?
---@return lye.skeleton.Skeleton
function skeleton.build(text, tree, annotations)
	return buildInternal(text, tree, annotations)
end

local tokenAtOrAfter = hash.tokenAtOrAfter


---@param tokens lye.lexer.Tokens
---@param from integer
---@return integer
local function firstTouching(tokens, from)
	local index = tokenAtOrAfter(tokens, from)
	local stops = tokens.stops
	while index > 1 and stops[index - 1] >= from do index = index - 1 end
	return index
end

---@param text string
---@return boolean
local function isDocComment(text)
	if text:byte(1) == 45 and text:byte(2) == 45 and text:byte(3) == 45 then return true end
	return text:find("@", 1, true) ~= nil
end


--- Whether an edit touched a doc comment. A pure insertion immediately before one only shifts it;
--- the comment survives verbatim, so a body patch may keep it. An edit inside or changing a doc
--- comment still rebuilds.
---@param oldTokens lye.lexer.Tokens?
---@param tree lye.Tree
---@param text string
---@param editStart integer
---@param editStop integer
---@param newStop integer
---@param delta integer
---@return boolean
local function touchesDocComment(oldTokens, tree, text, editStart, editStop, newStop, delta)
	---@param tokens lye.lexer.Tokens
	---@param from integer
	---@param to integer
	---@return boolean
	local function touched(tokens, from, to)
		if from > to then to = from end
		local starts, kinds, texts = tokens.starts, tokens.kinds, tokens.texts
		local index = firstTouching(tokens, from)
		while index <= tokens.count and starts[index] <= to do
			local tokenText = texts[index] --[[@as string ]]
			if kinds[index] == lexer.KIND.comment and isDocComment(tokenText) then return true end
			index = index + 1
		end
		return false
	end
	if touched(tree.tokens, editStart, newStop) then return true end
	if oldTokens == nil or not touched(oldTokens, editStart, editStop) then return false end
	if editStop >= editStart then return true end
	local firstOld = tokenAtOrAfter(oldTokens, editStart)
	if firstOld < 1 or oldTokens.starts[firstOld] ~= editStart
		or oldTokens.kinds[firstOld] ~= lexer.KIND.comment
		or not isDocComment(oldTokens.texts[firstOld] --[[@as string ]]) then
		return true
	end
	local length = oldTokens.stops[firstOld] - editStart + 1
	local shifted = editStart + delta
	return text:sub(shifted, shifted + length - 1) ~= oldTokens.texts[firstOld]
end

---@param functions lye.skeleton.Function[]
---@param position integer
---@return integer
local function functionIndexAtOrBefore(functions, position)
	local low, high, found = 1, #functions, 0
	while low <= high do
		local mid = math.floor((low + high) / 2)
		local record = functions[mid] --[[@as lye.skeleton.Function]]
		if record.start <= position then found = mid; low = mid + 1 else high = mid - 1 end
	end
	return found
end


---@param tree lye.Tree
---@param node integer
---@return integer
local function subtreeStart(tree, node)
	local columns, stride = tree.columns, STRIDE
	local startColumn = C_START
	local nodeStart = columns[node * stride + startColumn]
	local at = node - 1
	while at > 0 do
		if columns[at * stride + startColumn] < nodeStart then break end
		at = at - 1
	end
	return at + 1
end

--- Whether a record's position is inside the edit's span. Old records keep a base coordinate;
--- after a deletion their current position maps before the new body start, so the base span is
--- the only stable classification. Fresh records from the scan are already in current text.
---@param record { start: integer }
---@param baseFrom integer?
---@param baseTo integer?
---@param from integer
---@param to integer
---@return boolean
local function recordInSpan(record, baseFrom, baseTo, from, to)
	local base = rawget(record, "startBase") --[[@as integer? ]]
	if base ~= nil and baseFrom ~= nil then return base >= baseFrom and base <= baseTo end
	return record.start >= from and record.start <= to
end

---@param list { start: integer }[]
---@param baseFrom integer?
---@param baseTo integer?
---@param from integer
---@param to integer
---@param additions { start: integer }[]
---@return { start: integer }[] merged
local function spliceRecords(list, baseFrom, baseTo, from, to, additions)
	local kept = {}
	for index = 1, #list do
		local record = list[index]
		if not recordInSpan(record, baseFrom, baseTo, from, to) then kept[#kept + 1] = record end
	end
	local merged = {}
	local left, right = 1, 1
	while left <= #kept and right <= #additions do
		if kept[left].start <= additions[right].start then
			merged[#merged + 1] = kept[left]; left = left + 1
		else
			merged[#merged + 1] = additions[right]; right = right + 1
		end
	end
	while left <= #kept do merged[#merged + 1] = kept[left]; left = left + 1 end
	while right <= #additions do merged[#merged + 1] = additions[right]; right = right + 1 end
	return merged
end

---@param class lye.skeleton.Class
---@param functionIndex integer
---@param additions { start: integer, write: lye.skeleton.SelfWrite }[]
local function spliceSelfWrites(class, functionIndex, additions)
	local kept, removed = {}, false
	for _, write in ipairs(class.selfWrites) do
		if write.functionIndex == functionIndex then removed = true else kept[#kept + 1] = write end
	end
	if not removed and #additions == 0 then return end
	local result = {}
	local inserted = false
	for _, write in ipairs(kept) do
		if not inserted and write.functionIndex > functionIndex then
			for index = 1, #additions do result[#result + 1] = additions[index].write end
			inserted = true
		end
		result[#result + 1] = write
	end
	if not inserted then
		for index = 1, #additions do result[#result + 1] = additions[index].write end
	end
	class.selfWrites = result
end

--- The global writes the current tree makes, in source order. This is the file's whole global
--- contribution; a body patch keeps the previous list only when it equals this set exactly.
--- With `id` only that assignment's writes are collected into `out` (the dirty body's list).
---@param state lye.skeleton.State
---@param tree lye.Tree
---@param id integer?
---@param out {name: string, start: integer}[]?
---@return {name: string, start: integer}[]
local function currentGlobals(state, tree, id, out)
	out = out or {}
	if id ~= nil then
		assignmentGlobals(state, tree, id, out)
		return out
	end
	-- `state.assignmentNodes` is narrowed to the dirty function's subtree by `scanNodes` before
	-- this runs, so walk the tree's assignment index: the file's whole global contribution is
	-- every target of every assignment, in source order, by the same rule the build uses.
	for at = 1, tree:kindCount(KIND.assignment) do
		assignmentGlobals(state, tree, tree:kindAt(KIND.assignment, at), out)
	end
	return out
end

---@param a lye.skeleton.Global[]
---@param b lye.skeleton.Global[]
---@return boolean
local function sameGlobals(a, b)
	if #a ~= #b then return false end
	for index = 1, #a do
		local left = a[index]
		local right = b[index] --[[@as lye.skeleton.Global]]
		if left.name ~= right.name or left.start ~= right.start then return false end
	end
	return true
end

---@param old lye.skeleton.Skeleton
---@param baseFrom integer?
---@param baseTo integer?
---@param from integer
---@param to integer
---@param additions lye.skeleton.Global[]
---@param tree lye.Tree
---@return lye.skeleton.Global[]
local function spliceGlobals(old, baseFrom, baseTo, from, to, additions, tree)
	---@type lye.skeleton.Global[]
	local kept = {}
	---@type string[]
	local removed = {}
	for _, record in ipairs(old.globals) do
		if recordInSpan(record, baseFrom, baseTo, from, to) then
			removed[#removed + 1] = record.name
		else
			kept[#kept + 1] = record
		end
	end
	---@type table<string, lye.skeleton.Global>
	local byName = {}
	for _, record in ipairs(kept) do byName[record.name] = record end
	---@type lye.skeleton.Global[]
	local valid = {}
	for _, record in ipairs(additions) do
		if record.name ~= nil then
			local held = byName[record.name]
			if not held then
				byName[record.name] = record
				valid[#valid + 1] = record
			elseif record.start < held.start then
				offset.set(held, "start", record.start)
			end
		end
	end
	if #removed > 0 then
		local columns = state.columns
		for _, name in ipairs(removed) do
			if not byName[name] then
				local found = 0
				for _, record in ipairs(currentGlobals(state, tree)) do
					if record.name == name and (found == 0 or record.start < found) then
						found = record.start
					end
				end
				if found ~= 0 then
					local record = { name = name, start = found }
					byName[name] = record
					valid[#valid + 1] = record
				end
			end
		end
	end
	---@type lye.skeleton.Global[]
	local merged = {}
	for _, record in ipairs(kept) do merged[#merged + 1] = record end
	for _, record in ipairs(valid) do merged[#merged + 1] = record end
	table.sort(merged, compareStart)
	return merged
end

--- Patch `old` after one contiguous edit inside a function body. The dirty function's records
--- are rebuilt through the same encoders as `build`; later offsets shift in place; structural
--- edits fall back to the full builder.
---@param old lye.skeleton.Skeleton
---@param tree lye.Tree
---@param editStart integer
---@param editStop integer
---@param delta integer
---@param annotations lye.doc.File?
---@param oldTokens lye.lexer.Tokens? the stream the old skeleton was built from
---@return lye.skeleton.Skeleton
function skeleton.update(old, tree, editStart, editStop, delta, annotations, oldTokens)
	local text = tree.source
	-- The string pool is reused and append-only: an edit that interns a string (require text, a
	-- string literal, a renamed local) leaves the old text behind and appends the new one, so the
	-- patched skeleton would encode differently from a full build even with every record right.
	-- Rebuild from the tree in that case; it is still far cheaper than reopening the document.
	local stringCount = #old.strings
	local fallback = function() return buildInternal(text, tree, annotations --[[@as lye.doc.File? ]]) end
	-- The cast rows and the expression encoder read the annotations; a patch that skipped them
	-- could not equal a cold build of the same text, so parse them the way a build would.
	if not annotations then annotations = expr.annotations(text, tree) end
	if type(text) ~= "string" or old.textLength + delta ~= #text then return fallback() end
	local functions = old.functions
	local functionCount = tree:kindCount(KIND["function"])
	if functionCount ~= #functions then return fallback() end
	local newLength = editStop - editStart + 1 + delta
	if newLength < 0 or editStart + newLength - 1 > #text then return fallback() end
	local newStop = editStart + newLength - 1

	-- A patch rebuilds only the dirty body; every other record keeps its id, name, parameter list
	-- and signature. An edit inside a function's header (`function` or the name path up to the
	-- first body byte) changes exactly those fields, and the record that contains the edit can be
	-- the parent when the parse recovered the header as a body statement. Rebuild instead, so the
	-- patched skeleton is the cold one.
	-- Both sides are old-text positions: the previous build's log has not taken this edit yet. An
	-- insertion occupies no old range, so it touches a header only strictly inside it; an
	-- insertion at either edge leaves the header's own text the same. Only a function starting at
	-- or before the edit can contain it, and its ancestors are reached through `parent`, so the
	-- walk is the nesting depth. A function that starts inside a multi-function edit makes the
	-- last such record the one to test.
	---@param record lye.skeleton.Function
	---@return boolean
	local function touchesHeader(record)
		return record.start ~= nil and record.bodyStart ~= nil
			and record.start <= editStop and record.bodyStart > editStart
	end
	local enclosing = functionIndexAtOrBefore(functions, editStart)
	while enclosing ~= 0 do
		local record = functions[enclosing] --[[@as lye.skeleton.Function]]
		if touchesHeader(record) then return fallback() end
		enclosing = record.parent
	end
	local lastStarting = functionIndexAtOrBefore(functions, editStop)
	if lastStarting ~= 0 and touchesHeader(functions[lastStarting] --[[@as lye.skeleton.Function]]) then return fallback() end

	local dirty = functionIndexAtOrBefore(functions, editStart)
	while dirty ~= 0 do
		local record = functions[dirty] --[[@as lye.skeleton.Function]]
		if record.bodyStart <= editStart and editStop <= record.bodyStop then break end
		dirty = record.parent
	end
	if dirty == 0 then return fallback() end
	local dirtyRecord = functions[dirty] --[[@as lye.skeleton.FunctionBuild]]
	-- `importWrites` is built from the whole module's assignments and is not patched per body.
	-- A write the dirty body had is gone or moved; a write it gains is below. Either way the
	-- cold builder is the only rule that rebuilds the list, so the edit takes that path.
	if old.importWrites ~= nil then
		for index = 1, #old.importWrites do
			if old.importWrites[index].owner == dirty then return fallback() end
		end
	end
	local dirtyBodyStart, dirtyBodyStop = dirtyRecord.bodyStart, dirtyRecord.bodyStop
	-- Both sides are checked. A deletion has no range in the new text, and the token that held it
	-- is the one that says what it was: removing a dash from `---@param` leaves a plain comment
	-- that still carries the `@`, while removing one from `--- prose` leaves nothing the new
	-- stream can see, and the annotation or the documentation that line held is gone either way.
	if touchesDocComment(oldTokens, tree, text, editStart, editStop, newStop, delta) then return fallback() end
	-- The update patches the previous build's arrays in place (`returnNodes`, `assignmentNodes`
	-- and `callNodes` are shifted, not rebuilt), so those counts stay. Every field only a full
	-- build assigns is cleared here: a document comment cannot reach this path.
	state.casts = nil --[[@as lye.skeleton.Cast[] ]]
	state.inlineCasts = nil --[[@as lye.skeleton.InlineCast[] ]]
	state.inlineCastByNode = nil
	state.context = nil
	state.moduleContext = nil --[[@as lye.skeleton.ExprContext ]]
	state.returnGroups = nil
	state.returnExpr = nil
	state.moduleReturnDone = false
	state.moduleReturnNode = 0
	state.text, state.tree, state.tokens = text, tree, tree.tokens
	state.annotations = annotations and annotations.annotations or EMPTY_ANNOTATIONS
	state.blocks = annotationText.annotationBlocks(state.annotations, text)
	local inlineCasts = {}
	for index = 1, #state.annotations do
		local annotation = state.annotations[index]
		if castOfAnnotation(annotation) == nil then
			local inline = inlineCastOfAnnotation(annotation, tree, text)
			if inline ~= nil then inlineCasts[#inlineCasts + 1] = inline end
		end
	end
	expr.noteInlineCasts(state, inlineCasts)
	state.columns, state.ids = tree.columns, tree.ids
	state.tree = tree
	state.sliceHeads, state.sliceLengths = tree.sliceHeads, tree.sliceLengths
	state.treeStrings = tree.strings
	state.mapEntries, state.fields, state.spans = tree.mapEntries, tree.fields, tree.spans
	state.declOf = tree.binding
	state.declarations = tree.declarations
	state.pool = old.pool
	state.strings = old.strings
	state.stringHashes = old.stringHashes
	state.stringIndex = old.stringIndex --[[@as table<string, integer> ]]
	if not state.stringIndex then
		state.stringIndex = {}
		for index = 1, #old.strings do state.stringIndex[old.strings[index]] = index end
		old.stringIndex = state.stringIndex
	end
	state.moduleIndex = {}
	state.moduleIndexByName = {}
	for index = 1, columns.fileLocalCount(old) do
		state.moduleIndexByName[columns.fileLocalName(old, index)] = index
	end
	state.localByName = old.localByName
	if not state.localByName then
		state.localByName = {}
		for index = 1, columns.fileLocalCount(old) do
			state.localByName[columns.fileLocalName(old, index)] = index
		end
		old.localByName = state.localByName
	end
	state.paramPosition = {}
	state.functions = functions --[[@as lye.skeleton.FunctionBuild[] ]]
	-- The module locals are not rebuilt by a body edit, and a reference the dirty body starts
	-- making needs their index in the previous build's slice. The packed columns are the only
	-- copy, so a name lookup reads them directly instead of materializing records.
	state.oldSkeleton = old
	state.ownerOf = ownerColumn(tree)
	state.position = positionColumn(tree)
	buildLoopControlTypes()
	state.contexts = {}
	state.context = nil

	-- Only the dirty function and its nested functions can change. Match those; records
	-- outside are offset-shifted in place.
	local position = state.position
	local updateNodes = state.sortKeys
	local kindHead, kindNodes = tree.kindHead, tree.kindNodes
	local kindLength = tree.kindLength[KIND["function"]]
	local functionHead = kindHead[KIND["function"]]
	local dirtyNewStart = dirtyRecord.start > editStop and dirtyRecord.start + delta or dirtyRecord.start
	local dirtyNewStop = dirtyRecord.stop > editStop and dirtyRecord.stop + delta or dirtyRecord.stop
	local nested = {}
	local nestedCount = 0
	local expected = {}
	local nestedFirst = functionIndexAtOrBefore(functions, dirtyRecord.start) + 1
	local nestedIndex = nestedFirst
	while nestedIndex <= #functions and (functions[nestedIndex] --[[@as lye.skeleton.Function]]).start <= dirtyRecord.stop do
		local record = functions[nestedIndex] --[[@as lye.skeleton.Function]]
		if record.stop <= dirtyRecord.stop then
			local expectedStart = record.start > editStop and record.start + delta or record.start
			local expectedStop = record.stop > editStop and record.stop + delta
				or (record.stop >= editStart and record.stop + delta) or record.stop
			local expectedBodyStart = record.bodyStart > editStop and record.bodyStart + delta
				or record.bodyStart
			local expectedBodyStop = record.bodyStop > editStop and record.bodyStop + delta
				or record.bodyStop
			expected[expectedStart] = { index = nestedIndex, stop = expectedStop,
				bodyStart = expectedBodyStart, bodyStop = expectedBodyStop }
			nestedCount = nestedCount + 1
			nested[nestedCount] = { index = nestedIndex, start = expectedStart, stop = expectedStop }
		end
		nestedIndex = nestedIndex + 1
	end
	local dirtyNode, matched = 0, 0
	for at = 1, kindLength do
		local node = kindNodes[functionHead + at - 1]
		local nodeStart = state.tree:columnAt(node, C_START)
		if nodeStart == dirtyNewStart then
			dirtyNode = node
			position[node] = dirty
		elseif nodeStart > dirtyNewStart and nodeStart <= dirtyNewStop then
			local entry = expected[nodeStart]
			if entry then
				if state.tree:columnAt(node, C_STOP) ~= entry.stop then return fallback() end
				-- A nested body can change shape without moving its node start/stop (a recovered
				-- header turns a statement into the body). Its hash must cover the body the
				-- lowering reads, or a retained check answers from a different instruction range.
				local bodyStart, bodyStop = state.tree:functionInterior(node)
				if bodyStart ~= entry.bodyStart or bodyStop ~= entry.bodyStop then return fallback() end
				position[node] = entry.index
				updateNodes[entry.index] = node
				matched = matched + 1
			end
		end
	end
	if dirtyNode == 0 or matched ~= nestedCount then return fallback() end
	updateNodes[dirty] = dirtyNode
	-- The position column may have been regrown and zeroed by this tree; rebuild every
	-- function node's index, not only the dirty one, so parameter references in other bodies
	-- keep the function index their expression hash recorded.
	for index = 1, #functions do
		local record = functions[index]
		local expectedStart = record.start > editStop and record.start + delta or record.start
		for at = 1, kindLength do
			local node = kindNodes[functionHead + at - 1]
			if state.tree:columnAt(node, C_START) == expectedStart then
				position[node] = index
				break
			end
		end
	end

	-- A body edit moves the edited function's whole node by the edit delta. When the new tree's
	-- extent differs from that, the function swallowed or lost statements at its edge (a recovered
	-- tree can end it early), and a patch would describe a different body than a cold build. A
	-- faulted parse's spans are recovery guesses, so only a valid tree is held to the shift; the
	-- engine's body-fault checks decide whether a recovered edit can keep its other records.
	if tree.diagnostics == nil or #tree.diagnostics == 0 then
		local dirtyNodeStart = state.tree:columnAt(dirtyNode, C_START)
		local dirtyNodeStop = state.tree:columnAt(dirtyNode, C_STOP)
			if dirtyNodeStart ~= dirtyRecord.start
				or dirtyNodeStop ~= dirtyRecord.stop + delta then
				return fallback()
			end
	end
	nodeBodyStart, nodeBodyStop = state.tree:functionInterior(dirtyNode)
		if nodeBodyStart == nil or nodeBodyStart ~= dirtyBodyStart
			or nodeBodyStop ~= dirtyBodyStop + delta then
			return fallback()
		end

	-- The log applies the shift lazily; no record is touched.
	local newBodyStart = nodeBodyStart --[[@as integer ]]
	local newBodyStop = nodeBodyStop --[[@as integer ]]
	local baseBodyStart, baseBodyStop
	if dirtyBodyStart ~= nil and dirtyBodyStop ~= nil then
		baseBodyStart = offset.baseOf(old, dirtyBodyStart)
		baseBodyStop = offset.baseOf(old, dirtyBodyStop)
	end
	offset.add(old, offset.baseOf(old, editStart), delta)
	-- Class records carry position arrays (`parentStarts`/`parentStops`), which the scalar lazy
	-- log cannot hold. They are few, so shift them eagerly. A class whose comment lies inside the
	-- dirty body is rebuilt by the patch in current coordinates and is skipped here.
	local oldClasses = old.classes
	---@param position integer?
	---@return integer
	local function shifted(position)
		if position ~= nil and position > editStop then return position + delta end
		return position --[[@as integer ]]
	end
	if oldClasses ~= nil then
		for classIndex = 1, #oldClasses do
			local class = oldClasses[classIndex]
			local start = class.start
			if start ~= nil and not (start >= dirtyBodyStart and start <= dirtyBodyStop) then
				class.start = shifted(class.start)
				class.stop = shifted(class.stop)
				class.annotatedStart = shifted(class.annotatedStart)
				local parentStarts, parentStops = class.parentStarts, class.parentStops
				if parentStarts ~= nil then
					for index = 1, #parentStarts do parentStarts[index] = shifted(parentStarts[index]) end
				end
				if parentStops ~= nil then
					for index = 1, #parentStops do parentStops[index] = shifted(parentStops[index]) end
				end
			end
		end
	end
	-- Function annotations carry their own offsets; those outside the rebuilt body move with
	-- the text exactly like the class arrays above.
	for fn = 1, #functions do
		local record = functions[fn]
		local annotations = record.annotations
		if annotations ~= nil and not (record.start >= dirtyBodyStart and record.start <= dirtyBodyStop) then
			local params = annotations.params
			if params ~= nil then
				for index = 1, #params do
					local param = params[index]
					param.typeStart = shifted(param.typeStart)
					param.typeStop = shifted(param.typeStop)
				end
			end
			local spans = annotations.returnSpans
			if spans ~= nil then
				for index = 1, #spans do
					spans[index].start = shifted(spans[index].start)
					spans[index].stop = shifted(spans[index].stop)
				end
			end
			spans = annotations.overloadSpans
			if spans ~= nil then
				for index = 1, #spans do
					spans[index].start = shifted(spans[index].start)
					spans[index].stop = shifted(spans[index].stop)
				end
			end
		end
	end
	-- The packed annotation span columns are current positions, not lazy bases: the scalar offset
	-- log cannot reach them. Shift them with the records they belong to.
	offset.shiftAnnotationSpans(old.columns, editStop, delta)

	local lo = subtreeStart(tree, dirtyNode)
	scanNodes(lo, dirtyNode)
	local owner = state.ownerOf
	for id = lo, dirtyNode do owner[id] = dirty end
	for nestedIndex = 1, nestedCount do
		local entry = nested[nestedIndex] --[[@as { index: integer, start: integer, stop: integer }]]
		local index = entry.index
		local node = updateNodes[index] --[[@as integer ]]
		local first = node
		local start = state.tree:columnAt(node, C_START) --[[@as integer ]]
		while first > lo and state.tree:columnAt(first - 1, C_START) >= start do
			first = first - 1
		end
		for id = first, node do owner[id] = index end
	end

	-- A nested closure's references and capture records depend on this body's local declarations.
	-- The patch rebuilds only the dirty body's own expressions, so a local added, removed or
	-- written here cannot update a nested body's declaring function or the capture union it
	-- reads. Those changes take the cold builder instead of leaving the nested record stale.
	if nestedCount > 0 then
		local needsCaptureRebuild = false
		for _, capture in ipairs(old.captures or {}) do
			local declStart = capture.declStart or 0
			if declStart >= dirtyBodyStart and declStart <= dirtyBodyStop then
				needsCaptureRebuild = true
				break
			end
		end
		if not needsCaptureRebuild and newStop >= editStart then
			local declarations = state.declarations
			for declaration = 1, tree:declarationCount() do
				local row = declarations[declaration]
				if row.functionNode == dirtyNode then
					if row.start <= newStop and row.stop >= editStart then
						needsCaptureRebuild = true
						break
					end
					local value = row.value or 0
					if value ~= 0 then
						local valueStart, valueStop = tree:columnAt(value, C_START),
							tree:columnAt(value, C_STOP)
						if valueStart <= newStop and valueStop >= editStart then
							needsCaptureRebuild = true
							break
						end
					end
				end
			end
		end
		if not needsCaptureRebuild and newStop >= editStart then
			for at = 1, state.assignmentCount do
				local id = state.assignmentNodes[at] --[[@as integer ]]
				if owner[id] == dirty then
					local target = rawTarget(tree, id)
					local declaration = target ~= 0 and state.declOf[target] or 0
					local row = declaration ~= 0 and state.declarations[declaration] or nil
					if row and row.functionNode == dirtyNode then
						local start, stop = tree:columnAt(id, C_START), tree:columnAt(id, C_STOP)
						if start <= newStop and stop >= editStart then
							needsCaptureRebuild = true
							break
						end
					end
				end
			end
		end
		if needsCaptureRebuild then return fallback() end
	end



	dirtyRecord.locals = {}
	local params = {}
	local paramSlice = state.tree:columnAt(dirtyNode, C_B)
	local paramCount = paramSlice == 0 and 0 or state.sliceLengths[paramSlice]
	for paramIndex = 1, paramCount do
		params[state.ids[state.sliceHeads[paramSlice] + paramIndex - 1]] = paramIndex
	end
	local dirtyWrites, dirtyWriteNodes = {}, {}
	local context = newContext(position, dirty, params, dirtyRecord.locals,
		state.moduleIndex, dirtyWrites, dirtyWriteNodes)
	state.contexts[dirty] = context
	context.trackLocals = true
	---@type table<string, { owner: integer, start: integer, expr: integer, functionIndex: integer? }[]>
	local moduleAdds = {}
	---@type table<string, boolean>
	local moduleTouched = {}
	---@type lye.skeleton.Global[]
	local newGlobals = {}
	---@type table<string, { start: integer, write: lye.skeleton.SelfWrite }[]>
	local newSelfWrites = {}
	local deferredSelfWrites = {}
	local newRequires, newCdefs = {}, {}
	---@type table<string, lye.skeleton.Class>
	local classMap = {}
	for _, class in ipairs(old.classes) do classMap[class.name] = class end
	local className = dirtyRecord.className
	for at = 1, state.assignmentCount do
		local id = state.assignmentNodes[at] --[[@as integer ]]
		if owner[id] == dirty then
			local target = rawTarget(tree, id)
			local value = rawValue(tree, id)
			if target ~= 0 then
				local targetKind = state.tree:columnAt(target, C_KIND)
				if targetKind == KIND.prefix then
					local declaration = state.declOf[target]
					local isLocalName = false
					if declaration ~= 0 then
						local row = state.declarations[declaration]
						local qualifier = row.qualifier
						isLocalName = qualifier == QUALIFIER.localName or qualifier == QUALIFIER.param
							or qualifier == QUALIFIER.loop
						if isLocalName then
							dirtyWrites[declaration] = (dirtyWrites[declaration] or 0) + 1
							if value ~= 0 then
								local nodes = dirtyWriteNodes[declaration]
								if not nodes then nodes = {}; dirtyWriteNodes[declaration] = nodes end
								nodes[#nodes + 1] = { node = value, start = state.tree:columnAt(target, C_START) }
							end
							if qualifier == QUALIFIER.localName and row.depth == 0 and value ~= 0 then
								-- Keyed by name: `state.localByName` still maps to the pre-splice array,
								-- and the local splices below renumber `old.locals`, so an index kept
								-- from here can name no record at all.
								local localName = state.treeStrings[row.name]
								if localName ~= nil and moduleTouched ~= nil then
									local adds = moduleAdds[localName]
									if not adds then adds = {}; moduleAdds[localName] = adds end
									adds[#adds + 1] = {
										owner = dirty, start = state.tree:columnAt(target, C_START),
										expr = expr.encode(state, value, context),
										functionIndex = state.tree:columnAt(value, C_KIND) == KIND["function"]
											and state.position[value] or nil,
									}
									moduleTouched[localName] = true
								end
							end
						end
					end
				elseif targetKind == KIND.index and value ~= 0 then
					local base = state.tree:columnAt(target, C_A)
					-- A write to a table imported through `require` is a module-level import write;
					-- the patch keeps the old list, so an added one takes the cold builder.
					if base ~= 0 and offset.importWriteBase(state, base) then return fallback() end
					if className and base ~= 0 and state.tree:columnAt(base, C_KIND) == KIND.prefix
						and state.tree:columnAt(base, C_A) == ast.STR.self then
						local adds = newSelfWrites[className]
						if not adds then adds = {}; newSelfWrites[className] = adds end
						local write = {
							field = state.treeStrings[state.tree:columnAt(target, C_B)],
							functionIndex = dirty,
							expr = 0,
						}
						adds[#adds + 1] = {
							start = state.tree:columnAt(target, C_START),
							write = write,
						}
						deferredSelfWrites[#deferredSelfWrites + 1] = { node = value, write = write }
					end
					-- The dirty function's candidate field writes, rebuilt from the current text
					-- the way a full build records them.
					local field = state.tree:columnAt(target, C_B)
					if field ~= 0 and base ~= 0 and state.tree:columnAt(base, C_KIND) == KIND.prefix then
						local baseDeclaration = state.declOf[base]
						local declaration = baseDeclaration ~= 0 and state.declarations[baseDeclaration]
						local fieldName = state.treeStrings[field]
						if declaration and fieldName
							and state.treeStrings[state.tree:columnAt(base, C_A)] then
							fieldWriteBuild.add(dirtyRecord, context, fieldName, base, value,
								state.tree:columnAt(id, C_START))
						end
					end
				end
			end
			currentGlobals(state, tree, id, newGlobals)
		end
	end
	-- A `setmetatable({ ... }, Class)` constructor builds its self-written fields from the
	-- literal, as the cold build records them. Record the dirty body's fields before the pool
	-- flushes so the learned field set is the one a full build gives the new text.
	for at = 1, tree:kindCount(KIND.call) do
		local id = tree:kindAt(KIND.call, at)
		if owner[id] == dirty and isSetmetatableCall(id) then
			local args = state.tree:columnAt(id, C_D)
			if args ~= 0 and state.sliceLengths[args] >= 2 then
				local first = state.ids[state.sliceHeads[args]]
				local second = state.ids[state.sliceHeads[args] + 1]
				if state.tree:columnAt(second, C_KIND) == KIND.prefix
					and state.tree:columnAt(first, C_KIND) == KIND.table then
					local name = state.treeStrings[state.tree:columnAt(second, C_A)]
					local class = name and classMap[name]
					if class == nil and name ~= nil and className ~= nil then
						local suffix = className:match("([^%.]+)$")
						if name == className or name == suffix then class = classMap[className] end
					end
					if class then
						local adds = newSelfWrites[class.name]
						if not adds then adds = {}; newSelfWrites[class.name] = adds end
						local baseStart = state.tree:columnAt(first, C_START)
						local fieldSlice = state.tree:columnAt(first, C_A)
						if fieldSlice ~= 0 then
							for index = 1, state.sliceLengths[fieldSlice] do
								local field = state.fields[state.ids[state.sliceHeads[fieldSlice] + index - 1]]
								if field then
									local fieldName = field.name
									if type(fieldName) ~= "string" then
										fieldName = state.treeStrings[fieldName]
									end
									if type(fieldName) == "string" and fieldName ~= "" and field.value ~= 0 then
										local write = {
											field = fieldName, functionIndex = dirty, expr = 0,
										}
										adds[#adds + 1] = {
											start = baseStart + #adds,
											write = write,
										}
										expr.defer(field.value, context, write, "expr")
									end
								end
							end
						end
						local mapSlice = state.tree:columnAt(first, C_B)
						if mapSlice ~= 0 then
							for index = 1, state.sliceLengths[mapSlice] do
								local entry = state.mapEntries[state.ids[state.sliceHeads[mapSlice] + index - 1]]
								if entry then
									local fieldName = entry.name
									if type(fieldName) ~= "string" then
										fieldName = state.treeStrings[fieldName]
									end
									if type(fieldName) == "string" and fieldName ~= "" and entry.value ~= 0 then
										local write = {
											field = fieldName, functionIndex = dirty, expr = 0,
										}
										adds[#adds + 1] = {
											start = baseStart + #adds,
											write = write,
										}
										expr.defer(entry.value, context, write, "expr")
									end
								end
							end
						end
					end
				end
			end
		end
	end
	for _, held in ipairs(deferredSelfWrites) do
		expr.defer(held.node, context, held.write, "expr")
	end
	expr.flush(state)
	-- Returns encode after the assignment roots, the order a cold build's one flush sees, so
	-- locals first reached by an assignment keep their summary indexes in a patched skeleton.
	local returnBuild = {}
	resetReturnStatements()
	for at = 1, state.returnCount do
		local id = state.returnNodes[at] --[[@as integer ]]
		if owner[id] == dirty then
			local children = state.tree:columnAt(id, C_CHILD)
			local childCount = children == 0 and 0 or state.sliceLengths[children]
			local statement = { values = {}, guards = EMPTY_GUARDS }
			mapReturnStatement(id, statement)
			for childIndex = 1, childCount do
				local value = state.ids[state.sliceHeads[children] + childIndex - 1]
				statement.values[#statement.values + 1] = {
					kind = returnKind(value), expr = expr.encode(state, value, context),
				}
			end
			returnBuild[#returnBuild + 1] = {
				start = state.tree:columnAt(id, C_START), statement = statement,
			}
		end
	end
	-- The same rule as the full build, with the never-returning names the functions before this
	-- one established. A change to the answer is part of the inferred return and can also change
	-- the walks of later bodies (through `neverFns`) and the table-tail fixpoint; the patch cannot
	-- re-walk those bodies from the previous tree, so such an edit takes the full builder.
	local previousFallsOffEnd = dirtyRecord.fallsOffEnd
	local dirtyHasReturn = false
	for at = 1, state.returnCount do
		if (state.ownerOf[state.returnNodes[at]] or 0) == dirty then dirtyHasReturn = true break end
	end
	-- A `return` appearing or disappearing changes the never-returning names later bodies walk
	-- with, which a patch cannot re-walk, so it takes the full builder like a `fallsOffEnd` flip.
	if dirtyHasReturn ~= (dirtyRecord.hasReturn == true) then return fallback() end
	dirtyRecord.hasReturn = dirtyHasReturn
	local neverFns = neverFnsBefore(functions, dirty)
	local dirtyFallsOffEnd = fallsOffEnd(dirtyNode, state.tree:columnAt(dirtyNode, C_C),
		context, neverFns)
	if dirtyFallsOffEnd then
		local byName = old.tables ~= nil and state.pool ~= nil
			and tableTailTargets(old.tables, state.pool) or nil
		if byName ~= nil and tailCallsNever(functions, byName, state.tree, dirtyNode, dirty) then
			dirtyFallsOffEnd = false
		end
	end
	if dirtyFallsOffEnd ~= previousFallsOffEnd then return fallback() end
	dirtyRecord.fallsOffEnd = dirtyFallsOffEnd
	expr.flush(state)
	table.sort(returnBuild, compareReturnOrder)
	local returns = {}
	for index = 1, #returnBuild do returns[index] = returnBuild[index].statement end
	columns.setReturns(old.columns, dirtyRecord, dirty, returns)
	context.trackLocals = false
	-- Return value roots first, then the guards each return ran under, in the same order as a
	-- cold build's `returnGroups.roots`. A guard condition affects what a caller sees returned, so
	-- omitting it makes a warm body's `returnsHash` differ from a cold build of the same text.
	---@type integer[]
	local roots = {}
	local rootCount = 0
	for _, statement in ipairs(returns) do
		local statementRecord = statement --[[@as lye.skeleton.ReturnStatement]]
		for _, value in ipairs(statementRecord.values) do
			local valueRecord = value --[[@as lye.skeleton.ReturnValue]]
			rootCount = rootCount + 1
			roots[rootCount] = valueRecord.expr
		end
	end
	local positiveMark = expr.guardMark(state.pool, true)
	local negativeMark = expr.guardMark(state.pool, false)
	for _, statement in ipairs(returns) do
		local statementRecord = statement --[[@as lye.skeleton.ReturnStatement]]
		for _, guard in ipairs(statementRecord.guards) do
			rootCount = rootCount + 1
			roots[rootCount] = guard.positive and positiveMark or negativeMark
			rootCount = rootCount + 1
			roots[rootCount] = guard.expr
		end
	end
	dirtyRecord.returnsHash = (expr.hashRoots(state, state.pool, roots, rootCount) * 2
		+ (dirtyRecord.fallsOffEnd and 1 or 0)) % 2 ^ 52
	for at = 1, state.callCount do
		local id = state.callNodes[at] --[[@as integer ]]
		if isRequireCall(id) then
			local name = stringArgument(id)
			if name then
				newRequires[#newRequires + 1] = { name = name, start = state.tree:columnAt(id, C_START) }
			end
		elseif isCdefCall(id) then
			local args = state.tree:columnAt(id, C_D)
			if args ~= 0 and state.sliceLengths[args] >= 1 then
				local argument = state.ids[state.sliceHeads[args]]
				if state.tree:columnAt(argument, C_KIND) == KIND.string then
					newCdefs[#newCdefs + 1] = {
						start = state.tree:columnAt(argument, C_START),
						stop = state.tree:columnAt(argument, C_STOP),
					}
				end
			end
		elseif isSetmetatableCall(id) and owner[id] == dirty then
			local args = state.tree:columnAt(id, C_D)
			if args ~= 0 and state.sliceLengths[args] >= 2 then
				local second = state.ids[state.sliceHeads[args] + 1]
				if state.tree:columnAt(second, C_KIND) == KIND.prefix then
					local name = state.treeStrings[state.tree:columnAt(second, C_A)]
					local class = name and classMap[name]
					if class then
						if class.constructorIndex == EMPTY_GUARDS then class.constructorIndex = {} end
						class.constructorIndex[#class.constructorIndex + 1] = dirty
					end
				end
			end
		end
	end
	table.sort(newRequires, compareStart)
	table.sort(newCdefs, compareStart)
	table.sort(newGlobals, compareStart)
	-- A stamp inside inserted text compacts the log, and compaction only rebases records the old
	-- lists hold. The new records are not spliced in yet, so resolve every ambiguous position
	-- once before the first stamp: after this pass either nothing was ambiguous or the log is
	-- empty, and no later stamp can compact an already-stamped record out of its coordinates.
	---@param records { start: integer?, stop: integer?, name: string? }[]
	---@param keys string[]
	local function prepare(records, keys)
		for _, record in ipairs(records) do
			local row = record --[[@as table<string, unknown> ]]
			for keyIndex = 1, #keys do
				local key = keys[keyIndex]
				local value = row[key] --[[@as integer? ]]
				if value ~= nil then offset.baseOf(old, value) end
			end
		end
	end
	prepare(newRequires, singlePositionKeys)
	prepare(newCdefs, cdefPositionKeys)
	prepare(newGlobals, singlePositionKeys)
	for _, record in ipairs(newRequires) do offset.stampCurrent(old, record, singlePositionKeys) end
	for _, record in ipairs(newCdefs) do offset.stampCurrent(old, record, cdefPositionKeys) end
	for _, record in ipairs(newGlobals) do offset.stampCurrent(old, record, singlePositionKeys) end
	expr.fillLocals(state, context)
	columns.setLocals(old.columns, dirtyRecord, dirty, dirtyRecord.locals)
	dirtyRecord.locals = nil --[[@as lye.skeleton.LocalSummary[] ]]
	columns.setFieldWrites(old.columns, dirtyRecord, dirty, dirtyRecord.fieldWrites)
	dirtyRecord.fieldWrites = nil
	dirtyRecord.fieldWritesHash = fieldWriteBuild.hash(old.columns, dirty)
	-- Both packers compact every function's slice, so every record must take its new bounds: a
	-- record left on the old bounds reads another function's row (or past the columns) after the
	-- dirty function's list changed size.
	local packed = old.columns
	for functionIndex = 1, #functions do
		local record = functions[functionIndex]
		local slot = functionIndex - 1
		record.returnStart = packed.returnStart[slot]
		record.returnCount = packed.returnCount[slot]
		record.summaryStart = packed.summaryStart[slot]
		record.summaryCount = packed.summaryCount[slot]
		record.fieldWriteStart = packed.fieldWriteStart[slot]
		record.fieldWriteCount = packed.fieldWriteCount[slot]
	end

	local children = {}
	for nestedIndex = 1, nestedCount do
		local entry = nested[nestedIndex] --[[@as { index: integer, start: integer, stop: integer }]]
		local record = functions[entry.index] --[[@as lye.skeleton.Function]]
		if record.parent == dirty then
			children[#children + 1] = {
				bodyStart = record.bodyStart, bodyStop = record.bodyStop, sigHash = record.sigHash,
			}
		end
	end
	table.sort(children, compareChildSpan)
	dirtyRecord.bodyHash = hash.tokenDigest(tree.tokens, newBodyStart, newBodyStop,
		children, #children)
	dirtyRecord.annotationHash = hash.annotationDigest(tree.tokens, newBodyStart, newBodyStop,
		children, #children)

	-- The records this edit replaces, compared after the splice with what the tree says: a record
	-- added or removed inside the body (a new `require` line, a `ffi.cdef`), or a position the
	-- splice would only approximate, is a structural change the patch does not represent.
	---@type lye.skeleton.Require[]
	local previousRequires = {}
	for _, record in ipairs(old.requires) do
		local base = rawget(record, "startBase") --[[@as integer? ]]
		local inSpan
		if base ~= nil and baseBodyStart ~= nil then
			inSpan = base >= baseBodyStart and base <= baseBodyStop
		else
			inSpan = record.start >= newBodyStart and record.start <= newBodyStop
		end
		if inSpan then previousRequires[#previousRequires + 1] = record end
	end
	old.requires = spliceRecords(old.requires, baseBodyStart, baseBodyStop, newBodyStart, newBodyStop,
		newRequires) --[[@as lye.skeleton.Require[] ]]
	old.cdefs = spliceRecords(old.cdefs, baseBodyStart, baseBodyStop, newBodyStart, newBodyStop,
		newCdefs) --[[@as lye.skeleton.Cdef[] ]]
	local previousGlobals = old.globals
	local globals = spliceGlobals(old, baseBodyStart, baseBodyStop, newBodyStart, newBodyStop,
		newGlobals, tree)
	local globalsChanged = #globals ~= #previousGlobals
	if not globalsChanged then
		for index = 1, #globals do
			local held = previousGlobals[index] --[[@as lye.skeleton.Global]]
			local fresh = globals[index]
			if held.name ~= fresh.name or held.start ~= fresh.start then globalsChanged = true; break end
		end
	end
	old.globals = globals
	if not sameGlobals(currentGlobals(state, tree), old.globals) then return fallback() end
	if globalsChanged then
		-- A global write added or removed inside the body is a declaration change. Replay the
		-- declaration fold over the records this patch keeps instead of rebuilding the file: the
		-- typing path creates a global on the keystroke that completes `name =` and would pay a
		-- full build per keystroke otherwise.
		hash.rehashDeclarations(old, functions)
	end

	for _, class in ipairs(old.classes) do
		local additions = newSelfWrites[class.name]
		if additions then
			table.sort(additions, compareSelfWriteOrder)
		else
			additions = EMPTY_SELF_WRITES
		end
		spliceSelfWrites(class, dirty, additions)
		local kept = {}
		for _, index in ipairs(class.constructorIndex) do
			if index ~= dirty then kept[#kept + 1] = index end
		end
		class.constructorIndex = kept
	end
	if className then
		local class = classMap[className]
		local last = dirtyRecord.name and dirtyRecord.name:match("[.:]([^.:]+)$")
		if class and (last == "new" or last == "init") then
			if class.constructorIndex == EMPTY_GUARDS then class.constructorIndex = {} end
			class.constructorIndex[#class.constructorIndex + 1] = dirty
		end
	end
	for _, class in ipairs(old.classes) do
		table.sort(class.constructorIndex)
		local unique, last = {}, 0
		for _, index in ipairs(class.constructorIndex) do
			if index ~= last then unique[#unique + 1] = index; last = index end
		end
		class.constructorIndex = unique
	end

	if next(moduleTouched) then
		local localCount = columns.fileLocalCount(old)
		local captureByIndex, indexByName = {}, {}
		for index = 1, localCount do indexByName[columns.fileLocalName(old, index)] = index end
		for _, capture in ipairs(old.captures) do
			local index = indexByName[capture.name]
			if index then captureByIndex[index] = capture end
		end
		local updates = {}
		for localName in pairs(moduleTouched) do
			local localIndex = indexByName[localName]
			local capture = localIndex ~= nil and captureByIndex[localIndex] or nil
			local adds = moduleAdds[localName] --[[@as { owner: integer, start: integer, expr: integer, functionIndex: integer? }[] ]]
			table.sort(adds, compareCaptureOrder)
			-- A name the packed slice no longer holds cannot carry a write union; the next full
			-- build gives it a record of its own.
			if localIndex ~= nil then
				local localRecord = old.locals and old.locals[localIndex]
				if not (localRecord and localRecord.valueKind == "function") then
					for add = 1, #adds do
						local functionIndex = adds[add].functionIndex
						if functionIndex then
							columns.setFileLocalFunction(old, localIndex, functionIndex)
							if localRecord then localRecord.functionIndex = functionIndex end
							break
						end
					end
				end
				local oldDirty = 0
				if capture then
					for _, ownerIndex in ipairs(capture.owners) do
						if ownerIndex == dirty then oldDirty = oldDirty + 1 end
					end
				end
				local count = #adds
				local total = columns.fileLocalWrites(old, localIndex) - oldDirty + count
				local newOwners, newExprs = {}, {}
				local inserted = false
				local oldCount = columns.fileLocalWriteCount(old, localIndex)
				for at = 1, oldCount do
					local ownerIndex = columns.fileLocalWriteOwner(old, localIndex, at)
					if not inserted and ownerIndex > dirty then
						for add = 1, count do
							newOwners[#newOwners + 1] = dirty
							newExprs[#newExprs + 1] = adds[add].expr
						end
						inserted = true
					end
					if ownerIndex ~= dirty then
						newOwners[#newOwners + 1] = ownerIndex
						newExprs[#newExprs + 1] = columns.fileLocalWriteExpr(old, localIndex, at)
					end
				end
				if not inserted then
					for add = 1, count do
						newOwners[#newOwners + 1] = dirty
						newExprs[#newExprs + 1] = adds[add].expr
					end
				end
				updates[localIndex] = { writes = total, owners = newOwners, exprs = newExprs }
				local owners, writes = {}, {}
				local insertedWrites = false
				if capture then
					for at = 1, #capture.owners do
						local ownerIndex = capture.owners[at]
						if not insertedWrites and ownerIndex > dirty then
							for add = 1, count do
								owners[#owners + 1] = dirty
								writes[#writes + 1] = adds[add].expr
							end
							insertedWrites = true
						end
						if ownerIndex ~= dirty then
							owners[#owners + 1] = ownerIndex
							writes[#writes + 1] = capture.writes[at]
						end
					end
				end
				if not insertedWrites then
					for add = 1, count do
						owners[#owners + 1] = dirty
						writes[#writes + 1] = adds[add].expr
					end
				end
				if #writes == 0 then
					captureByIndex[localIndex] = nil
				else
					local updated = {
						name = localName, declStart = columns.fileLocalStart(old, localIndex),
						owners = owners, writes = writes,
					}
					offset.stampCurrent(old, updated, { "declStart" })
					captureByIndex[localIndex] = updated
				end
			end
		end
		columns.setFileLocalWrites(old, updates)
		---@type lye.skeleton.Capture[]
		local captures = {}
		for index = 1, localCount do
			local capture = captureByIndex[index]
			if capture then captures[#captures + 1] = capture --[[@as lye.skeleton.Capture]] end
		end
		old.captures = captures
	end


	local requiresChanged = #previousRequires ~= #newRequires
	if not requiresChanged then
		for index = 1, #newRequires do
			local held = previousRequires[index] --[[@as lye.skeleton.Require]]
			local fresh = newRequires[index]
			if held.name ~= fresh.name or held.start ~= fresh.start then requiresChanged = true; break end
		end
	end
	if #old.strings > stringCount or requiresChanged then
		-- `old` is replaced by the fresh skeleton, so its pool is left as it is: the caller may
		-- still read ids from the skeleton it passed in until it swaps in this answer.
		release()
		return buildInternal(text, tree, annotations)
	end
	-- Cast rows are plain records read directly, not a column the offset log moves. Shift the
	-- ones after the edit, and rebuild the ones the edit touches from the same builders the full
	-- build uses over the current text, so the patched cast set is what a cold build would make.
	local rebuiltCasts, rebuiltInline = {}, {}
	for _, annotation in ipairs(state.annotations) do
		local cast = castOfAnnotation(annotation)
		if cast ~= nil then
			if cast.offset >= editStart and cast.offset <= newStop then
				rebuiltCasts[#rebuiltCasts + 1] = cast
			end
		else
			local inline = inlineCastOfAnnotation(annotation, tree, state.text)
			if inline ~= nil and inline.exprStop >= editStart and inline.exprStart <= newStop then
				rebuiltInline[#rebuiltInline + 1] = inline
			end
		end
	end
	if old.casts ~= nil then
		if old.casts == EMPTY_GUARDS then old.casts = {} end
		local kept = 0
		for index = 1, #old.casts do
			local cast = old.casts[index]
			if cast.offset < editStart then
				kept = kept + 1
				old.casts[kept] = cast
			elseif cast.offset > editStop then
				cast.offset = cast.offset + delta
				kept = kept + 1
				old.casts[kept] = cast
			end
		end
		for index = 1, #rebuiltCasts do kept = kept + 1; old.casts[kept] = rebuiltCasts[index] end
		table.sort(old.casts, function(left, right) return left.offset < right.offset end)
		for index = kept + 1, #old.casts do old.casts[index] = nil end
	end
	if old.inlineCasts ~= nil then
		if old.inlineCasts == EMPTY_GUARDS then old.inlineCasts = {} end
		local kept = 0
		for index = 1, #old.inlineCasts do
			local cast = old.inlineCasts[index]
			if cast.exprStop < editStart then
				kept = kept + 1
				old.inlineCasts[kept] = cast
			elseif cast.exprStart > editStop then
				cast.exprStart = cast.exprStart + delta
				cast.exprStop = cast.exprStop + delta
				kept = kept + 1
				old.inlineCasts[kept] = cast
			end
		end
		for index = 1, #rebuiltInline do kept = kept + 1; old.inlineCasts[kept] = rebuiltInline[index] end
		table.sort(old.inlineCasts, function(left, right) return left.exprStart < right.exprStart end)
		for index = kept + 1, #old.inlineCasts do old.inlineCasts[index] = nil end
	end
	-- The class splices above changed which fields the bodies write. Those are learned, not
	-- declared, so the declaration hash is carried; only the learned answer moves.
	for _, class in ipairs(old.classes) do class.learnedHash = learnedHashOfClass(class) end
	old.learnedHash = learnedHashOfClasses(old.classes)
	old.textLength = #text
	old.revision = (old.revision or 0) + 1
	-- A patch moves records between slots and drops others; the id index names the new layout.
	local indexById = {}
	for index = 1, #functions do indexById[functions[index].id] = index end
	old.indexById = indexById
	release()
	return old
end

return skeleton
