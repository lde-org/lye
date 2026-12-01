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
---@class lye.ast.ffi.inline: ffi.cdata*
---@field text integer
---@field start integer
---@field stop integer

---@class lye.ast.ffi.elseIf: ffi.cdata*
---@field condition integer
---@field body integer
---@field bodyStart integer
---@field bodyStop integer
---@field start integer

---@class lye.ast.ffi.field: ffi.cdata*
---@field kind integer
---@field name integer
---@field nameStart integer
---@field nameStop integer
---@field key integer
---@field value integer
---@field separator integer

---@class lye.ast.ffi.mapEntry: ffi.cdata*
---@field name integer
---@field kind integer
---@field value integer
---@field anchor integer

---@class lye.ast.ffi.span: ffi.cdata*
---@field start integer
---@field stop integer

---@class lye.ast.ffi.decl: ffi.cdata*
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

---@class lye.ast.ffi.scope: ffi.cdata*
---@field start integer
---@field stop integer
---@field depth integer
---@field branch integer
---@field condition integer
---@field flags integer

---@class lye.ast.ffi.poolMark: ffi.cdata*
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
--- the constructor reads it once. `ffi.typeof("struct T[?]")` is the variable-length array the
--- struct name alone could not spell.
---@type table<string, ffi.ctype*>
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

--- Node kinds. They are integers so a dispatch is a number compare; `KIND_NAMES` maps one to
--- the word the old tree used, for diagnostics and display.
local KIND = {
	chunk = 1, prefix = 2, call = 3, index = 4, table = 5, ["function"] = 6, literal = 7,
	string = 8, number = 9, unary = 10, binary = 11, ternary = 12, ["if"] = 13, ["while"] = 14,
	["repeat"] = 15, forLoop = 16, doBlock = 17, localName = 18, const = 19, returnStmt = 20,
	assignment = 21, breakStmt = 22, gotoStmt = 23, label = 24,
}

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
--- Every node may adopt children, so they get a column of their own: a statement that also
--- owns declarations or a target does not have to share one.
local C_CHILD = 15
local STRIDE = 15

--- The column numbers, for a builder that writes a row directly instead of calling the setters.
--- `lye-parser.ast` hands these to the grammar: a method call per slot is most of what emitting
--- a node costs.
local COLUMN = {
	kind = C_KIND, flags = C_FLAGS, start = C_START, stop = C_STOP, depth = C_DEPTH,
	parent = C_PARENT, a = C_A, b = C_B, c = C_C, d = C_D, e = C_E, f = C_F, g = C_G,
	h = C_H, child = C_CHILD,
}

--- The metatype classes. Their methods are the API; there is no field-name access.
---@class lye.Node
---@field id integer the arena row
---@field tree integer the tree's registry index
local Node = {}

---@class lye.Declaration
---@field id integer the arena row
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
---@field values ffi.array<ffi.double> numeric literal values per node
---@field ids ffi.array<ffi.uint32_t> every list element, in the order a list was built
---@field idCount integer
---@field sliceHeads ffi.array<ffi.uint32_t>
---@field sliceLengths ffi.array<ffi.uint32_t>
---@field sliceCount integer
---@field spans ffi.cdata* the `struct lye_ast_span[]` column
---@field spanCount integer
---@field inlines ffi.cdata* the `struct lye_ast_inline[]` column
---@field inlineCount integer
---@field elseIfs ffi.cdata* the `struct lye_ast_else_if[]` column
---@field elseIfTotal integer
---@field fields ffi.cdata* the `struct lye_ast_field[]` column
---@field fieldTotal integer
---@field mapEntries ffi.cdata* the `struct lye_ast_map_entry[]` column
---@field mapTotal integer
---@field declarations ffi.cdata* the `struct lye_ast_decl[]` column
---@field declTotal integer
---@field scopes ffi.cdata* the `struct lye_ast_scope[]` column
---@field scopeTotal integer
---@field poolMarks ffi.cdata* the `struct lye_ast_pool_mark[]` column, one per top-level statement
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
---@field rootId integer
---@field source string
---@field tokens lye.lexer.Tokens
---@field diagnostics lye.parser.Problem[]
---@field resumeStats lye.parser.ResumeStats
local Tree = {}
Tree.__index = Tree

--- The trees handles may point at. Weak values, so a parse result nothing holds is collected
--- and its handle answers nothing rather than pinning a whole arena; the row index stays.
local registry = setmetatable({}, { __mode = "v" })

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
	cachedIndex = index
	cachedTree = tree
	cachedColumns, cachedValues = tree.columns, tree.values
	return tree
end

--- Every struct array grows by doubling and copies its rows, like the lexer's token arena.
---@param self lye.Tree
---@param name string
---@param elementType string
---@param capacityField string
---@param countField string
---@param wanted integer
---@return ffi.cdata* array
local function growStruct(self, name, elementType, capacityField, countField, wanted)
	local capacity = self[capacityField]
	if wanted <= capacity then return self[name] end
	while capacity < wanted do capacity = capacity * 2 end
	local array = ROW_ARRAYS[elementType](capacity + 1)
	local old = self[name]
	ffi.copy(array, old, (self[countField] + 1) * ffi.sizeof(elementType))
	self[name] = array
	self[capacityField] = capacity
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
	self.columns, self.values, self.capacity = columns, values, capacity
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
---@param source string
---@param tokens lye.lexer.Tokens
---@param diagnostics lye.parser.Problem[]
local function newTree(source, tokens, diagnostics)
	-- Node density is about one row per thirteen bytes on ordinary code and one per seven on
	-- dense code, so the estimate sits between them: most files never grow, and a dense one
	-- pays a single double.
	local capacity = math.max(16, math.floor(#source / 10) + 16)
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
		kindHead = ffi.new("uint32_t[?]", KIND_COUNT + 1),
		kindLength = ffi.new("uint32_t[?]", KIND_COUNT + 1),
		kindNodes = ffi.new("uint32_t[?]", capacity + 1), kindNodeCapacity = capacity,
		statements = ffi.new("uint32_t[?]", statementCapacity + 1), statementTotal = 0,
		statementCapacity = statementCapacity,
		rootId = 0,
		source = source, tokens = tokens, diagnostics = diagnostics,
		resumeStats = { nodes = 0, tokens = 0 },
	}, Tree)
	for id = 1, #HOT do
		self.strings[id] = HOT[id]
		self.stringIds[HOT[id]] = id
	end
	self.stringCount = #HOT
	self.index = #registry + 1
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

---@return integer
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
function Tree:start(id) return self.columns[id * STRIDE + C_START] end
---@param id integer
---@return integer
function Tree:stop(id) return self.columns[id * STRIDE + C_STOP] end
---@param id integer
---@return integer
function Tree:depth(id) return self.columns[id * STRIDE + C_DEPTH] end

--- The parent node's id, or nil when the node belongs to no other.
---@param id integer
---@return integer?
function Tree:parent(id)
	local parent = self.columns[id * STRIDE + C_PARENT]
	if parent == 0 then return nil end
	return parent
end

---@param id integer
---@param column integer
---@return integer
function Tree:slot(id, column)
	return self.columns[id * STRIDE + column]
end

---@param id integer
---@param column integer
---@param value integer
function Tree:setSlot(id, column, value)
	self.columns[id * STRIDE + column] = value
end

--- Emit a row. The parser's construction-time setters fill its slots afterwards.
---@param kind integer
---@param start integer
---@param stop integer
---@param depth integer
---@return integer
function Tree:add(kind, start, stop, depth)
	local id = self.count + 1
	ensureNodes(self, id)
	self.count = id
	local base = id * STRIDE
	local columns = self.columns
	columns[base + C_KIND] = kind
	columns[base + C_START] = start
	columns[base + C_STOP] = stop
	columns[base + C_DEPTH] = depth
	return id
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

---@param id integer
---@param target integer
function Tree:setTarget(id, target) self:setSlot(id, C_A, target) end
---@param id integer
---@param text string
function Tree:setField(id, text) self:setSlot(id, C_B, self:intern(text)) end
---@param id integer
---@param text string
function Tree:setCallField(id, text) self:setSlot(id, C_C, self:intern(text)) end
---@param id integer
---@param text string?
function Tree:setCallee(id, text) self:setSlot(id, C_A, self:stringId(text)) end
---@param id integer
---@param text string?
function Tree:setCallCallee(id, text) self:setSlot(id, C_B, self:stringId(text)) end
---@param id integer
---@param text string
function Tree:setOp(id, text) self:setSlot(id, C_A, self:intern(text)) end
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
---@param text string
function Tree:setText(id, text) self:setSlot(id, C_A, self:intern(text)) end
---@param id integer
---@param text string
function Tree:setStringValue(id, text) self:setSlot(id, C_A, self:intern(text)) end

--- A number keeps both what it spells and what it is worth; a cdata-suffixed literal has only
--- the text, which is why the two presence flags exist.
---@param id integer
---@param text string
---@param value number?
function Tree:setNumber(id, text, value)
	self.columns[id * STRIDE + C_A] = self:intern(text)
	if value then
		self.values[id] = value
		self:setFlag(id, FLAG.HAS_VALUE)
	else
		self:setFlag(id, FLAG.HAS_TEXT)
	end
end

---@param id integer
---@param node integer
function Tree:setGroup(id, node) self:setSlot(id, C_B, node) end
---@param id integer
---@param node integer
function Tree:setKey(id, node) self:setSlot(id, C_C, node) end
---@param id integer
---@param node integer
function Tree:setBody(id, node) self:setSlot(id, C_A, node) end
---@param id integer
---@param node integer
function Tree:setCondition(id, node) self:setSlot(id, C_A, node) end
---@param id integer
---@param node integer
function Tree:setLeft(id, node)
	if self:kind(id) == KIND.ternary then
		self:setSlot(id, C_A, node)
	else
		self:setSlot(id, C_B, node)
	end
end
---@param id integer
---@param node integer
function Tree:setRight(id, node)
	if self:kind(id) == KIND.ternary then
		self:setSlot(id, C_B, node)
	else
		self:setSlot(id, C_C, node)
	end
end
---@param id integer
---@param node integer
function Tree:setAlternative(id, node) self:setSlot(id, C_C, node) end
---@param id integer
---@param node integer
function Tree:setOperand(id, node) self:setSlot(id, C_B, node) end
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
function Tree:setArguments(id, values) self:setList(id, C_D, values) end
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
	self.spans = growStruct(self, "spans", "struct lye_ast_span", "spanCapacity", "spanCount", span)
	self.spanCount = span
	local row = self.spans[span]
	row.start, row.stop = start, stop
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
	self.inlines = growStruct(self, "inlines", "struct lye_ast_inline", "inlineCapacity",
		"inlineCount", inline)
	self.inlineCount = inline
	local row = self.inlines[inline]
	row.text, row.start, row.stop = self:intern(text), start or 0, stop or 0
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
	self.elseIfs = growStruct(self, "elseIfs", "struct lye_ast_else_if", "elseIfCapacity",
		"elseIfTotal", record)
	self.elseIfTotal = record
	local row = self.elseIfs[record]
	row.condition, row.body, row.bodyStart, row.bodyStop, row.start =
		condition, body, bodyStart, bodyStop, start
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
	self.fields = growStruct(self, "fields", "struct lye_ast_field", "fieldCapacity",
		"fieldTotal", record)
	self.fieldTotal = record
	local row = self.fields[record]
	row.kind = kind
	row.name = self:stringId(name)
	row.nameStart, row.nameStop = nameStart or 0, nameStop or 0
	row.key, row.value = key or 0, value
	row.separator = self:stringId(separator)
	return record
end

---@param name string
---@param kind string
---@param value integer
---@param anchor integer?
---@return integer
function Tree:addMapEntry(name, kind, value, anchor)
	local record = self.mapTotal + 1
	self.mapEntries = growStruct(self, "mapEntries", "struct lye_ast_map_entry", "mapCapacity",
		"mapTotal", record)
	self.mapTotal = record
	local row = self.mapEntries[record]
	row.name, row.kind, row.value, row.anchor =
		self:intern(name), self:intern(kind), value, anchor or 0
	return record
end

---@param record integer
---@param kind string
---@param value integer
---@param anchor integer?
function Tree:setMapEntry(record, kind, value, anchor)
	local row = self.mapEntries[record]
	row.kind, row.value, row.anchor = self:intern(kind), value, anchor or 0
end

---@param name string
---@param qualifier lye.parser.Qualifier
---@param start integer
---@param stop integer
---@param depth integer
---@param isFunction boolean?
---@param position integer?
---@return integer
function Tree:addDeclaration(name, qualifier, start, stop, depth, isFunction, position)
	local id = self.declTotal + 1
	self.declarations = growStruct(self, "declarations", "struct lye_ast_decl",
		"declarationCapacity", "declTotal", id)
	self.declTotal = id
	local row = self.declarations[id]
	row.name = self:intern(name)
	row.qualifier = QUALIFIER_IDS[qualifier] or QUALIFIER.localName
	row.start, row.stop, row.depth = start, stop, depth
	row.flags = isFunction and DECL_FLAG.FUNCTION or 0
	row.initializer, row.value, row.valuePosition, row.anchor, row.position = 0, 0, 0, 0, position or 0
	row.inlineType, row.inlineTypeStart, row.inlineTypeStop = 0, 0, 0
	return id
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
	self.scopes = growStruct(self, "scopes", "struct lye_ast_scope", "scopeCapacity",
		"scopeTotal", id)
	self.scopeTotal = id
	local row = self.scopes[id]
	row.start, row.stop = start, start
	row.depth = 0
	row.branch, row.condition, row.flags = 0, condition or 0, isLoop and SCOPE_FLAG.LOOP or 0
	return id
end

---@param id integer
---@param depth integer
function Tree:setScopeDepth(id, depth)
	self.scopes[id].depth = depth
end

---@param id integer
---@param stop integer
---@param branch string?
function Tree:closeScope(id, stop, branch)
	local row = self.scopes[id]
	row.stop, row.branch = stop, self:stringId(branch)
end

---@param id integer
---@param condition integer
function Tree:setScopeCondition(id, condition)
	self.scopes[id].condition = condition
end

---@param id integer
---@return integer
function Tree:scopeStartAt(id) return self.scopes[id].start end
---@param id integer
---@return integer
function Tree:scopeStopAt(id) return self.scopes[id].stop end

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
---@return integer?
function Tree:group(id)
	if self:kind(id) ~= KIND.prefix then return nil end
	return optional(self:slot(id, C_B))
end
---@param id integer
---@return integer?
function Tree:target(id)
	local kind = self:kind(id)
	if kind ~= KIND.index and kind ~= KIND.call and kind ~= KIND.assignment then return nil end
	return optional(self:slot(id, C_A))
end

--- Whether an access continues a chain a safe navigation guards: `s?.:lower():find(…)` runs only
--- when `s` was there, so every later call reads a present receiver and the chain's result is
--- nil when the guarded value was. The chain is the written suffix; a grouped prefix ends it, as
--- `(s?.x).y` is a different expression.
---@param id integer
---@return boolean
function Tree:inSafeChain(id)
	local at = id
	while at ~= nil do
		if self:is(at, FLAG.SAFE) then return true end
		local kind = self:kind(at)
		if kind ~= KIND.call and kind ~= KIND.index then return false end
		at = self:target(at)
	end
	return false
end
---@param id integer
---@return integer?
function Tree:key(id)
	if self:kind(id) ~= KIND.index then return nil end
	return optional(self:slot(id, C_C))
end
---@param id integer
---@return integer?
function Tree:body(id)
	if self:kind(id) ~= KIND["function"] then return nil end
	return optional(self:slot(id, C_A))
end
---@param id integer
---@return integer?
function Tree:condition(id)
	local kind = self:kind(id)
	if kind ~= KIND["if"] and kind ~= KIND["while"] and kind ~= KIND["repeat"] then return nil end
	return optional(self:slot(id, C_A))
end
---@param id integer
---@return integer?
function Tree:left(id)
	local kind = self:kind(id)
	if kind ~= KIND.binary and kind ~= KIND.ternary then return nil end
	return optional(self:slot(id, kind == KIND.binary and C_B or C_A))
end
---@param id integer
---@return integer?
function Tree:right(id)
	local kind = self:kind(id)
	if kind ~= KIND.binary and kind ~= KIND.ternary then return nil end
	return optional(self:slot(id, kind == KIND.binary and C_C or C_B))
end
---@param id integer
---@return integer?
function Tree:alternative(id)
	if self:kind(id) ~= KIND.ternary then return nil end
	return optional(self:slot(id, C_C))
end
---@param id integer
---@return integer?
function Tree:operand(id)
	if self:kind(id) ~= KIND.unary then return nil end
	return optional(self:slot(id, C_B))
end
---@param id integer
---@return integer?
function Tree:fromValue(id)
	if self:kind(id) ~= KIND.forLoop then return nil end
	return optional(self:slot(id, C_A))
end
---@param id integer
---@return integer?
function Tree:toValue(id)
	if self:kind(id) ~= KIND.forLoop then return nil end
	return optional(self:slot(id, C_B))
end
---@param id integer
---@return integer?
function Tree:stepValue(id)
	if self:kind(id) ~= KIND.forLoop then return nil end
	return optional(self:slot(id, C_C))
end
---@param id integer
---@return integer?
function Tree:valueIndex(id)
	if self:kind(id) ~= KIND.assignment then return nil end
	return optional(self:slot(id, C_B))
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
---@return string?
function Tree:text(id)
	local kind = self:kind(id)
	if kind ~= KIND.literal and kind ~= KIND.number then return nil end
	return self.strings[self:slot(id, C_A)]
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
	ref.id = id
	ref.tree = self.index
	return ref
end

---@param id integer
---@return lye.Declaration
function Tree:declaration(id)
	local ref = ffi.new("struct lye_decl_ref")
	ref.id = id
	ref.tree = self.index
	return ref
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
---@return integer
function Tree:kindAt(kind, index)
	return self.kindNodes[self.kindHead[kind] + index - 1]
end

---@return integer
function Tree:statementCount() return self.statementTotal end
---@param index integer
---@return integer
function Tree:statementAt(index) return self.statements[index] end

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
--- comparator reads them as upvalues: a shared module slot would keep the last tree's columns
--- alive after the sort.
---@param columns ffi.array<ffi.int32_t>
local function statementComparator(columns)
	---@param left integer
	---@param right integer
	return function(left, right)
		local startLeft = columns[left * STRIDE + C_START]
		local startRight = columns[right * STRIDE + C_START]
		if startLeft ~= startRight then return startLeft < startRight end
		return left < right
	end
end

--- Build the kind index and the statement list. Called once, when the parse is whole.
function Tree:finish()
	local count = self.count
	ensureKindNodes(self, count)
	ensureStatements(self, count)
	local lengths, head, nodes = self.kindLength, self.kindHead, self.kindNodes
	for kind = 1, KIND_COUNT do lengths[kind] = 0 end
	local columns = self.columns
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
	local statements = newTable(count, 0)
	local statementCount = 0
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
			statements[statementCount] = id
		end
	end
	table.sort(statements, statementComparator(columns))
	self.statementTotal = statementCount
	local target = self.statements
	for index = 1, statementCount do target[index] = statements[index] end
end

--- Record every pool size at the start of a top-level statement. The pools only grow and a parse
--- allocates in source order, so the sizes at a cut are what the kept text built and what a
--- resumed tree must begin with. The text after the cut is re-read and allocates its own entries
--- again; copying the sizes a finished parse ended with would copy those entries twice.
---@param start integer the byte the statement begins at
function Tree:addPoolMark(start)
	local count = self.markCount + 1
	self.poolMarks = growStruct(self, "poolMarks", "struct lye_ast_pool_mark", "markCapacity",
		"markCount", count)
	self.markCount = count
	local row = self.poolMarks[count]
	row.start = start
	row.slices, row.ids = self.sliceCount, self.idCount
	row.spans, row.inlines = self.spanCount, self.inlineCount
	row.elseIfs, row.fields, row.maps = self.elseIfTotal, self.fieldTotal, self.mapTotal
	row.declarations, row.scopes = self.declTotal, self.scopeTotal
	row.strings = self.stringCount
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
	self.count = keep
	-- The interner is copied to the prefix's entries only. Ids are assigned in intern order, so a
	-- kept node's string id names the same text, and the texts the re-read suffix interns are
	-- interned again rather than carried along with every edit.
	local stringCount = resume.stringCount
	for id = 1, stringCount do self.strings[id] = old.strings[id] end
	for text, id in pairs(old.stringIds) do
		if id <= stringCount then self.stringIds[text] = id end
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
	local function copyStruct(name, elementType, capacityField, countField, count)
		self[name] = growStruct(self, name, elementType, capacityField, countField, count)
		local array = self[name]
		local source = old[name]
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
			"markCount", markCount)
		ffi.copy(self.poolMarks, oldMarks, (markCount + 1) * ffi.sizeof("struct lye_ast_pool_mark"))
	end
	self.markCount = markCount
	-- A kept statement was adopted by the old chunk, which is not kept. Clearing the link makes
	-- it parentless again, which is what the new chunk adopts.
	local chunk = resume.chunkIndex
	for id = 1, keep do
		local at = id * STRIDE + C_PARENT
		if columns[at] == chunk then columns[at] = 0 end
	end
end

-- The metatype registrations. A handle answers methods only; reading an unknown name errors.
ffi.metatype("struct lye_node_ref", {
	__index = Node,
	__eq = function(left, right)
		if type(left) ~= "cdata" or type(right) ~= "cdata" then return false end
		if not ffi.istype("struct lye_node_ref", left) or not ffi.istype("struct lye_node_ref", right) then
			return false
		end
		return left.id == right.id and left.tree == right.tree
	end,
})
ffi.metatype("struct lye_decl_ref", { __index = Declaration })
ffi.metatype("struct lye_scope_ref", { __index = Scope })

---@param ref lye.Node
local function nodeTree(ref)
	if ref.tree ~= cachedIndex then selectTree(ref.tree) end
	return cachedTree
end

---@param ref lye.Declaration
local function declarationTree(ref)
	return registry[ref.tree]
end

---@param ref lye.Scope
local function scopeTree(ref)
	return registry[ref.tree]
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

---@return integer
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
function Node:isGrouped() return self:is(FLAG.GROUPED) end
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
function Node:isBareArrow() return self:is(FLAG.BARE_ARROW) end
---@return boolean
function Node:isLocal() return self:is(FLAG.LOCAL) end
---@return boolean
function Node:hasParens() return self:is(FLAG.HAS_PARENS) end
---@return boolean
function Node:isNumeric() return self:is(FLAG.NUMERIC) end
---@return boolean
function Node:isField() return self:is(FLAG.FIELD) end
---@return boolean
function Node:hasValue() return self:is(FLAG.HAS_VALUE) end
---@return boolean
function Node:hasText() return self:is(FLAG.HAS_TEXT) end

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
---@param index integer
---@return lye.Declaration
function Node:controlDeclarationAt(index)
	local tree = nodeTree(self)
	return tree:declaration(tree:controlDeclarationIdAt(self.id, index))
end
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
---@return lye.Node
function Node:elseIfConditionAt(index)
	local tree = nodeTree(self)
	return tree:node(assert(tree:elseIfCondition(self.id, index)))
end
---@param index integer
---@return integer
function Node:elseIfBodyCountAt(index) return nodeTree(self):elseIfBodyCount(self.id, index) end
---@param index integer
---@param at integer
---@return lye.Node
function Node:elseIfBodyAt(index, at)
	local tree = nodeTree(self)
	return tree:node(tree:elseIfBodyAt(self.id, index, at))
end
---@param index integer
---@return integer
function Node:elseIfBodyStartAt(index) return assert(nodeTree(self):elseIfBodyStart(self.id, index)) end
---@param index integer
---@return integer
function Node:elseIfBodyStopAt(index) return assert(nodeTree(self):elseIfBodyStop(self.id, index)) end
---@param index integer
---@return integer
function Node:elseIfStartAt(index) return assert(nodeTree(self):elseIfStart(self.id, index)) end

---@return integer
function Node:fieldCount() return nodeTree(self):fieldCount(self.id) end
---@param index integer
---@return string?
function Node:fieldKindAt(index) return nodeTree(self):fieldKind(self.id, index) end
---@param index integer
---@return string?
function Node:fieldNameAt(index) return nodeTree(self):fieldName(self.id, index) end
---@param index integer
---@return integer?
function Node:fieldNameStartAt(index) return nodeTree(self):fieldNameStart(self.id, index) end
---@param index integer
---@return integer?
function Node:fieldNameStopAt(index) return nodeTree(self):fieldNameStop(self.id, index) end
---@param index integer
---@return lye.Node?
function Node:fieldKeyAt(index)
	local tree = nodeTree(self)
	local id = tree:fieldKey(self.id, index)
	if not id then return nil end
	return tree:node(id)
end
---@param index integer
---@return lye.Node
function Node:fieldValueAt(index) local tree = nodeTree(self) return tree:node(assert(tree:fieldValue(self.id, index))) end
---@param index integer
---@return string?
function Node:fieldSeparatorAt(index) return nodeTree(self):fieldSeparator(self.id, index) end

---@return integer
function Node:mapCount() return nodeTree(self):mapCount(self.id) end
---@param index integer
---@return string?
function Node:mapNameAt(index) return nodeTree(self):mapName(self.id, index) end
---@param index integer
---@return string?
function Node:mapKindAt(index) return nodeTree(self):mapKind(self.id, index) end
---@param index integer
---@return lye.Node
function Node:mapValueAt(index) local tree = nodeTree(self) return tree:node(assert(tree:mapValue(self.id, index))) end
---@param index integer
---@return integer?
function Node:mapAnchorAt(index) return nodeTree(self):mapAnchor(self.id, index) end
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
---@return integer?, lye.Node?
local function bodyStep(node, index)
	local following = index + 1
	if following > node:bodyCount() then return nil end
	local tree = nodeTree(node)
	return following, tree:node(tree:bodyAt(node.id, following))
end

---@param node lye.Node
---@param index integer
---@return integer?, lye.Declaration?
local function parameterStep(node, index)
	local following = index + 1
	if following > node:parameterCount() then return nil end
	return following, node:parameterAt(following)
end

---@param node lye.Node
---@param index integer
---@return integer?, lye.Declaration?
local function declarationStep(node, index)
	local following = index + 1
	if following > node:declarationCount() then return nil end
	return following, node:declarationAt(following)
end

---@param node lye.Node
---@param index integer
---@return integer?, lye.Node?
local function targetStep(node, index)
	local following = index + 1
	if following > node:targetCount() then return nil end
	local tree = nodeTree(node)
	return following, tree:node(tree:targetAt(node.id, following))
end

---@param node lye.Node
---@param index integer
---@return integer?, lye.Node?
local function assignedValueStep(node, index)
	local following = index + 1
	if following > node:assignedValueCount() then return nil end
	local tree = nodeTree(node)
	return following, tree:node(tree:assignedValueAt(node.id, following))
end

---@param node lye.Node
---@param index integer
---@return integer?, lye.Node?
local function iteratorStep(node, index)
	local following = index + 1
	if following > node:iteratorCount() then return nil end
	local tree = nodeTree(node)
	return following, tree:node(tree:iteratorAt(node.id, following))
end

---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachChild() return childStep, self, 0 end
---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachArg() return argStep, self, 0 end
---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachBody() return bodyStep, self, 0 end
---@return lye.parser.DeclarationStep, lye.Node, integer
function Node:eachParameter() return parameterStep, self, 0 end
---@return lye.parser.DeclarationStep, lye.Node, integer
function Node:eachDeclaration() return declarationStep, self, 0 end
---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachTarget() return targetStep, self, 0 end
---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachAssignedValue() return assignedValueStep, self, 0 end
---@return lye.parser.NodeStep, lye.Node, integer
function Node:eachIterator() return iteratorStep, self, 0 end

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
---@return boolean
function Declaration:isFunction()
	return bit.band(declarationTree(self).declarations[self.id].flags, DECL_FLAG.FUNCTION) ~= 0
end
---@return string?
function Declaration:initializer()
	local tree = declarationTree(self)
	return tree.strings[tree.declarations[self.id].initializer]
end
---@return integer?
function Declaration:valueIndex()
	local value = declarationTree(self).declarations[self.id].value
	if value == 0 then return nil end
	return value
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
---@return integer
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
---@return boolean
function Scope:isLoop()
	return bit.band(scopeTree(self).scopes[self.id].flags, SCOPE_FLAG.LOOP) ~= 0
end
---@return integer
function Scope:index() return self.id end

--- The tree-level iterators are made once, so a loop allocates nothing for itself.
---@type function[]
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
function Tree:eachOfKind(kind) return kindSteps[kind], self, 0 end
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
