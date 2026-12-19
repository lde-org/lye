--[[
	The tree a parse builds: a struct-of-arrays node arena behind by-value handles.

	A node is a row of integer columns. Its kind is a closed integer (`KIND`), its booleans a
	flag word, its children lists slices of one shared `uint32_t` pool, and every name an id into
	the tree's string table. A `lye.Node` handle carries only the row id and the tree's registry
	index, so growing the arena cannot invalidate a handle a caller already holds.

	The arena has two levels of the same API. `lye.Tree` reads a row by its integer id, which is
	what hot code uses; `lye.Node` is a by-value `struct lye_node_ref` whose methods answer the
	same questions for plugins and editor features. There is no field-name emulation: reading a
	name that is not a method is an error.

	Columns are immutable once `parse()` returns. The setters below exist for the parser while it
	builds the tree; a consumer that attaches data keeps it in a side table keyed by node id.

	Name binding is a second, parallel column: `tree.binding[nodeId]` is the declaration id a name
	node resolves to, or 0 when the name is global. The parser writes it for every `prefix` node
	that names a variable, so a consumer never resolves a name again. The column is one `int32_t`
	per node and grows with the arena; hot code reads `tree.binding[id]` directly, and
	`tree:bindingOf(id)` is the checked handle-level accessor. The value is an index into
	`tree.declarations`, the same id a `lye.Declaration` handle carries.

	A dotted function statement's base name (`t` in `function t:m()`) is a `prefix` node of its
	own, because consumers need to know whether the receiver is a local, an upvalue or a global.
	The function node holds its id in `C_I`, read with `tree:functionBase(id)`; the rest of the
	dotted path stays a field name.

	A bare arrow's written parameter is a declaration, not a reference. Its `prefix` node stays
	so hover and navigation keep working, and the binding column points at the parameter
	declaration; the node carries `FLAG.DECLARATION` so a reference count skips it.

	A node the parser emits and then discards carries `FLAG.DISCARDED`. A grouped expression
	`(expr)` leaves its wrapper prefix node behind, and a bare arrow leaves the prefix node its
	written parameter was read as. Neither appears in any parent's child list, though its handle
	stays valid: no tree walk reaches it. Every walker (the lowering pre-pass, the skeleton scan)
	must skip a discarded node with one flag read.
]]

local ffi = require("ffi")
local bit = require("bit")
local newTable = require("table.new")

ffi.cdef[[
	struct lye_node_ref {
		uint32_t id;
		uint32_t tree;
	};
	struct lye_decl_ref {
		uint32_t id;
		uint32_t tree;
	};
	struct lye_scope_ref {
		uint32_t id;
		uint32_t tree;
	};
	struct lye_ast_inline {
		uint32_t text;
		int32_t start;
		int32_t stop;
	};
	struct lye_ast_else_if {
		uint32_t condition;
		uint32_t body;
		int32_t bodyStart;
		int32_t bodyStop;
		int32_t start;
	};
	struct lye_ast_field {
		uint32_t kind;
		uint32_t name;
		int32_t nameStart;
		int32_t nameStop;
		uint32_t key;
		uint32_t value;
		uint32_t separator;
	};
	struct lye_ast_map_entry {
		uint32_t name;
		uint32_t kind;
		uint32_t value;
		int32_t anchor;
	};
	struct lye_ast_span {
		int32_t start;
		int32_t stop;
	};
	struct lye_ast_decl {
		uint32_t name;
		uint32_t qualifier;
		int32_t start;
		int32_t stop;
		int32_t depth;
		uint32_t flags;
		uint32_t initializer;
		uint32_t value;
		int32_t valuePosition;
		int32_t anchor;
		int32_t position;
		uint32_t inlineType;
		int32_t inlineTypeStart;
		int32_t inlineTypeStop;
		int32_t functionNode;
	};
	struct lye_ast_scope {
		int32_t start;
		int32_t stop;
		int32_t depth;
		uint32_t branch;
		uint32_t condition;
		uint32_t flags;
	};
	struct lye_ast_pool_mark {
		int32_t start;
		uint32_t slices;
		uint32_t ids;
		uint32_t spans;
		uint32_t inlines;
		uint32_t elseIfs;
		uint32_t fields;
		uint32_t maps;
		uint32_t declarations;
		uint32_t scopes;
		uint32_t strings;
	};
]]

-- The record arrays. The language server cannot see `ffi.cdef`, so each row is a class whose
-- fields are the ones the C declaration has.
---@class lye.ast.ffi.inline
---@field text integer
---@field start integer
---@field stop integer

---@class lye.ast.ffi.elseIf
---@field condition integer
---@field body integer
---@field bodyStart integer
---@field bodyStop integer
---@field start integer

---@class lye.ast.ffi.field
---@field kind integer
---@field name integer
---@field nameStart integer
---@field nameStop integer
---@field key integer
---@field value integer
---@field separator integer

---@class lye.ast.ffi.mapEntry
---@field name integer
---@field kind integer
---@field value integer
---@field anchor integer

---@class lye.ast.ffi.span
---@field start integer
---@field stop integer

---@class lye.ast.ffi.decl
---@field name integer
---@field qualifier integer
---@field start integer
---@field stop integer
---@field depth integer
---@field flags integer
---@field initializer integer
---@field value integer
---@field valuePosition integer
---@field anchor integer
---@field position integer
---@field inlineType integer
---@field inlineTypeStart integer
---@field inlineTypeStop integer
---@field functionNode integer the function node that owns this declaration, 0 for the chunk

---@class lye.ast.ffi.scope
---@field start integer
---@field stop integer
---@field depth integer
---@field branch integer
---@field condition integer
---@field flags integer

---@class lye.ast.ffi.poolMark
---@field start integer
---@field slices integer
---@field ids integer
---@field spans integer
---@field inlines integer
---@field elseIfs integer
---@field fields integer
---@field maps integer
---@field declarations integer
---@field scopes integer
---@field strings integer

--- A cached constructor for each row array, keyed by the struct name. `ffi.new` parses its type
--- string on every call, so growing one of these arrays would read the same declaration again;
--- the constructor reads it once. The allocation passes it to `ffi.new` rather than calling it:
--- the guarded test allocator replaces `ffi.new` and recognises a cached ctype, so a growth is
--- still covered and an out-of-bounds write faults instead of corrupting the heap.
---@type table<string, ffi.ctype<ffi.dynamic*>>
local ROW_ARRAYS = {
	["struct lye_ast_inline"] = ffi.typeof("struct lye_ast_inline[?]"),
	["struct lye_ast_else_if"] = ffi.typeof("struct lye_ast_else_if[?]"),
	["struct lye_ast_field"] = ffi.typeof("struct lye_ast_field[?]"),
	["struct lye_ast_map_entry"] = ffi.typeof("struct lye_ast_map_entry[?]"),
	["struct lye_ast_span"] = ffi.typeof("struct lye_ast_span[?]"),
	["struct lye_ast_decl"] = ffi.typeof("struct lye_ast_decl[?]"),
	["struct lye_ast_scope"] = ffi.typeof("struct lye_ast_scope[?]"),
	["struct lye_ast_pool_mark"] = ffi.typeof("struct lye_ast_pool_mark[?]"),
}

--- The record rows again, as word counts. Every field of every record struct is a 32-bit
--- integer, so a row is a run of words with no padding between them, and the builder writes a
--- row through an `int32_t*` over the array the way the lexer writes its token arena. A cdata
--- field store names the field at run time; a parse makes tens of thousands of them.
local DECL_WORDS, SCOPE_WORDS, FIELD_WORDS, MAP_WORDS = 15, 6, 7, 4
local SPAN_WORDS, ELSE_IF_WORDS, INLINE_WORDS, MARK_WORDS = 2, 5, 3, 11

--- Node kinds. They are integers so a dispatch is a number compare; `KIND_NAMES` maps one to
--- the word the old tree used, for diagnostics and display.
local KIND = {
	chunk = 1, prefix = 2, call = 3, index = 4, table = 5, ["function"] = 6, literal = 7,
	string = 8, number = 9, unary = 10, binary = 11, ternary = 12, ["if"] = 13, ["while"] = 14,
	["repeat"] = 15, forLoop = 16, doBlock = 17, localName = 18, const = 19, returnStmt = 20,
	assignment = 21, breakStmt = 22, gotoStmt = 23, label = 24,
}

---@type table<integer, string>
local KIND_NAMES = {
	[KIND.chunk] = "chunk",
	[KIND.prefix] = "prefix",
	[KIND.call] = "call",
	[KIND.index] = "index",
	[KIND.table] = "table",
	[KIND["function"]] = "function",
	[KIND.literal] = "literal",
	[KIND.string] = "string",
	[KIND.number] = "number",
	[KIND.unary] = "unary",
	[KIND.binary] = "binary",
	[KIND.ternary] = "ternary",
	[KIND["if"]] = "if",
	[KIND["while"]] = "while",
	[KIND["repeat"]] = "repeat",
	[KIND.forLoop] = "for",
	[KIND.doBlock] = "do",
	[KIND.localName] = "local",
	[KIND.const] = "const",
	[KIND.returnStmt] = "return",
	[KIND.assignment] = "assignment",
	[KIND.breakStmt] = "break",
	[KIND.gotoStmt] = "goto",
	[KIND.label] = "label",
}
local KIND_COUNT = 24

--- Whether tree indexes are validated. Off by default; `lye-lexer.testing.setup` turns it on for
--- tests, and a production trace never sees the branch because the option is a module constant.
---@type { checkTrees?: boolean, checkIds?: boolean }?
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"] --[[@as { checkTrees?: boolean, checkIds?: boolean }? ]]
local CHECK_TREES = TEST_SETUP ~= nil and TEST_SETUP.checkTrees == true
--- Ids are checked separately from row bounds: `columns` grows ahead of `count`, so an offset
--- passed where a node id belongs reads a live-looking but wrong row unless this fails loudly.
local CHECK_IDS = TEST_SETUP ~= nil and TEST_SETUP.checkIds == true

---@param enabled boolean
local function setTreeChecking(enabled)
	CHECK_TREES = enabled == true
end

--- One bit per boolean a node can carry. A flag test is a `band`, and a node's flags are
--- written in one store.
local FLAG = {
	STATEMENT = 1,
	GROUPED = 2,
	SAFE = 4,
	METHOD = 8,
	CALL = 16,
	DYNAMIC = 32,
	FUNCTION = 64,
	VARIADIC = 128,
	ARROW = 256,
	BARE_ARROW = 512,
	LOCAL = 1024,
	HAS_PARENS = 2048,
	NUMERIC = 8192,
	HAS_VALUE = 16384,
	HAS_TEXT = 32768,
	FIELD = 65536,
	PARENS_KNOWN = 131072,
	FUNCTION_STATEMENT = 262144,
	DECLARATION = 524288,
	DISCARDED = 1048576,
}

--- Declaration qualifiers. The words are what a reader displays; the enum is what a test reads.
local QUALIFIER = { localName = 1, global = 2, field = 3, param = 4, loop = 5, label = 6 }
local QUALIFIER_NAMES = {
	[QUALIFIER.localName] = "local",
	[QUALIFIER.global] = "global",
	[QUALIFIER.field] = "field",
	[QUALIFIER.param] = "param",
	[QUALIFIER.loop] = "loop",
	[QUALIFIER.label] = "label",
}
local QUALIFIER_IDS = {
	["local"] = QUALIFIER.localName,
	global = QUALIFIER.global,
	field = QUALIFIER.field,
	param = QUALIFIER.param,
	loop = QUALIFIER.loop,
	label = QUALIFIER.label,
}

local DECL_FLAG = { FUNCTION = 1, CONST = 2, OPTIONAL = 4, IMPLICIT = 8 }
local SCOPE_FLAG = { LOOP = 1 }

local FIELD_KIND = { name = 1, key = 2, element = 3 }
local FIELD_KIND_NAMES = { "name", "key", "element" }

--- Hot names. Every tree interns these first, at these ids, so a comparison in a hot path is
--- `tree:calleeId(node) == STR.require`. The ids are the same in every tree, including one a
--- resume built, which is why a kept node's string id is still the name it was.
local HOT = {
	"require", "type", "assert", "select", "pcall", "xpcall", "pairs", "ipairs", "next",
	"setmetatable", "getmetatable", "rawget", "rawset", "print", "error", "tostring",
	"tonumber", "ffi", "cdef", "new", "cast", "table", "insert", "concat", "string", "math",
	"io", "os", "coroutine", "debug", "load", "loadstring", "dofile", "self", "super",
	"unpack", "pack", "match", "format", "sort", "remove", "byte", "char", "sub", "len",
	"+", "-", "*", "/", "%", "^", "..", "<", ">", "<=", ">=", "~=", "==", "!=", "|", "&",
	"<<", ">>", "~>>", "and", "or", "&&", "||", "??", "#", "~", "!", "not", "=", "+=", "-=",
	"*=", "/=", "%=", "^=", "..=", "|=", "&=", "<<=", ">>=", "~>>=",
	"nil", "true", "false", "...", "unknown",
	"then", "elseif", "else", "do", "body", "local", "global", "field", "param", "loop",
	"label",
}
--- The id of a hot name. `STR.require` is the interned id of `require`, not its text.
local STR = {}
for id = 1, #HOT do STR[HOT[id]] = id end

--- Node columns are one `int32_t` array and a stride, so a growth is one `ffi.copy` and a row
--- read is one multiply. `values` is separate because it is the only `double`.
local C_KIND, C_FLAGS, C_START, C_STOP, C_DEPTH, C_PARENT = 1, 2, 3, 4, 5, 6
local C_A, C_B, C_C, C_D, C_E, C_F, C_G, C_H = 7, 8, 9, 10, 11, 12, 13, 14
--- The function a dotted statement's name is read from: `t` in `function t:m()`.
local C_I = 15
--- Every node may adopt children, so they get a column of their own: a statement that also
--- owns declarations or a target does not have to share one.
local C_CHILD = 16
local STRIDE = 16

--- The column numbers, for a builder that writes a row directly instead of calling the setters.
--- `lye-parser.ast` hands these to the grammar: a method call per slot is most of what emitting
--- a node costs.
local COLUMN = {
	kind = C_KIND, flags = C_FLAGS, start = C_START, stop = C_STOP, depth = C_DEPTH,
	parent = C_PARENT, a = C_A, b = C_B, c = C_C, d = C_D, e = C_E, f = C_F, g = C_G,
	h = C_H, i = C_I, child = C_CHILD,
}

---@opaque lye.NodeId integer
---@opaque lye.DeclarationId integer

--- The metatype classes. Their methods are the API; there is no field-name access.
---@class lye.Node
---@field id lye.NodeId the arena row
---@field tree integer the tree's registry index
local Node = {}

---@class lye.Declaration
---@field id lye.DeclarationId the arena row
---@field tree integer the tree's registry index
local Declaration = {}

---@class lye.Scope
---@field id integer the arena row
---@field tree integer the tree's registry index
local Scope = {}

-- A stateless iterator: the first result stops the loop when nil, so callers check the second
-- only while it runs. Its optional tail is what makes that contract visible to a reader.
---@alias lye.parser.NodeStep fun(node: lye.Node, index: integer): integer?, lye.Node?
---@alias lye.parser.DeclarationStep fun(node: lye.Node, index: integer): integer?, lye.Declaration?
---@alias lye.parser.TreeStep fun(tree: lye.Tree, index: integer): integer?, integer?
---@alias lye.parser.TreeDeclarationStep fun(tree: lye.Tree, index: integer): integer?, lye.Declaration?
---@alias lye.parser.TreeScopeStep fun(tree: lye.Tree, index: integer): integer?, lye.Scope?

---@class lye.Tree
---@field index integer the registry index a handle carries
---@field count integer nodes in use, 0 unused
---@field capacity integer node rows allocated
---@field columns ffi.array<ffi.int32_t> node columns, `id * STRIDE + column`
---@field binding ffi.array<ffi.int32_t> the declaration id each name node resolves to, 0 for a global; one entry per node
---@field values ffi.array<ffi.double> numeric literal values per node
---@field ids ffi.array<ffi.uint32_t> every list element, in the order a list was built
---@field idCount integer
---@field sliceHeads ffi.array<ffi.uint32_t>
---@field sliceLengths ffi.array<ffi.uint32_t>
---@field sliceCount integer
---@field spans ffi.array<lye_ast_span> the `struct lye_ast_span[]` column
---@field spanCount integer
---@field inlines ffi.array<lye_ast_inline> the `struct lye_ast_inline[]` column
---@field inlineCount integer
---@field elseIfs ffi.array<lye_ast_else_if> the `struct lye_ast_else_if[]` column
---@field elseIfTotal integer
---@field fields ffi.array<lye_ast_field> the `struct lye_ast_field[]` column
---@field fieldTotal integer
---@field mapEntries ffi.array<lye_ast_map_entry> the `struct lye_ast_map_entry[]` column
---@field mapTotal integer
---@field declarations ffi.array<lye_ast_decl> the `struct lye_ast_decl[]` column
---@field declTotal integer
---@field scopes ffi.array<lye_ast_scope> the `struct lye_ast_scope[]` column
---@field scopeTotal integer
---@field poolMarks ffi.array<lye_ast_pool_mark> the `struct lye_ast_pool_mark[]` column, one per top-level statement
---@field markCount integer
---@field markCapacity integer
---@field strings string[] interned strings, 0 unused
---@field stringIds table<string, integer>
---@field stringCount integer
---@field kindHead ffi.array<ffi.uint32_t>
---@field kindLength ffi.array<ffi.uint32_t>
---@field kindNodes ffi.array<ffi.uint32_t> every node id, grouped by kind in emission order
---@field statements ffi.array<ffi.uint32_t> statement node ids in source order
---@field statementTotal integer
---@field rootId lye.NodeId
---@field source string
---@field tokens lye.lexer.Tokens
---@field diagnostics lye.parser.Problem[]
---@field syntaxRecovered boolean? the parse recovered from a syntax problem
---@field definition boolean? the source describes a library definition
---@field binderFrom lye.Tree? the retained tree a resumed parse kept its binder prefix from
---@field binderDeclPrefix integer? declarations the binder reused
---@field binderTokenIndex integer? token index the reused binder stopped at
---@field resumeStats lye.parser.ResumeStats
---@field idCapacity integer
---@field sliceCapacity integer
---@field spanCapacity integer
---@field inlineCapacity integer
---@field elseIfCapacity integer
---@field fieldCapacity integer
---@field mapCapacity integer
---@field declarationCapacity integer
---@field scopeCapacity integer
---@field markCapacity integer
---@field kindNodeCapacity integer
---@field statementCapacity integer
---@field spanWords ffi.ptr<ffi.int32_t>
---@field inlineWords ffi.ptr<ffi.int32_t>
---@field elseIfWords ffi.ptr<ffi.int32_t>
---@field fieldWords ffi.ptr<ffi.int32_t>
---@field mapWords ffi.ptr<ffi.int32_t>
---@field declWords ffi.ptr<ffi.int32_t>
---@field scopeWords ffi.ptr<ffi.int32_t>
---@field markWords ffi.ptr<ffi.int32_t>
---@field finished boolean?
local Tree = {}
Tree.__index = Tree

--- The trees handles may point at. Weak values, so a parse result nothing holds is collected
--- and its handle answers nothing rather than pinning a whole arena; the row index stays.
---@type table<integer, lye.Tree>
local registry = setmetatable({}, { __mode = "v" })
-- Monotonic: a collected tree's registry slot must never be handed to a new tree. A handle
-- carries only its registry index, so a reused index would quietly bind an old node id to the new
-- tree's columns — a read at a foreign row, not a wrong answer.
local registryCount = 0

--- The columns of the tree the last handle method dereferenced. A handle carries only a row id
--- and a registry index, so without this every method would do a hash lookup and a field read
--- on the tree. A growth replaces the arrays and points the cache at the new ones.
local cachedIndex = 0
---@type ffi.array<ffi.int32_t>
local cachedColumns
---@type ffi.array<ffi.double>
local cachedValues
---@type lye.Tree
local cachedTree

---@param index integer
local function selectTree(index)
	local tree = registry[index]
	assert(tree ~= nil, "a node handle outlived its tree")
	cachedIndex = index
	cachedTree = tree
	cachedColumns, cachedValues = tree.columns, tree.values
	return tree
end

--- The word view each record array carries, so a growth can re-point it: the view aliases the
--- memory, and an array the collector frees would leave it writing somewhere else.
---@type table<string, string>
local VIEW_FIELDS = {
	spans = "spanWords", inlines = "inlineWords", elseIfs = "elseIfWords",
	fields = "fieldWords", mapEntries = "mapWords", declarations = "declWords",
	scopes = "scopeWords", poolMarks = "markWords",
}

--- Every struct array grows by doubling and copies its rows, like the lexer's token arena.
---@param self lye.Tree
---@param name string
---@param elementType string
---@param capacityField string
---@param countField string
---@param wanted integer
---@return ffi.dynamic* array
local function growStruct(self, name, elementType, capacityField, countField, wanted)
	local fields = self --[[@as table<string, unknown>]]
	local capacity = fields[capacityField] --[[@as integer]]
	if wanted <= capacity then return fields[name] --[[@as ffi.dynamic* ]] end
	while capacity < wanted do capacity = capacity * 2 end
	local constructor = assert(ROW_ARRAYS[elementType])
	local array = ffi.new(constructor, capacity + 1)
	local old = fields[name] --[[@as ffi.dynamic* ]]
	local count = fields[countField] --[[@as integer]]
	ffi.copy(array, old, (count + 1) * ffi.sizeof(elementType))
	fields[name] = array
	fields[capacityField] = capacity
	fields[assert(VIEW_FIELDS[name])] = ffi.cast("int32_t*", array)
	return array
end

---@param self lye.Tree
---@param wanted integer
local function ensureNodes(self, wanted)
	if wanted <= self.capacity then return end
	local capacity = self.capacity
	while capacity < wanted do capacity = capacity * 2 end
	local columns = ffi.new("int32_t[?]", (capacity + 1) * STRIDE + 1)
	local oldColumns = self.columns
	ffi.copy(columns, oldColumns, ((self.count + 1) * STRIDE + 1) * 4)
	local values = ffi.new("double[?]", capacity + 1)
	local oldValues = self.values
	ffi.copy(values, oldValues, (self.count + 1) * 8)
	local binding = ffi.new("int32_t[?]", capacity + 1)
	local oldBinding = self.binding
	ffi.copy(binding, oldBinding, (self.count + 1) * 4)
	self.columns, self.values, self.binding, self.capacity = columns, values, binding, capacity
	if cachedIndex == self.index then
		cachedColumns, cachedValues = columns, values
	end
end

---@param self lye.Tree
---@param wanted integer
local function ensureIds(self, wanted)
	if wanted <= self.idCapacity then return end
	local capacity = self.idCapacity
	while capacity < wanted do capacity = capacity * 2 end
	local ids = ffi.new("uint32_t[?]", capacity + 1)
	local old = self.ids
	ffi.copy(ids, old, (self.idCount + 1) * 4)
	self.ids, self.idCapacity = ids, capacity
end

---@param self lye.Tree
---@param wanted integer
local function ensureSlices(self, wanted)
	if wanted <= self.sliceCapacity then return end
	local capacity = self.sliceCapacity
	while capacity < wanted do capacity = capacity * 2 end
	local heads = ffi.new("uint32_t[?]", capacity + 1)
	local lengths = ffi.new("uint32_t[?]", capacity + 1)
	local oldHeads, oldLengths = self.sliceHeads, self.sliceLengths
	ffi.copy(heads, oldHeads, (self.sliceCount + 1) * 4)
	ffi.copy(lengths, oldLengths, (self.sliceCount + 1) * 4)
	self.sliceHeads, self.sliceLengths, self.sliceCapacity = heads, lengths, capacity
end

---@param self lye.Tree
---@param wanted integer
local function ensureKindNodes(self, wanted)
	if wanted <= self.kindNodeCapacity then return end
	local capacity = self.kindNodeCapacity
	while capacity < wanted do capacity = capacity * 2 end
	local nodes = ffi.new("uint32_t[?]", capacity + 1)
	self.kindNodes, self.kindNodeCapacity = nodes, capacity
end

---@param self lye.Tree
---@param wanted integer
local function ensureStatements(self, wanted)
	if wanted <= self.statementCapacity then return end
	local capacity = self.statementCapacity
	while capacity < wanted do capacity = capacity * 2 end
	local statements = ffi.new("uint32_t[?]", capacity + 1)
	self.statements, self.statementCapacity = statements, capacity
end

--- A fresh tree for one parse. `source`, `tokens` and `diagnostics` are the caller's; the
--- columns start near the size a source usually needs, as the parser's node estimate did.
--- A resumed parse knows its kept node count, so it passes that as `capacityHint`: the kept rows
--- are copied over the fresh arena and the re-read text adds to them.
---@param source string
---@param tokens lye.lexer.Tokens
---@param diagnostics lye.parser.Problem[]
---@param capacityHint integer? node rows to make room for
---@return lye.Tree
local function newTree(source, tokens, diagnostics, capacityHint)
	-- Node density is about one row per sixteen bytes over the corpus and one per nine on the
	-- densest files (a quarter are denser than one per twelve). The estimate sits at one per
	-- eleven: most files never grow, and this arena is what a reader keeps alive, so the reserve
	-- for the densest file is not worth a quarter of a line-per-node's columns on ordinary code.
	local capacity = math.max(16, capacityHint or (math.floor(#source / 11) + 16))
	-- The list pool, slices and statement index are each smaller than the node arena on purpose.
	-- Sizing them from the node estimate reserved most of a megabyte for tables most files do
	-- not fill: a list element is 1.1 per node, a slice 0.6 and a statement 0.2.
	local idCapacity = math.max(16, math.floor(#source / 8) + 16)
	local sliceCapacity = math.max(8, math.floor(#source / 24) + 8)
	local statementCapacity = math.max(8, math.floor(#source / 48) + 8)
	-- Record arenas hold one row per table field, block span, else-branch or inline type, not one
	-- per node. A small start and doubling is cheaper than a block most files never touch.
	local recordCapacity = 16
	local self = setmetatable({
		count = 0, capacity = capacity,
		columns = ffi.new("int32_t[?]", (capacity + 1) * STRIDE + 1),
		values = ffi.new("double[?]", capacity + 1),
		binding = ffi.new("int32_t[?]", capacity + 1),
		ids = ffi.new("uint32_t[?]", idCapacity + 1), idCount = 0, idCapacity = idCapacity,
		sliceHeads = ffi.new("uint32_t[?]", sliceCapacity + 1),
		sliceLengths = ffi.new("uint32_t[?]", sliceCapacity + 1),
		sliceCount = 0, sliceCapacity = sliceCapacity,
		spans = ffi.new("struct lye_ast_span[?]", recordCapacity + 1),
		spanCount = 0, spanCapacity = recordCapacity,
		inlines = ffi.new("struct lye_ast_inline[?]", recordCapacity + 1),
		inlineCount = 0, inlineCapacity = recordCapacity,
		elseIfs = ffi.new("struct lye_ast_else_if[?]", recordCapacity + 1),
		elseIfTotal = 0, elseIfCapacity = recordCapacity,
		fields = ffi.new("struct lye_ast_field[?]", recordCapacity + 1),
		fieldTotal = 0, fieldCapacity = recordCapacity,
		mapEntries = ffi.new("struct lye_ast_map_entry[?]", recordCapacity + 1),
		mapTotal = 0, mapCapacity = recordCapacity,
		declarations = ffi.new("struct lye_ast_decl[?]", 17),
		declTotal = 0, declarationCapacity = 16,
		scopes = ffi.new("struct lye_ast_scope[?]", 17),
		scopeTotal = 0, scopeCapacity = 16,
		poolMarks = ffi.new("struct lye_ast_pool_mark[?]", recordCapacity + 1),
		markCount = 0, markCapacity = recordCapacity,
		strings = {}, stringIds = {}, stringCount = 0,
		finished = false,
		kindHead = ffi.new("uint32_t[?]", KIND_COUNT + 1),
		kindLength = ffi.new("uint32_t[?]", KIND_COUNT + 1),
		kindNodes = ffi.new("uint32_t[?]", capacity + 1), kindNodeCapacity = capacity,
		statements = ffi.new("uint32_t[?]", statementCapacity + 1), statementTotal = 0,
		statementCapacity = statementCapacity,
		rootId = 0 --[[@as lye.NodeId]],
		source = source, tokens = tokens, diagnostics = diagnostics,
		-- The parse recovered from a syntax problem. Type findings live on the engine result, not
		-- on this tree, so this is the flag a cache/kind map must use for "recovered".
		syntaxRecovered = diagnostics ~= nil and #diagnostics > 0,
		resumeStats = { nodes = 0, tokens = 0 },
	}, Tree)
	self.declWords = ffi.cast("int32_t*", self.declarations)
	self.scopeWords = ffi.cast("int32_t*", self.scopes)
	self.fieldWords = ffi.cast("int32_t*", self.fields)
	self.mapWords = ffi.cast("int32_t*", self.mapEntries)
	self.spanWords = ffi.cast("int32_t*", self.spans)
	self.elseIfWords = ffi.cast("int32_t*", self.elseIfs)
	self.inlineWords = ffi.cast("int32_t*", self.inlines)
	self.markWords = ffi.cast("int32_t*", self.poolMarks)
	for id = 1, #HOT do
		self.strings[id] = HOT[id]
		self.stringIds[HOT[id]] = id
	end
	self.stringCount = #HOT
	registryCount = registryCount + 1
	self.index = registryCount
	registry[self.index] = self
	return self
end

---@param text string
---@return integer
function Tree:intern(text)
	local id = self.stringIds[text]
	if id then return id end
	id = self.stringCount + 1
	self.strings[id] = text
	self.stringIds[text] = id
	self.stringCount = id
	return id
end

--- The text of an interned id, or nil for 0.
---@param id integer
---@return string?
function Tree:string(id)
	if id == 0 then return nil end
	return self.strings[id]
end

--- The id of a text, interning it when it is new, or 0 for nil. A setter that carries a string
--- read from the source (a field name, a callee, an inline type) uses this: the id has to name
--- the text whether or not an earlier node interned it.
---@param text string?
---@return integer
function Tree:stringId(text)
	if not text then return 0 end
	return self:intern(text)
end

---@return integer
function Tree:id()
	return self.index
end

---@return integer
function Tree:nodeCount()
	return self.count
end

---@return lye.NodeId
function Tree:root()
	return self.rootId
end

---@param id integer
---@return integer
function Tree:kind(id)
	return self.columns[id * STRIDE + C_KIND]
end

---@param id integer
---@return integer
function Tree:flags(id)
	return self.columns[id * STRIDE + C_FLAGS]
end

---@param id integer
---@param flag integer
---@return boolean
function Tree:is(id, flag)
	return bit.band(self.columns[id * STRIDE + C_FLAGS], flag) ~= 0
end

---@param id integer
---@return integer
function Tree:start(id)
	if CHECK_IDS and id > self.count then
		error(string.format("start node %d out of range (count %d)\n%s",
			id, self.count, debug.traceback("", 2)), 2)
	end
	return self.columns[id * STRIDE + C_START]
end
---@param id integer
---@return integer
function Tree:stop(id)
	if CHECK_IDS and id > self.count then
		error(string.format("stop node %d out of range (count %d)\n%s",
			id, self.count, debug.traceback("", 2)), 2)
	end
	return self.columns[id * STRIDE + C_STOP]
end
---@param id integer
---@return integer
function Tree:depth(id) return self.columns[id * STRIDE + C_DEPTH] end

--- The parent node's id, or nil when the node belongs to no other.
---@param id integer
---@return lye.NodeId?
function Tree:parent(id)
	local parent = self.columns[id * STRIDE + C_PARENT]
	if parent == 0 then return nil end
	return parent --[[@as lye.NodeId]]
end

--- The declaration a name node resolves to, as a declaration id, or 0 when the name is global
--- or the node is not a name. The direct column is `tree.binding[id]`, which hot code reads.
---@param id integer
---@return integer
function Tree:bindingOf(id)
	return self.binding[id]
end

---@param id integer
---@param column integer
---@return integer
function Tree:slot(id, column)
	return self.columns[id * STRIDE + column]
end

--- A node column read through the checked accessor. Readers outside this module use it so the
--- bounds are asserted under `checkTrees` instead of being a silent out-of-range load; the
--- function inlines to the same indexed load in a production trace.
---@param id integer
---@param column integer
---@return integer
function Tree:columnAt(id, column)
	if CHECK_TREES then
		if self.finished ~= true then
			error("columnAt on an unfinished tree\n" .. debug.traceback("", 2), 2)
		end
		if id < 0 or id > self.capacity then
			error(string.format("columnAt node %d out of range (capacity %d, count %d)\n%s",
				id, self.capacity, self.count, debug.traceback("", 2)), 2)
		end
	end
	if CHECK_IDS and id > self.count then
		error(string.format("columnAt node %d out of range (count %d)\n%s",
			id, self.count, debug.traceback("", 2)), 2)
	end
	return self.columns[id * STRIDE + column]
end

---@param id integer
---@param column integer
---@param value integer
function Tree:setSlot(id, column, value)
	self.columns[id * STRIDE + column] = value
end

---@param id integer
---@param flag integer
function Tree:setFlag(id, flag)
	local at = id * STRIDE + C_FLAGS
	self.columns[at] = bit.bor(self.columns[at], flag)
end

---@param child integer
---@param parent integer
function Tree:setParent(child, parent)
	self.columns[child * STRIDE + C_PARENT] = parent
end

--- The id of a node slot, or nil for 0. Node-valued slots use the same convention everywhere.
---@param value integer
local function optional(value)
	if value == 0 then return nil end
	return value
end

---@param value integer
---@return lye.NodeId?
local function optionalNode(value)
	if value == 0 then return nil end
	return value --[[@as lye.NodeId]]
end

---@param id integer
---@param target integer
function Tree:setTarget(id, target) self:setSlot(id, C_A, target) end
---@param id integer
---@param text string
function Tree:setAssignmentOp(id, text) self:setSlot(id, C_H, self:intern(text)) end
---@param id integer
---@param text string
function Tree:setKeyword(id, text) self:setSlot(id, C_A, self:intern(text)) end
---@param id integer
---@param text string
function Tree:setName(id, text) self:setSlot(id, C_A, self:intern(text)) end
---@param id integer
---@param text string
function Tree:setFunctionName(id, text) self:setSlot(id, C_E, self:intern(text)) end
---@param id integer
---@param node integer? the base name node
function Tree:setFunctionBase(id, node) self:setSlot(id, C_I, node or 0) end
---@param id integer
---@param text string
function Tree:setText(id, text) self:setSlot(id, C_A, self:intern(text)) end
---@param id integer
---@param text string
function Tree:setStringValue(id, text) self:setSlot(id, C_A, self:intern(text)) end


---@param id integer
---@param node integer
function Tree:setBody(id, node) self:setSlot(id, C_A, node) end
---@param id integer
---@param node integer
function Tree:setCondition(id, node) self:setSlot(id, C_A, node) end
---@param id integer
---@param node integer
function Tree:setFromValue(id, node) self:setSlot(id, C_A, node) end
---@param id integer
---@param node integer
function Tree:setToValue(id, node) self:setSlot(id, C_B, node) end
---@param id integer
---@param node integer
function Tree:setStepValue(id, node) self:setSlot(id, C_C, node) end
---@param id integer
---@param node integer
function Tree:setValueIndex(id, node) self:setSlot(id, C_B, node) end
---@param id integer
---@param tokenIndex integer
function Tree:setAnchor(id, tokenIndex) self:setSlot(id, C_G, tokenIndex) end

--- Build a slice over a Lua list and give back its id. An empty list is a slice of length 0,
--- which is not the same as a slot of 0: `f()` has an argument list, a bare `f` does not.
---
--- The capacity checks are written out: a slice is made for every argument list, parameter
--- list and block body, and two calls per slice is what most of this function used to cost.
---@param values integer[]
---@return integer
function Tree:newSlice(values)
	local length = #values
	local head = self.idCount + 1
	if head + length - 1 > self.idCapacity then ensureIds(self, head + length - 1) end
	local ids = self.ids
	if length == 1 then
		ids[head] = values[1]
	else
		for index = 1, length do ids[head + index - 1] = values[index] end
	end
	self.idCount = head + length - 1
	local slice = self.sliceCount + 1
	if slice > self.sliceCapacity then ensureSlices(self, slice) end
	self.sliceCount = slice
	self.sliceHeads[slice] = head
	self.sliceLengths[slice] = length
	return slice
end

--- The length of a slice, or -1 when the slot holds no list. The two cases are different:
--- `f()` has an argument list of length 0, `f` alone has none.
---@param slice integer
---@return integer
function Tree:sliceLength(slice)
	if slice == 0 then return -1 end
	return self.sliceLengths[slice]
end

---@param slice integer
---@param index integer
---@return integer
function Tree:sliceAt(slice, index)
	return self.ids[self.sliceHeads[slice] + index - 1]
end

---@param id integer
---@param column integer
---@param values integer[]
function Tree:setList(id, column, values)
	self:setSlot(id, column, self:newSlice(values))
end

---@param id integer
---@param values integer[]
function Tree:setChildren(id, values)
	-- An adoption of nothing writes nothing: the old tree had no `children` field on a local with
	-- no values or a chunk with no statements, and a slice of length 0 would claim otherwise.
	local length = #values
	if length == 0 then return end
	self:setList(id, C_CHILD, values)
	-- The parent column is written here rather than through `setParent`: an adoption walks every
	-- child of a block, and a method call per child was most of the walk.
	local columns = self.columns
	for index = 1, length do
		columns[values[index] * STRIDE + C_PARENT] = id
	end
end

---@param id integer
---@param values integer[]
function Tree:setParameters(id, values) self:setList(id, C_B, values) end
--- Which column holds a node kind's body statements.
---@param kind integer
---@return integer
function Tree:bodyColumnFor(kind)
	if kind == KIND["while"] or kind == KIND["repeat"] then return C_B end
	if kind == KIND.doBlock then return C_A end
	if kind == KIND.forLoop then return C_E end
	return C_C
end

---@param id integer
---@param values integer[]
function Tree:setBodyStatements(id, values)
	self:setList(id, self:bodyColumnFor(self:kind(id)), values)
end
---@param id integer
---@param values integer[]
function Tree:setDeclarations(id, values) self:setList(id, C_A, values) end
---@param id integer
---@param values integer[]
function Tree:setTargets(id, values) self:setList(id, C_C, values) end
---@param id integer
---@param values integer[]
function Tree:setAssignedValues(id, values) self:setList(id, C_D, values) end
---@param id integer
---@param values integer[]
function Tree:setTargetValues(id, values) self:setList(id, C_E, values) end
---@param id integer
---@param values integer[]
function Tree:setTargetPositions(id, values) self:setList(id, C_F, values) end
---@param id integer
---@param values integer[]
function Tree:setIteratorValues(id, values) self:setList(id, C_D, values) end
---@param id integer
---@param values integer[]
function Tree:setControlDeclarations(id, values) self:setList(id, C_G, values) end
---@param id integer
---@param values integer[]
function Tree:setControlNames(id, values) self:setList(id, C_H, values) end
---@param id integer
---@param values integer[]
function Tree:setThenBody(id, values) self:setList(id, C_B, values) end
---@param id integer
---@param values integer[]
function Tree:setElseBody(id, values) self:setList(id, C_E, values) end
---@param id integer
---@param values integer[]
function Tree:setElseIfs(id, values) self:setList(id, C_D, values) end
---@param id integer
---@param values integer[]
function Tree:setFields(id, values) self:setList(id, C_A, values) end
---@param id integer
---@param values integer[]
function Tree:setFieldMap(id, values) self:setList(id, C_B, values) end
---@param id integer
---@param values integer[]
function Tree:setElements(id, values) self:setList(id, C_C, values) end

---@param start integer
---@param stop integer
---@return integer
function Tree:newSpan(start, stop)
	local span = self.spanCount + 1
	if span > self.spanCapacity then
		self.spans = growStruct(self, "spans", "struct lye_ast_span", "spanCapacity", "spanCount",
			span) --[[@as ffi.array<lye_ast_span> ]]
	end
	self.spanCount = span
	local words = self.spanWords
	local base = span * SPAN_WORDS
	words[base], words[base + 1] = start, stop
	return span
end

--- Which column holds a node kind's body span.
---@param kind integer
---@return integer
function Tree:spanColumnFor(kind)
	if kind == KIND["function"] then return C_D end
	if kind == KIND.forLoop then return C_F end
	if kind == KIND.doBlock then return C_B end
	return C_C
end

---@param id integer
---@param start integer
---@param stop integer
function Tree:setBodySpan(id, start, stop)
	self:setSlot(id, self:spanColumnFor(self:kind(id)), self:newSpan(start, stop))
end
---@param id integer
---@param start integer
---@param stop integer
function Tree:setThenSpan(id, start, stop) self:setSlot(id, C_C, self:newSpan(start, stop)) end
---@param id integer
---@param start integer
---@param stop integer
function Tree:setElseSpan(id, start, stop) self:setSlot(id, C_F, self:newSpan(start, stop)) end

---@param text string?
---@param start integer?
---@param stop integer?
---@return integer
function Tree:newInline(text, start, stop)
	if not text then return 0 end
	local inline = self.inlineCount + 1
	if inline > self.inlineCapacity then
		self.inlines = growStruct(self, "inlines", "struct lye_ast_inline", "inlineCapacity",
			"inlineCount", inline) --[[@as ffi.array<lye_ast_inline> ]]
	end
	self.inlineCount = inline
	local words = self.inlineWords
	local base = inline * INLINE_WORDS
	words[base], words[base + 1], words[base + 2] = self:intern(text), start or 0, stop or 0
	return inline
end

---@param id integer
---@param text string?
---@param start integer?
---@param stop integer?
function Tree:setInlineReturns(id, text, start, stop)
	self:setSlot(id, C_G, self:newInline(text, start, stop))
end
---@param id integer
---@param text string?
---@param start integer?
---@param stop integer?
function Tree:setInlineVariadic(id, text, start, stop)
	self:setSlot(id, C_H, self:newInline(text, start, stop))
end
---@param id integer
---@param text string?
function Tree:setInlineGenerics(id, text) self:setSlot(id, C_F, self:stringId(text)) end

---@param condition integer
---@param body integer
---@param bodyStart integer
---@param bodyStop integer
---@param start integer
---@return integer
function Tree:addElseIf(condition, body, bodyStart, bodyStop, start)
	local record = self.elseIfTotal + 1
	if record > self.elseIfCapacity then
		self.elseIfs = growStruct(self, "elseIfs", "struct lye_ast_else_if", "elseIfCapacity",
			"elseIfTotal", record) --[[@as ffi.array<lye_ast_else_if> ]]
	end
	self.elseIfTotal = record
	local words = self.elseIfWords
	local base = record * ELSE_IF_WORDS
	words[base], words[base + 1] = condition, body
	words[base + 2], words[base + 3], words[base + 4] = bodyStart, bodyStop, start
	return record
end

---@param kind integer one of FIELD_KIND
---@param name string?
---@param nameStart integer?
---@param nameStop integer?
---@param key integer?
---@param value integer
---@param separator string?
---@return integer
function Tree:addField(kind, name, nameStart, nameStop, key, value, separator)
	local record = self.fieldTotal + 1
	if record > self.fieldCapacity then
		self.fields = growStruct(self, "fields", "struct lye_ast_field", "fieldCapacity",
			"fieldTotal", record) --[[@as ffi.array<lye_ast_field> ]]
	end
	self.fieldTotal = record
	local words = self.fieldWords
	local base = record * FIELD_WORDS
	words[base] = kind
	words[base + 1] = self:stringId(name)
	words[base + 2], words[base + 3] = nameStart or 0, nameStop or 0
	words[base + 4], words[base + 5] = key or 0, value
	words[base + 6] = self:stringId(separator)
	return record
end

---@param name string
---@param kind string
---@param value integer
---@param anchor integer?
---@return integer
function Tree:addMapEntry(name, kind, value, anchor)
	local record = self.mapTotal + 1
	if record > self.mapCapacity then
		self.mapEntries = growStruct(self, "mapEntries", "struct lye_ast_map_entry", "mapCapacity",
			"mapTotal", record) --[[@as ffi.array<lye_ast_map_entry> ]]
	end
	self.mapTotal = record
	local words = self.mapWords
	local base = record * MAP_WORDS
	words[base], words[base + 1] = self:intern(name), self:intern(kind)
	words[base + 2], words[base + 3] = value, anchor or 0
	return record
end

---@param record integer
---@param kind string
---@param value integer
---@param anchor integer?
function Tree:setMapEntry(record, kind, value, anchor)
	local words = self.mapWords
	local base = record * MAP_WORDS
	words[base + 1], words[base + 2], words[base + 3] = self:intern(kind), value, anchor or 0
end

---@param name string
---@param qualifier lye.parser.Qualifier
---@param start integer
---@param stop integer
---@param depth integer
---@param isFunction boolean?
---@param position integer?
---@return lye.DeclarationId
function Tree:addDeclaration(name, qualifier, start, stop, depth, isFunction, position)
	if CHECK_IDS then
		local seen = self.declarationStarts
		if seen == nil then seen = {}; self.declarationStarts = seen end
		local previous = seen[start]
		if previous ~= nil then
			error(string.format("two declarations at %d: `%s` and `%s`", start, previous, name), 2)
		end
		seen[start] = name
	end
	local id = self.declTotal + 1
	if id > self.declarationCapacity then
		self.declarations = growStruct(self, "declarations", "struct lye_ast_decl",
			"declarationCapacity", "declTotal", id) --[[@as ffi.array<lye_ast_decl> ]]
	end
	self.declTotal = id
	local words = self.declWords
	local base = id * DECL_WORDS
	words[base] = self:intern(name)
	words[base + 1] = QUALIFIER_IDS[qualifier] or QUALIFIER.localName
	words[base + 2], words[base + 3], words[base + 4] = start, stop, depth
	words[base + 5] = isFunction and DECL_FLAG.FUNCTION or 0
	words[base + 6], words[base + 7], words[base + 8] = 0, 0, 0
	words[base + 9], words[base + 10] = 0, position or 0
	words[base + 11], words[base + 12], words[base + 13] = 0, 0, 0
	words[base + 14] = 0
	return id --[[@as lye.DeclarationId]]
end

---@return integer
function Tree:declarationCount() return self.declTotal end
---@param index integer
---@return lye.Declaration
function Tree:declarationAt(index) return self:declaration(index) end

---@param id integer
---@return integer
function Tree:declarationCountAt(id)
	local kind = self:kind(id)
	if kind ~= KIND.localName and kind ~= KIND.const then return -1 end
	return self:listLength(id, C_A)
end
---@param id integer
---@param index integer
---@return integer
function Tree:declarationIdAt(id, index) return self:listAt(id, C_A, index) end

---@param id integer
---@param kind string?
---@param value integer?
function Tree:setDeclarationInitializer(id, kind, value)
	if id < 1 or id > self.declTotal then return end
	local row = self.declarations[id]
	row.initializer = self:stringId(kind)
	row.value = value or 0
end

---@param id integer
---@param value integer?
---@param position integer?
function Tree:setDeclarationValue(id, value, position)
	if id < 1 or id > self.declTotal then return end
	local row = self.declarations[id]
	row.value, row.valuePosition = value or 0, position or 0
end

---@param id integer
---@param anchor integer
function Tree:setDeclarationAnchor(id, anchor)
	if id < 1 or id > self.declTotal then return end
	self.declarations[id].anchor = anchor
end

---@param id integer
---@param text string?
---@param start integer?
---@param stop integer?
function Tree:setDeclarationInlineType(id, text, start, stop)
	if id < 1 or id > self.declTotal then return end
	local row = self.declarations[id]
	row.inlineType, row.inlineTypeStart, row.inlineTypeStop = self:stringId(text), start or 0, stop or 0
end

---@param id integer
function Tree:setDeclarationOptional(id)
	if id < 1 or id > self.declTotal then return end
	self.declarations[id].flags = bit.bor(self.declarations[id].flags, DECL_FLAG.OPTIONAL)
end

---@param id integer
function Tree:setDeclarationConst(id)
	if id < 1 or id > self.declTotal then return end
	self.declarations[id].flags = bit.bor(self.declarations[id].flags, DECL_FLAG.CONST)
end

---@param id integer
function Tree:setDeclarationImplicit(id)
	if id < 1 or id > self.declTotal then return end
	self.declarations[id].flags = bit.bor(self.declarations[id].flags, DECL_FLAG.IMPLICIT)
end

---@param start integer
---@param condition integer?
---@param isLoop boolean?
---@return integer
function Tree:addScope(start, condition, isLoop)
	local id = self.scopeTotal + 1
	if id > self.scopeCapacity then
		self.scopes = growStruct(self, "scopes", "struct lye_ast_scope", "scopeCapacity",
			"scopeTotal", id) --[[@as ffi.array<lye_ast_scope> ]]
	end
	self.scopeTotal = id
	local words = self.scopeWords
	local base = id * SCOPE_WORDS
	words[base], words[base + 1] = start, start
	words[base + 2] = 0
	words[base + 3], words[base + 4] = 0, condition or 0
	words[base + 5] = isLoop and SCOPE_FLAG.LOOP or 0
	return id
end

---@param id integer
---@param depth integer
function Tree:setScopeDepth(id, depth)
	self.scopeWords[id * SCOPE_WORDS + 2] = depth
end

---@param id integer
---@param stop integer
---@param branch string?
function Tree:closeScope(id, stop, branch)
	local words = self.scopeWords
	local base = id * SCOPE_WORDS
	words[base + 1], words[base + 3] = stop, self:stringId(branch)
end

---@param id integer
---@param condition integer
function Tree:setScopeCondition(id, condition)
	self.scopeWords[id * SCOPE_WORDS + 4] = condition
end

---@param id integer
---@return integer
function Tree:scopeStartAt(id) return self.scopeWords[id * SCOPE_WORDS] end
---@param id integer
---@return integer
function Tree:scopeStopAt(id) return self.scopeWords[id * SCOPE_WORDS + 1] end

---@return integer
function Tree:scopeCount() return self.scopeTotal end
---@param index integer
---@return lye.Scope
function Tree:scopeAt(index) return self:scope(index) end

---@param id integer
---@param column integer
---@return integer
function Tree:listLength(id, column)
	return self:sliceLength(self:slot(id, column))
end

---@param id integer
---@param column integer
---@param index integer
---@return integer
function Tree:listAt(id, column, index)
	return self:sliceAt(self:slot(id, column), index)
end

---@param id integer
---@return integer
function Tree:childCount(id) return self:listLength(id, C_CHILD) end
---@param id integer
---@param index integer
---@return integer
function Tree:childAt(id, index) return self:listAt(id, C_CHILD, index) end
---@param id integer
---@return integer
function Tree:argCount(id)
	if self:kind(id) ~= KIND.call then return -1 end
	return self:listLength(id, C_D)
end
---@param id integer
---@param index integer
---@return integer
function Tree:argAt(id, index) return self:listAt(id, C_D, index) end

---@param id integer
---@return integer
function Tree:bodyCount(id)
	local kind = self:kind(id)
	if kind ~= KIND["function"] and kind ~= KIND["while"] and kind ~= KIND["repeat"]
		and kind ~= KIND.forLoop and kind ~= KIND.doBlock then return -1 end
	return self:listLength(id, self:bodyColumnFor(kind))
end
---@param id integer
---@param index integer
---@return integer
function Tree:bodyAt(id, index) return self:listAt(id, self:bodyColumnFor(self:kind(id)), index) end

---@param id integer
---@return integer
function Tree:parameterCount(id)
	if self:kind(id) ~= KIND["function"] then return -1 end
	return self:listLength(id, C_B)
end
---@param id integer
---@param index integer
---@return integer
function Tree:parameterIdAt(id, index) return self:listAt(id, C_B, index) end

---@param id integer
---@return integer
function Tree:controlDeclarationCount(id)
	if self:kind(id) ~= KIND.forLoop then return -1 end
	return self:listLength(id, C_G)
end
---@param id integer
---@param index integer
---@return integer
function Tree:controlDeclarationIdAt(id, index) return self:listAt(id, C_G, index) end

---@param id integer
---@return integer
function Tree:controlNameCount(id)
	if self:kind(id) ~= KIND.forLoop then return -1 end
	return self:listLength(id, C_H)
end
---@param id integer
---@param index integer
---@return string?
function Tree:controlName(id, index)
	if self:kind(id) ~= KIND.forLoop then return nil end
	return self.strings[self:listAt(id, C_H, index)]
end

---@param id integer
---@return integer
function Tree:targetCount(id)
	if self:kind(id) ~= KIND.assignment then return -1 end
	return self:listLength(id, C_C)
end
---@param id integer
---@param index integer
---@return integer
function Tree:targetAt(id, index) return self:listAt(id, C_C, index) end

---@param id integer
---@return integer
function Tree:assignedValueCount(id)
	if self:kind(id) ~= KIND.assignment then return -1 end
	return self:listLength(id, C_D)
end
---@param id integer
---@param index integer
---@return integer
function Tree:assignedValueAt(id, index) return self:listAt(id, C_D, index) end

---@param id integer
---@return integer
function Tree:targetValueCount(id)
	if self:kind(id) ~= KIND.assignment then return -1 end
	return self:listLength(id, C_E)
end
---@param id integer
---@param index integer
---@return integer
function Tree:targetValueAt(id, index) return self:listAt(id, C_E, index) end

---@param id integer
---@return integer
function Tree:targetPositionCount(id)
	if self:kind(id) ~= KIND.assignment then return -1 end
	return self:listLength(id, C_F)
end
---@param id integer
---@param index integer
---@return integer
function Tree:targetPositionAt(id, index) return self:listAt(id, C_F, index) end

---@param id integer
---@return integer
function Tree:iteratorCount(id)
	if self:kind(id) ~= KIND.forLoop then return -1 end
	return self:listLength(id, C_D)
end
---@param id integer
---@param index integer
---@return integer
function Tree:iteratorAt(id, index) return self:listAt(id, C_D, index) end

---@param id integer
---@return integer
function Tree:elseIfCount(id)
	if self:kind(id) ~= KIND["if"] then return -1 end
	return self:listLength(id, C_D)
end
---@param id integer
---@param index integer
---@return integer
function Tree:elseIfRecordAt(id, index) return self:listAt(id, C_D, index) end

---@param id integer
---@return integer
function Tree:fieldCount(id)
	if self:kind(id) ~= KIND.table then return -1 end
	return self:listLength(id, C_A)
end
---@param id integer
---@param index integer
---@return integer
function Tree:fieldRecordAt(id, index) return self:listAt(id, C_A, index) end

---@param id integer
---@return integer
function Tree:mapCount(id)
	if self:kind(id) ~= KIND.table then return -1 end
	return self:listLength(id, C_B)
end
---@param id integer
---@param index integer
---@return integer
function Tree:mapRecordAt(id, index) return self:listAt(id, C_B, index) end

---@param id integer
---@return integer
function Tree:elementCount(id)
	if self:kind(id) ~= KIND.table then return -1 end
	return self:listLength(id, C_C)
end
---@param id integer
---@param index integer
---@return integer
function Tree:elementAt(id, index) return self:listAt(id, C_C, index) end

---@param id integer
---@return integer
function Tree:thenBodyCount(id)
	if self:kind(id) ~= KIND["if"] then return -1 end
	return self:listLength(id, C_B)
end
---@param id integer
---@param index integer
---@return integer
function Tree:thenBodyAt(id, index) return self:listAt(id, C_B, index) end

---@param id integer
---@return integer
function Tree:elseBodyCount(id)
	if self:kind(id) ~= KIND["if"] then return -1 end
	return self:listLength(id, C_E)
end
---@param id integer
---@param index integer
---@return integer
function Tree:elseBodyAt(id, index) return self:listAt(id, C_E, index) end

---@param id integer
---@return lye.NodeId?
function Tree:group(id)
	if self:kind(id) ~= KIND.prefix then return nil end
	return optionalNode(self:slot(id, C_B))
end
---@param id integer
---@return lye.NodeId?
function Tree:target(id)
	local kind = self:kind(id)
	if kind ~= KIND.index and kind ~= KIND.call and kind ~= KIND.assignment then return nil end
	return optionalNode(self:slot(id, C_A))
end

--- Whether an access continues a chain a safe navigation guards: `s?.:lower():find(…)` runs only
--- when `s` was there, so every later call reads a present receiver and the chain's result is
--- nil when the guarded value was. The chain is the written suffix; a grouped prefix ends it, as
--- `(s?.x).y` is a different expression.
---@param id integer
---@return boolean
function Tree:inSafeChain(id)
	local at = id
	-- Unroll the common short suffix: a loop in a helper called from another trace aborts as an
	-- inner loop in the root trace. Long chains fall through to the same walk below.
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	local kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	if at == nil then return false end
	if self:is(at, FLAG.SAFE) then return true end
	kind = self:kind(at)
	if kind ~= KIND.call and kind ~= KIND.index then return false end
	at = self:target(at)
	while at ~= nil do
		if self:is(at, FLAG.SAFE) then return true end
		kind = self:kind(at)
		if kind ~= KIND.call and kind ~= KIND.index then return false end
		at = self:target(at)
	end
	return false
end
---@param id integer
---@return lye.NodeId?
function Tree:key(id)
	if self:kind(id) ~= KIND.index then return nil end
	return optionalNode(self:slot(id, C_C))
end
---@param id integer
---@return lye.NodeId?
function Tree:body(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	return optionalNode(self:slot(id, C_A))
end
--- The region a function's body may be edited in: after its parameter list (and an inline
--- return type a definition file writes) up to before the closing `end`. A cursor types on the
--- first and last lines of a body before it types next to a statement, so the region starts where
--- the header ends, not at the first body token. An arrow function stores its body node.
---@param id integer
---@return integer? bodyStart
---@return integer? bodyStop
function Tree:functionInterior(id)
	if self:kind(id) ~= KIND["function"] then return nil, nil end
	local body = self:body(id)
	if body then return self:start(body), self:stop(body) end
	local tokens = self.tokens
	if tokens == nil then return nil, nil end
	local arena, texts = tokens.arena, tokens.texts
	local nodeStart, nodeStop = self:start(id), self:stop(id)
	local low, high = 1, tokens.count
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if arena[middle].start < nodeStart then low = middle + 1 else high = middle - 1 end
	end
	local from, angle, opener = low, 0, nil
	for index = from, tokens.count do
		local token = arena[index]
		if token.start > nodeStop then break end
		local text = texts[token.index]
		if text == "<" then
			angle = angle + 1
		elseif text == ">" then
			if angle > 0 then angle = angle - 1 end
		elseif text == "(" and angle == 0 then
			opener = index
			break
		elseif text == "end" then
			break
		end
	end
	if opener == nil then return nil, nil end
	local depth, closing = 0, nil
	for index = opener, tokens.count do
		local token = arena[index]
		if token.start > nodeStop then break end
		local text = texts[token.index]
		if text == "(" then
			depth = depth + 1
		elseif text == ")" then
			depth = depth - 1
			if depth == 0 then
				closing = token
				break
			end
		end
	end
	if closing == nil then return nil, nil end
	local bodyStart = (self:inlineReturnsStop(id) or closing.stop) + 1
	-- A recovered header can make the first `(` a call's, so the interior would begin after a
	-- statement the lowering still reads. The interior never starts later than the first body
	-- statement: the body hash must cover every token the lowering consumes.
	if self:bodyCount(id) > 0 then
		local first = self:start(self:bodyAt(id, 1))
		if first < bodyStart then bodyStart = first end
	end
	-- The last token is `end` for a block function; its keyword opens at `stop - 3`, and slicing
	-- from its offset rather than assuming three bytes keeps a malformed tail from being cut off.
	local lowLast, highLast, last = 1, tokens.count, nil
	while lowLast <= highLast do
		local middle = math.floor((lowLast + highLast) / 2)
		if arena[middle].start <= nodeStop then last = arena[middle]; lowLast = middle + 1
		else highLast = middle - 1 end
	end
	local bodyStop = nodeStop
	if last ~= nil and last.stop == nodeStop and texts[last.index] == "end" then
		bodyStop = last.start - 1
	end
	if bodyStop < bodyStart then bodyStop = bodyStart - 1 end
	return bodyStart, bodyStop
end

--- The base name node of a dotted function statement, or nil for a plain name.
--- `function t:m()` and `function a.b.c()` keep the node for `t` and `a`.
---@param id integer
---@return lye.NodeId?
function Tree:functionBase(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	return optionalNode(self:slot(id, C_I))
end
---@param id integer
---@return lye.NodeId?
function Tree:condition(id)
	local kind = self:kind(id)
	if kind ~= KIND["if"] and kind ~= KIND["while"] and kind ~= KIND["repeat"] then return nil end
	return optionalNode(self:slot(id, C_A))
end
---@param id integer
---@return lye.NodeId?
function Tree:left(id)
	local kind = self:kind(id)
	if kind ~= KIND.binary and kind ~= KIND.ternary then return nil end
	return optionalNode(self:slot(id, kind == KIND.binary and C_B or C_A))
end
---@param id integer
---@return lye.NodeId?
function Tree:right(id)
	local kind = self:kind(id)
	if kind ~= KIND.binary and kind ~= KIND.ternary then return nil end
	return optionalNode(self:slot(id, kind == KIND.binary and C_C or C_B))
end
---@param id integer
---@return lye.NodeId?
function Tree:alternative(id)
	if self:kind(id) ~= KIND.ternary then return nil end
	return optionalNode(self:slot(id, C_C))
end
---@param id integer
---@return lye.NodeId?
function Tree:operand(id)
	if self:kind(id) ~= KIND.unary then return nil end
	return optionalNode(self:slot(id, C_B))
end
---@param id integer
---@return lye.NodeId?
function Tree:fromValue(id)
	if self:kind(id) ~= KIND.forLoop then return nil end
	return optionalNode(self:slot(id, C_A))
end
---@param id integer
---@return lye.NodeId?
function Tree:toValue(id)
	if self:kind(id) ~= KIND.forLoop then return nil end
	return optionalNode(self:slot(id, C_B))
end
---@param id integer
---@return lye.NodeId?
function Tree:stepValue(id)
	if self:kind(id) ~= KIND.forLoop then return nil end
	return optionalNode(self:slot(id, C_C))
end
---@param id integer
---@return lye.NodeId?
function Tree:valueIndex(id)
	if self:kind(id) ~= KIND.assignment then return nil end
	return optionalNode(self:slot(id, C_B))
end
---@param id integer
---@return integer?
function Tree:anchorIndex(id)
	if self:kind(id) ~= KIND.assignment then return nil end
	return optional(self:slot(id, C_G))
end

---@param id integer
---@return integer
function Tree:calleeId(id)
	local kind = self:kind(id)
	if kind ~= KIND.prefix and kind ~= KIND.call then return 0 end
	return self:slot(id, kind == KIND.call and C_B or C_A)
end
---@param id integer
---@return string?
function Tree:callee(id) return self.strings[self:calleeId(id)] end
---@param id integer
---@return integer
function Tree:fieldId(id)
	local kind = self:kind(id)
	if kind == KIND.call then return self:slot(id, C_C) end
	if kind ~= KIND.index then return 0 end
	return self:slot(id, C_B)
end
---@param id integer
---@return string?
function Tree:field(id) return self.strings[self:fieldId(id)] end
---@param id integer
---@return integer
function Tree:opId(id)
	local kind = self:kind(id)
	if kind == KIND.assignment then return self:slot(id, C_H) end
	if kind ~= KIND.unary and kind ~= KIND.binary then return 0 end
	return self:slot(id, C_A)
end
---@param id integer
---@return string?
function Tree:op(id) return self.strings[self:opId(id)] end
---@param id integer
---@return integer
function Tree:nameId(id)
	local kind = self:kind(id)
	if kind == KIND["function"] then return self:slot(id, C_E) end
	if kind == KIND.gotoStmt or kind == KIND.label then return self:slot(id, C_A) end
	return 0
end
---@param id integer
---@return string?
function Tree:name(id) return self.strings[self:nameId(id)] end
---@param id integer
---@return integer
function Tree:keywordId(id)
	if self:kind(id) ~= KIND.breakStmt then return 0 end
	return self:slot(id, C_A)
end
---@param id integer
---@return string?
function Tree:keyword(id) return self.strings[self:keywordId(id)] end
---@param id integer
---@return integer
function Tree:textId(id)
	local kind = self:kind(id)
	if kind ~= KIND.literal and kind ~= KIND.number then return 0 end
	return self:slot(id, C_A)
end
---@param id integer
---@return string?
function Tree:text(id)
	return self.strings[self:textId(id)]
end
---@param id integer
---@return string|number|nil
function Tree:value(id)
	local kind = self:kind(id)
	if kind == KIND.number then
		if bit.band(self:flags(id), FLAG.HAS_VALUE) == 0 then return nil end
		return self.values[id]
	end
	if kind == KIND.string then
		return self.strings[self:slot(id, C_A)]
	end
	return nil
end

---@param self lye.Tree
---@param record integer
local function inlineText(self, record)
	if record == 0 then return nil end
	return self.strings[self.inlines[record].text]
end

---@param id integer
---@return string?
function Tree:inlineReturns(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	return inlineText(self, self:slot(id, C_G))
end
---@param id integer
---@return integer?
function Tree:inlineReturnsStart(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	local record = self:slot(id, C_G)
	if record == 0 then return nil end
	return self.inlines[record].start
end
---@param id integer
---@return integer?
function Tree:inlineReturnsStop(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	local record = self:slot(id, C_G)
	if record == 0 then return nil end
	return self.inlines[record].stop
end
---@param id integer
---@return string?
function Tree:inlineVariadic(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	return inlineText(self, self:slot(id, C_H))
end
---@param id integer
---@return integer?
function Tree:inlineVariadicStart(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	local record = self:slot(id, C_H)
	if record == 0 then return nil end
	return self.inlines[record].start
end
---@param id integer
---@return integer?
function Tree:inlineVariadicStop(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	local record = self:slot(id, C_H)
	if record == 0 then return nil end
	return self.inlines[record].stop
end
---@param id integer
---@return string?
function Tree:inlineGenerics(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	return self.strings[self:slot(id, C_F)]
end

---@param kind integer
local function hasBodySpan(kind)
	return kind == KIND["function"] or kind == KIND["while"] or kind == KIND["repeat"]
		or kind == KIND.forLoop or kind == KIND.doBlock
end

---@param id integer
---@return integer?
function Tree:bodyStart(id)
	if not hasBodySpan(self:kind(id)) then return nil end
	local span = self:slot(id, self:spanColumnFor(self:kind(id)))
	if span == 0 then return nil end
	return self.spans[span].start
end
---@param id integer
---@return integer?
function Tree:bodyStop(id)
	if not hasBodySpan(self:kind(id)) then return nil end
	local span = self:slot(id, self:spanColumnFor(self:kind(id)))
	if span == 0 then return nil end
	return self.spans[span].stop
end
---@param id integer
---@return integer?
function Tree:thenStart(id)
	if self:kind(id) ~= KIND["if"] then return nil end
	local span = self:slot(id, C_C)
	if span == 0 then return nil end
	return self.spans[span].start
end
---@param id integer
---@return integer?
function Tree:thenStop(id)
	if self:kind(id) ~= KIND["if"] then return nil end
	local span = self:slot(id, C_C)
	if span == 0 then return nil end
	return self.spans[span].stop
end
---@param id integer
---@return integer?
function Tree:elseStart(id)
	if self:kind(id) ~= KIND["if"] then return nil end
	local span = self:slot(id, C_F)
	if span == 0 then return nil end
	return self.spans[span].start
end
---@param id integer
---@return integer?
function Tree:elseStop(id)
	if self:kind(id) ~= KIND["if"] then return nil end
	local span = self:slot(id, C_F)
	if span == 0 then return nil end
	return self.spans[span].stop
end

---@param id integer
---@param index integer
---@return integer?
function Tree:elseIfCondition(id, index)
	if index < 1 or index > self:elseIfCount(id) then return nil end
	return self.elseIfs[self:elseIfRecordAt(id, index)].condition
end
---@param id integer
---@param index integer
---@return integer
function Tree:elseIfBodyCount(id, index)
	if index < 1 or index > self:elseIfCount(id) then return 0 end
	return self:sliceLength(self.elseIfs[self:elseIfRecordAt(id, index)].body)
end
---@param id integer
---@param index integer
---@param at integer
---@return integer
function Tree:elseIfBodyAt(id, index, at)
	return self:sliceAt(self.elseIfs[self:elseIfRecordAt(id, index)].body, at)
end
---@param id integer
---@param index integer
---@return integer?
function Tree:elseIfBodyStart(id, index)
	if index < 1 or index > self:elseIfCount(id) then return nil end
	return self.elseIfs[self:elseIfRecordAt(id, index)].bodyStart
end
---@param id integer
---@param index integer
---@return integer?
function Tree:elseIfBodyStop(id, index)
	if index < 1 or index > self:elseIfCount(id) then return nil end
	return self.elseIfs[self:elseIfRecordAt(id, index)].bodyStop
end
---@param id integer
---@param index integer
---@return integer?
function Tree:elseIfStart(id, index)
	if index < 1 or index > self:elseIfCount(id) then return nil end
	return self.elseIfs[self:elseIfRecordAt(id, index)].start
end

---@param id integer
---@param index integer
---@return string?
function Tree:fieldKind(id, index)
	if index < 1 or index > self:fieldCount(id) then return nil end
	return FIELD_KIND_NAMES[self.fields[self:fieldRecordAt(id, index)].kind]
end
---@param id integer
---@param index integer
---@return string?
function Tree:fieldName(id, index)
	if index < 1 or index > self:fieldCount(id) then return nil end
	return self.strings[self.fields[self:fieldRecordAt(id, index)].name]
end
---@param id integer
---@param index integer
---@return integer?
function Tree:fieldNameStart(id, index)
	if index < 1 or index > self:fieldCount(id) then return nil end
	local value = self.fields[self:fieldRecordAt(id, index)].nameStart
	if value == 0 then return nil end
	return value
end
---@param id integer
---@param index integer
---@return integer?
function Tree:fieldNameStop(id, index)
	if index < 1 or index > self:fieldCount(id) then return nil end
	local value = self.fields[self:fieldRecordAt(id, index)].nameStop
	if value == 0 then return nil end
	return value
end
---@param id integer
---@param index integer
---@return integer?
function Tree:fieldKey(id, index)
	if index < 1 or index > self:fieldCount(id) then return nil end
	return optional(self.fields[self:fieldRecordAt(id, index)].key)
end
---@param id integer
---@param index integer
---@return integer?
function Tree:fieldValue(id, index)
	if index < 1 or index > self:fieldCount(id) then return nil end
	return self.fields[self:fieldRecordAt(id, index)].value
end
---@param id integer
---@param index integer
---@return string?
function Tree:fieldSeparator(id, index)
	if index < 1 or index > self:fieldCount(id) then return nil end
	return self.strings[self.fields[self:fieldRecordAt(id, index)].separator]
end

---@param id integer
---@param index integer
---@return string?
function Tree:mapName(id, index)
	if index < 1 or index > self:mapCount(id) then return nil end
	return self.strings[self.mapEntries[self:mapRecordAt(id, index)].name]
end
---@param id integer
---@param index integer
---@return string?
function Tree:mapKind(id, index)
	if index < 1 or index > self:mapCount(id) then return nil end
	return self.strings[self.mapEntries[self:mapRecordAt(id, index)].kind]
end
---@param id integer
---@param index integer
---@return integer?
function Tree:mapValue(id, index)
	if index < 1 or index > self:mapCount(id) then return nil end
	return self.mapEntries[self:mapRecordAt(id, index)].value
end
---@param id integer
---@param index integer
---@return integer?
function Tree:mapAnchor(id, index)
	if index < 1 or index > self:mapCount(id) then return nil end
	local value = self.mapEntries[self:mapRecordAt(id, index)].anchor
	if value == 0 then return nil end
	return value
end

---@param id integer
---@return lye.Node
function Tree:node(id)
	local ref = ffi.new("struct lye_node_ref")
	ref.id = id --[[@as lye.NodeId]]
	ref.tree = self.index
	return ref --[[@as lye.Node]]
end

---@param id integer
---@return lye.Declaration
function Tree:declaration(id)
	local ref = ffi.new("struct lye_decl_ref")
	ref.id = id --[[@as lye.DeclarationId]]
	ref.tree = self.index
	return ref --[[@as lye.Declaration]]
end

---@param id integer
---@return lye.Scope
function Tree:scope(id)
	local ref = ffi.new("struct lye_scope_ref")
	ref.id = id
	ref.tree = self.index
	return ref
end

---@param kind integer
---@return integer
function Tree:kindCount(kind)
	return self.kindLength[kind]
end

---@param kind integer
---@param index integer
---@return lye.NodeId
function Tree:kindAt(kind, index)
	if CHECK_TREES then
		if self.finished ~= true then
			error("kindAt on an unfinished tree\n" .. debug.traceback("", 2), 2)
		end
		local length = self.kindLength[kind]
		assert(index >= 1 and index <= length, "kindAt index out of range")
		local at = self.kindHead[kind] + index - 1
		assert(at <= self.kindNodeCapacity, "kindAt past the kind node list")
		return self.kindNodes[at] --[[@as lye.NodeId]]
	end
	return self.kindNodes[self.kindHead[kind] + index - 1] --[[@as lye.NodeId]]
end

---@return integer
function Tree:statementCount() return self.statementTotal end
---@param index integer
---@return lye.NodeId
function Tree:statementAt(index)
	if CHECK_TREES then
		if index < 1 or index > self.statementTotal then
			error(string.format("statementAt index %d out of range 1..%d\n%s",
				index, self.statementTotal, debug.traceback("", 2)), 2)
		end
		if index > self.statementCapacity then
			error(string.format("statementAt index %d outgrew its array (capacity %d, total %d)\n%s",
				index, self.statementCapacity, self.statementTotal, debug.traceback("", 2)), 2)
		end
		end
	return self.statements[index] --[[@as lye.NodeId]]
end

--- The chunk's children as a list that is always present: the old `topLevel` was `{}` for an
--- empty file even though the chunk had no `children` field.
---@return integer
function Tree:topLevelCount()
	local count = self:childCount(self.rootId)
	if count < 0 then return 0 end
	return count
end
---@param index integer
---@return integer
function Tree:topLevelAt(index) return self:childAt(self.rootId, index) end

--- The comparator `finish` sorts statements with. The columns are held by the closure, so the
--- A statement's sort key packs its start offset above its node id: 2^21 nodes is more than a
--- single source file has, and the product stays exact in a double well past a 4 GiB file.
local STATEMENT_BITS = 21
local STATEMENT_STRIDE = 2 ^ STATEMENT_BITS

--- Build the kind index and the statement list. Called once, when the parse is whole.
function Tree:finish()
	self.finished = false
	local count = self.count
	local old = self.resumeOldTree
	local keep = old and self.resumeNodeCount or 0
	ensureKindNodes(self, count)
	ensureStatements(self, count)
	local lengths, head, nodes = self.kindLength, self.kindHead, self.kindNodes
	local columns = self.columns
	local statements = newTable(count, 0) --[[@as integer[] ]]
	local statementCount = 0
	if old then
		-- The kept prefix already has its kind index and sorted statement list. Copy each kind's
		-- prefix segment, then append the re-read suffix; no kept node is visited.
		local oldLengths, oldHead, oldNodes = old.kindLength, old.kindHead, old.kindNodes
		---@type table<integer, integer>
		local prefixLengths = {}
		---@type table<integer, integer>
		local suffixLengths = {}
		for kind = 1, KIND_COUNT do suffixLengths[kind] = 0 end
		for id = keep + 1, count do
			local kind = columns[id * STRIDE + C_KIND]
			if kind ~= KIND.chunk then suffixLengths[kind] = (suffixLengths[kind] --[[@as integer ]]) + 1 end
		end
		local at = 1
		for kind = 1, KIND_COUNT do
			local oldCount = oldLengths[kind]
			local start = oldHead[kind]
			local low, high = 0, oldCount
			while low < high do
				local middle = math.floor((low + high + 1) / 2)
				if oldNodes[start + middle - 1] <= keep then low = middle else high = middle - 1 end
			end
			prefixLengths[kind] = low
			lengths[kind] = low + (suffixLengths[kind] --[[@as integer ]])
			head[kind] = at
			if low > 0 then ffi.copy(nodes + at, oldNodes + start, low * 4) end
			at = at + lengths[kind]
		end
		---@type table<integer, integer>
		local cursor = {}
		for kind = 1, KIND_COUNT do cursor[kind] = head[kind] + (prefixLengths[kind] --[[@as integer ]]) end
		for id = keep + 1, count do
			local base = id * STRIDE
			local kind = columns[base + C_KIND]
			if kind ~= KIND.chunk then
				local place = cursor[kind]
				nodes[place] = id
				cursor[kind] = place + 1
			end
			if bit.band(columns[base + C_FLAGS], FLAG.STATEMENT) ~= 0 then
				statementCount = statementCount + 1
				statements[statementCount] = id
			end
		end
		local oldStatements = old.statements
		local prefixCount = 0
		local oldStatementCount = old.statementTotal
		while prefixCount < oldStatementCount
			and old:start(oldStatements[prefixCount + 1]) < self.resumeFrom do
			prefixCount = prefixCount + 1
		end
		local target = self.statements
		if prefixCount > 0 then ffi.copy(target + 1, oldStatements + 1, prefixCount * 4) end
		if prefixCount + statementCount > self.statementCapacity then
			-- The prefix scan and the re-read suffix can name the same straddling statement once
			-- each; the estimate is by source length, so the total is measured, not assumed.
			ensureStatements(self, prefixCount + statementCount)
			target = self.statements
		end
		if CHECK_TREES then
			assert(prefixCount + statementCount <= self.statementCapacity,
				"statement index outgrew its array")
		end
		for index = 1, statementCount do target[prefixCount + index] = statements[index] end
		self.statementTotal = prefixCount + statementCount
		self.resumeOldTree = nil
		self.finished = true
		return
	end
	for kind = 1, KIND_COUNT do lengths[kind] = 0 end
	for id = 1, count do
		local kind = columns[id * STRIDE + C_KIND]
		if kind ~= KIND.chunk then
			lengths[kind] = lengths[kind] + 1
		end
	end
	local at = 1
	for kind = 1, KIND_COUNT do
		head[kind] = at
		at = at + lengths[kind]
	end
	local cursor = {}
	for kind = 1, KIND_COUNT do cursor[kind] = head[kind] end
	for id = 1, count do
		local base = id * STRIDE
		local kind = columns[base + C_KIND]
		if kind ~= KIND.chunk then
			local place = cursor[kind]
			nodes[place] = id
			cursor[kind] = place + 1
		end
		if bit.band(columns[base + C_FLAGS], FLAG.STATEMENT) ~= 0 then
			statementCount = statementCount + 1
			-- One number holds the statement's place in the file: its start offset above the
			-- low `STATEMENT_BITS`, its node id below. Sorting numbers needs no comparator, and
			-- a comparator is one interpreted call per comparison — tens of thousands for a file
			-- this size, because `table.sort` cannot record a trace through its callback.
			statements[statementCount] = columns[base + C_START] * STATEMENT_STRIDE + id
		end
	end
	table.sort(statements)
	self.statementTotal = statementCount
	local target = self.statements
	for index = 1, statementCount do
		local packed = statements[index] --[[@as integer ]]
		target[index] = packed - math.floor(packed / STATEMENT_STRIDE) * STATEMENT_STRIDE
	end
	if CHECK_TREES then
		local total = 0
		for kind = 1, KIND_COUNT do
			total = total + lengths[kind]
			assert(head[kind] + lengths[kind] - 1 <= self.kindNodeCapacity + 1,
				"kind index outgrew its node list")
		end
		assert(total == count - 1, "kind index dropped or duplicated nodes")
	end
	self.finished = true
end

--- Record every pool size at the start of a top-level statement. The pools only grow and a parse
--- allocates in source order, so the sizes at a cut are what the kept text built and what a
--- resumed tree must begin with. The text after the cut is re-read and allocates its own entries
--- again; copying the sizes a finished parse ended with would copy those entries twice.
---@param start integer the byte the statement begins at
function Tree:addPoolMark(start)
	local count = self.markCount + 1
	if count > self.markCapacity then
		self.poolMarks = growStruct(self, "poolMarks", "struct lye_ast_pool_mark", "markCapacity",
			"markCount", count) --[[@as ffi.array<lye_ast_pool_mark> ]]
	end
	self.markCount = count
	local words = self.markWords
	local base = count * MARK_WORDS
	words[base] = start
	words[base + 1], words[base + 2] = self.sliceCount, self.idCount
	words[base + 3], words[base + 4] = self.spanCount, self.inlineCount
	words[base + 5], words[base + 6], words[base + 7] = self.elseIfTotal, self.fieldTotal,
		self.mapTotal
	words[base + 8], words[base + 9] = self.declTotal, self.scopeTotal
	words[base + 10] = self.stringCount
end

--- The mark at a statement start, or nil when no statement begins there. Marks are appended in
--- source order, so the offset a cut names is found by binary search.
---@param start integer
---@return lye.ast.ffi.poolMark?
function Tree:poolMarkAt(start)
	local marks = self.poolMarks
	local low, high = 1, self.markCount
	while low <= high do
		local mid = math.floor((low + high) / 2)
		local at = marks[mid].start
		if at == start then return marks[mid] end
		if at < start then low = mid + 1 else high = mid - 1 end
	end
	return nil
end

--- Copy the kept prefix of a previous parse. Columns are copied row by row with `ffi.copy`, the
--- way `lexer.resume` copies its tokens, so the previous tree stays valid and the kept ids keep
--- their meaning. Ids are assigned in intern order, so the interner is copied up to the point the
--- kept text reached and the re-read text interns its own names again.
---
--- The pools are copied only to the sizes the resume recorded for the kept prefix. A finished
--- parse's sizes include the entries the re-read text built, and the resumed parse builds them
--- again, so copying them would make the pool grow by one suffix per edit.
---@param resume lye.parser.Resume
function Tree:copyPrefix(resume)
	local old = resume.tree
	local keep = resume.nodeCount
	ensureNodes(self, keep)
	local columns, values = self.columns, self.values
	local oldColumns, oldValues = old.columns, old.values
	ffi.copy(columns, oldColumns, ((keep + 1) * STRIDE + 1) * 4)
	ffi.copy(values, oldValues, (keep + 1) * 8)
	ffi.copy(self.binding, old.binding, (keep + 1) * 4)
	self.count = keep
	-- The interner is copied to the prefix's entries only. Ids are assigned in intern order, so a
	-- kept node's string id names the same text, and the texts the re-read suffix interns are
	-- interned again rather than carried along with every edit.
	local stringCount = resume.stringCount
	local strings = self.strings
	local stringIds = self.stringIds
	for id = 1, stringCount do
		local text = old.strings[id] --[[@as string ]]
		strings[id] = text
		stringIds[text] = id
	end
	self.stringCount = stringCount
	local idCount = resume.idCount
	ensureIds(self, idCount)
	local ids = self.ids
	local oldIds = old.ids
	if idCount > 0 then ffi.copy(ids, oldIds, (idCount + 1) * 4) end
	self.idCount = idCount
	local sliceCount = resume.sliceCount
	ensureSlices(self, sliceCount)
	local heads, lengths = self.sliceHeads, self.sliceLengths
	local oldHeads, oldLengths = old.sliceHeads, old.sliceLengths
	if sliceCount > 0 then
		ffi.copy(heads, oldHeads, (sliceCount + 1) * 4)
		ffi.copy(lengths, oldLengths, (sliceCount + 1) * 4)
	end
	self.sliceCount = sliceCount
	---@param name string
	---@param elementType string
	---@param capacityField string
	---@param countField string
	---@param count integer
	local function copyStruct(name, elementType, capacityField, countField, count)
		local fields = self --[[@as table<string, unknown>]]
		local oldFields = old --[[@as table<string, unknown>]]
		fields[name] = growStruct(self, name, elementType, capacityField, countField, count)
		local array = fields[name] --[[@as ffi.dynamic* ]]
		local source = oldFields[name] --[[@as ffi.dynamic* ]]
		if count > 0 then ffi.copy(array, source, (count + 1) * ffi.sizeof(elementType)) end
	end
	copyStruct("spans", "struct lye_ast_span", "spanCapacity", "spanCount", resume.spanCount)
	self.spanCount = resume.spanCount
	copyStruct("inlines", "struct lye_ast_inline", "inlineCapacity", "inlineCount", resume.inlineCount)
	self.inlineCount = resume.inlineCount
	copyStruct("elseIfs", "struct lye_ast_else_if", "elseIfCapacity", "elseIfTotal", resume.elseIfCount)
	self.elseIfTotal = resume.elseIfCount
	copyStruct("fields", "struct lye_ast_field", "fieldCapacity", "fieldTotal", resume.fieldCount)
	self.fieldTotal = resume.fieldCount
	copyStruct("mapEntries", "struct lye_ast_map_entry", "mapCapacity", "mapTotal", resume.mapCount)
	self.mapTotal = resume.mapCount
	copyStruct("declarations", "struct lye_ast_decl", "declarationCapacity", "declTotal",
		resume.declarationCount)
	self.declTotal = resume.declarationCount
	copyStruct("scopes", "struct lye_ast_scope", "scopeCapacity", "scopeTotal",
		resume.scopeCount)
	self.scopeTotal = resume.scopeCount
	-- The marks of the kept statements describe sizes a later resume of this tree can use, so the
	-- ones before the cut carry over. A mark at the cut itself is not kept: the statement there is
	-- re-read and records its own.
	local oldMarks = old.poolMarks
	local markCount = 0
	local low, high = 1, old.markCount
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if oldMarks[mid].start < resume.from then
			markCount = mid
			low = mid + 1
		else
			high = mid - 1
		end
	end
	if markCount > 0 then
		self.poolMarks = growStruct(self, "poolMarks", "struct lye_ast_pool_mark", "markCapacity",
			"markCount", markCount) --[[@as ffi.array<lye_ast_pool_mark> ]]
		ffi.copy(self.poolMarks, oldMarks, (markCount + 1) * ffi.sizeof("struct lye_ast_pool_mark"))
	end
	self.markCount = markCount
	-- A kept top-level statement was adopted by the old chunk, which is not kept. Clearing the
	-- link makes it parentless again, which is what the new chunk adopts; only the chunk's own
	-- children can carry that link, so the walk is over those and not every kept node.
	local chunk = resume.chunkIndex
	local children = old:childCount(chunk)
	for index = 1, children do
		local id = old:childAt(chunk, index)
		if id <= keep then columns[id * STRIDE + C_PARENT] = 0 end
	end
	self.resumeOldTree = old
	self.resumeNodeCount = keep
	self.resumeFrom = resume.from
end

--- The one string-id column a node kind carries, if any. String ids are the values that need
--- remapping when the interner changed across the edit; node, slice and token ids do not.
---@type table<integer, integer>
local NODE_STRING_COLUMN = {
	[KIND.prefix] = C_A,
	[KIND.call] = C_B,
	[KIND.index] = C_B,
	[KIND.literal] = C_A,
	[KIND.string] = C_A,
	[KIND.number] = C_A,
	[KIND.unary] = C_A,
	[KIND.binary] = C_A,
	[KIND["function"]] = C_E,
	[KIND.assignment] = C_H,
	[KIND.gotoStmt] = C_A,
	[KIND.label] = C_A,
	[KIND.breakStmt] = C_A,
}

--- Carry the suffix of a previous parse into this tree after the grammar has reached a
--- statement boundary where the rest of the text is unchanged. The caller has checked the
--- suffix bytes, the token stream, the pool counts at the boundary and the absence of parser
--- problems in the old suffix, so every id this copies names the same thing it named there.
--- Byte offsets move by the length the edit added; the token indices a node or declaration
--- anchors to move by the tokens it added. Node, slice, declaration and scope ids do not move.
---@param old lye.Tree
---@param oldChunk integer the previous parse's chunk node id
---@param markIndex integer the pool mark at the splice boundary
---@param boundary integer the last old node id before the splice
---@param delta integer bytes added by the edit
---@param tokenDelta integer tokens added by the edit
---@param names table<integer, integer>? the parser's current name bindings, for kept-prefix names
---@param declBoundary integer? declarations at or below this id resolve through `names`
---@param last integer? last node id to carry, defaults to the old chunk minus one
---@param endMark lye.ast.ffi.poolMark? the previous parse's pool mark at the end of a nested block
---@param markEnd integer? one past the last old pool mark to carry
function Tree:spliceSuffix(old, oldChunk, markIndex, boundary, delta, tokenDelta, names, declBoundary,
	last, endMark, markEnd)
	-- The previous parse's chunk is its last node; the new parse emits its own, so the copy stops
	-- above it. A nested block stops at its last carried statement instead.
	local count = last or (old.count - 1)
	ensureNodes(self, count)
	local suffix = count - boundary
	local columns, values, binding = self.columns, self.values, self.binding
	if suffix > 0 then
		-- The child column is the word after a full row, so the copy carries one column past the
		-- rows it copies; the destination's next row is the new chunk and is written afterwards.
		local first = (boundary + 1) * STRIDE
		ffi.copy(columns + first, old.columns + first, (suffix * STRIDE + 1) * 4)
		ffi.copy(values + boundary + 1, old.values + boundary + 1, suffix * 8)
		ffi.copy(binding + boundary + 1, old.binding + boundary + 1, suffix * 4)
	end
	for id = boundary + 1, count do
		local base = id * STRIDE
		columns[base + C_START] += delta
		columns[base + C_STOP] += delta
		-- The old chunk adopted these statements; the new one is emitted after the splice.
		if columns[base + C_PARENT] == oldChunk then columns[base + C_PARENT] = 0 end
		-- An assignment anchors at the token its statement starts with.
		if columns[base + C_KIND] == KIND.assignment then
			local anchor = columns[base + C_G]
			if anchor ~= 0 then columns[base + C_G] = anchor + tokenDelta end
		end
	end
	self.count = count

	-- The old chunk adopted its statements last: that child list is the last slice and the last
	-- ids run, and the new parse allocates its own when it adopts this tree's chunk. Carrying the
	-- old one would leave a duplicate list no node names.
	local rootSlice = old.columns[old.count * STRIDE + C_CHILD]
	local idCount, sliceCount = old.idCount, old.sliceCount
	if endMark ~= nil then
		idCount, sliceCount = endMark.ids, endMark.slices
	elseif rootSlice ~= 0 and rootSlice == sliceCount then
		local head = old.sliceHeads[rootSlice]
		local length = old.sliceLengths[rootSlice]
		if head + length - 1 == idCount then
			idCount = idCount - length
			sliceCount = sliceCount - 1
		end
	end
	local mark = old.poolMarks[markIndex]
	if idCount > mark.ids then
		ensureIds(self, idCount)
		ffi.copy(self.ids + mark.ids + 1, old.ids + mark.ids + 1, (idCount - mark.ids) * 4)
	end
	self.idCount = idCount

	if sliceCount > mark.slices then
		ensureSlices(self, sliceCount)
		ffi.copy(self.sliceHeads + mark.slices + 1, old.sliceHeads + mark.slices + 1,
			(sliceCount - mark.slices) * 4)
		ffi.copy(self.sliceLengths + mark.slices + 1, old.sliceLengths + mark.slices + 1,
			(sliceCount - mark.slices) * 4)
	end
	self.sliceCount = sliceCount

	local spanCount = endMark ~= nil and endMark.spans or old.spanCount
	local spans = growStruct(self, "spans", "struct lye_ast_span", "spanCapacity", "spanCount",
		spanCount) --[[@as ffi.array<lye_ast_span> ]]
	if spanCount > mark.spans then
		local moved = spanCount - mark.spans
		ffi.copy(spans + mark.spans + 1, old.spans + mark.spans + 1,
			moved * ffi.sizeof("struct lye_ast_span"))
		for index = mark.spans + 1, spanCount do
			local row = spans[index]
			if row.start ~= 0 then row.start += delta end
			if row.stop ~= 0 then row.stop += delta end
		end
	end
	self.spanCount = spanCount

	local inlineCount = endMark ~= nil and endMark.inlines or old.inlineCount
	local inlines = growStruct(self, "inlines", "struct lye_ast_inline", "inlineCapacity",
		"inlineCount", inlineCount) --[[@as ffi.array<lye_ast_inline> ]]
	if inlineCount > mark.inlines then
		local moved = inlineCount - mark.inlines
		ffi.copy(inlines + mark.inlines + 1, old.inlines + mark.inlines + 1,
			moved * ffi.sizeof("struct lye_ast_inline"))
		for index = mark.inlines + 1, inlineCount do
			local row = inlines[index]
			if row.start ~= 0 then row.start += delta end
			if row.stop ~= 0 then row.stop += delta end
		end
	end
	self.inlineCount = inlineCount

	local elseIfTotal = endMark ~= nil and endMark.elseIfs or old.elseIfTotal
	local elseIfs = growStruct(self, "elseIfs", "struct lye_ast_else_if", "elseIfCapacity",
		"elseIfTotal", elseIfTotal) --[[@as ffi.array<lye_ast_else_if> ]]
	if elseIfTotal > mark.elseIfs then
		local moved = elseIfTotal - mark.elseIfs
		ffi.copy(elseIfs + mark.elseIfs + 1, old.elseIfs + mark.elseIfs + 1,
			moved * ffi.sizeof("struct lye_ast_else_if"))
		for index = mark.elseIfs + 1, elseIfTotal do
			local row = elseIfs[index]
			if row.start ~= 0 then row.start += delta end
			if row.bodyStart ~= 0 then row.bodyStart += delta end
			if row.bodyStop ~= 0 then row.bodyStop += delta end
		end
	end
	self.elseIfTotal = elseIfTotal

	local fieldTotal = endMark ~= nil and endMark.fields or old.fieldTotal
	local fields = growStruct(self, "fields", "struct lye_ast_field", "fieldCapacity", "fieldTotal",
		fieldTotal) --[[@as ffi.array<lye_ast_field> ]]
	if fieldTotal > mark.fields then
		local moved = fieldTotal - mark.fields
		ffi.copy(fields + mark.fields + 1, old.fields + mark.fields + 1,
			moved * ffi.sizeof("struct lye_ast_field"))
		for index = mark.fields + 1, fieldTotal do
			local row = fields[index]
			if row.nameStart ~= 0 then row.nameStart += delta end
			if row.nameStop ~= 0 then row.nameStop += delta end
		end
	end
	self.fieldTotal = fieldTotal

	local mapTotal = endMark ~= nil and endMark.maps or old.mapTotal
	local maps = growStruct(self, "mapEntries", "struct lye_ast_map_entry", "mapCapacity",
		"mapTotal", mapTotal) --[[@as ffi.array<lye_ast_map_entry> ]]
	if mapTotal > mark.maps then
		local moved = mapTotal - mark.maps
		ffi.copy(maps + mark.maps + 1, old.mapEntries + mark.maps + 1,
			moved * ffi.sizeof("struct lye_ast_map_entry"))
		for index = mark.maps + 1, mapTotal do
			local anchor = maps[index].anchor
			if anchor ~= 0 then maps[index].anchor = anchor + tokenDelta end
		end
	end
	self.mapTotal = mapTotal

	local declTotal = endMark ~= nil and endMark.declarations or old.declTotal
	local declarations = growStruct(self, "declarations", "struct lye_ast_decl",
		"declarationCapacity", "declTotal", declTotal) --[[@as ffi.array<lye_ast_decl> ]]
	if declTotal > mark.declarations then
		local moved = declTotal - mark.declarations
		ffi.copy(declarations + mark.declarations + 1, old.declarations + mark.declarations + 1,
			moved * ffi.sizeof("struct lye_ast_decl"))
		for index = mark.declarations + 1, declTotal do
			local row = declarations[index]
			if row.start ~= 0 then row.start += delta end
			if row.stop ~= 0 then row.stop += delta end
			local anchor = row.anchor
			if anchor ~= 0 then row.anchor = anchor + tokenDelta end
			if row.inlineTypeStart ~= 0 then row.inlineTypeStart += delta end
			if row.inlineTypeStop ~= 0 then row.inlineTypeStop += delta end
		end
	end
	self.declTotal = declTotal

	local scopeTotal = endMark ~= nil and endMark.scopes or old.scopeTotal
	local scopes = growStruct(self, "scopes", "struct lye_ast_scope", "scopeCapacity",
		"scopeTotal", scopeTotal) --[[@as ffi.array<lye_ast_scope> ]]
	if scopeTotal > mark.scopes then
		local moved = scopeTotal - mark.scopes
		ffi.copy(scopes + mark.scopes + 1, old.scopes + mark.scopes + 1,
			moved * ffi.sizeof("struct lye_ast_scope"))
		for index = mark.scopes + 1, scopeTotal do
			local row = scopes[index]
			if row.start ~= 0 then row.start += delta end
			if row.stop ~= 0 then row.stop += delta end
		end
	end
	self.scopeTotal = scopeTotal

	-- The interner may have diverged from the previous parse: the re-read text can intern a
	-- different string where the old text did, and later first uses then land at different ids.
	-- Every string-bearing slot in the carried rows is resolved by its old id's text and interned
	-- into this tree. The references are ordered by the byte where they are written, which is the
	-- order a fresh scan would intern them, so the carried marks can record the same counts.
	local baseStringCount = self.stringCount
	-- When the re-read text added no string at all, the new interner is the old one: every carried
	-- id already names its text. Checking the texts (not just the count) keeps an edit that swaps
	-- two existing strings for each other on the remapping path.
	local sameInterner = self.stringCount == old.stringCount
	if sameInterner then
		local strings, oldStrings = self.strings, old.strings
		for id = 1, self.stringCount do
			if strings[id] ~= oldStrings[id] then
				sameInterner = false
				break
			end
		end
	end
	---@type table<integer, integer>?
	local remap
	if not sameInterner then
	---@type { position: integer, value: integer, order: integer? }[]
	local references = {}
	---@param position integer?
	---@param value integer
	local function addReference(position, value)
		if value ~= 0 and value <= old.stringCount and old.strings[value] ~= nil then
			references[#references + 1] = { position = position or 0, value = value }
		end
	end
	-- A node's strings are interned when it is emitted, which is when the parse finishes it: a
	-- call's callee after its arguments, a function's name after its body. Its last byte is that
	-- moment; a declaration's name is interned where it is written.
	for id = boundary + 1, count do
		local base = id * STRIDE
		local kind = columns[base + C_KIND]
		local column = NODE_STRING_COLUMN[kind]
		local emitted = columns[base + C_STOP]
		if column ~= nil then addReference(emitted, columns[base + column]) end
		if kind == KIND.call then addReference(emitted, columns[base + C_C]) end
		if kind == KIND.forLoop then
			local slice = columns[base + C_H]
			if slice ~= 0 then
				local head = self.sliceHeads[slice]
				local length = self.sliceLengths[slice]
				for at = head, head + length - 1 do addReference(emitted, self.ids[at]) end
			end
		end
	end
	for index = mark.fields + 1, fieldTotal do
		local row = fields[index]
		addReference(row.nameStart, row.name)
		addReference(row.nameStart, row.separator)
	end
	for index = mark.maps + 1, mapTotal do
		local row = maps[index]
		local position = 0
		if row.anchor ~= 0 and row.anchor <= old.tokens.count then
			position = old.tokens.starts[row.anchor]
		end
		addReference(position, row.name)
		addReference(position, row.kind)
	end
	for index = mark.inlines + 1, inlineCount do
		local row = inlines[index]
		addReference(row.start, row.text)
	end
	for index = mark.declarations + 1, declTotal do
		local row = declarations[index]
		addReference(row.start, row.name)
		addReference(row.start, row.initializer)
		addReference(row.start, row.inlineType)
	end
	-- The rows above are gathered pool by pool, so a node's name comes before a declaration that is
	-- written ahead of it. Sorted by byte, the carried strings are interned in the order a fresh
	-- parse meets them; references at one byte keep the order they were gathered in.
	for referenceIndex = 1, #references do references[referenceIndex].order = referenceIndex end
	table.sort(references, function(a, b)
		if a.position ~= b.position then return a.position < b.position end
		return a.order < b.order
	end)
	remap = {}
	for referenceIndex = 1, #references do
		local reference = references[referenceIndex]
		if remap[reference.value] == nil then
			remap[reference.value] = self:intern(old.strings[reference.value])
		end
	end
	end
	---@param value integer
	---@return integer
	local function fixString(value)
		local map = remap
		if map == nil then return value end
		local mapped = map[value]
		if mapped ~= nil then return mapped end
		return value
	end
	for id = boundary + 1, count do
		local base = id * STRIDE
		local kind = columns[base + C_KIND]
		local column = NODE_STRING_COLUMN[kind]
		if column ~= nil and columns[base + column] ~= 0 then
			columns[base + column] = fixString(columns[base + column])
		end
		if kind == KIND.call and columns[base + C_C] ~= 0 then
			columns[base + C_C] = fixString(columns[base + C_C])
		end
	end
	for index = mark.fields + 1, fieldTotal do
		local row = fields[index]
		if row.name ~= 0 then row.name = fixString(row.name) end
		if row.separator ~= 0 then row.separator = fixString(row.separator) end
	end
	for index = mark.maps + 1, mapTotal do
		local row = maps[index]
		if row.name ~= 0 then row.name = fixString(row.name) end
		if row.kind ~= 0 then row.kind = fixString(row.kind) end
	end
	for index = mark.inlines + 1, inlineCount do
		local row = inlines[index]
		if row.text ~= 0 then row.text = fixString(row.text) end
	end
	for index = mark.declarations + 1, declTotal do
		local row = declarations[index]
		if row.name ~= 0 then row.name = fixString(row.name) end
		if row.initializer ~= 0 then row.initializer = fixString(row.initializer) end
		if row.inlineType ~= 0 then row.inlineType = fixString(row.inlineType) end
	end
	for id = boundary + 1, count do
		local base = id * STRIDE
		if columns[base + C_KIND] == KIND.forLoop then
			local slice = columns[base + C_H]
			if slice ~= 0 then
				local head = self.sliceHeads[slice]
				local length = self.sliceLengths[slice]
				for at = head, head + length - 1 do
					if self.ids[at] ~= 0 then self.ids[at] = fixString(self.ids[at]) end
				end
			end
		end
	end
	if names ~= nil then
		-- A name that binds before the carried range resolves against the current parser's scope
		-- map, because the re-read middle may have moved declaration ids even with equal counts.
		-- Names bound to a carried declaration keep their old id, which is the same id here.
		for id = boundary + 1, count do
			local base = id * STRIDE
			if columns[base + C_KIND] == KIND.prefix
				and bit.band(columns[base + C_FLAGS], FLAG.DECLARATION) == 0 then
				local declaration = old.binding[id]
				if declaration <= declBoundary then
					local nameId = columns[base + C_A]
					self.binding[id] = (nameId ~= 0 and names[nameId]) or 0
				end
			end
		end
	end

	-- A carried mark records the interner count at its statement in this tree: the new middle's
	-- count plus every string this splice appended whose first reference lies before the mark.
	local movedMarks = (markEnd or (old.markCount + 1)) - markIndex
	if movedMarks > 0 then
		local marks = growStruct(self, "poolMarks", "struct lye_ast_pool_mark", "markCapacity",
			"markCount", self.markCount + movedMarks) --[[@as ffi.array<lye_ast_pool_mark> ]]
		for at = 0, movedMarks - 1 do
			local source = old.poolMarks[markIndex + at]
			local target = marks[self.markCount + 1 + at]
			target.start = source.start + delta
			target.slices = source.slices
			target.ids = source.ids
			target.spans = source.spans
			target.inlines = source.inlines
			target.elseIfs = source.elseIfs
			target.fields = source.fields
			target.maps = source.maps
			target.declarations = source.declarations
			target.scopes = source.scopes
			-- The count is the whole interner after this splice. A later resume may copy more
			-- strings than a cold parse had at that statement, which is harmless: every id still
			-- names the same text and the extra texts are reused when the new scan reaches them.
			target.strings = self.stringCount
		end
		self.markCount = self.markCount + movedMarks
	end
	-- The binder can keep the previous index for this upper range as well as the kept prefix:
	-- the rows were copied with their old ids and their byte offsets shifted. A nested block is
	-- a hole in the id space, so only a whole-tail splice offers that.
	if endMark == nil then
		self.resumeSplicedAt = boundary
		self.resumeSpliceDecls = mark.declarations
	end
end

-- The metatype registrations. A handle answers methods only; reading an unknown name errors.
---@param left unknown
---@param right unknown
---@return boolean
local function nodeRefEquals(left, right)
	if type(left) ~= "cdata" or type(right) ~= "cdata" then return false end
	if not ffi.istype("struct lye_node_ref", left) or not ffi.istype("struct lye_node_ref", right) then
		return false
	end
	local a = left --[[@as lye_node_ref ]]
	local b = right --[[@as lye_node_ref ]]
	return a.id == b.id and a.tree == b.tree
end
ffi.metatype("struct lye_node_ref", {
	__index = Node,
	__eq = nodeRefEquals,
})
ffi.metatype("struct lye_decl_ref", { __index = Declaration })
ffi.metatype("struct lye_scope_ref", { __index = Scope })

---@param ref lye.Node
---@return lye.Tree
local function nodeTree(ref)
	if ref.tree ~= cachedIndex then selectTree(ref.tree) end
	return cachedTree
end

---@param ref lye.Declaration
---@return lye.Tree
local function declarationTree(ref)
	return assert(registry[ref.tree])
end

---@param ref lye.Scope
---@return lye.Tree
local function scopeTree(ref)
	return assert(registry[ref.tree])
end

---@return integer
function Node:kind()
	if self.tree ~= cachedIndex then selectTree(self.tree) end
	return cachedColumns[self.id * STRIDE + C_KIND]
end

---@return integer
function Node:flags()
	if self.tree ~= cachedIndex then selectTree(self.tree) end
	return cachedColumns[self.id * STRIDE + C_FLAGS]
end

---@param flag integer
---@return boolean
function Node:is(flag) return bit.band(self:flags(), flag) ~= 0 end

---@return lye.NodeId
function Node:index() return self.id end
---@return integer
function Node:start()
	if self.tree ~= cachedIndex then selectTree(self.tree) end
	return cachedColumns[self.id * STRIDE + C_START]
end
---@return integer
function Node:stop()
	if self.tree ~= cachedIndex then selectTree(self.tree) end
	return cachedColumns[self.id * STRIDE + C_STOP]
end
---@return integer
function Node:depth()
	if self.tree ~= cachedIndex then selectTree(self.tree) end
	return cachedColumns[self.id * STRIDE + C_DEPTH]
end

---@return lye.Node?
function Node:parent()
	local tree = nodeTree(self)
	local parent = tree:parent(self.id)
	if not parent then return nil end
	return tree:node(parent)
end

--- The tree this handle belongs to. A handle does not keep it alive: a use after the parse
--- result was collected answers from an empty registry.
---@return lye.Tree?
function Node:owner() return nodeTree(self) end

---@return string?
function Node:kindName() return KIND_NAMES[self:kind()] end

---@return boolean
function Node:isStatement() return self:is(FLAG.STATEMENT) end
---@return boolean
function Node:isSafe() return self:is(FLAG.SAFE) end
---@return boolean
function Node:isMethod() return self:is(FLAG.METHOD) end
---@return boolean
function Node:isCall() return self:is(FLAG.CALL) end
---@return boolean
function Node:isDynamic() return self:is(FLAG.DYNAMIC) end
---@return boolean
function Node:isFunction() return self:is(FLAG.FUNCTION) end
---@return boolean
function Node:isVariadic() return self:is(FLAG.VARIADIC) end
---@return boolean
function Node:isArrow() return self:is(FLAG.ARROW) end
---@return boolean
function Node:isLocal() return self:is(FLAG.LOCAL) end
---@return boolean
function Node:hasParens() return self:is(FLAG.HAS_PARENS) end
---@return boolean
function Node:isNumeric() return self:is(FLAG.NUMERIC) end
---@return boolean
function Node:isField() return self:is(FLAG.FIELD) end

---@return integer
function Node:childCount() return nodeTree(self):childCount(self.id) end
---@param index integer
---@return lye.Node?
function Node:childAt(index)
	local tree = nodeTree(self)
	local id = tree:childAt(self.id, index)
	if not id then return nil end
	return tree:node(id)
end

---@return integer
function Node:argCount() return nodeTree(self):argCount(self.id) end
---@param index integer
---@return lye.Node
function Node:argAt(index) local tree = nodeTree(self) return tree:node(tree:argAt(self.id, index)) end
---@return integer
function Node:bodyCount() return nodeTree(self):bodyCount(self.id) end
---@param index integer
---@return lye.Node
function Node:bodyAt(index) local tree = nodeTree(self) return tree:node(tree:bodyAt(self.id, index)) end
---@return integer
function Node:parameterCount() return nodeTree(self):parameterCount(self.id) end
---@param index integer
---@return lye.Declaration
function Node:parameterAt(index)
	local tree = nodeTree(self)
	return tree:declaration(tree:parameterIdAt(self.id, index))
end
---@return integer
function Node:declarationCount() return nodeTree(self):declarationCountAt(self.id) end
---@param index integer
---@return lye.Declaration
function Node:declarationAt(index)
	local tree = nodeTree(self)
	return tree:declaration(tree:declarationIdAt(self.id, index))
end
---@return integer
function Node:controlDeclarationCount() return nodeTree(self):controlDeclarationCount(self.id) end
---@return integer
function Node:controlNameCount() return nodeTree(self):controlNameCount(self.id) end
---@param index integer
---@return string?
function Node:controlNameAt(index) return nodeTree(self):controlName(self.id, index) end

---@return integer
function Node:targetCount() return nodeTree(self):targetCount(self.id) end
---@param index integer
---@return lye.Node
function Node:targetAt(index) local tree = nodeTree(self) return tree:node(tree:targetAt(self.id, index)) end
---@return integer
function Node:assignedValueCount() return nodeTree(self):assignedValueCount(self.id) end
---@param index integer
---@return lye.Node
function Node:assignedValueAt(index) local tree = nodeTree(self) return tree:node(tree:assignedValueAt(self.id, index)) end
---@return integer
function Node:targetValueCount() return nodeTree(self):targetValueCount(self.id) end
---@param index integer
---@return lye.Node
function Node:targetValueAt(index) local tree = nodeTree(self) return tree:node(tree:targetValueAt(self.id, index)) end
---@return integer
function Node:targetPositionCount() return nodeTree(self):targetPositionCount(self.id) end
---@param index integer
---@return integer
function Node:targetPositionAt(index) return nodeTree(self):targetPositionAt(self.id, index) end
---@return integer
function Node:iteratorCount() return nodeTree(self):iteratorCount(self.id) end
---@param index integer
---@return lye.Node
function Node:iteratorAt(index) local tree = nodeTree(self) return tree:node(tree:iteratorAt(self.id, index)) end

---@return integer
function Node:elseIfCount() return nodeTree(self):elseIfCount(self.id) end
---@param index integer
---@param at integer
---@return lye.Node
function Node:elseIfBodyAt(index, at)
	local tree = nodeTree(self)
	return tree:node(tree:elseIfBodyAt(self.id, index, at))
end

---@return integer
function Node:fieldCount() return nodeTree(self):fieldCount(self.id) end
---@param index integer
---@return string?
function Node:fieldKindAt(index) return nodeTree(self):fieldKind(self.id, index) end
---@param index integer
---@return string?
function Node:fieldNameAt(index) return nodeTree(self):fieldName(self.id, index) end
---@param index integer
---@return string?
function Node:fieldSeparatorAt(index) return nodeTree(self):fieldSeparator(self.id, index) end

---@return integer
function Node:mapCount() return nodeTree(self):mapCount(self.id) end
---@param index integer
---@return string?
function Node:mapNameAt(index) return nodeTree(self):mapName(self.id, index) end
---@return integer
function Node:elementCount() return nodeTree(self):elementCount(self.id) end
---@param index integer
---@return lye.Node
function Node:elementAt(index) local tree = nodeTree(self) return tree:node(tree:elementAt(self.id, index)) end

---@return integer
function Node:thenBodyCount() return nodeTree(self):thenBodyCount(self.id) end
---@param index integer
---@return lye.Node
function Node:thenBodyAt(index) local tree = nodeTree(self) return tree:node(tree:thenBodyAt(self.id, index)) end
---@return integer
function Node:elseBodyCount() return nodeTree(self):elseBodyCount(self.id) end
---@param index integer
---@return lye.Node
function Node:elseBodyAt(index) local tree = nodeTree(self) return tree:node(tree:elseBodyAt(self.id, index)) end

--- Node-valued slots.
---@param ref lye.Node
---@param value integer?
local function optionalNode(ref, value)
	if not value then return nil end
	return nodeTree(ref):node(value)
end
---@return lye.Node?
function Node:group() return optionalNode(self, nodeTree(self):group(self.id)) end
---@return lye.Node?
function Node:target() return optionalNode(self, nodeTree(self):target(self.id)) end
---@return lye.Node?
function Node:key() return optionalNode(self, nodeTree(self):key(self.id)) end
---@return lye.Node?
function Node:body() return optionalNode(self, nodeTree(self):body(self.id)) end
---@return lye.Node?
function Node:functionBase() return optionalNode(self, nodeTree(self):functionBase(self.id)) end
---@return lye.Node?
function Node:condition() return optionalNode(self, nodeTree(self):condition(self.id)) end
---@return lye.Node?
function Node:left() return optionalNode(self, nodeTree(self):left(self.id)) end
---@return lye.Node?
function Node:right() return optionalNode(self, nodeTree(self):right(self.id)) end
---@return lye.Node?
function Node:alternative() return optionalNode(self, nodeTree(self):alternative(self.id)) end
---@return lye.Node?
function Node:operand() return optionalNode(self, nodeTree(self):operand(self.id)) end
---@return lye.Node?
function Node:fromValue() return optionalNode(self, nodeTree(self):fromValue(self.id)) end
---@return lye.Node?
function Node:toValue() return optionalNode(self, nodeTree(self):toValue(self.id)) end
---@return lye.Node?
function Node:stepValue() return optionalNode(self, nodeTree(self):stepValue(self.id)) end
---@return lye.Node?
function Node:valueIndex() return optionalNode(self, nodeTree(self):valueIndex(self.id)) end
---@return integer?
function Node:anchorIndex() return nodeTree(self):anchorIndex(self.id) end

--- Strings.
---@return integer
function Node:calleeId() return nodeTree(self):calleeId(self.id) end
---@return string?
function Node:callee() return nodeTree(self):callee(self.id) end
---@return integer
function Node:fieldId() return nodeTree(self):fieldId(self.id) end
---@return string?
function Node:field() return nodeTree(self):field(self.id) end
---@return integer
function Node:opId() return nodeTree(self):opId(self.id) end
---@return string?
function Node:op() return nodeTree(self):op(self.id) end
---@return integer
function Node:nameId() return nodeTree(self):nameId(self.id) end
---@return string?
function Node:name() return nodeTree(self):name(self.id) end
---@return integer
function Node:keywordId() return nodeTree(self):keywordId(self.id) end
---@return string?
function Node:keyword() return nodeTree(self):keyword(self.id) end
---@return integer
function Node:textId() return nodeTree(self):textId(self.id) end
---@return string?
function Node:text() return nodeTree(self):text(self.id) end
---@return string|number|nil
function Node:value() return nodeTree(self):value(self.id) end

---@return string?
function Node:inlineReturns() return nodeTree(self):inlineReturns(self.id) end
---@return integer?
function Node:inlineReturnsStart() return nodeTree(self):inlineReturnsStart(self.id) end
---@return integer?
function Node:inlineReturnsStop() return nodeTree(self):inlineReturnsStop(self.id) end
---@return string?
function Node:inlineVariadic() return nodeTree(self):inlineVariadic(self.id) end
---@return integer?
function Node:inlineVariadicStart() return nodeTree(self):inlineVariadicStart(self.id) end
---@return integer?
function Node:inlineVariadicStop() return nodeTree(self):inlineVariadicStop(self.id) end
---@return string?
function Node:inlineGenerics() return nodeTree(self):inlineGenerics(self.id) end

---@return integer?
function Node:bodyStart() return nodeTree(self):bodyStart(self.id) end
---@return integer?
function Node:bodyStop() return nodeTree(self):bodyStop(self.id) end
---@return integer?
function Node:thenStart() return nodeTree(self):thenStart(self.id) end
---@return integer?
function Node:thenStop() return nodeTree(self):thenStop(self.id) end
---@return integer?
function Node:elseStart() return nodeTree(self):elseStart(self.id) end
---@return integer?
function Node:elseStop() return nodeTree(self):elseStop(self.id) end

-- Stateless iterators. Each returns a step function, the handle to walk and the control; the
-- step reads the next row of its list. No closure is made per call.

---@param node lye.Node
---@param index integer
---@return integer?, lye.Node?
local function childStep(node, index)
	local following = index + 1
	if following > node:childCount() then return nil end
	local tree = nodeTree(node)
	return following, tree:node(tree:childAt(node.id, following))
end

---@param node lye.Node
---@param index integer
---@return integer?, lye.Node?
local function argStep(node, index)
	local following = index + 1
	if following > node:argCount() then return nil end
	local tree = nodeTree(node)
	return following, tree:node(tree:argAt(node.id, following))
end

---@param node lye.Node
---@param index integer
---@return integer?, lye.Declaration?
local function declarationStep(node, index)
	local following = index + 1
	if following > node:declarationCount() then return nil end
	return following, node:declarationAt(following)
end

---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachChild() return childStep, self, 0 end
---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachArg() return argStep, self, 0 end
---@return lye.parser.DeclarationStep, lye.Node, integer
function Node:eachDeclaration() return declarationStep, self, 0 end


--- The declaration's name text.
---@return string?
function Declaration:name() return declarationTree(self).strings[self:nameId()] end
---@return integer
function Declaration:nameId() return declarationTree(self).declarations[self.id].name end
---@return string?
function Declaration:qualifier()
	return QUALIFIER_NAMES[declarationTree(self).declarations[self.id].qualifier]
end
---@return integer
function Declaration:start() return declarationTree(self).declarations[self.id].start end
---@return integer
function Declaration:stop() return declarationTree(self).declarations[self.id].stop end
---@return integer
function Declaration:depth() return declarationTree(self).declarations[self.id].depth end

--- The function node whose parameter or body scope holds this declaration, or 0 for the chunk.
---@return integer
function Declaration:functionNode()
	return declarationTree(self).declarations[self.id].functionNode
end
---@return boolean
function Declaration:isFunction()
	return bit.band(declarationTree(self).declarations[self.id].flags, DECL_FLAG.FUNCTION) ~= 0
end
---@return string?
function Declaration:initializer()
	local tree = declarationTree(self)
	return tree.strings[tree.declarations[self.id].initializer]
end
---@return lye.NodeId?
function Declaration:valueIndex()
	local value = declarationTree(self).declarations[self.id].value
	if value == 0 then return nil end
	return value --[[@as lye.NodeId]]
end
---@return lye.Node?
function Declaration:value()
	local tree = declarationTree(self)
	local id = tree.declarations[self.id].value
	if id == 0 then return nil end
	return tree:node(id)
end
---@return integer?
function Declaration:anchorIndex()
	local value = declarationTree(self).declarations[self.id].anchor
	if value == 0 then return nil end
	return value
end
---@return integer?
function Declaration:position()
	local value = declarationTree(self).declarations[self.id].position
	if value == 0 then return nil end
	return value
end
---@return integer?
function Declaration:valuePosition()
	local value = declarationTree(self).declarations[self.id].valuePosition
	if value == 0 then return nil end
	return value
end
---@return boolean
function Declaration:isConst()
	return bit.band(declarationTree(self).declarations[self.id].flags, DECL_FLAG.CONST) ~= 0
end
---@return boolean
function Declaration:isOptional()
	return bit.band(declarationTree(self).declarations[self.id].flags, DECL_FLAG.OPTIONAL) ~= 0
end
---@return boolean
function Declaration:isImplicit()
	return bit.band(declarationTree(self).declarations[self.id].flags, DECL_FLAG.IMPLICIT) ~= 0
end
---@return string?
function Declaration:inlineType()
	local tree = declarationTree(self)
	return tree.strings[tree.declarations[self.id].inlineType]
end
---@return integer?
function Declaration:inlineTypeStart()
	local value = declarationTree(self).declarations[self.id].inlineTypeStart
	if value == 0 then return nil end
	return value
end
---@return integer?
function Declaration:inlineTypeStop()
	local value = declarationTree(self).declarations[self.id].inlineTypeStop
	if value == 0 then return nil end
	return value
end
---@return lye.DeclarationId
function Declaration:index() return self.id end

---@return integer
function Scope:start() return scopeTree(self).scopes[self.id].start end
---@return integer
function Scope:stop() return scopeTree(self).scopes[self.id].stop end
---@return integer
function Scope:depth() return scopeTree(self).scopes[self.id].depth end
---@return string?
function Scope:branch() return scopeTree(self).strings[scopeTree(self).scopes[self.id].branch] end
---@return integer?
function Scope:conditionIndex()
	local value = scopeTree(self).scopes[self.id].condition
	if value == 0 then return nil end
	return value
end
---@return lye.Node?
function Scope:condition()
	local tree = scopeTree(self)
	local value = tree.scopes[self.id].condition
	if value == 0 then return nil end
	return tree:node(value)
end
---@return integer
function Scope:index() return self.id end

--- The tree-level iterators are made once, so a loop allocates nothing for itself.
---@type lye.parser.TreeStep[]
local kindSteps = {}
for kind = 1, KIND_COUNT do
	---@param tree lye.Tree
	---@param index integer
	---@return integer?, integer?
	local function step(tree, index)
		local following = index + 1
		local count = tree.kindLength[kind]
		if following > count then return nil end
		return following, tree.kindNodes[tree.kindHead[kind] + following - 1]
	end
	kindSteps[kind] = step
end

---@param tree lye.Tree
---@param index integer
---@return integer?, integer?
local function statementStep(tree, index)
	local following = index + 1
	if following > tree.statementTotal then return nil end
	if CHECK_TREES and following > tree.statementCapacity then
		error(string.format("statement iteration index %d outgrew its array (capacity %d, total %d)",
			following, tree.statementCapacity, tree.statementTotal), 2)
	end
	return following, tree.statements[following]
end

---@param tree lye.Tree
---@param index integer
---@return integer?, lye.Declaration?
local function declarationStepTree(tree, index)
	local following = index + 1
	if following > tree.declTotal then return nil end
	return following, tree:declaration(following)
end

---@param tree lye.Tree
---@param index integer
---@return integer?, lye.Scope?
local function scopeStep(tree, index)
	local following = index + 1
	if following > tree.scopeTotal then return nil end
	return following, tree:scope(following)
end

---@param kind integer
---@return lye.parser.TreeStep, lye.Tree, integer
function Tree:eachOfKind(kind) return assert(kindSteps[kind]), self, 0 end
---@return lye.parser.TreeStep, lye.Tree, integer
function Tree:eachStatement() return statementStep, self, 0 end
---@return lye.parser.TreeDeclarationStep, lye.Tree, integer
function Tree:eachDeclaration() return declarationStepTree, self, 0 end
---@return lye.parser.TreeScopeStep, lye.Tree, integer
function Tree:eachScope() return scopeStep, self, 0 end

---@param kind integer
---@return string?
function Tree:kindName(kind) return KIND_NAMES[kind] end

--- Whether the last argument of a call may hand it more than one value. A call and `...` do; the
--- count of a parenthesized call or a literal is the one written, so they do not.
---@param tree lye.Tree
---@param node integer
local function trailingExpands(tree, node)
	local argCount = tree:argCount(node)
	if argCount <= 0 then return false end
	local last = tree:argAt(node, argCount)
	local kind = tree:kind(last)
	return kind == KIND.call or (kind == KIND.literal and tree:text(last) == "...")
end

local ast = {
	KIND = KIND,
	KIND_COUNT = KIND_COUNT,
	setTreeChecking = setTreeChecking,
	KIND_NAMES = KIND_NAMES,
	FLAG = FLAG,
	DECL_FLAG = DECL_FLAG,
	SCOPE_FLAG = SCOPE_FLAG,
	FIELD_KIND = FIELD_KIND,
	STR = STR,
	QUALIFIER = QUALIFIER,
	Tree = Tree,
	Node = Node,
	Declaration = Declaration,
	Scope = Scope,
	new = newTree,
	trailingExpands = trailingExpands,
	-- The raw row layout, for the grammar's emitter: a slot write is one indexed store when the
	-- builder knows the column, and a method call per slot is most of what emission costs.
	STRIDE = STRIDE,
	COLUMN = COLUMN,
	growNodes = ensureNodes,
}

return ast
