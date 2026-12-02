--[[
Name resolution, evolving types and narrowing.

A variable's type is the union of every value assigned to it up to an offset, so it evolves; an
explicit ` ---@type` fixes it instead, and a condition narrows what holds inside its branch.
]]

-- An analysis is thousands of short loops, so LuaJIT's defaults are wrong for it twice over: a cache
-- of 1000 traces flushes and refills for the whole run, and a side trace is compiled after 10 takes.
jit.opt.start("maxtrace=40000", "maxmcode=65536", "hotexit=250")

local Parser = require("lye-parser")
local doc = require("lye-doc")
local plugin = require("lye-plugin")
local types = require("lye-doc.type")
local KIND = types.KIND
local FLAG = types.FLAG
local diagnostic = require("lye-analyzer.diagnostic")
local infer = require("lye-analyzer.infer")
local shadow = require("lye-analyzer.shadow")
-- Dependency recording is off unless a switch asked for it: the off path is one local test,
-- not a call that bumps a version field on every name a pass writes.
local deps = shadow.enabled
local names = require("lye-analyzer.names")
local narrow = require("lye-analyzer.narrow")
local raising = require("lye-analyzer.raising")
local annotations = require("lye-analyzer.annotations")
local checks = require("lye-analyzer.checks")
local typing = require("lye-analyzer.typing")
local items = require("lye-analyzer.items")
local reuse = require("lye-analyzer.reuse")
local memo = require("lye-analyzer.memo")
local dead = require("lye-analyzer.dead")
local rapidhash = require("rapidhash")
local ast = require("lye-parser.ast")
local callName, writtenNameOf = names.callName, names.writtenNameOf
-- The AST kinds and flags. `KIND` and `FLAG` above are the type system's; the parse tree's are
-- their own closed enums, so a node's kind is compared as `AST_KIND.call` rather than as a word.
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG

--- The key and value of a table walk, typed from the table. The shipped `pairs` names the table
--- with a parameter of its own and leaves the key and value unbound, so a loop written over it
--- reads both as unknown. This one takes the table by its key and value, which is the same walk
--- with the types the table actually has.
---@generic K, V
---@param held table<K, V>
---@return fun(held: table<K, V>): K, V
local function pairs(held) return next, held, nil end

--- The values a synthetic declaration's surface is read from. `make` adds the tree the values
--- come from, so it is absent on the literals callers pass.
---@class lye.analyzer.SyntheticSpec
---@field tree lye.Tree?
---@field name string
---@field qualifier string
---@field start integer
---@field stop integer
---@field depth integer
---@field isFunction boolean?
---@field initializer string?
---@field valueIdx integer?
---@field anchorIdx integer?
---@field position integer?
---@field valuePosition integer?
---@field isConst boolean?
---@field isOptional boolean?
---@field isImplicit boolean?
---@field inlineType string?
---@field inlineTypeStart integer?
---@field inlineTypeStop integer?

--- A declaration the parse does not hold: a statement this file reads as a function's declaration
--- — an assignment, a table field or a `return function` — or a global the program assigns without
--- declaring. The annotation readers ask a declaration the same questions whether the parser made
--- it or this file did, so a synthetic answers the `lye.Declaration` surface over the values it was
--- built from. `id` is negative so it never collides with a tree row.
---@class lye.analyzer.SyntheticDeclaration
---@field id integer
---@field spec lye.analyzer.SyntheticSpec the values the surface is read from
local SyntheticDeclaration = {}
SyntheticDeclaration.__index = SyntheticDeclaration

---@param id integer
---@param spec lye.analyzer.SyntheticSpec
local function syntheticDeclaration(id, spec)
	return setmetatable({ id = id, spec = spec }, SyntheticDeclaration)
end

---@return integer
function SyntheticDeclaration:index() return self.id end
---@return string?
function SyntheticDeclaration:name() return self.spec.name end
---@return integer
function SyntheticDeclaration:nameId()
	local name = self.spec.name
	local tree = self.spec.tree
	return tree ~= nil and name ~= nil and tree:stringId(name) or 0
end
---@return string?
function SyntheticDeclaration:qualifier() return self.spec.qualifier end
---@return integer
function SyntheticDeclaration:start() return self.spec.start end
---@return integer
function SyntheticDeclaration:stop() return self.spec.stop end
---@return integer
function SyntheticDeclaration:depth() return self.spec.depth or 0 end
---@return boolean
function SyntheticDeclaration:isFunction() return self.spec.isFunction == true end
---@return string?
function SyntheticDeclaration:initializer() return self.spec.initializer end
---@return integer?
function SyntheticDeclaration:valueIndex() return self.spec.valueIdx end
---@return lye.Node?
function SyntheticDeclaration:value()
	local index = self.spec.valueIdx
	if not index then return nil end
	local tree = self.spec.tree
	if not tree then return nil end
	return tree:node(index)
end
---@return integer?
function SyntheticDeclaration:anchorIndex() return self.spec.anchorIdx end
---@return integer?
function SyntheticDeclaration:position() return self.spec.position end
---@return integer?
function SyntheticDeclaration:valuePosition() return self.spec.valuePosition end
---@return boolean
function SyntheticDeclaration:isConst() return self.spec.isConst == true end
---@return boolean
function SyntheticDeclaration:isOptional() return self.spec.isOptional == true end
---@return boolean
function SyntheticDeclaration:isImplicit() return self.spec.isImplicit == true end
---@return string?
function SyntheticDeclaration:inlineType() return self.spec.inlineType end
---@return integer?
function SyntheticDeclaration:inlineTypeStart() return self.spec.inlineTypeStart end
---@return integer?
function SyntheticDeclaration:inlineTypeStop() return self.spec.inlineTypeStop end

--- The declaration objects one analysis writes, and the tree its real rows come from. A synthetic
--- id is negative, so `at` tells the two apart without a second table.
---@class lye.analyzer.SyntheticDeclarations
---@field tree lye.Tree
---@field byId table<integer, lye.analyzer.SyntheticDeclaration>
---@field count integer
local SyntheticDeclarations = {}
SyntheticDeclarations.__index = SyntheticDeclarations

---@param tree lye.Tree
local function syntheticDeclarations(tree)
	return setmetatable({ tree = tree, byId = {}, count = 0 }, SyntheticDeclarations)
end

---@param spec lye.analyzer.SyntheticSpec
---@return lye.analyzer.SyntheticDeclaration
function SyntheticDeclarations:make(spec)
	self.count += 1
	local id = -self.count
	spec.tree = self.tree
	local declaration = syntheticDeclaration(id, spec)
	self.byId[id] = declaration
	return declaration
end

---@param id integer
---@return lye.Declaration|lye.analyzer.SyntheticDeclaration
function SyntheticDeclarations:at(id)
	if id > 0 then return self.tree:declarationAt(id) end
	return self.byId[id]
end

--- The parameters a function node declares, in order, as declaration ids.
---@param tree lye.Tree
---@param functionIdx integer
local function functionParameters(tree, functionIdx)
	local count = tree:parameterCount(functionIdx)
	if count <= 0 then return nil end
	local list = {}
	for index = 1, count do list[index] = tree:parameterIdAt(functionIdx, index) end
	return list
end

--- The ids of one node kind, materialized once and reused, so a check that walks a kind does not
--- build its list again for every pass.
---@param tree lye.Tree
---@param dirty table<integer, integer[]>? the nodes an incremental analysis has to look at
---@param empty integer[]
---@return fun(kind: integer): integer[]
local function kindLister(tree, dirty, empty)
	local all = {}
	return function(kind)
		if dirty then return dirty[kind] or empty end
		local list = all[kind]
		if not list then
			list = {}
			local count = tree:kindCount(kind)
			for index = 1, count do list[index] = tree:kindAt(kind, index) end
			all[kind] = list
		end
		return list
	end
end

--- Record the text of one assignment under a plain name it writes, for the digest of that name's
--- writes. A statement with several targets calls this once per target.
---@param moduleWrites table<string, string[]>
---@param source string
---@param written string?
---@param from integer
---@param to integer
local function addModuleWrite(moduleWrites, source, written, from, to)
	if written and not written:find("[%.:]") then
		local parts = moduleWrites[written]
		if parts then
			parts[#parts + 1] = source:sub(from, to)
		else
			moduleWrites[written] = { source:sub(from, to) }
		end
	end
end

local annotationValues, annotationSpan, documentationOf, trailsCode, sameLine, collectAssignments, factHolds, withGenerics, signatureOf, paramTypeOf, callLabel =
annotations.annotationValues, annotations.annotationSpan, annotations.documentationOf, annotations.trailsCode, annotations.sameLine, annotations.collectAssignments, annotations.factHolds, annotations.withGenerics, annotations.signatureOf, annotations.paramTypeOf, annotations.callLabel

--- Read a written type through the memo. `memo.parse` answers `any` to a caller in another
--- module, since its result crosses a module boundary; the cast says what it really gives.
---@param text string?
---@param resolve fun(text: string): lye.Type?
local function parseType(text, resolve)
	local held = memo.parse(text, resolve)
	---@cast held lye.Type?
	return held
end

--- A copy of a callable's alternative result lists, so a reused item hands this analysis its own
--- objects rather than the previous result's.
---@param alternatives lye.analyzer.ValueList[]?
local function copyAlternatives(alternatives)
	if not alternatives then return nil end
	local out = {}
	for index, values in ipairs(alternatives) do
		---@type lye.analyzer.ValueList
		local list = {}
		for position, value in ipairs(values) do
			list[position] = reuse.copyType(value)
		end
		list.spread = values.spread
		out[index] = list
	end
	return out
end

local analyzer = {}

-- The exported functions, named before they are defined: one of them reads another that is
-- written below it, and a local name is what keeps that read typed. The types are written here
-- because a name read before the statement that gives it a function is otherwise unknown.
---@type fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, offset: integer): lye.Type
local typeAt
---@type fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, declared: lye.Type?, offset: integer): lye.Type
local flowBase
---@type fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, offset: integer): lye.Type
local capturedBase
---@type fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, declared: lye.Type?, inferred: lye.Type?, offset: integer, widenStart: boolean?): lye.Type
local legacyBase
---@type fun(self: lye.analyzer.Result, name: string, offset: integer): lye.analyzer.Variable?
local lookupAt

--- The plugins lye ships, for a caller that did not name the ones a document is read with: a
--- library, a tool, or a test reads the same language an editor does unless it says otherwise.
--- Loaded once — the loader protects and names each hook — and an empty list means no plugins.
---@type lye.plugin.Spec[]?
local shippedPlugins

local function defaultPlugins()
	if not shippedPlugins then
		shippedPlugins = plugin.load(nil, nil, function() return nil end, function() end)
	end
	return assert(shippedPlugins)
end

--- A write to a name: where it was written, the type it assigned, and the value it took.
---@class lye.analyzer.Assignment
---@field at integer
---@field stop integer? the statement's stop, so a read inside its own right-hand side is before it
---@field type lye.Type
---@field valueIdx integer?
---@field valuePosition integer?
---@field op string? the compound operator (`+=`) this assignment also computes, when it is one
---@field targetIdx integer? the target a compound assignment reads and writes back

---@class lye.analyzer.Variable
---@field id integer its index in the arena, the key every per-name table uses
---@field declaration lye.Declaration
---@field name string
---@field qualifier lye.parser.Qualifier
---@field start integer
---@field stop integer
---@field scope lye.analyzer.Scope
---@field declared lye.Type? the type an annotation fixed, if any
---@field declaredOwnClass boolean? the type is a class declared above the local that defines it
---@field inferred lye.Type? what the call sites hand an unannotated parameter, unioned
---@field isContextual boolean? the type came from a written callable the function is assigned to
---@field receiver lye.analyzer.Variable? the table an implicit method `self` is a value of
---@field evolvedType lye.Type? the shape an empty table took from a parameter it was passed to
---@field initializer lye.Type
---@field visibleFrom integer? where the name comes into scope, when that is not its declaration start
---@field pending boolean? the type is still being worked out
---@field assignments lye.analyzer.Assignment[]
---@field references integer[]
---@field declaredExplicit boolean? the type was written, not inferred
---@field isPrelude boolean? the variable comes from the definitions
---@field flowBlocks table<integer, lye.analyzer.FlowBlock>? the state of each block, by scope id
---@field flowEvents { count: integer, byScope: table<integer, lye.analyzer.FlowBlock> }? the epoch-independent steps of each block
---@field flowWrites { count: integer, byScope: table<integer, integer[]> }? the write indexes of each scope
---@field flowMarks { count: integer, marks: table<integer, boolean> }? the scopes whose flow holds this name
---@field literalSet { epoch: integer, count: integer, kept: boolean }? whether the name's writes keep a finite set of string literals
---@field typePrefix { epoch: integer, baseId: integer, types: lye.Type[] }? the running type of a global's writes
---@field capturedWrite integer|false? the first byte of the nested function that writes the name
---@field capturedWriteCount integer? the write count `capturedWrite` was read at
---@field declarationFunction lye.analyzer.FunctionSpan|false? the function literal the name is declared in, when it has one
---@field factLists table<integer, lye.analyzer.Narrowing[]|false>? the conditions each scope holds for the name, by scope id
---@field factListsVersion integer? the facts version those lists were read at
---@field factHas table<integer, boolean>? whether each scope holds a condition for the name, by scope id
---@field factHasVersion integer? the facts version those answers were read at
---@field correlations lye.analyzer.Correlation[]? the destructured results this name takes a position of
---@field loopOwner integer|false? the `for` whose control name this is

--- The declarations of a name, and the scope that first declared it, remembered per scope.
---@class lye.analyzer.NameSlot
---@field declared lye.analyzer.Variable[]|false
---@field owner lye.analyzer.Scope?

---@class lye.analyzer.Scope
---@field id integer its index in the arena, the key every per-scope table uses
---@field start integer
---@field stop integer
---@field parent lye.analyzer.Scope?
---@field depth integer
---@field variables table<string, lye.analyzer.Variable[]> the declarations of each name
---@field children lye.analyzer.Scope[]
---@field facts table<string, lye.analyzer.Narrowing[]> conditions that hold over this scope
---@field branch string? "then"|"elseif"|"else" when this scope is a clause of an `if`
---@field conditionIdx integer? the expression guarding this block, for a `while`, `repeat` or `if` body
---@field isLoop boolean? the scope a `for` opens around its control names
---@field platformTruth boolean? what a platform comparison said about this block's condition, when it decided it
---@field names table<string, lye.analyzer.NameSlot>? which scope each name was found in, remembered
---@field lastLookupName string?
---@field lastLookupOffset integer?
---@field lastLookupResult lye.analyzer.Variable?
---@field hasLastLookup boolean?
---@field flowIsFunction boolean? whether this block is a function literal's body (see flowStartsFunction)

--- What a condition says about its subject, read from the expression node guarding a block.
---@class lye.analyzer.Condition
---@field name string
---@field field string?
---@field kind string "truthy"|"nil"|"notnil"|"type"|"nottype"|"field"|"notfield"|"any"
---@field wantTruthy boolean
---@field typeName string? for a `type(x) == "T"` test
---@field type lye.Type? the parsed type, for a predicate that names a class or an alias
---@field alternatives lye.analyzer.Condition[]? for `any`, the conditions any one of which holds
---@field fromCallee boolean? the condition came from a callable a field or method call holds
---@field guard boolean? the condition is a declared `---@return x is T` promise, narrowed by intersection
---@field write integer? the field write that makes the fact hold past the `if` it guards

--- A condition that narrows a name, or a field of one, over a span of source.
---@class lye.analyzer.Narrowing
---@field name string
---@field field string?
---@field kind string "truthy"|"nil"|"notnil"|"type"|"nottype"|"field"|"notfield"|"any"
---@field wantTruthy boolean
---@field typeName string? for a `type(x) == "T"` test
---@field type lye.Type? the parsed type, for a predicate that names a class or an alias
---@field alternatives lye.analyzer.Condition[]? for `any`, the conditions any one of which holds
---@field guard boolean? the condition is a declared `---@return x is T` promise, narrowed by intersection
---@field start integer
---@field stop integer
---@field disturbance integer? when a write or call first invalidates this fact
---@field disturbanceStop integer? the end of that write or call
---@field disturbanceScope lye.analyzer.Scope? the scope holding that write or call
---@field holdStop integer? where the fact ends when that write cannot reach the read
---@field order integer? the order the fact was gathered in, for facts that start together
---@field openWrite integer? the first write after this fact started, which a closure may see
---@field write integer? the field write the fact relies on, checked against the value it stores
---@field resolvedVariable lye.analyzer.Variable? the name resolves to this variable at its start
---@field resolved boolean? whether that lookup has been made

--- One answer a call can give, position by position: a `return` statement's values, or one
--- same-shaped overload's. `spread` marks the position a `...` or `T ...` opens, from which every
--- later position is the last entry.
---@class lye.analyzer.ValueList
---@field [integer] lye.Type
---@field spread integer?

--- A name that takes one position of a call's several results: `local at, to = f()` ties both
--- names to one answer, so a condition on one says what the other is.
---@class lye.analyzer.Correlation
---@field at integer the offset the names took their positions at
---@field callIdx integer the call whose several results they are
---@field position integer which result this name takes
---@field byPosition table<integer, lye.analyzer.Variable> every name of the destructuring, by position

--- A function literal's span, for telling a write in a nested body from one in the body a read is
--- written in. Bodies nest, so each span names the one that holds it.
---@class lye.analyzer.FunctionSpan
---@field start integer
---@field stop integer
---@field id integer the node the span was made from
---@field parent lye.analyzer.FunctionSpan?

--- The running type of the writes that reach a field, built once per scope and bisected on the
--- read instead of being recombined on every query.
---@class lye.analyzer.FieldPrefix
---@field epoch integer
---@field entries lye.analyzer.FieldWrite[] the writes whose scope covers the read
---@field types (lye.Type?)[] the combined type after each of them
---@field built integer how many of `types` are filled in

--- The running type of the writes one shape's field took, built once per scope and bisected on the
--- read. The writes are the records the arena keeps: a shape outlives the analysis that wrote it,
--- so they name their analysis and scope by id.
---@class lye.analyzer.ShapePrefix
---@field epoch integer
---@field entries lye.doc.FieldWrite[] the writes whose scope covers the read
---@field types (lye.Type?)[] the combined type after each of them
---@field built integer how many of `types` are filled in
---@field count integer the write count this prefix was built from

--- A converted source range: the one field of the protocol range the analyzer's own diagnostics
--- carry. The offsets are the analyzer's; the line and character are what the editor layer wrote.
---@class lye.analyzer.Range
---@field start { line: integer, character: integer }

---@class lye.analyzer.Diagnostic
---@field message string
---@field start integer
---@field stop integer
---@field severity integer
---@field code string? the stable name a directive or a workspace policy can name
---@field range lye.analyzer.Range? the LSP range, once that layer has converted the offsets

--- What the annotations above a declaration say about it. The generic names a declaration
--- introduces are recorded by name, with whether each stands for a sequence and what it is
--- limited to, so a call site can check an argument against the limit.
--- A `---@return v is -nil` line: the call narrows a parameter rather than returning a type.
--- `v is T` narrows `v` where the call's value is truthy, and `v is -T` narrows it to what is
--- *not* a T wherever the call came back at all — which is what `assert` does, since the other
--- path raises.
---@class lye.analyzer.Predicate
---@field param string the parameter the call says something about
---@field type string the type, as written
---@field negated boolean whether the annotation carries the `-` marker
---@field parsed lye.Type? the type, read once and kept, since every call shares it

---@class lye.analyzer.Signature
---@field params lye.doc.Annotation[]
---@field returns lye.doc.Annotation?
---@field values string[]? every value the signature names, `---@return A, B` being two
---@field inferred lye.Type? what the body gives back where a call reads one value
---@field bodyReturn lye.Type? the answer an unwritten return was promoted to, and the object to
--- revise when a later round gives a different one
---@field inferredValues lye.Type[]? every value the body gives back, when nothing was written
---@field generics table<string, boolean>
---@field constraints table<string, string>
---@field predicates lye.analyzer.Predicate[]
---@field overloads string[] the shapes a call may take besides the parameters, as written
---@field declaration lye.Declaration? the declaration it was read from, in this document
---@field doc string? the prose written above the declaration, as markdown
---@field deprecated boolean? the declaration carries `---@deprecated`
---@field nodiscard boolean? a call whose result is dropped should be reported
---@field async boolean? the callable may yield

---@class lye.analyzer.Prelude: lye.doc.Namespace
---@field classes table<string, lye.doc.Class>
---@field aliases table<string, lye.doc.Alias>
---@field built table<string, lye.Type>?
---@field signatures table<string, lye.analyzer.Signature>
---@field fields table<lye.Type, lye.analyzer.Signature> the annotations a field's type was built from
---@field returns table<string, lye.Type>
---@field globalNames table<string, boolean> the globals the definitions declare, `arg` among them
---@field globals table<string, string> the class each global's table describes, by global name
---@field globalTypes table<string, lye.Type> the type a definition gives a global with `---@type`
---@field returnsSpread table<string, boolean> names whose definition returns `T ...`
---@field evolved table<string, table<string, lye.Type>>? methods an analysis grew onto a class

--- What a caller may tell an analysis beyond its arguments. Every field is optional.
---@class lye.analyzer.Options
---@field uri string? the document's URI, used by structural item IDs and cache keys
---@field root string? the package root, for plugins that read files beside it
---@field previous lye.analyzer.Result? the last result for this text's predecessor
---@field from integer? 1-based byte where the edit starts
---@field incremental boolean? false runs the cold path, whatever `previous` and `from` hold
---@field counters table<string, number>? filled in place with phase timings, in seconds
---@field reuse boolean? carry clean item results over from `previous`
---@field rebase boolean? allow items after the edit to be rebased
---@field declarationsVersion integer? the caller's declaration generation, for the reuse fast path
---@field modulesVersion integer? the caller's module-cache generation, for the reuse fast path
---@field methods table<string, table<string, lye.Type>>? methods declared in other files, by class
---@field target lye.Target? the platform `jit.os` and `ffi.os` are compared against; the host when absent
---@field onTyped fun(result: lye.analyzer.Result): boolean? called once every type is settled and `result.module` is final, before the checks run

---@class lye.analyzer.ClassField: lye.analyzer.Signature
---@field isFunction boolean
---@field isMethod boolean? the definition declared it with `:`, so its parameters leave the receiver out
---@field params lye.doc.Annotation[]
---@field returns lye.doc.Annotation?
---@field generics table<string, boolean>
---@field constraints table<string, string>
---@field predicates lye.analyzer.Predicate[]
---@field overloads string[]
---@field values string[]?
---@field doc string?
---@field deprecated boolean?
---@field nodiscard boolean?
---@field async boolean?

--- A write to a named field: where it was written, the value it assigned, and the scope that holds it.
---@class lye.analyzer.FieldWrite
---@field at integer
---@field stop integer?
---@field valueIdx integer?
---@field valuePosition integer?
---@field scope lye.analyzer.Scope

--- What a plugin offers an analysis: annotation files it contributes, problems it already found,
--- and an attach hook that answers about constructs only it understands.
---@class lye.analyzer.Contribution
---@field annotations lye.doc.File[]?
---@field diagnostics lye.analyzer.Diagnostic[]?
---@field attach fun(resolve: fun(text: string): lye.Type?): lye.plugin.TypeProviders?

--- The typing context while a document is being read: the shared context plus the flags the
--- rounds set while they work.
---@class lye.analyzer.WorkingTypingContext: lye.analyzer.TypingContext
---@field pending boolean? a name still holds a placeholder
---@field callsChanged boolean? a call was bound after its result had been read
---@field counters table<string, number>? the phase timings, when the caller asked for them
---@field varargScanned boolean? the `...` types of every body were collected
---@field boundCalls integer[]? the calls later rounds bind generics through, in document order
---@field functionOrder integer[]? the bodies in the order their values are read
---@field functionOrderCount integer? the callable count the order was built from

---@class lye.analyzer.Keys
---@field code string the code digest this analysis read
---@field annotations string? the annotation digest it read
---@field plugins string? the plugins digest it read
---@field declarationsVersion integer? the caller's declaration generation
---@field modulesVersion integer? the caller's module-cache generation
---@field target string? the digest of the platform this analysis compared against

---@class lye.analyzer.Result
---@field parser lye.Tree the parse this analysis read
---@field doc lye.doc.File the annotations the analysis read
---@field declaredMethodTypes table<integer, lye.Type> the callable each field body is read as, by body node
---@field root lye.analyzer.Scope
---@field scopes lye.analyzer.Scope[] sorted by start offset for lexical lookup
---@field lastScope lye.analyzer.Scope?
---@field lastScopeOffset integer?
---@field scopeCache table<integer, lye.analyzer.Scope>? the scope each offset was already found in
---@field variables lye.analyzer.Variable[]
---@field byStart table<integer, lye.analyzer.Variable>
---@field diagnostics lye.analyzer.Diagnostic[]
---@field validationDiagnostics lye.analyzer.Diagnostic[]? the annotation-validation findings, kept to reuse when a body edit leaves them in place
---@field unreachable { from: integer, stop: integer }[]? ranges a contradiction proved dead
---@field learnedAway { held: lye.Type, field: string, had: lye.Type? }[]? fields this analysis added to a type another file declares, in write order, with what they were
---@field deadScopes table<integer, { from: integer, stop: integer }[]>? the dead ranges of each scope, by scope id
---@field inactive lye.platform.Inactive[]? branches a platform comparison proved cannot run
---@field platformState lye.platform.State? the target this analysis read comparisons against
---@field flowEpoch integer? bumped whenever a type a flow cache was built from may have changed
---@field fieldPrefixes table<string, table<integer, lye.analyzer.FieldPrefix>>? running field types, by `base.field` then scope id
---@field shapePrefixes table<lye.Type, table<string, table<integer, lye.analyzer.ShapePrefix>>>? running field types of built shapes, by shape then field then scope id
---@field shapeWriteBuilding table<lye.Type, table<string, boolean>>? the shape writes being typed, so a read inside one does not recurse
---@field flowBlocks table<lye.analyzer.Variable, table<integer, lye.analyzer.FlowBlock>>? the state of each block, by variable row then scope id
---@field functionAtCache table<integer, lye.analyzer.FunctionSpan|false>? the function literal holding each offset
---@field flowTypeCall fun(callIdx: integer): boolean
---@field flowBodies table<integer, integer>? the last statement of each block, keyed by the offset it stops at
---@field flowLasts table<integer, integer|false>? the last statement of each scope, cached by scope id
---@field raising lye.analyzer.Raising? the bodies that cannot come back, worked out once
---@field neverAsking table<integer, boolean>? the calls whose callee is being read right now
---@field factScopes table<string, lye.analyzer.Scope[]>? scopes whose facts mention each name
---@field factsVersion integer? bumped when conditions are added after the scopes were built
---@field resolve fun(text: string): lye.Type? the annotation resolver a condition is read through
---@field functionSpans lye.analyzer.FunctionSpan[]? the function literals of the document, outermost first
---@field signatures table<string, lye.analyzer.Signature>
---@field signatureOfDeclaration table<integer, lye.analyzer.Signature> the same records, by declaration
---@field returns table<string, lye.Type>
---@field callTypes table<integer, lye.Type> what each call was bound to, by node index
---@field growCalls integer[]? the calls that hand an empty table to a generic list, found once and read by every settle round
---@field typingStarted boolean? the first typing round has run, so a read of an argument's type is settled enough to grow a table from
---@field shapeWrites { baseIdx: integer, field: string?, keyIdx: integer?, valueIdx: integer?, valuePosition: integer, start: integer, stop: integer, targetIdx: integer?, anchorIdx: integer? }[]? the field and computed-key writes, read once per round
---@field fieldWrites table<string, lye.analyzer.FieldWrite[]> writes to a named field, by `base.field`
---@field callAlternatives table<integer, { epoch: integer, lists: lye.analyzer.ValueList[]? }>? the alternative answers of a call, by node index
---@field alternativeBuilding table<integer, boolean>? the calls whose alternatives are being worked out, so a read inside one ends
---@field inferCtx lye.infer.Context? the inference context, for a field read that needs a write's value typed
---@field fieldWriteBuilding table<string, boolean>? the field writes being typed, so a read inside one does not recurse
---@field isDefinition boolean the document declares a library rather than an implementation
---@field module lye.Type? what `require` of this file means, when it returns a table
---@field isModuleSettled boolean? no mutable placeholder is reachable from `module`
---@field providers lye.plugin.TypeProviders[]? what the plugins of this document answer
---@field items lye.analyzer.ItemTree the item manifest, built for every analysis
---@field keys lye.analyzer.Keys the code digest this analysis read, kept for the next one
---@field reused table<string, boolean> item IDs whose cached results were reused
---@field declarationNames table<string, boolean> names resolved through `elsewhere`
---@field foreignNames table<string, boolean> every name asked of `elsewhere`, true when it named a type
---@field requiredModules table<string, boolean> names passed to the `modules` callback
---@field counters table<string, number>? the phase timings, when the caller asked for them
---@field methodsComplete boolean? the analysis was handed the workspace's method index
---@field analysisId integer names this analysis in records the arena keeps
---@field scopeById table<integer, lye.analyzer.Scope> the scope each id names

--- A number that names one analysis in the records the arena keeps. Those records must not hold
--- the analysis itself: the arena lives as long as the process, so a reference there would retain
--- every analysis, its parse tree and its types.
local nextAnalysisId = 1

local ARITHMETIC = {
	["+"] = true, ["-"] = true, ["*"] = true, ["/"] = true, ["%"] = true, ["^"] = true,
	["&"] = true, ["|"] = true, ["~"] = true, ["<<"] = true, [">>"] = true, ["~>>"] = true,
}

--- The word a kind is written as. An index signature keeps its key family as a word — `string`,
--- `integer`, `boolean` — because the display reads it back, so a kind is turned back into one.
---@type table<integer, string>
local KIND_NAME = {}
for name, kind in pairs(KIND) do KIND_NAME[kind] = name end

---@param result lye.Tree
---@return lye.analyzer.Scope root
---@return table<integer, lye.analyzer.Scope> byRecord the parser scope id of each record
---@return lye.analyzer.Scope[] scopes
local function buildScopes(result)
	local root = { id = 1, start = 1, stop = math.huge, depth = 0, variables = {}, children = {}, facts = {} }
	---@type table<integer, lye.analyzer.Scope>
	local byRecord = {}

	-- Children are appended in start order, so the innermost scope holding an offset is
	-- found by bisection rather than a walk of every sibling.
	---@param scope lye.analyzer.Scope
	---@param from integer
	---@param stop integer
	local function innermost(scope, from, stop)
		local children = scope.children
		local low, high = 1, #children
		while low <= high do
			local mid = math.floor((low + high) / 2)
			if children[mid].start <= from then low = mid + 1 else high = mid - 1 end
		end
		local candidate = children[high]
		if candidate and stop <= candidate.stop then return innermost(candidate, from, stop) end
		return scope
	end

	-- The parser emits scopes in the order they open, which is source order, so the list a reader
	-- needs is the parse's own, one id per record.
	local scopes = {}
	for id = 1, result:scopeCount() do
		local record = result:scopeAt(id)
		local from, stop = record:start(), record:stop()
		local parent = innermost(root, from, stop)
		local scope = {
			id = id + 1, start = from, stop = stop, parent = parent, depth = parent.depth + 1,
			variables = {}, children = {}, facts = {},
			-- What kind of block this is, for the flow solver: a clause of an `if`, a body a
			-- condition guards, or the scope a `for` opens around its control names.
			branch = record:branch(), conditionIdx = record:conditionIndex(), isLoop = record:isLoop(),
		}
		parent.children[#parent.children + 1] = scope
		byRecord[id] = scope
		scopes[#scopes + 1] = scope
	end
	return root, byRecord, scopes
end

--- The scopes are fixed for an analysis, so the scope holding an offset is the same every time
--- it is asked: a read's answer is remembered by offset rather than bisected again. The flow
--- solver asks about the same reads once per epoch, which is why one remembered answer per offset
--- is worth the table.
---@param self lye.analyzer.Result
---@param offset integer
local function scopeAt(self, offset)
	local cache = self.scopeCache
	if cache then
		local known = cache[offset]
		if known then return known end
	else
		cache = {}
		self.scopeCache = cache
	end
	local scopes = self.scopes
	local low, high = 1, #scopes
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if scopes[mid].start <= offset then low = mid + 1 else high = mid - 1 end
	end
	local scope = scopes[high]
	while scope and offset > scope.stop do scope = scope.parent end
	scope = scope or self.root
	cache[offset] = scope
	return scope --[[@as lye.analyzer.Scope]]
end

--- The table a method is written for and the method's own name, from `A.B:c` or `A.B.c`. The
--- captures of `string.match` come back as `any`, so reading them through a function that says
--- what they are keeps a caller's comparison typed.
---@param text string
---@return string? className
---@return string? methodName
local function methodNameOf(text)
	return text:match("^([%w_%.]+)%s*[%.:]([%w_]+)$")
end

--- An empty list of scopes, typed as one from the start: an empty literal written under a
--- `---@type` is given the element type of whatever is pushed into it later, which reads the
--- pushed value before the typing rounds have settled it.
---@return lye.analyzer.Scope[]
local function scopeList()
	return {}
end

--- The empty list every read that meets no fact shares. Readers only iterate it, so one table
--- answers all of them and the read allocates nothing; a fresh list per read was one of the
--- field lookup's few allocations.
---@type lye.analyzer.Scope[]
local EMPTY_SCOPES = scopeList()

--- Resolve a name where it is read: an inner declaration of the same name only takes over
--- from its own offset on, which is what makes shadowing resolve rather than collide.
---@param scope lye.analyzer.Scope
---@param name string
---@param offset integer
local function lookupIn(scope, name, offset)
	-- Which scope first declares the name does not depend on the offset, so that walk outwards is
	-- done once per name and remembered. Whether each declaration is *visible* does depend on the
	-- offset — a name read above its own `local` is the outer one — so the scan runs every time,
	-- and a scope holding the name whose declarations are not in scope yet keeps walking outwards.
	local names = scope.names or {}
	scope.names = names
	local held = names[name]
	---@type lye.analyzer.Variable[]|false
	local declared
	---@type lye.analyzer.Scope?
	local owner
	if held then
		declared, owner = held.declared, held.owner
	else
		owner = scope
		while owner do
			declared = owner.variables[name]
			if declared then break end
			owner = owner.parent
		end
		declared = declared or false
		names[name] = { declared = declared, owner = owner }
	end
	while owner do
		if declared then
			for index = #declared, 1, -1 do
				local candidate = declared[index]
				-- A local is visible after its initializer, but its own name stays a declaration target.
				if offset >= (candidate.visibleFrom or candidate.start)
				or (offset >= candidate.start and offset <= candidate.stop) then
					---@cast candidate lye.analyzer.Variable
					return candidate
				end
			end
		end
		owner = owner.parent
		declared = owner and owner.variables[name] or false
	end
	return nil
end

--- The type an annotation says this declaration is, when it is one that says a type at all.
--- `---@as T` is the same thing said the other way round. It lives at module level because a
--- closure inside `declaredTypeFor` made that function a parent, and every one of its returns
--- then aborted the trace inlining it at `UCLO`.
---@param annotation lye.doc.Annotation
---@param declaration lye.Declaration|lye.analyzer.SyntheticDeclaration
---@param resolve fun(text: string): lye.Type?
local function typedBy(annotation, declaration, resolve)
	if annotation.tag ~= "type" and annotation.tag ~= "as" then return nil end
	-- A function type is one type however many values it returns: the commas in
	-- `fun(): A, B` are not the commas that give each name of `local a, b` its own type.
	local whole = parseType(annotation.type, resolve)
	if whole and whole:kind() == KIND.fn then return whole end
	-- `---@type A, B` names one type per name of the statement, in order.
	local written = types.splitValues(annotation.type or "")
	if #written > 1 then
		local at = declaration:position() or 1
		if written[at] then return parseType(written[at], resolve) end
	end
	return whole
end

--- The `@type` that describes a declaration, or nil when it has none.
---
--- An annotation describes a declaration when it is the comment immediately before the
--- statement that declares it, or the one written after it on the same line. That is a question
--- about tokens — the parser records which token opens the declaration — so no gap is ever
--- measured or copied.
---@param parsed lye.Tree
---@param file lye.doc.File
---@param declaration lye.Declaration|lye.analyzer.SyntheticDeclaration
---@param resolve fun(text: string): lye.Type?
---@return lye.Type?
---@return boolean? ownClass the type is a class declared above the local that defines it
local function declaredTypeFor(parsed, file, declaration, resolve)
	-- A definition file writes the type where the name is — `local held: number = 1` — and that is
	-- the type the declaration has. An annotation above it is the older, louder spelling of the
	-- same thing, and it wins where both are written.
	---@type string?
	local inline = declaration:inlineType()
	if inline and inline ~= "" then
		local held = parseType(inline, resolve)
		if held then return held end
	end
	local start, stop = declaration:start(), declaration:stop()
	local valueIdx = declaration:valueIndex()
	local valueStop = valueIdx and parsed:stop(valueIdx)

	-- Annotations are in source order, so the candidate is the last one before the declaration.
	local annotations = file.annotations
	local low, high = 1, #annotations
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if annotations[mid].start < start then low = mid + 1 else high = mid - 1 end
	end
	-- A trailing annotation belongs to the declaration it was written after, so it is never read as
	-- the type of the next one. An inline one is a cast, and the inline reader owns it.
	---@type lye.doc.Annotation?
	local trailing
	for index = high + 1, #annotations do
		local annotation = annotations[index]
		if annotation.start > stop and not (valueStop and annotation.start <= valueStop)
		and sameLine(parsed, stop, annotation.start) then
			trailing = annotation
		else
			break
		end
	end
	-- The trailing annotation is written at the declaration it describes, so it is the answer
	-- whether or not there is a block above; everything below looks upwards.
	if trailing then
		local written = typedBy(trailing, declaration, resolve)
		if written then return written end
	end

	local spanStart = annotationSpan(parsed, declaration:anchorIndex())
	if not spanStart then return nil end

	-- Searching back skips the trailing annotations of earlier lines, which describe those lines,
	-- and a directive: `---@diagnostic disable-next-line` may sit between the type it silences
	-- and the declaration the type is for, and it is not the type. An annotation lye does not
	-- know — a formatter's `---@format disable-next`, an editor's `---@see` — says nothing about
	-- the declaration either, so it does not hide the `---@type` written above it.
	---@type lye.doc.Annotation?
	local previous
	for index = high, 1, -1 do
		local annotation = annotations[index]
		if annotation.start < spanStart then break end
		if not trailsCode(parsed, annotation) then
			if annotation.tag ~= "diagnostic" and annotation.tag ~= "unknown" then
				previous = annotation
				break
			end
		end
	end
	if not previous then return nil end
	-- A `---@type` or `---@as` written in the same block as a class is the declaration's type:
	-- the class describes the table or the function's result, not the function itself.
	if previous.tag == "type" or previous.tag == "as" then
		return typedBy(previous, declaration, resolve)
	end
	-- A class declared above a declaration is that declaration's type, looked for rather than taken
	-- from the last line because its `---@field` lines follow it. What it describes is a value the
	-- declaration builds: a table written in place, or a constructor's result. A function is the
	-- other answer, below, and says what it returns.
	local initializer = declaration:initializer()
	local buildsClass = initializer == "table" or initializer == "call"
	or (valueIdx ~= nil and parsed:kind(valueIdx) == AST_KIND.table)
	-- Above a function the class is what it returns, which is how `---@class osdate` over
	-- `function os.date` is written.
	if declaration:isFunction() then
		for index = high, 1, -1 do
			local annotation = annotations[index]
			if annotation.start < spanStart then break end
			if annotation.tag == "class" then
				local name = annotation.name or (annotation.text or ""):match("^([%w_%.]+)")
				return nil, name and resolve(name) or nil
			end
		end
	end
	if buildsClass then
		for index = high, 1, -1 do
			local annotation = annotations[index]
			if annotation.start < spanStart then break end
			if annotation.tag == "class" then
				local name = annotation.name or (annotation.text or ""):match("^([%w_%.]+)")
				-- The table and the class share their last segment: `---@class lde.Package`
				-- over `local Package = {}`. A class written for another name is still a type
				-- the workspace knows, but it is not this table's type.
				local held = name and resolve(name) or nil
				-- A class written above the local that defines its value declares what that local
				-- is; it is not a promise the initializer has to meet at this line. The fields a
				-- program adds below are part of the class, and the checks that compare the value
				-- use this to tell a definition from a contract.
				if held then return held, true end
				return nil
			end
		end
	end
	-- `---@as T` says what `---@type T` does: what follows is a T, whoever built it. It is the
	-- spelling a reader reaches for when the value comes from where the analyzer cannot follow.
	return typedBy(previous, declaration, resolve)
end

--- A fact belongs to the variable its condition resolved to, so an inner `local` of the same
--- name never inherits an outer narrowing. A name that does not resolve is left alone, which is
--- the safer half of the two.
---@param self lye.analyzer.Result
---@param fact lye.analyzer.Narrowing
---@param variable lye.analyzer.Variable
local function factReaches(self, fact, variable)
	-- Where a fact's name resolves does not depend on the read: the fact keeps its own start and
	-- the scope tree is fixed, so the lookup is made once per fact rather than once per read.
	if not fact.resolved then
		fact.resolvedVariable = lookupIn(scopeAt(self, fact.start), fact.name, fact.start)
		fact.resolved = true
	end
	return fact.resolvedVariable ~= nil and fact.resolvedVariable == variable
end

--- Keep the union members a field comparison could describe. A table with an index signature
--- does not declare its keys, so a field the comparison cannot find is no proof that the value
--- cannot hold it: saying so turned a `table<string, unknown>` parameter into `never`.
---@param base lye.Type
---@param field string
---@param wanted lye.Type
---@param want boolean
---@return lye.Type?
local function narrowDiscriminant(base, field, wanted, want)
	local narrowed = types.narrowDiscriminant(base, field, wanted, want)
	-- The bare `table` spells a map whose every field reads `any`: keeping it alive through a
	-- discriminant comparison would turn those reads into `any` uses, so a miss there keeps the
	-- usual answer, which is no narrowing at all.
	if narrowed == nil and base ~= types.LOOSE_TABLE and base:indexed() ~= nil then return base end
	return narrowed
end

--- What a condition says about a type, or nil when it cannot be said of this one.
---@param base lye.Type
---@param fact lye.analyzer.Condition
---@param onField boolean? read as the field's own value rather than as the object
local function applyFact(base, fact, onField)
	if fact.kind == "type" or fact.kind == "nottype" then
		local want = fact.kind == "type"
		-- `type(t.k) == "string"` is a test on the field's value, so it says which member is in
		-- hand, not that the object is a string: `t` stays one of the shapes whose `k` is one.
		if fact.field and fact.type and not onField then
			return narrowDiscriminant(base, fact.field, fact.type, want)
		end
		if fact.type then
			if not want then return types.excludeType(base, fact.type) end
			-- A declared guard is intersected with the value's own type; a `type(x) == "T"` test
			-- selects which of the value's possible kinds it is.
			if fact.guard then return types.narrowGuardType(base, fact.type) end
			return types.narrowToType(base, fact.type)
		end
		if want then return types.narrowTo(base, fact.typeName or "") end
		return types.exclude(base, fact.typeName or "")
	elseif fact.kind == "cast" then
		-- A cast is what the writer says the value is, so it *replaces* what was known: narrowing an
		-- `unknown` to a class would leave the unknown, which is the one case `---@cast` exists for.
		return fact.type
	elseif fact.kind == "field" or fact.kind == "notfield" then
		local want = fact.kind == "field"
		-- Read *as* the field the comparison is about the value itself, keeping the union members that
		-- value can be; read as the object it is about which member is in hand.
		if onField then
			return want and types.narrowToType(base, fact.type) or types.excludeType(base, fact.type)
		end
		local wanted = fact.type
		if not wanted then return nil end
		return narrowDiscriminant(base, fact.field or "", wanted, want)
	elseif fact.kind == "any" then
		-- `not (a and b)` leaves a value that satisfies either negation, so a member survives when
		-- any alternative keeps it; a member none keeps is gone.
		local kept
		for _, alternative in ipairs(fact.alternatives or {}) do
			local narrowed = applyFact(base, alternative, onField)
			-- A field test says nothing certain about the object unless the object is a union the
			-- field tells apart; on any other shape the alternative adds no constraint rather
			-- than ruling the value out.
			if not narrowed and alternative.field ~= nil and not onField then narrowed = base end
			if narrowed then
				if kept == nil then
					kept = narrowed
				elseif kept ~= narrowed then
					kept = types.union({ kept, narrowed })
				end
			end
		end
		return kept
	elseif fact.kind == "nil" or fact.kind == "notnil" then
		return types.narrowNil(base, fact.kind == "nil")
	elseif fact.field and not onField then
		-- A condition on `a.x` narrows that field of `a`; read *as* the field's own value, which is
		-- what a field read is asking for, the fact applies to the value instead. A truthiness test
		-- on a field says nothing that can rule the object itself out: a member whose field could
		-- be either survives both branches, so an empty narrowing is not a contradiction here.
		return types.narrowField(base, fact.field, fact.wantTruthy) or base
	end
	return types.narrowTruthiness(base, fact.wantTruthy)
end

--- The type of a field read at an offset: what the field holds, narrowed by any condition on it
--- that still holds where it is read. A condition stops holding where something could have changed
--- what it was about, which is where its span ends — see where the spans are cut.
--- Whether `outer` is the scope `inner` is written in, or an outer one: a write there has already
--- happened however the branches below it ran.
---@param outer lye.analyzer.Scope
---@param inner lye.analyzer.Scope
---@return boolean
local function scopeCovers(outer, inner)
	local at = inner
	while at do
		if at == outer then return true end
		at = at.parent
	end
	return false
end

--- The function literals of the document, outermost first, each naming the one that holds it:
--- a write in a nested body is not the enclosing body's to apply.
---@param self lye.analyzer.Result
local function functionSpans(self)
	---@type lye.analyzer.FunctionSpan[]?
	local cached = self.functionSpans
	if cached then return cached end
	---@type lye.analyzer.FunctionSpan[]
	local spans = {}
	local tree = self.parser
	for at = 1, tree:kindCount(AST_KIND["function"]) do
		local id = tree:kindAt(AST_KIND["function"], at)
		spans[#spans + 1] = { start = tree:start(id), stop = tree:stop(id), id = id }
	end
	table.sort(spans, function(left, right) return left.start < right.start end)
	local open = {}
	for index = 1, #spans do
		local span = spans[index]
		while #open > 0 and open[#open].stop < span.start do open[#open] = nil end
		span.parent = open[#open]
		open[#open + 1] = span
	end
	self.functionSpans = spans
	return spans
end

--- The innermost function literal holding an offset, or nil at the top level.
---@param self lye.analyzer.Result
---@param offset integer
local function functionAt(self, offset)
	local cache = self.functionAtCache
	if cache then
		local known = cache[offset]
		if known ~= nil then
			if known == false then return nil end
			return known --[[@as lye.analyzer.FunctionSpan]]
		end
	else
		cache = {}
		self.functionAtCache = cache
	end
	local spans = self.functionSpans or functionSpans(self)
	local low, high = 1, #spans
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if spans[mid].start <= offset then low = mid + 1 else high = mid - 1 end
	end
	local span = spans[high]
	while span and span.stop < offset do span = span.parent end
	cache[offset] = span or false
	return span
end

--- The function literal a variable is declared in, when it has one. The declaration does not
--- move while a document is analysed, and every read of the name used to look this up again.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
local function declarationFunctionOf(self, variable)
	---@type lye.analyzer.FunctionSpan|false?
	local known
	known = variable.declarationFunction
	if known == nil then
		known = functionAt(self, math.max(variable.declaration:start(), 1)) or false
		variable.declarationFunction = known
	end
	return known or nil
end

--- Something a flow cache was built from may have changed: a write's type, an initializer. The
--- caches compare the epoch and rebuild rather than trusting a running type that moved.
---@param self lye.analyzer.Result
local function bumpFlowEpoch(self)
	self.flowEpoch = (self.flowEpoch or 0) + 1
end

--- The last write at or before an offset, leaving out the write a read is written in: an
--- assignment evaluates its value before it stores it. Writes are in source order, so the answer
--- is a bisection rather than a walk of every one.
---@param self lye.analyzer.Result
---@param assignments { at: integer, stop: integer?, type: lye.Type, valueIdx: integer? }[]
---@param offset integer
local function writeBefore(self, assignments, offset)
	local low, high = 1, #assignments
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if assignments[mid].at <= offset then low = mid + 1 else high = mid - 1 end
	end
	local index = high
	while index >= 1 do
		local assignment = assignments[index]
		local valueIdx = assignment.valueIdx
		local valueStart = valueIdx and self.parser:start(valueIdx)
		local valueStop = valueIdx and self.parser:stop(valueIdx)
		-- The whole statement evaluates before any target is stored: a read in another right-hand
		-- side of `l, r = r, l` sees the values from before the swap.
		if assignment.stop ~= nil and offset <= assignment.stop then
			index -= 1
		elseif valueStart and valueStop and offset >= valueStart and offset <= valueStop then
			index -= 1
		else
			break
		end
	end
	return index
end

--- What the writes to a field leave at an offset, over the writes whose scope holds the read.
--- The running type is built once per scope and bisected on the read; a write that has not
--- settled is left out, and a write the read is written inside is evaluated before it happens.
---@param self lye.analyzer.Result
---@param key string
---@param writes lye.analyzer.FieldWrite[]
---@param offset integer
local function fieldWriteType(self, key, writes, offset)
	local readScope = scopeAt(self, offset)
	local caches = self.fieldPrefixes
	if not caches then
		caches = {}
		self.fieldPrefixes = caches
	end
	local byScope = caches[key]
	if not byScope then
		byScope = {}
		caches[key] = byScope
	end
	local epoch = self.flowEpoch or 0
	local cache = byScope[readScope.id]
	if not cache or cache.epoch ~= epoch then
		cache = { epoch = epoch, entries = {}, types = {}, built = 0 }
		byScope[readScope.id] = cache
	end
	local entries = cache.entries
	if #entries == 0 then
		for _, entry in ipairs(writes) do
			if type(entry) == "table" and type(entry.at) == "number"
				and scopeCovers(entry.scope --[[@as lye.analyzer.Scope]], readScope) then
				entries[#entries + 1] = entry
			end
		end
	end
	local low, high = 1, #entries
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if entries[mid].at <= offset then low = mid + 1 else high = mid - 1 end
	end
	local index = high
	while index >= 1 do
		local entry = entries[index]
		local valueIdx = entry.valueIdx
		local valueStart = valueIdx and self.parser:start(valueIdx)
		local valueStop = valueIdx and self.parser:stop(valueIdx)
		if entry.stop ~= nil and offset <= entry.stop then
			index -= 1
		elseif valueStart and valueStop and offset >= valueStart and offset <= valueStop then
			index -= 1
		else
			break
		end
	end
	if index <= cache.built then return index >= 1 and cache.types[index] or nil end
	local inferCtx = self.inferCtx
	if not inferCtx then return nil end
	self.fieldWriteBuilding = self.fieldWriteBuilding or {}
	local wasBuilding = self.fieldWriteBuilding[key]
	self.fieldWriteBuilding[key] = true
	local running = cache.built > 0 and cache.types[cache.built] or nil
	for position = cache.built + 1, index do
		local value = infer.at(inferCtx, entries[position].valueIdx)
		if value and value:kind() ~= KIND["nil"] and not types.isMutable(value) then
			running = running and types.combine(running, value) or value
		end
		cache.types[position] = running
	end
	self.fieldWriteBuilding[key] = wasBuilding or nil
	cache.built = index
	return running
end

--- The writes to one field of one shape that can reach an offset, over the writes whose scope
--- holds the read. The shape is the identity every reference shares, so `a.n = 8` through an
--- alias, a parameter or a returned table answers a read of `t.n` as well. A write the read is
--- written inside is evaluated before it happens, so it is left out.
---@param self lye.analyzer.Result
---@param shape lye.Type
---@param field string
---@param offset integer
local function shapeWriteType(self, shape, field, offset)
	local writeMap = shape:fieldWrites()
	local writes
	if type(writeMap) == "table" then writes = writeMap[field] end
	if type(writes) ~= "table" or #writes == 0 then return nil end
	local readScope = scopeAt(self, offset)
	local caches = self.shapePrefixes
	if not caches then
		caches = {}
		self.shapePrefixes = caches
	end
	local byField = caches[shape]
	if not byField then
		byField = {}
		caches[shape] = byField
	end
	local byScope = byField[field]
	if not byScope then
		byScope = {}
		byField[field] = byScope
	end
	local epoch = self.flowEpoch or 0
	local cache = byScope[readScope.id]
	if not cache or cache.epoch ~= epoch or cache.count ~= #writes then
		cache = { epoch = epoch, entries = {}, types = {}, built = 0, count = #writes }
		byScope[readScope.id] = cache
	end
	local entries = cache.entries
	if #entries == 0 then
		local scopeById = self.scopeById
		for _, entry in ipairs(writes) do
			if type(entry) == "table" and type(entry.at) == "number"
				and entry.fileId == self.analysisId then
				local scopeId = entry.scopeId
				local writeScope = type(scopeId) == "number" and scopeById[scopeId] or nil
				if writeScope and scopeCovers(writeScope, readScope) then
					entries[#entries + 1] = entry
				end
			end
		end
	end
	local low, high = 1, #entries
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if entries[mid].at <= offset then low = mid + 1 else high = mid - 1 end
	end
	local index = high
	while index >= 1 do
		local entry = entries[index]
		local valueIdx = entry.valueIdx
		local valueStart = valueIdx and self.parser:start(valueIdx)
		local valueStop = valueIdx and self.parser:stop(valueIdx)
		-- The whole statement is evaluated before any of its targets is stored: a read in
		-- another right-hand side of `l, r = r, l` still sees the old value.
		if entry.stop ~= nil and offset <= entry.stop then
			index -= 1
		elseif valueStart and valueStop and offset >= valueStart and offset <= valueStop then
			index -= 1
		else
			break
		end
	end
	if index <= cache.built then return index >= 1 and cache.types[index] or nil end
	local inferCtx = self.inferCtx
	if not inferCtx then return nil end
	self.shapeWriteBuilding = self.shapeWriteBuilding or {}
	local byShape = self.shapeWriteBuilding[shape]
	if not byShape then
		byShape = {}
		self.shapeWriteBuilding[shape] = byShape
	end
	local wasBuilding = byShape[field]
	byShape[field] = true
	local running = cache.built > 0 and cache.types[cache.built] or nil
	for position = cache.built + 1, index do
		local entry = entries[position]
		-- A `---@type` written over the assignment is what it stores; the literal behind it is
		-- not the field's type.
		if entry.type ~= nil then
			-- The annotation is the promise about what the write stores; the literal behind it is
			-- not the field's type. Widening it here made `M.field = v ---@type T|false` read
			-- `T|boolean` once another write to the same field had been seen, so a field whose
			-- element writes widen `false` looked widened to a reader too.
			local held = entry.type
			if not types.isMutable(held) and held:kind() ~= KIND.unknown then
				running = running and types.combine(running, held) or held
			end
		elseif entry.valueIdx then
			local value = infer.valuesAt(inferCtx, entry.valueIdx, entry.valuePosition or 1)
			if value then
				local kind = value:kind()
				if kind ~= KIND["nil"] and kind ~= KIND.void
				and not types.isMutable(value) and kind ~= KIND.unknown then
					value = types.widenLiteral(value)
					running = running and types.combine(running, value) or value
				end
			end
		end
		cache.types[position] = running
	end
	byShape[field] = wasBuilding or nil
	cache.built = index
	return running
end

---@param self lye.analyzer.Result
---@param base lye.Type
---@param field string
---@param offset integer
local function shapeFieldAt(self, base, field, offset)
	if base:kind() == KIND.union then
		-- Only members with a dominating write change the answer; the rest keep the field they
		-- declare. A member that does not carry the field adds nothing, exactly as a union read
		-- of a declared shape does — returning nil for it made `t:kind() == KIND.union or ...`
		-- read `t:members()` as optional.
		local parts, hasWrites = {}, false
		for index = 1, base:memberCount() do
			local member = base:memberAt(index)
			local found = shapeWriteType(self, member, field, offset)
			if found ~= nil then
				hasWrites = true
			else
				found = types.fieldOf(member, field)
				if found == nil and member:kind() == KIND.object then
					local indexed = member:indexed()
					if indexed and indexed.key == "string" then found = indexed.type end
				end
			end
			if found ~= nil then parts[#parts + 1] = found end
		end
		if not hasWrites then return nil end
		return #parts > 0 and types.union(parts) or nil
	end
	if base:kind() ~= KIND.object then return nil end
	return shapeWriteType(self, base, field, offset)
end

--- Whether a function span is the read's function or one written inside it.
---@param span lye.analyzer.FunctionSpan?
---@param ancestor lye.analyzer.FunctionSpan?
---@return boolean
local function functionWithin(span, ancestor)
	while span ~= nil do
		if span == ancestor then return true end
		span = span.parent
	end
	return false
end

--- Whether `member` holds `field` as one a later write added, and whether that write may not have
--- happened yet where `offset` reads it: a write in the read's own function or a closure it holds.
--- Module level rather than a closure of `optionalFieldAt`: a function made per read is one the
--- trace compiler cannot record through.
---@param self lye.analyzer.Result
---@param member lye.Type
---@param field string
---@param offset integer
---@return boolean added
---@return boolean mayBeMissing
local function addedFieldState(self, member, field, offset)
	if member:kind() ~= KIND.object then return false, false end
	local addedFields = member:addedFields()
	if type(addedFields) ~= "table" or not addedFields[field] then return false, false end
	local writeMap = member:fieldWrites()
	local entries
	if type(writeMap) == "table" then entries = writeMap[field] end
	if type(entries) == "table" then
		local readFunction = functionAt(self, offset)
		for _, entry in ipairs(entries) do
			-- Another file's offsets are not this document's spans. The table that file built
			-- is complete by the time it is required, so its fields are not optional here.
			if type(entry) == "table" and type(entry.at) == "number"
			and entry.fileId == self.analysisId
			and functionWithin(functionAt(self, entry.at), readFunction) then
				return true, true
			end
		end
	end
	return true, false
end

--- A field the constructor did not write is optional only where the read can see that the write
--- may not have happened yet: a write written in the read's own function or in a closure it holds.
--- A table a module built is complete when another file requires it, so its fields are not
--- optional there even though the write is in another function.
---@param self lye.analyzer.Result
---@param base lye.Type
---@param field string
---@param held lye.Type
---@param offset integer
local function optionalFieldAt(self, base, field, held, offset)
	if field == nil then return held end
	local added, missing = false, false
	if base:kind() == KIND.union then
		for index = 1, base:memberCount() do
			local isAdded, isMissing = addedFieldState(self, base:memberAt(index), field, offset)
			if isAdded then added = true end
			if isMissing then missing = true end
		end
	else
		added, missing = addedFieldState(self, base, field, offset)
	end
	if not added or missing then return held end
	return types.excludeType(held, types.NIL_TYPE) or held
end

--- Whether the write a guard fact remembers stores a value the guard's truth holds for, so the
--- condition really holds past the `if` it guards. The value is typed here, when a field read asks,
--- because conditions are gathered before the writes have types.
---@param self lye.analyzer.Result
---@param fact lye.analyzer.Narrowing
local function guardWriteProves(self, fact)
	local writeAt = fact.write
	if not writeAt then return true end
	local key = fact.name
	if fact.field then key = key .. "." .. fact.field end
	local writes = self.fieldWrites and self.fieldWrites[key]
	local entry
	if writes then
		for _, candidate in ipairs(writes) do
			if candidate.at == writeAt then entry = candidate break end
		end
	end
	if not entry or not entry.valueIdx or not self.inferCtx then return false end
	local value = infer.at(self.inferCtx, entry.valueIdx)
	-- A truthy guard needs a value that is neither nil nor false; a nil guard only needs one that
	-- is there. An `any` or a value still being worked out answers for neither and proves nothing.
	if value == nil then return false end
	if fact.kind == "truthy" then return types.truthiness(value) == true end
	return types.narrowNil(value, true) == nil
end

---@param self lye.analyzer.Result
---@param base lye.Type
---@param baseName string? the written name of the read's target: `a` for `a.b`, `a.b` for `a.b.c`
---@param field string
---@param offset integer
---@return lye.Type?
local function fieldTypeAt(self, base, baseName, field, offset)
	-- The base may be an inner field of the same name — `a.b.c` reads `c` from `a.b`. A fact is
	-- keyed by the root name with the whole path, which is the read the condition was written on.
	local rootName, path = baseName, field
	if baseName then
		local dot = baseName:find(".", 1, true)
		if dot then
			rootName = baseName:sub(1, dot - 1)
			path = baseName:sub(dot + 1) .. "." .. field
		end
	end
	---@cast rootName string
	---@cast path string
	local immediate = path == field and baseName or nil
	-- A plugin that knows the construct answers first: `ffi.C` is the functions the file's own
	-- blocks declared, and a workspace without the ffi plugin has no such answer. Its hook names
	-- the table the read starts from, which a nested read does not have as a name.
	if self.providers then
		for _, provided in ipairs(self.providers) do
			if provided.field then
				local found = provided.field(base, immediate, field, offset)
				---@cast found lye.Type?
				if found then return found end
			end
		end
	end
	-- A string reads the `string` table's fields, because Lua points the string metatable's `__index`
	-- at it. That is how the environment is arranged, so this layer owns the rule.
	local held
	if types.mayBe(base, KIND.string) then
		local library = lookupAt(self, "string", offset)
		local declared = library and typeAt(self, library, offset)
		held = declared and types.fieldOf(declared, field) or nil
	end
	held = held or types.indexResult(base, field)
	-- A table with a metatable may answer for a field this analysis has not seen written yet:
	-- `self.count = 0` in a constructor teaches the class its field after the first round, and
	-- a read typed before that is left a placeholder so refinement reads it again. The placeholder
	-- is made only if the read actually reaches the declared type: a shape or dominating write
	-- below answers first, and a fresh table per read is the analysis's largest allocation.
	local isPlaceholder = held ~= nil and held:kind() == KIND["nil"]
		and base:kind() == KIND.object and base:metatable() ~= nil
	if not baseName then
		if field then
			local combined = shapeFieldAt(self, base, field, offset)
			if combined then return combined end
		end
		if isPlaceholder then held = types.mutable() end
		return optionalFieldAt(self, base, field, held, offset)
	end
	if isPlaceholder then held = types.mutable() end

	-- The same name has to be the same thing here as it was in the condition: an inner `local`
	-- of the same name ends the fact rather than inheriting it.
	local hereAt = scopeAt(self, offset)
	local here = lookupIn(hereAt, rootName, offset)
	-- A list of the scopes that state a fact about this name. Most reads meet no fact, so the
	-- shared empty list answers them; a table is allocated only when there is something to put in
	-- it. The slot is always a table because a nil/table mix here is a persistent type instability
	-- that kept this loop from compiling.
	local hasFacts = false
	local probe = hereAt
	while probe do
		if probe.facts[rootName] then hasFacts = true break end
		probe = probe.parent
	end
	local guarding = EMPTY_SCOPES
	if hasFacts then
		guarding = {}
		local cursor = hereAt
		while cursor do
			if cursor.facts[rootName] then guarding[#guarding + 1] = cursor end
			cursor = cursor.parent
		end
	end

	local narrowed = held
	for index = #guarding, 1, -1 do
		for _, fact in ipairs(guarding[index].facts[rootName]) do
			local same = lookupIn(scopeAt(self, fact.start), rootName, fact.start) == here
			-- Only this path's facts: a condition on `a.x` says nothing about `a.y`, and a
			-- condition on `a.b.c` says nothing about `a.b`.
			if fact.field == path and same and factHolds(fact, offset, hereAt)
			and guardWriteProves(self, fact) then
				local next_ = applyFact(narrowed, fact, true)
				-- A condition that rules every member out is a contradiction, so the branch cannot
				-- run: what the field holds as declared is more honest than a made-up type.
				if not next_ then return held end
				narrowed = next_
			end
		end
	end
	-- A write to the field before this read is what the field holds here, whichever name it used:
	-- the shape is the identity every reference shares, so a write through an alias, a parameter
	-- or a returned table is the table's own write.
	if field then
		local combined = shapeFieldAt(self, base, field, offset)
		if combined then return combined end
	end
	-- A write to the field before this read is what the field holds here, when the write dominates
	-- the read: `a.x = 1; return a.x + 1` is a number even when `x` was declared optional, and a
	-- write inside a branch that may not have run leaves the declared type alone.
	if baseName and field and self.fieldWrites then
		local key = baseName .. "." .. field
		local writes = self.fieldWrites[key]
		if writes and not (self.fieldWriteBuilding and self.fieldWriteBuilding[key]) then
			local combined = fieldWriteType(self, key, writes, offset)
			if combined then return combined end
		end
	end
	return optionalFieldAt(self, base, field, narrowed, offset)
end

--- The alternative answers of a call, worked out once per flow epoch: reading one position of
--- `spanOf(...)` does not need the callee's body again.
---@param self lye.analyzer.Result
---@param callIdx integer
local function callAlternativesOf(self, callIdx)
	local epoch = self.flowEpoch or 0
	local cache = self.callAlternatives
	local held = cache and cache[callIdx]
	if held and held.epoch == epoch then return held.lists end
	local inferCtx = self.inferCtx
	if not inferCtx then return nil end
	local building = self.alternativeBuilding
	if not building then
		building = {}
		self.alternativeBuilding = building
	end
	if building[callIdx] then return nil end
	building[callIdx] = true
	local lists = callIdx and infer.callAlternatives(inferCtx, callIdx) or nil
	building[callIdx] = nil
	if not cache then
		cache = {}
		self.callAlternatives = cache
	end
	cache[callIdx] = { epoch = epoch, lists = lists }
	return lists
end

--- The value a list holds at a position: a list that stops short gives nil there, and an
--- open-ended one gives its last entry from the marker on.
---@param values lye.analyzer.ValueList
---@param position integer
local function valueAtPosition(values, position)
	return values[position]
	or (values.spread and position >= values.spread and values[values.spread])
	or types.NIL_TYPE
end

--- The type a destructured name reads from the answers its call can give, once the answers a
--- sibling's condition contradicts are dropped. `local at, to = spanOf(...)` ties both names to
--- one `return`, so `if at then` says `to` was the other value of that same return.
--- Nil when there is no correlation here, or when no answer was dropped: the position-wise base
--- is the answer then, exactly as it was before alternatives existed.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param offset integer
local function correlatedType(self, variable, offset)
	-- A type the writer declared is a promise about the name, not an answer to pick.
	if variable.declared then return nil end
	local list = variable.correlations
	if not list then return nil end
	local correlation
	for _, entry in ipairs(list) do
		if entry.at <= offset and (not correlation or entry.at > correlation.at) then
			correlation = entry
		end
	end
	if not correlation then return nil end
	-- A write after the destructuring replaces the name's value, so the call no longer says what
	-- it holds. A sibling that was written no longer speaks for its position either.
	local assignments = variable.assignments
	local last = writeBefore(self, assignments, offset)
	if last >= 1 and assignments[last].at > correlation.at then return nil end
	local readScope = scopeAt(self, offset)
	---@type { position: integer, fact: lye.analyzer.Narrowing }[]
	local facts = {}
	---@type lye.analyzer.FunctionSpan?
	local readBody
	for position, sibling in pairs(correlation.byPosition) do
		local siblingAssignments = sibling.assignments
		local siblingLast = writeBefore(self, siblingAssignments, offset)
		local written = siblingLast >= 1 and siblingAssignments[siblingLast].at > correlation.at
		if not written then
			local guard = readScope
			while guard do
				for _, fact in ipairs(guard.facts[sibling.name] or {}) do
					-- A field's condition says nothing about the value this position holds.
					if fact.field == nil and factHolds(fact, offset, readScope)
					and factReaches(self, fact, sibling) then
						local carries = true
						if fact.openWrite then
							if readBody == nil then readBody = functionAt(self, offset) end
							carries = functionAt(self, fact.start) == readBody
						end
						if carries then facts[#facts + 1] = { position = position, fact = fact } end
					end
				end
				guard = guard.parent
			end
		end
	end
	if #facts == 0 then return nil end
	local alternatives = callAlternativesOf(self, correlation.callIdx)
	if not alternatives then return nil end
	---@type lye.Type[]
	local kept = {}
	local dropped = false
	for _, values in ipairs(alternatives) do
		local holds = true
		for _, entry in ipairs(facts) do
			local value = valueAtPosition(values, entry.position)
			-- A position the analysis has not settled says nothing for or against the fact: the
			-- answer may be the one the condition holds for, so it stays.
			if not (types.isSettledUnknown(value) or types.isMutable(value))
			and not applyFact(value, entry.fact) then
				holds = false
				break
			end
		end
		if holds then
			kept[#kept + 1] = valueAtPosition(values, correlation.position)
		else
			dropped = true
		end
	end
	if not dropped then return nil end
	-- Every answer contradicts a condition that holds here, so this path cannot run.
	if #kept == 0 then
		dead.mark(self, offset, readScope)
		return types.NEVER
	end
	return types.union(kept)
end

--- A flow state is a type and whether an assignment already put it there. It is passed as two
--- values rather than a table: a block records one after every step, and a table there was the
--- analysis's largest per-analysis allocation.
--- Constants for a step's kind, in the lexicographic order of the kind names the support sort
--- used when they were strings: `"block" < "if" < "loop" < "write"`.
local EVENT_BLOCK, EVENT_IF, EVENT_LOOP, EVENT_WRITE = 1, 2, 3, 4

--- One block of the flow, evaluated once per epoch: the writes directly in it and the joins at
--- the end of the constructs inside it. A read bisects this list instead of walking the writes.
--- The steps and the states after them are parallel arrays; `eventClauses` holds the clause list
--- of an `if` step and is nil for the other kinds, and `eventBody` the scope of a loop or block.
---@class lye.analyzer.FlowBlock
---@field epoch integer
---@field declaredId integer the annotation row the block was evaluated for, 0 when none
---@field entryType lye.Type
---@field entryWritten boolean?
---@field assignments integer the assignment count the block was built from
---@field initializerId integer the initializer row the entry was built from
---@field inferredId integer the parameter-answer row the entry was built from, 0 when none
---@field evolvedId integer the evolved-shape row the entry was built from, 0 when none
---@field eventCount integer
---@field eventAt integer[]
---@field eventKind integer[]
---@field eventAssignment lye.analyzer.Assignment[] the write of a `write` step
---@field eventClauses (lye.analyzer.Scope[]?)[] the clauses of an `if` step, nil for other kinds
---@field eventBody (lye.analyzer.Scope?)[] the body of a loop or `do` step, nil for other kinds
---@field statesType lye.Type[] the type after each step
---@field statesWritten boolean[] whether an assignment reached the name by then
---@field endingType lye.Type the type after the last step
---@field endingWritten boolean?

--- The type a name starts from in its own declaration's scope. The second answer is whether an
--- assignment already widened it, which is false at a declaration.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param offset integer
local function flowStartState(self, variable, declared, offset)
	if declared ~= nil then
		return declared
	end
	local start
	if variable.receiver and variable.receiver ~= variable then
		start = typeAt(self, variable.receiver, offset)
	else
		start = variable.inferred or variable.evolvedType or variable.initializer or types.mutable()
		-- A declaration with neither annotation nor initializer holds nothing yet, so it starts at
		-- `nil` exactly as `local t = nil` does. A loop's own name is the exception: the loop
		-- assigns it before its body runs, and the iterator's answer is what it holds.
		if variable.declaration and not variable.declaration:valueIndex()
		and variable.qualifier ~= "loop" and types.isMutable(start) then
			start = types.NIL_TYPE
		end
	end
	return start
end

--- The last statement of each block, keyed by the offset its body stops at. Every construct stores
--- the list it parsed, and the block scope closes on the same byte, so this maps a scope to its
--- own statements rather than to the last statement nested somewhere inside it. The scope only
--- ever asks for that last statement, so the id is what is kept.
---@param self lye.analyzer.Result
local function flowBodies(self)
	if self.flowBodies then return self.flowBodies end
	local tree = self.parser
	local map = {}
	for at = 1, tree:nodeCount() do
		local kind = tree:kind(at)
		if kind == AST_KIND["if"] then
			local thenStop = tree:thenStop(at)
			if thenStop then
				local count = tree:thenBodyCount(at)
				if count > 0 then map[thenStop] = tree:thenBodyAt(at, count) end
			end
			local clauseCount = tree:elseIfCount(at)
			for clause = 1, clauseCount do
				local bodyStop = tree:elseIfBodyStop(at, clause)
				local count = tree:elseIfBodyCount(at, clause)
				if bodyStop and count > 0 then map[bodyStop] = tree:elseIfBodyAt(at, clause, count) end
			end
			local elseStop = tree:elseStop(at)
			if elseStop then
				local count = tree:elseBodyCount(at)
				if count > 0 then map[elseStop] = tree:elseBodyAt(at, count) end
			end
		elseif kind == AST_KIND["while"] or kind == AST_KIND["repeat"] or kind == AST_KIND.forLoop
		or kind == AST_KIND.doBlock or kind == AST_KIND["function"] then
			local bodyStop = tree:bodyStop(at)
			local count = tree:bodyCount(at)
			if bodyStop and count > 0 then map[bodyStop] = tree:bodyAt(at, count) end
		end
	end
	self.flowBodies = map
	return map
end

--- Whether a call cannot come back. A written `---@return never` says so, and so does a body
--- whose own statements say it; a call from another file is read from the type it was given.
---@param self lye.analyzer.Result
---@param node integer
local function flowNeverCall(self, node)
	local called = callName(self.parser, node) or self.parser:callee(node)
	if called then
		local signature = self.signatures and self.signatures[called]
		local written = signature and signature.returns and signature.returns.type
		if written ~= nil and (written:gsub("%s+", "")) == "never" then return true end
		if raising.nameRaises(self, called) then return true end
	end
	-- A function another file wrote has no body here to read: the type of the callee is the
	-- answer, and asking for it works while the body that holds the call is still being typed.
	local ctx = self.inferCtx
	if ctx ~= nil then
		local asking = self.neverAsking
		if asking == nil then
			asking = {}
			self.neverAsking = asking
		end
		if not asking[node] then
			asking[node] = true
			local calleeType = infer.calleeTypeOf(ctx, node)
			asking[node] = nil
			if calleeType ~= nil and types.isFn(calleeType) then
				local returned = calleeType:returns()
				if returned ~= nil and returned:kind() == KIND.never then return true end
			end
		end
	end
	local bound = self.callTypes and self.callTypes[node]
	return bound ~= nil and bound:kind() == KIND.never
end

--- The last statement of a body list, or nil when the list is absent or empty.
---@param tree lye.Tree
---@param id integer
local function flowBodyLast(tree, id)
	local count = tree:bodyCount(id)
	if count <= 0 then return nil end
	return tree:bodyAt(id, count)
end

--- The last statement of a block, when that statement itself never lets control past it.
--- A `do` block and an `if` whose every clause leaves are leaving too, which is what makes
--- `if not handle then error("...") end` narrow `handle` for the rest of the block.
---@param self lye.analyzer.Result
---@param node integer?
---@param keepBreak boolean? treat `break`/`goto` as staying: inside a loop their writes still
--- reach the code after the loop, so the join has to keep them
local function flowLeaves(self, node, keepBreak)
	if not node then return false end
	local tree = self.parser
	local kind = tree:kind(node)
	if kind == AST_KIND.breakStmt or kind == AST_KIND.gotoStmt then return not keepBreak end
	if kind == AST_KIND.returnStmt then return true end
	if kind == AST_KIND.call then return flowNeverCall(self, node) end
	if kind == AST_KIND.doBlock then
		return flowLeaves(self, flowBodyLast(tree, node), keepBreak)
	end
	if kind == AST_KIND["if"] then
		-- An absent `else` is a path past the `if`; an empty one has already left.
		if tree:elseBodyCount(node) < 0 then return false end
		local thenCount = tree:thenBodyCount(node)
		if not flowLeaves(self, thenCount > 0 and tree:thenBodyAt(node, thenCount) or nil, keepBreak) then
			return false
		end
		local clauseCount = tree:elseIfCount(node)
		for clause = 1, clauseCount do
			local count = tree:elseIfBodyCount(node, clause)
			local last = count > 0 and tree:elseIfBodyAt(node, clause, count) or nil
			if not flowLeaves(self, last, keepBreak) then return false end
		end
		local elseCount = tree:elseBodyCount(node)
		return flowLeaves(self, elseCount > 0 and tree:elseBodyAt(node, elseCount) or nil, keepBreak)
	end
	return false
end

--- Whether every path through a statement list returns (or cannot come back), which is what a
--- loop body needs: a body that always returns never reaches another iteration. `break` and `goto`
--- leave the loop rather than the function, so a write before one still happened.
---@param self lye.analyzer.Result
---@param node integer?
local function flowReturns(self, node)
	if not node then return false end
	local tree = self.parser
	local kind = tree:kind(node)
	if kind == AST_KIND.returnStmt then return true end
	if kind == AST_KIND.call then return flowNeverCall(self, node) end
	if kind == AST_KIND.doBlock then
		return flowReturns(self, flowBodyLast(tree, node))
	end
	if kind == AST_KIND["if"] then
		if tree:elseBodyCount(node) < 0 then return false end
		local thenCount = tree:thenBodyCount(node)
		if not flowReturns(self, thenCount > 0 and tree:thenBodyAt(node, thenCount) or nil) then
			return false
		end
		local clauseCount = tree:elseIfCount(node)
		for clause = 1, clauseCount do
			local count = tree:elseIfBodyCount(node, clause)
			local last = count > 0 and tree:elseIfBodyAt(node, clause, count) or nil
			if not flowReturns(self, last) then return false end
		end
		local elseCount = tree:elseBodyCount(node)
		return flowReturns(self, elseCount > 0 and tree:elseBodyAt(node, elseCount) or nil)
	end
	return false
end

---@param self lye.analyzer.Result
---@param scope lye.analyzer.Scope
local function flowScopeLast(self, scope)
	local cached = self.flowLasts
	if cached then
		local known = cached[scope.id]
		if known ~= nil then return known ~= false and known or nil end
	end
	local tree = self.parser
	---@type integer|false
	local node
	if scope == self.root then
		local count = tree:topLevelCount()
		node = count > 0 and tree:topLevelAt(count) or false
	else
		node = flowBodies(self)[scope.stop] or false
	end
	if not cached then
		cached = {}
		self.flowLasts = cached
	end
	cached[scope.id] = node
	return node ~= false and node or nil
end

---@param self lye.analyzer.Result
---@param scope lye.analyzer.Scope
---@param keepBreak boolean?
local function flowScopeLeaves(self, scope, keepBreak)
	return flowLeaves(self, flowScopeLast(self, scope), keepBreak)
end

--- Whether a scope runs inside a loop in the same function. A `break` there leaves the loop
--- rather than the function, so its writes are still part of what the loop left behind.
---@param self lye.analyzer.Result
---@param scope lye.analyzer.Scope
---@return boolean
local function flowInLoop(self, scope)
	local bodyFunction = functionAt(self, scope.start)
	local at = scope
	while at do
		if (at.conditionIdx and not at.branch) or (at.parent and at.parent.isLoop) then
			return true
		end
		at = at.parent
		if at and functionAt(self, at.start) ~= bodyFunction then return false end
	end
	return false
end

---@param self lye.analyzer.Result
---@param scope lye.analyzer.Scope
local function flowScopeReturns(self, scope)
	return flowReturns(self, flowScopeLast(self, scope))
end

--- The condition a `type()` test proves something about is only the global builtin; a writer's
--- own function named `type` proves nothing. The rule is the one narrowing already uses.
---@param self lye.analyzer.Result
local function flowTypeCall(self)
	if not self.flowTypeCall then self.flowTypeCall = narrow.typeCallTest(self.parser) end
	return self.flowTypeCall
end

--- The state a block starts in, narrowed by the condition that guards it. A branch knows its own
--- condition and that every earlier clause failed; those are the facts the scope already carries.
---@param self lye.analyzer.Result
---@param type lye.Type
---@param written boolean?
---@param scope lye.analyzer.Scope
---@param variable lye.analyzer.Variable
---@return lye.Type? type, nil when the condition cannot hold
---@return boolean? written
local function flowNarrowEntry(self, type, written, scope, variable)
	-- The list a scope holds for this name does not change while the document is typed, except
	-- when the late predicate facts are added; the version says when that happened. Asking the
	-- fact map by name for every block was a string hash on every call.
	local version = self.factsVersion or 0
	local lists = variable.factLists
	---@type lye.analyzer.Narrowing[]|false?
	local list
	---@type lye.analyzer.Narrowing[]|false?
	local cached
	if lists ~= nil and variable.factListsVersion == version then
		cached = lists[scope.id]
		if cached ~= nil then list = cached end
	else
		lists = {}
		variable.factLists = lists
		variable.factListsVersion = version
	end
	if list == nil then
		list = scope.facts[variable.name] or false
		lists[scope.id] = list
	end
	if not list then return type, written end
	local held = type
	local changed = false
	for _, fact in ipairs(list) do
		-- Only the conditions that hold from the first byte of the block. An `assert` or a cast
		-- written inside it starts later and narrows the reads after it, not the branch itself.
		if fact.field == nil and fact.start <= scope.start
		and factHolds(fact, scope.start, scope) and factReaches(self, fact, variable) then
			local next_ = applyFact(held, fact)
			if not next_ then return nil end
			if next_ ~= held then changed = true end
			held = next_
		end
	end
	if not changed then return type, written end
	return held, written
end

--- The resolver an analysis without one hands to `narrow.conditions`: a shared function, not a
--- closure built at every condition, and no FNEW for the trace that reads conditions.
local function resolveNothing() return nil end

--- The state after an `if` that no clause took: the negated condition of every clause, which is
--- what makes `if count == nil then count = 1 end` read `number` after the join.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param type lye.Type
---@param written boolean?
---@param clauses lye.analyzer.Scope[]
---@return lye.Type? type, nil when the conditions cannot all fail
---@return boolean? written
local function flowSkipState(self, variable, type, written, clauses)
	local held = type
	for _, clause in ipairs(clauses) do
		local conditionIdx = clause.conditionIdx
		if conditionIdx then
			local at = self.parser:start(conditionIdx) or clause.start
			local conditions = narrow.conditions(self.parser, conditionIdx, true,
				self.signatures or {}, self.resolve or resolveNothing, flowTypeCall(self))
			for _, condition in ipairs(conditions) do
				if condition.field == nil and condition.name == variable.name
				and lookupIn(scopeAt(self, at), condition.name, at) == variable then
					local next_ = applyFact(held, condition)
					if not next_ then return nil end
					held = next_
				end
			end
		end
	end
	if held == type then return type, written end
	return held, written
end

--- The join of every path that reaches a point. A name written on any path is widened to its base
--- type, as a reassignment always was; a condition that writes nothing keeps a literal. The paths
--- are two parallel arrays: a nil type is a path that contributes nothing.
---@param members (lye.Type?)[]
---@param written (boolean|nil)[]
---@param count integer
---@param widen boolean
---@return lye.Type? type
---@return boolean written
local function flowJoin(members, written, count, widen)
	local anyWritten = false
	for index = 1, count do
		if written[index] then
			anyWritten = true
			break
		end
	end
	-- A join with no write below it is a condition narrowing a value, not a reassignment: the
	-- literal it started as survives both paths. Only a name an assignment reached is widened.
	local held
	for index = 1, count do
		local member = members[index]
		if member ~= nil then
			if widen and anyWritten then member = types.widenLiteral(member) end
			held = held and types.combine(held, member) or member
		end
	end
	if held == nil then return nil, false end
	return held, anyWritten
end

--- Whether a name is written with a union of string literals. A comparison proved a finite set of
--- values for it, and widening a write or a join would lose what the branch proved. The answer
--- follows the epoch: an assignment's type settles while the typing rounds run.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
local function keepsLiteralSet(self, variable)
	local assignments = variable.assignments
	local cached = variable.literalSet
	local epoch = self.flowEpoch or 0
	if cached and cached.epoch == epoch and cached.count == #assignments then return cached.kept end
	local kept = false
	for _, assignment in ipairs(assignments) do
		if types.isLiteralUnion(assignment.type) then
			kept = true
			break
		end
	end
	variable.literalSet = { epoch = epoch, count = #assignments, kept = kept }
	return kept
end

--- Whether a child scope is a function literal's body rather than a block the outer function runs
--- through. A body's writes are its own: the enclosing function may never call it.
---@param self lye.analyzer.Result
---@param parent lye.analyzer.Scope
---@param child lye.analyzer.Scope
local function flowStartsFunction(self, parent, child)
	if child.flowIsFunction ~= nil then return child.flowIsFunction end
	local inner = functionAt(self, child.start)
	if not inner then
		child.flowIsFunction = false
		return false
	end
	-- The chunk starts at byte 1, which a function written first also does; its body is still the
	-- function's own.
	local isFunction = parent.parent == nil or functionAt(self, parent.start) ~= inner
	child.flowIsFunction = isFunction
	return isFunction
end

--- Mark one scope and its ancestors up to the function boundary as holding flow for a name.
--- File-level rather than a closure in `flowMarks`: that runs once per name per flow epoch, and
--- the closure's FNEW was aborting the trace of the loop that calls it.
---@param self lye.analyzer.Result
---@param marks table<integer, boolean> keyed by scope id
---@param scope lye.analyzer.Scope
---@param boundary lye.analyzer.FunctionSpan?
local function flowMarkScope(self, marks, scope, boundary)
	while scope do
		local parent = scope.parent
		if parent == nil then
			-- The chunk contains a top-level write whatever offset happens to start a function.
			if boundary == nil then marks[scope.id] = true end
			return
		end
		marks[scope.id] = true
		if functionAt(self, parent.start) ~= boundary then
			-- A write in a nested function is not the enclosing function's flow.
			if parent.parent == nil and boundary == nil then marks[parent.id] = true end
			return
		end
		scope = parent
	end
end

--- The blocks whose state this variable's reads have to build: every scope holding one of its
--- writes or one of its conditions, plus the ancestors that lead there. A construct with neither
--- changes nothing, so a read there is answered by the state before it.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@return table<lye.analyzer.Scope, boolean>
local function flowMarks(self, variable)
	local cached = variable.flowMarks
	-- Assignments are attached after some reads have already been typed, so a list built from an
	-- empty variable list must not outlive the writes it never saw.
	if cached and cached.count == #variable.assignments then return cached.marks end
	---@type table<integer, boolean> keyed by scope id
	local marks = {}
	variable.flowMarks = { count = #variable.assignments, marks = marks }
	for _, assignment in ipairs(variable.assignments) do
		flowMarkScope(self, marks, scopeAt(self, assignment.at), functionAt(self, assignment.at))
	end
	---@type table<string, lye.analyzer.Scope[]>
	local byName = self.factScopes or {}
	if not self.factScopes then
		for _, scope in ipairs(self.scopes) do
			for name, list in pairs(scope.facts) do
				if #list > 0 then
					local known = byName[name]
					if not known then
						known = {}
						byName[name] = known
					end
					known[#known + 1] = scope
				end
			end
		end
		self.factScopes = byName
	end
	for _, scope in ipairs(byName[variable.name] or {}) do
		flowMarkScope(self, marks, scope, functionAt(self, scope.start))
	end
	return marks
end

--- The last byte a write to a name knows: the whole statement, because every right-hand side of
--- `l, r = r, l` is evaluated before any target is stored, so a read in another right-hand side
--- still sees the old value. Without a statement span the value's own end is the answer.
---@param self lye.analyzer.Result
---@param assignment { at: integer, stop: integer?, valueIdx: integer? }
local function flowWriteAt(self, assignment)
	if assignment.stop ~= nil then return assignment.stop end
	local valueIdx = assignment.valueIdx
	if not valueIdx then return assignment.at end
	return self.parser:stop(valueIdx) or assignment.at
end

---@type fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, declared: lye.Type?, annotated: boolean, scope: lye.analyzer.Scope): lye.analyzer.FlowBlock
local flowBlock
---@type fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, declared: lye.Type?, annotated: boolean, scope: lye.analyzer.Scope, entryType: lye.Type, entryWritten: boolean?, epoch: integer): lye.analyzer.FlowBlock
local flowBlockWithEntry
---@type fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, declared: lye.Type?, annotated: boolean, scope: lye.analyzer.Scope, offset: integer): lye.Type, boolean?
local flowState

--- Whether a block cache still describes the name it was built for. An initializer is reassigned
--- while a typing round runs, without moving the epoch, and a block whose entry came from the old
--- answer would keep handing the stale type to every read below it.
---@param self lye.analyzer.Result
---@param cache lye.analyzer.FlowBlock?
---@param epoch integer
---@param declared lye.Type?
---@param variable lye.analyzer.Variable
local function flowValid(self, cache, epoch, declared, variable)
	-- Handles compare equal by their row, and `==` on two of them runs a metamethod that asks the
	-- FFI what each one is. What the cache needs is the row identity, so it keeps the ids: four
	-- number comparisons instead of four metamethod calls for every block a read asks for.
	return cache ~= nil and cache.epoch == epoch
		and cache.declaredId == (declared and declared.id or 0)
		and cache.assignments == #variable.assignments
		and cache.initializerId == variable.initializer.id
		and cache.inferredId == (variable.inferred and variable.inferred.id or 0)
		and cache.evolvedId == (variable.evolvedType and variable.evolvedType.id or 0)
end

-- The two columns `eventBefore` orders by, set for the length of one sort. The comparator is a
-- module function rather than a closure over them: a function made per block is one the trace
-- compiler cannot record, and every block a read builds made one.
---@type integer[]
local sortingAt = {}
---@type integer[]
local sortingKind = {}

---@param left integer
---@param right integer
local function eventBefore(left, right)
	if sortingAt[left] ~= sortingAt[right] then return sortingAt[left] < sortingAt[right] end
	return sortingKind[left] < sortingKind[right]
end

--- The steps of a block in source order: writes to this name directly in it, and the joins at the
--- end of the `if`, loop and `do` constructs directly in it. Nested functions are skipped.
--- The steps are parallel arrays on the block so a read bisects numbers rather than loading a
--- table per step; the sort permutes the arrays through a list of indexes with the same
--- comparator, which gives the order the event tables had.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param scope lye.analyzer.Scope
---@param epoch integer
---@param declaredId integer
---@param entryType lye.Type
---@param entryWritten boolean?
---@param assignmentsCount integer
---@param initializerId integer
---@param inferredId integer
---@param evolvedId integer
---@return lye.analyzer.FlowBlock
local function flowEvents(self, variable, scope, epoch, declaredId, entryType, entryWritten,
	assignmentsCount, initializerId, inferredId, evolvedId)
	local caches = variable.flowEvents
	if not caches then
		caches = { count = 0, byScope = {} }
		variable.flowEvents = caches
	end
	local count = #variable.assignments
	if caches.count ~= count then
		caches.count = count
		caches.byScope = {}
	end
	local held = caches.byScope[scope.id]
	if held then return held end
	local eventAt, eventKind, eventAssignment, eventClauses, eventBody = {}, {}, {}, {}, {}
	local eventCount = 0
	local writes = variable.flowWrites
	if not writes or writes.count ~= #variable.assignments then
		local byScope = {}
		for index, assignment in ipairs(variable.assignments) do
			local writeScope = scopeAt(self, assignment.at)
			local list = byScope[writeScope.id]
			if not list then
				list = {}
				byScope[writeScope.id] = list
			end
			list[#list + 1] = index
		end
		writes = { count = #variable.assignments, byScope = byScope }
		variable.flowWrites = writes
	end
	local direct = writes.byScope[scope.id]
	if direct then
		for _, index in ipairs(direct) do
			local assignment = variable.assignments[index]
			eventCount += 1
			eventAt[eventCount] = flowWriteAt(self, assignment)
			eventKind[eventCount] = EVENT_WRITE
			eventAssignment[eventCount] = assignment
		end
	end
	local marks = flowMarks(self, variable)
	local children = scope.children
	local index = 1
	while index <= #children do
		local child = children[index]
		if flowStartsFunction(self, scope, child) then
			index += 1
		elseif child.branch then
			-- The clauses of one `if` are siblings in the order then, elseif..., else.
			local clauses, groupStop = {}, child.stop
			local nextIndex, seen = index, 0
			while nextIndex <= #children do
				local candidate = children[nextIndex]
				local branch = candidate.branch
				if not branch or (branch == "then" and seen > 0) then break end
				if branch ~= "then" and branch ~= "elseif" and branch ~= "else" then break end
				seen += 1
				-- A clause the platform proved cannot run contributes no write to a later read,
				-- so it is not a path of this `if` at all.
				if candidate.platformTruth ~= false then clauses[#clauses + 1] = candidate end
				if candidate.stop > groupStop then groupStop = candidate.stop end
				nextIndex += 1
				if branch == "else" then break end
			end
			local relevant = false
			for _, clause in ipairs(clauses) do
				if marks[clause.id] then relevant = true end
			end
			if relevant then
				eventCount += 1
				eventAt[eventCount] = groupStop
				eventKind[eventCount] = EVENT_IF
				eventClauses[eventCount] = clauses
			end
			index = nextIndex
		elseif child.isLoop then
			-- A `for` opens a scope for its control names; the body is the child with no
			-- function of its own.
			local body
			for _, inner in ipairs(child.children) do
				if not flowStartsFunction(self, child, inner) then body = inner; break end
			end
			if body and marks[body.id] then
				eventCount += 1
				eventAt[eventCount] = body.stop
				eventKind[eventCount] = EVENT_LOOP
				eventBody[eventCount] = body
			end
			index += 1
		elseif child.conditionIdx then
			-- A loop the platform proved never runs contributes no write either: its body is not
			-- one of the paths that reach a later read.
			if marks[child.id] and child.platformTruth ~= false then
				eventCount += 1
				eventAt[eventCount] = child.stop
				eventKind[eventCount] = EVENT_LOOP
				eventBody[eventCount] = child
			end
			index += 1
		else
			if marks[child.id] then
				eventCount += 1
				eventAt[eventCount] = child.stop
				eventKind[eventCount] = EVENT_BLOCK
				eventBody[eventCount] = child
			end
			index += 1
		end
	end
	-- The indexes are sorted with the comparator the event tables used: it reads only the two
	-- sorted columns, so the permutation is the one table.sort produced for the tables.
	local order = {}
	for position = 1, eventCount do order[position] = position end
	sortingAt, sortingKind = eventAt, eventKind
	table.sort(order, eventBefore)
	local block = {
		epoch = epoch, declaredId = declaredId, entryType = entryType, entryWritten = entryWritten,
		assignments = assignmentsCount, initializerId = initializerId, inferredId = inferredId,
		evolvedId = evolvedId,
		-- The block's final state is the entry state until the steps are applied; a block with no
		-- events keeps it, and `flowBlockWithEntry` writes the state after the last step either way.
		endingType = entryType, endingWritten = entryWritten,
		eventCount = eventCount, eventAt = {}, eventKind = {}, eventAssignment = {},
		eventClauses = {}, eventBody = {}, statesType = {}, statesWritten = {},
	}
	for position = 1, eventCount do
		local from = order[position]
		block.eventAt[position] = eventAt[from]
		block.eventKind[position] = eventKind[from]
		block.eventAssignment[position] = eventAssignment[from]
		block.eventClauses[position] = eventClauses[from]
		block.eventBody[position] = eventBody[from]
	end
	caches.byScope[scope.id] = block
	return block
end

--- Apply one step to a state. An `if` joins the paths its clauses take and, when there is no
--- `else`, the path that skips them all; a loop joins its body with the path that runs it zero
--- times; a `do` block always runs.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param annotated boolean
---@param type lye.Type
---@param written boolean?
---@param block lye.analyzer.FlowBlock
---@param index integer the step in `block`
---@return lye.Type type
---@return boolean? written
local function flowApplyEvent(self, variable, declared, annotated, type, written, block, index)
	local widen = not annotated and not keepsLiteralSet(self, variable)
	local kind = block.eventKind[index]
	if kind == EVENT_WRITE then
		local assignment = block.eventAssignment[index]
		---@cast assignment { at: integer, type: lye.Type, valueIdx: integer? }
		local held = assignment.type
		-- A name written again is widened the way the running type always was; an annotation is
		-- the promise about the name, so the written literal is kept against it.
		if widen then held = types.widenLiteral(held) end
		return held, true
	end
	local epoch = self.flowEpoch or 0
	if kind == EVENT_IF then
		local clauses = block.eventClauses[index]
		---@cast clauses lye.analyzer.Scope[]
		-- The conditions that already hold before this `if` hold on every path through it, the
		-- skipped one included. `if not a then return end` narrows `a`, and a write in a later
		-- branch must be joined with that narrowed value rather than the declaration's `a?`.
		local baseType, baseWritten = type, written
		local firstClause = clauses[1]
		if firstClause then
			local scope = scopeAt(self, firstClause.start)
			while scope do
				for _, fact in ipairs(scope.facts[variable.name] or {}) do
					if fact.field == nil and fact.start < firstClause.start
					and factHolds(fact, firstClause.start, scope)
					and factReaches(self, fact, variable) then
						local next_ = applyFact(baseType, fact)
						if not next_ then return types.NEVER, written end
						baseType = next_
					end
				end
				scope = scope.parent
			end
		end
		local pathTypes, pathWritten, pathCount = {}, {}, 0
		local hasElse, isTaken = false, false
		for _, clause in ipairs(clauses) do
			if clause.branch == "else" then hasElse = true end
			-- A clause the platform proved true is the only path through the `if`: the branch
			-- that skips every clause cannot run.
			if clause.platformTruth == true then isTaken = true end
			local entryType, entryWritten = flowNarrowEntry(self, baseType, baseWritten, clause, variable)
			if entryType then
				local child = flowBlockWithEntry(self, variable, declared, annotated, clause,
					entryType, entryWritten, epoch)
				-- A clause that returns or never comes back contributes no state. A `break` inside
				-- a loop is kept: the write before it is part of what the loop left behind.
				if not flowScopeLeaves(self, clause, flowInLoop(self, clause)) then
					pathCount += 1
					pathTypes[pathCount] = child.endingType
					pathWritten[pathCount] = child.endingWritten
				end
			end
		end
		if not hasElse and not isTaken then
			local skipType, skipWritten = flowSkipState(self, variable, baseType, baseWritten, clauses)
			if skipType then
				pathCount += 1
				pathTypes[pathCount] = skipType
				pathWritten[pathCount] = skipWritten
			end
		end
		local joined, joinedWritten = flowJoin(pathTypes, pathWritten, pathCount, widen)
		if joined == nil then return types.NEVER, written end
		return joined, joinedWritten
	end
	if kind == EVENT_LOOP then
		local body = block.eventBody[index]
		---@cast body lye.analyzer.Scope
		local entryType, entryWritten = flowNarrowEntry(self, type, written, body, variable)
		if entryType then
			local child = flowBlockWithEntry(self, variable, declared, annotated, body,
				entryType, entryWritten, epoch)
			-- The body may run zero times, so the pre-loop state survives the loop. A body that
			-- always returns cannot reach another iteration or the code after the loop.
			if not flowScopeReturns(self, body) then
				local joined, joinedWritten = flowJoin({ type, child.endingType },
					{ written, child.endingWritten }, 2, widen)
				if joined == nil then return type, written end
				return joined, joinedWritten
			end
		end
		return type, written
	end
	local body = block.eventBody[index]
	---@cast body lye.analyzer.Scope
	local entryType, entryWritten = flowNarrowEntry(self, type, written, body, variable)
	if not entryType then
		entryType, entryWritten = type, written
	end
	local child = flowBlockWithEntry(self, variable, declared, annotated, body, entryType,
		entryWritten, epoch)
	if flowScopeLeaves(self, body, flowInLoop(self, body)) then return type, written end
	return child.endingType, child.endingWritten
end

--- Evaluate a block from a given entry state, storing every step so reads bisect rather than walk.
--- The entry is passed instead of looked up so a construct can evaluate its body without asking
--- the block for the state it is in the middle of computing.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param annotated boolean
---@param scope lye.analyzer.Scope
---@param entryType lye.Type
---@param entryWritten boolean?
---@param epoch integer
---@return lye.analyzer.FlowBlock
flowBlockWithEntry = function(self, variable, declared, annotated, scope, entryType, entryWritten, epoch)
	local byScope = variable.flowBlocks
	if not byScope then
		byScope = {}
		variable.flowBlocks = byScope
	end
	local held = byScope[scope.id]
	if flowValid(self, held, epoch, declared, variable) then return held end
	local cache = flowEvents(self, variable, scope, epoch, declared and declared.id or 0,
		entryType, entryWritten, #variable.assignments, variable.initializer.id,
		variable.inferred and variable.inferred.id or 0,
		variable.evolvedType and variable.evolvedType.id or 0)
	cache.epoch = epoch
	cache.declaredId = declared and declared.id or 0
	cache.entryType = entryType
	cache.entryWritten = entryWritten
	cache.assignments = #variable.assignments
	cache.initializerId = variable.initializer.id
	cache.inferredId = variable.inferred and variable.inferred.id or 0
	cache.evolvedId = variable.evolvedType and variable.evolvedType.id or 0
	byScope[scope.id] = cache
	local eventCount = cache.eventCount
	local eventKind, eventAssignment = cache.eventKind, cache.eventAssignment
	local statesType, statesWritten = cache.statesType, cache.statesWritten
	local stateType, stateWritten = entryType, entryWritten
	-- Most steps are writes, and `flowApplyEvent` can reach inner loops for `if`/loop/block steps;
	-- recording one of those while inlining it aborts the trace of this loop, which is the loop
	-- every read of a name goes through. Keeping the write step here (identical to the branch in
	-- `flowApplyEvent`) lets the common iteration record without entering the general function.
	for index = 1, eventCount do
		if eventKind[index] == EVENT_WRITE then
			local assignment = eventAssignment[index]
			---@cast assignment { at: integer, type: lye.Type, valueIdx: integer? }
			local heldType = assignment.type
			-- A name written again is widened the way the running type always was; an annotation
			-- is the promise about the name, so the written literal is kept against it.
			if not annotated and not keepsLiteralSet(self, variable) then heldType = types.widenLiteral(heldType) end
			stateType, stateWritten = heldType, true
		else
			stateType, stateWritten = flowApplyEvent(self, variable, declared, annotated,
				stateType, stateWritten, cache, index)
		end
		statesType[index] = stateType
		statesWritten[index] = stateWritten
	end
	cache.endingType, cache.endingWritten = stateType, stateWritten
	return cache
end

--- The byte at which the enclosing function created a closure, when a read inside the closure may
--- start from the enclosing flow. The body of a function is not the enclosing function's flow: it
--- runs when the value is called, which may be any time after the closure was made. The value the
--- enclosing function had at that byte is therefore the one the body reads only when nothing can
--- write the name afterwards: no write in the enclosing function after the closure is written,
--- and no write in any function, whose call time the enclosing flow cannot see.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param closure lye.analyzer.FunctionSpan?
---@param declarationFunction lye.analyzer.FunctionSpan?
local function closureCaptureOffset(self, variable, closure, declarationFunction)
	if closure == nil or closure.parent ~= declarationFunction then return nil end
	local creation = closure.start
	for _, assignment in ipairs(variable.assignments) do
		if functionAt(self, assignment.at) ~= declarationFunction or assignment.at > creation then
			return nil
		end
	end
	return creation
end

--- The state a closure body may read a captured name from: the enclosing function's flow at the
--- byte the closure is created. See `closureCaptureOffset` for when that answer is sound.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param annotated boolean
---@param closure lye.analyzer.FunctionSpan
---@param creation integer
---@return lye.Type type
---@return boolean? written
local function closureCaptureState(self, variable, declared, annotated, closure, creation)
	local holder = scopeAt(self, creation)
	while holder and functionAt(self, holder.start) == closure do holder = holder.parent end
	if not holder then return flowStartState(self, variable, declared, creation), false end
	return flowState(self, variable, declared, annotated, holder, creation)
end

--- The type an upvalue starts from at a function's entry: the union of every write made to the
--- name anywhere, widened, together with the declaration's own type when it has an initializer.
--- The body may run several times and may run after any write in the program, so no write is
--- foreign to it. An uninitialized declaration holds nothing only until the first write, and a
--- closure gives no use-before-assignment error, so it contributes no nil when a write exists; a
--- value it was explicitly given, nil included, does. A write still being typed is left out: its
--- type is worked out from this very entry, and it is the body's own flow that applies it.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
local function upvalueStartState(self, variable)
	local start = variable.inferred or variable.evolvedType or variable.initializer or types.mutable()
	local uninitialized = variable.declaration and not variable.declaration:valueIndex()
		and variable.qualifier ~= "loop" and types.isMutable(start)
	---@type lye.Type?
	local base
	if not uninitialized then base = types.widenLiteral(start) end
	for _, assignment in ipairs(variable.assignments) do
		local held = assignment.type
		if held ~= nil and not types.isMutable(held) then
			local widened = types.widenLiteral(held)
			base = base and types.combine(base, widened) or widened
		end
	end
	if base ~= nil then return base end
	-- Nothing settled yet. A declaration with no value and at least one write is not nil; the
	-- write's own type is simply not known yet, and unknown says that without claiming nil.
	if uninitialized and #variable.assignments > 0 then return types.UNKNOWN_TYPE end
	return types.NIL_TYPE
end

--- The state a block starts in: the declaration's own type where it is declared, the flow of the
--- enclosing block elsewhere, and the union of every write once a function boundary is crossed —
--- unless the block belongs to a closure created in the declaration's function with no later
--- write, which starts from the enclosing state at the closure's creation. A function body then
--- narrows that entry through its own guards and its own assignments, as a local does.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param annotated boolean
---@param scope lye.analyzer.Scope
---@param epoch integer
---@return lye.Type type
---@return boolean? written
local function flowEntryState(self, variable, declared, annotated, scope, epoch)
	local blocks = variable.flowBlocks
	local known = blocks and blocks[scope.id]
	if known and flowValid(self, known, epoch, declared, variable) then
		return known.entryType, known.entryWritten
	end
	if scope == variable.scope or scope.parent == nil then
		return flowStartState(self, variable, declared, scope.start), false
	end
	local declarationFunction = declarationFunctionOf(self, variable)
	local scopeFunction = functionAt(self, scope.start)
	local parentFunction = scope.parent.parent and functionAt(self, scope.parent.start) or nil
	if parentFunction ~= scopeFunction then
		local creation = closureCaptureOffset(self, variable, scopeFunction, declarationFunction)
		if creation and scopeFunction then
			return closureCaptureState(self, variable, declared, annotated, scopeFunction, creation)
		end
		if scopeFunction then
			-- An upvalue starts from the union of everything written to it, not from the
			-- initializer's literal: this body may run several times, and the enclosing function
			-- or another closure may write the name between calls. An annotation is the promise
			-- about the name, so it starts from that instead. The body's own flow narrows from
			-- here through its guards and its own assignments.
			if declared ~= nil then return declared, false end
			return upvalueStartState(self, variable), false
		end
		return flowStartState(self, variable, declared, scope.start), false
	end
	local owner, at = scope.parent, scope.start
	if owner and owner.isLoop then
		-- A `for` body's entry is whatever the enclosing block has at the loop's header.
		owner, at = owner.parent, scope.parent.start
	end
	if not owner then return flowStartState(self, variable, declared, scope.start), false end
	local stateType, stateWritten = flowState(self, variable, declared, annotated, owner, at)
	local narrowedType, narrowedWritten = flowNarrowEntry(self, stateType, stateWritten, scope, variable)
	if narrowedType then return narrowedType, narrowedWritten end
	return stateType, stateWritten
end

---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param annotated boolean
---@param scope lye.analyzer.Scope
---@return lye.analyzer.FlowBlock
flowBlock = function(self, variable, declared, annotated, scope)
	local byScope = variable.flowBlocks
	if not byScope then
		byScope = {}
		variable.flowBlocks = byScope
	end
	local epoch = self.flowEpoch or 0
	local held = byScope[scope.id]
	if flowValid(self, held, epoch, declared, variable) then return held end
	local entryType, entryWritten = flowEntryState(self, variable, declared, annotated, scope, epoch)
	held = byScope[scope.id]
	if flowValid(self, held, epoch, declared, variable) then return held end
	return flowBlockWithEntry(self, variable, declared, annotated, scope, entryType, entryWritten, epoch)
end

--- The state of a name at an offset inside a block: the state after the last step that starts at
--- or before the read.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param annotated boolean
---@param scope lye.analyzer.Scope
---@param offset integer
---@return lye.Type type
---@return boolean? written
flowState = function(self, variable, declared, annotated, scope, offset)
	local block = flowBlock(self, variable, declared, annotated, scope)
	local eventAt, statesType, statesWritten = block.eventAt, block.statesType, block.statesWritten
	local count = block.eventCount
	-- Most reads are at or after the last step (a declaration or a settled block), and the binary
	-- search below is an inner loop that aborts a caller's trace when inlined, so answer those
	-- without a loop. Equal offsets take the last step either way, as the search does.
	if count == 0 then return block.entryType, block.entryWritten end
	if eventAt[count] <= offset then
		return statesType[count], statesWritten[count]
	end
	if eventAt[1] > offset then return block.entryType, block.entryWritten end
	local low, high = 1, count
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if eventAt[mid] <= offset then low = mid + 1 else high = mid - 1 end
	end
	if high >= 1 then return statesType[high], statesWritten[high] end
	return block.entryType, block.entryWritten
end

--- Whether a scope is the read's own block or an enclosing one.
---@param outer lye.analyzer.Scope
---@param inner lye.analyzer.Scope
---@return boolean
local function flowEncloses(outer, inner)
	local at = inner
	while at do
		if at == outer then return true end
		at = at.parent
	end
	return false
end

--- Whether a read is written inside the value of a write of the same name that lives in a loop
--- body. The back edge would then join the type the write is about to produce with the read that
--- produces it, which never settles; the value before that write is the honest answer there.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param offset integer
---@param body lye.analyzer.Scope
---@return boolean
local function flowInsideWrite(self, variable, offset, body)
	local tree = self.parser
	for _, assignment in ipairs(variable.assignments) do
		local valueIdx = assignment.valueIdx
		if valueIdx and offset >= tree:start(valueIdx) and offset <= tree:stop(valueIdx)
		and flowEncloses(body, scopeAt(self, assignment.at)) then
			return true
		end
	end
	return false
end

--- Where a nested function first writes a name declared outside it. From that point on the name
--- may have been changed by code this function cannot follow, so a read is the union of every
--- write rather than a flow narrowing: `local c = 0; local function add(n) c = c + n end` makes
--- every later read of `c` a number, not the literal zero, and a counter that returns `count`
--- after `count = count + 1` reads a number even on its second call.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
local function capturedWriteAt(self, variable)
	local known = variable.capturedWrite
	-- Writes are attached in pieces while the document is read, so a list built from the writes
	-- seen at the first read must not outlive the ones that arrived later: it answered "no
	-- closure writes this" for a name whose write was still being collected, and the read became
	-- the declaration's nil instead of the union.
	if known ~= nil and variable.capturedWriteCount == #variable.assignments then
		if known == false then return nil end
		return known
	end
	local declarationFunction = declarationFunctionOf(self, variable)
	local earliest
	for _, assignment in ipairs(variable.assignments) do
		local writeFunction = functionAt(self, assignment.at)
		if writeFunction ~= declarationFunction and writeFunction ~= nil then
			if earliest == nil or writeFunction.start < earliest then earliest = writeFunction.start end
		end
	end
	variable.capturedWrite = earliest or false
	variable.capturedWriteCount = #variable.assignments
	return earliest
end

--- Whether a write runs on every path to a read in this iteration of a loop body: it is in the
--- read's own block or an enclosing one inside the loop, and its statement ends before the read.
--- A write in a branch that does not enclose the read can be skipped, so it does not count.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param readScope lye.analyzer.Scope
---@param offset integer
---@param body lye.analyzer.Scope the loop body the read is in
---@return boolean
local function flowDominatesInLoop(self, variable, readScope, offset, body)
	local readFunction = functionAt(self, offset)
	for _, assignment in ipairs(variable.assignments) do
		if flowWriteAt(self, assignment) <= offset and functionAt(self, assignment.at) == readFunction then
			local writeScope = scopeAt(self, assignment.at)
			if flowEncloses(writeScope, readScope) and flowEncloses(body, writeScope) then return true end
		end
	end
	return false
end

--- The type a name holds where it is read. A write that dominates the read replaces what came
--- before it; a write in a branch that does not enclose the read is joined with the path that
--- skips the branch, carrying that path's negated condition. A read in a loop body also sees the
--- writes later in the same body, because the loop may come round again — but only when no write
--- in this iteration dominates it: the previous iteration's value cannot leak past a write that
--- always runs before the read.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param offset integer
---@return lye.Type
flowBase = function(self, variable, declared, offset)
	local annotated = declared ~= nil
	local readScope = scopeAt(self, offset)
	local readFunction = functionAt(self, offset)
	local declarationFunction = declarationFunctionOf(self, variable)
	local capturedAt = capturedWriteAt(self, variable)
	-- A read inside a function of its own follows that function's flow: it sees its own guards and
	-- its own assignments, starting from the union of every write as any upvalue does. Everywhere
	-- else the union without a flow stands: the declaring function cannot follow a nested closure's
	-- call time, and a read outside the declaration sees every write the program makes.
	local inUpvalue = readFunction ~= nil and readFunction ~= declarationFunction
		and (declarationFunction == nil or functionWithin(readFunction, declarationFunction))
	if not inUpvalue then
		if readFunction ~= declarationFunction then
			if declared ~= nil then
				return legacyBase(self, variable, declared, variable.inferred, offset)
			end
			return capturedBase(self, variable, offset)
		end
		if capturedAt ~= nil and offset >= capturedAt then
			-- A nested function has written it or may have: the value is the union of every write,
			-- widened, with no literal and no narrowing across the point the closure could have run.
			-- An annotation is still the promise it is, read the ordinary way.
			if declared ~= nil then
				return legacyBase(self, variable, declared, variable.inferred, offset)
			end
			return capturedBase(self, variable, offset)
		end
	end
	local stateType, stateWritten = flowState(self, variable, declared, annotated, readScope, offset)
	local scope = readScope
	while scope do
		local body
		if scope.conditionIdx and not scope.branch then
			body = scope
		elseif scope.parent and scope.parent.isLoop then
			body = scope
		end
		-- A name declared inside the body is a new name each time round, so the previous
		-- iteration's value is not this one. Only a name from outside the loop comes back.
		if body and variable.qualifier ~= "loop" and functionAt(self, body.start) == readFunction
		and flowEncloses(variable.scope, body) and not flowEncloses(body, variable.scope)
		and not flowScopeReturns(self, body)
		and not flowInsideWrite(self, variable, offset, body)
		and not flowDominatesInLoop(self, variable, readScope, offset, body) then
			local block = flowBlock(self, variable, declared, annotated, body)
			-- The previous iteration reached this read only through the same guards that hold
			-- here, so the body's ending is narrowed by them before it is joined.
			local backType, backWritten = flowNarrowEntry(self, block.endingType,
				block.endingWritten, readScope, variable)
			if backType then
				local joined, joinedWritten = flowJoin({ stateType, backType },
					{ stateWritten, backWritten }, 2, annotated == false and not keepsLiteralSet(self, variable))
				if joined ~= nil then
					stateType, stateWritten = joined, joinedWritten
				end
			end
		end
		scope = scope.parent
	end
	return stateType
end

--- What a global holds at an offset: the union of every write before it, widened as a name that
--- is written again always was. Every function of the file shares this name, so the order the
--- writes are written in is all that can be said about it.
--- The type a captured local holds once a nested function may have written it: every write the
--- program contains, widened, not only the writes above the read. A closure may have run before
--- this read — that is what capturing means — and it may run again, so a later write in source
--- order is still a value this read can see. A write in the read's own function that dominates it
--- replaces the union, as a normal read after an assignment does.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param offset integer
---@return lye.Type
capturedBase = function(self, variable, offset)
	local start = variable.inferred or variable.evolvedType or variable.initializer or types.mutable()
	if variable.declaration and not variable.declaration:valueIndex()
	and variable.qualifier ~= "loop" and types.isMutable(start) then
		-- An uninitialized declaration holds nothing only until the first write, and a closure
		-- that writes this name may have run before the read. It contributes no nil once a write
		-- exists, which is the same rule an upvalue's body starts from. With no write at all,
		-- nil is the whole answer.
		start = #variable.assignments > 0 and nil or types.NIL_TYPE
	end
	local base = start and types.widenLiteral(start) or nil
	local readFunction = functionAt(self, offset)
	local readScope = scopeAt(self, offset)
	local tree = self.parser
	for _, assignment in ipairs(variable.assignments) do
		local valueIdx = assignment.valueIdx
		local insideOwnValue = valueIdx ~= nil and offset >= tree:start(valueIdx) and offset <= tree:stop(valueIdx)
		local insideOwnStatement = assignment.stop ~= nil
			and assignment.at <= offset and offset <= assignment.stop
		if not insideOwnValue and not insideOwnStatement then
			if functionAt(self, assignment.at) == readFunction
			and assignment.at <= offset
			and scopeCovers(scopeAt(self, assignment.at), readScope) then
				base = assignment.type
			else
				local widened = types.widenLiteral(assignment.type)
				base = base and types.combine(types.widenLiteral(base), widened) or widened
			end
		end
	end
	return base or types.NIL_TYPE
end

---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param declared lye.Type?
---@param inferred lye.Type?
---@param offset integer
---@param widenStart boolean? whether the starting value is a widened family
---@return lye.Type
legacyBase = function(self, variable, declared, inferred, offset, widenStart)
	local assignments = variable.assignments
	local last = writeBefore(self, assignments, offset)
	if declared then
		local base = declared
		local readScope = scopeAt(self, offset)
		local readBody = functionAt(self, offset)
		local dominating = 0
		for index = last, 1, -1 do
			local assignment = assignments[index]
			if functionAt(self, assignment.at) == readBody
				and scopeCovers(scopeAt(self, assignment.at), readScope) then
				dominating = index
				break
			end
		end
		if dominating >= 1 then base = assignments[dominating].type end
		for index = dominating + 1, last do
			local assignment = assignments[index]
			if functionAt(self, assignment.at) == readBody then
				base = types.combine(base, assignment.type)
			end
		end
		return base
	end
	local start = variable.inferred or variable.evolvedType or variable.initializer or types.mutable()
	if variable.declaration and not variable.declaration:valueIndex()
	and variable.qualifier ~= "loop" and types.isMutable(start) then
		start = types.NIL_TYPE
	end
	-- The `inferred` parameter is the parameter-merge answer; a global has no parameters, but a
	-- caller may hand it the resolved type all the same.
	start = inferred or start
	if widenStart then start = types.widenLiteral(start) end
	local epoch = self.flowEpoch or 0
	local cache = variable.typePrefix
	local baseId = start.id
	if not cache or cache.epoch ~= epoch or cache.baseId ~= baseId then
		cache = { epoch = epoch, baseId = baseId, types = {} }
		variable.typePrefix = cache
	end
	if #cache.types < last then
		local running = #cache.types > 0 and cache.types[#cache.types] or start
		for index = #cache.types + 1, last do
			running = types.combine(types.widenLiteral(running), types.widenLiteral(assignments[index].type))
			cache.types[index] = running
		end
	end
	if last >= 1 then return cache.types[last] end
	return start
end

--- The type of a variable as seen at an offset: its annotation when one fixed it, otherwise
--- the type the writes that can reach that offset leave, narrowed by any covering condition.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param offset integer
---@return lye.Type
local function typeAtImpl(self, variable, offset)
	-- An unannotated parameter starts as `any` because nothing has said what it is. What the
	-- call sites pass is a better answer for the body to read — and only an answer to read: it
	-- is not a promise, so it never becomes `declared` and no argument is checked against it.
	-- Where the body did say something, the call's type is read only when it fits that claim:
	-- `user(n)` with `n * 2` and a call `user("a")` still reads `n` as a number in the body.
	local declared = variable.declared
	local inferred = variable.inferred
	if declared ~= nil and inferred ~= nil and variable.qualifier == "param"
		and not variable.declaredExplicit and not variable.isContextual then
		local kind = declared:kind()
		if kind == KIND.any or kind == KIND.unknown
		or types.isMutable(declared) or types.satisfies(inferred, declared) then
			declared = inferred
		end
	end

	---@type lye.Type
	local base
	if variable.qualifier == "global" then
		-- A global is a name in a shared environment: another file or a callee may have written it,
		-- so every write is part of what a read may see, and the flow of one body does not decide
		-- it. The running type is built once and bisected on the read.
		base = legacyBase(self, variable, declared, inferred, offset)
	else
		base = flowBase(self, variable, declared, offset)
	end

	-- Every enclosing scope may hold a condition on the name, outermost first so a nested one narrows
	-- on top of it: the scope chain is the containment. Whether each scope holds one for this name
	-- is kept per variable; the fact map is keyed by name, so asking it was a string hash for every
	-- scope of every read. The answers are dropped when the late predicate facts are added.
	local version = self.factsVersion or 0
	local factHas = variable.factHas
	if factHas == nil or variable.factHasVersion ~= version then
		factHas = {}
		variable.factHas = factHas
		variable.factHasVersion = version
	end
	-- The shared empty list is used until a scope with a fact is found: a read with no condition
	-- on it — the common one — then allocates nothing for the walk.
	local guarding = EMPTY_SCOPES
	local guardingCount = 0
	-- The scope an offset falls in is one answer, and the facts below ask it once per fact: the
	-- walk that finds the guarding scopes already took it, so the same one is handed on.
	local readScope = scopeAt(self, offset)
	local scope = readScope
	while scope do
		local has = factHas[scope.id]
		if has == nil then
			has = scope.facts[variable.name] ~= nil
			factHas[scope.id] = has
		end
		if has then
			if guardingCount == 0 then guarding = {} end
			guardingCount += 1
			guarding[guardingCount] = scope
		end
		scope = scope.parent
	end

	local narrowed = base
	-- A name destructured from a call's several results reads the answer its siblings allow rather
	-- than the position-wise union, which is what keeps `if at then to + 1 end` clean.
	local correlated = correlatedType(self, variable, offset)
	if correlated ~= nil then narrowed = correlated end
	local readBody
	local bodyKnown = false
	for index = guardingCount, 1, -1 do
		for _, fact in ipairs(guarding[index].facts[variable.name]) do
			-- A condition on one field narrows the object when the object is a union the field
			-- tells apart (`u.kind == "fn"`, `if x.foo then`). A literal comparison is still an
			-- identity claim about a single class, but a `type(f)` test on its field says what
			-- the field holds, not what the object is: applying it as a discriminant turned
			-- `type(self.plugins) ~= "function"` into a server that could never exist.
			local applies = fact.field == nil
			if not applies then
				local kind = fact.kind
				applies = narrowed:kind() == KIND.union or kind == "field" or kind == "notfield"
			end
			if applies and fact.write == nil and factHolds(fact, offset, readScope)
			and factReaches(self, fact, variable) then
				-- A closure may run after the enclosing body has written the name, so a fact about
				-- a captured variable is not carried into a body nested inside the one it was read
				-- in when a later write exists. Dropping it is the conservative half of the two.
				local isCaptured = false
				if fact.openWrite then
					if not bodyKnown then
						readBody = functionAt(self, offset)
						bodyKnown = true
					end
					isCaptured = functionAt(self, fact.start) ~= readBody
				end
				if not isCaptured then
					-- A predicate names a type the writer chose, so it is used as parsed; a `type(x) == "T"` test
					-- names a base type, which is not a type until something parses it.
					local next_ = applyFact(narrowed, fact)
					-- A condition that rules every member out is a contradiction: the path cannot
					-- run. The branch is dead, so it reads as `never` and checks leave it alone.
					if not next_ then
						dead.mark(self, offset, readScope, fact.stop)
						return types.NEVER
					end
					narrowed = next_
				end
			end
		end
	end
	return narrowed
end

--- A read of a name. A computation that made one is worked again when the name's state moves, so
--- the record keeps a stamp of the fields `typeAt` reads and the row of what it answered with.
--- The stamp is taken before the read: the answer is built from that state.
---@param self lye.analyzer.Result
---@param variable lye.analyzer.Variable
---@param offset integer
---@return lye.Type
function typeAt(self, variable, offset)
	if not deps then return typeAtImpl(self, variable, offset) end
	local context = self.inferCtx
	local session = context ~= nil and context.shadow or nil
	if session == nil or session.depth == 0 then return typeAtImpl(self, variable, offset) end
	session:readVariable(variable)
	local held = typeAtImpl(self, variable, offset)
	session:readRow(held)
	return held
end

--- The expressions whose value another construct reads without the parser recording a parent link:
--- a parenthesised group, the key of a computed index, the values of an assignment with several
--- targets, and the condition a scope is guarded by. The rest of the tree reparents what it holds.
---@param parsed lye.Tree
local function unparentedUses(parsed)
	local used = {}
	for id = 1, parsed:nodeCount() do
		local group = parsed:group(id)
		if group then used[group] = true end
		if parsed:is(id, AST_FLAG.DYNAMIC) then
			local key = parsed:key(id)
			if key then used[key] = true end
		end
		local count = parsed:targetValueCount(id)
		for at = 1, count do used[parsed:targetValueAt(id, at)] = true end
	end
	for id = 1, parsed:scopeCount() do
		local conditionIdx = parsed:scopeAt(id):conditionIndex()
		if conditionIdx then used[conditionIdx] = true end
	end
	return used
end

--- The byte span of each numeric `for`'s bounds. The parser reads them for their types but keeps
--- no node link to them, so a call written there would otherwise look like a statement of the chunk.
---@param parsed lye.Tree
---@return { from: integer, to: integer }[]
local function numericForBounds(parsed)
	local out = {}
	local tokens = parsed.tokens
	for at = 1, parsed:kindCount(AST_KIND.forLoop) do
		local id = parsed:kindAt(AST_KIND.forLoop, at)
		if parsed:is(id, AST_FLAG.NUMERIC) then
			local start, stop = parsed:start(id), parsed:stop(id)
			-- The `do` closing the header is the first `do` token of the loop: a bound is an
			-- expression, so it holds no keyword of its own.
			local low, high = 1, tokens.count
			while low <= high do
				local mid = math.floor((low + high) / 2)
				local midToken = tokens.arena[mid]
				if midToken and midToken.start < start then low = mid + 1 else high = mid - 1 end
			end
			local index = low
			while index <= tokens.count do
				local token = tokens.arena[index]
				if not token or token.start > stop then break end
				-- Only a keyword's text is written exactly `do`: a string literal keeps its quotes,
				-- a comment its dashes, so the text alone identifies the token.
				if tokens.texts[token.index] == "do" then
					out[#out + 1] = { from = start, to = token.start }
					break
				end
				index += 1
			end
		end
	end
	return out
end

--- Whether a call's result is thrown away: the call is a statement of its own rather than the
--- value of an assignment, an argument, a condition or a return. A call used as a value was
--- adopted by the node that holds it; one left without a parent is a statement of its block.
---@param parsed lye.Tree
---@param node integer
---@param used table<integer, boolean>
---@param bounds { from: integer, to: integer }[]
---@return boolean
local function discardedCall(parsed, node, used, bounds)
	local parent = parsed:parent(node)
	if parent ~= nil and parsed:kind(parent) ~= AST_KIND.chunk then return false end
	if used[node] then return false end
	local start, stop = parsed:start(node), parsed:stop(node)
	for _, span in ipairs(bounds) do
		if start >= span.from and stop <= span.to then return false end
	end
	return true
end

--- Check the arguments a call passes against the parameters the callee declares, and collect
--- what a named callee returns so a later `local x = f()` can be typed.
---@param self lye.analyzer.Result
---@param parsed lye.Tree
---@param signatureOfCall fun(node: integer): lye.analyzer.Signature?, lye.Type?, boolean
---@param returns table<string, lye.Type>
---@param resolve fun(text: string): lye.Type?
---@param inferCtx lye.infer.Context
---@param source string the document, so a string literal can be read where it was written
---@param positionalParams fun(signature: lye.analyzer.Signature, resolve: fun(text: string): lye.Type?): (lye.Type?)[]
---@param reused fun(start: integer, stop: integer): boolean?
local function checkCalls(self, parsed, signatureOfCall, returns, resolve, inferCtx, source, positionalParams, reused)
	--- A generic name in a signature is a type variable: the argument cannot be checked against
	--- the name itself, so it is checked against what the name was limited to, if anything.
	---@param signature lye.analyzer.Signature?
	local function resolveFor(signature)
		if not signature then return resolve end
		return withGenerics(signature.generics, signature.constraints, resolve)
	end

	-- A signature's parameters are parsed with its generic names kept as variables: the call site
	-- binds them from the arguments before the parameters are compared (`table.sort(list, cb)`
	-- makes `T` the list's element type), and only an unbound name is read permissively. Keeping
	-- them here is what lets that binding happen; an erased name could not be told from `unknown`.
	---@param signature lye.analyzer.Signature
	---@return fun(text: string): lye.Type?
	local function resolvePreservedFor(signature)
		if not signature then return resolve end
		return withGenerics(signature.generics, signature.constraints, resolve, true)
	end

	-- The types a signature was written with, parsed once. A call site reads the same parameters and
	-- the same return type as every other call site of the same function, and parsing them again for
	-- each one was most of the cost of this pass — for the definitions, where a signature is shared
	-- by every call in every document, it is parsed once per process.
	---@type table<lye.analyzer.Signature, { params: (lye.Type?)[], returns: lye.Type?, variadic: lye.Type? }>
	local parsedSignatures = {}

	-- The type a written text came to, read through the analysis's memo: a generic signature is read
	-- at every call site of the function, and one resolution context covers the whole analysis.
	---@param text string
	local function typeOfText(text)
		return parseType(text, resolve)
	end
	---@param signature lye.analyzer.Signature
	---@return (lye.Type?)[]
	---@return lye.Type?
	local function typesOf(signature)
		local held = parsedSignatures[signature]
		if held then return held.params, held.returns, held.variadic end

		local local_ = resolvePreservedFor(signature)
		local params = positionalParams(signature, local_)
		-- What the `...` a signature declares accepts, which is what an argument past the named
		-- parameters is checked against.
		local variadic
		for _, annotation in ipairs(signature.params or {}) do
			if annotation.name == "..." and annotation.type then
				variadic = parseType(annotation.type, local_) or nil
			end
		end
		local written = signature.returns and signature.returns.type
		local returned = written and parseType(written, resolveFor(signature)) or nil
		-- Kept for a generic signature too: what a name of its own stands for is read the same at
		-- every call — the call's own binding is applied by `types.substitute` on the answer, not
		-- by reading the signature again, and re-reading it per call was a tree per call.
		parsedSignatures[signature] = { params = params, returns = returned, variadic = variadic }
		return params, returned, variadic
	end

	--- The type an argument has as it was written. A string literal is the one string it spells,
	--- which is what `select("#", ...)` and the option flags in the definitions ask for; a name of
	--- type `string` is not that string, so this says nothing about one passed in its place.
	---@param argIdx integer
	local function argumentAt(argIdx)
		-- A cast written beside the argument says what this use is, so it is read before the
		-- literal and name shortcuts below: `f(v --[[@as string]])` casts the name, which the
		-- variable lookup would otherwise report as its declared type.
		local casts = inferCtx.casts
		if casts and casts[argIdx] then return infer.at(inferCtx, argIdx) end

		local kind = parsed:kind(argIdx)
		if kind == AST_KIND.string then
			-- The value the literal spells, not the text it was written with: `f([[read]])` and `f("read")`
			-- are the same argument, and only the value compares against a parameter written `"read"`.
			local written = parsed:value(argIdx)
			local start, stop = parsed:start(argIdx), parsed:stop(argIdx)
			return types.stringValue(type(written) == "string" and written or source:sub(start, stop))
		end
		if kind == AST_KIND.prefix then
			local callee = parsed:callee(argIdx)
			if callee then
				local start = parsed:start(argIdx)
				local variable = lookupIn(scopeAt(self, start), callee, start)
				if variable then return typeAt(self, variable, start) end
			end
		end
		return infer.at(inferCtx, argIdx)
	end

	---@param held lye.Type
	local function concrete(held)
		local kind = held:kind()
		if kind == KIND.union then
			for index = 1, held:memberCount() do
				if not concrete(held:memberAt(index)) then return false end
			end
			return true
		end
		return kind == KIND.number or kind == KIND.string or kind == KIND.boolean or kind == KIND.table
		or kind == KIND.class or kind == KIND.array or kind == KIND.object or kind == KIND.fn
		or kind == KIND["nil"] or kind == KIND.void
	end

	-- The check every argument and receiver goes through. Unknown fits everything by the type
	-- lattice, which is right when a value is passed through and wrong when it is used in a call.
	-- `isLenient` asks the question for a parameter nothing wrote, which may be a type the body's
	-- own uses gave it: a value nothing is known about is not an argument to report there, since
	-- the writer named no promise for it to break.
	---@param wanted lye.Type?
	---@param actual lye.Type?
	---@param label string
	---@param isLenient boolean?
	local function mismatch(wanted, actual, label, isLenient)
		-- A settled unknown cannot be handed to a parameter that says what it takes: passing it
		-- without a use is allowed, but a call is a use, and the callee promised a shape the
		-- argument does not have. `any` is assignable everywhere, which is TypeScript's rule, and
		-- a placeholder the typing rounds have not settled yet is not an answer either.
		if wanted and actual and concrete(wanted) and types.isSettledUnknown(actual) and not isLenient then
			return label .. " is unknown"
		end
		if wanted and actual and wanted:kind() == KIND.class and actual:kind() == KIND.object then
			local missing = types.missingRequiredFields(wanted, actual)
			if #missing > 0 then
				return string.format("%s is missing %s of %s", label,
				table.concat(missing, ", "), types.display(wanted))
			end
		end
		if not wanted or not actual then return nil end
		-- The same value is the same type whatever namespace resolved it. Comparing the display
		-- text instead made two different types that print alike — a class and the shape it
		-- describes, or two same-named classes from different files — pass unnoticed.
		if wanted == actual then return nil end
		return types.mismatch(wanted, actual, label)
	end

	--- Whether a table constructor argument is the value an expected type describes, read where it
	--- is written. A constructor's own type widens its fields and elements — a table is a mutable
	--- location — so `{ usages = { "VERTEX" } }` was `{ usages: string[] }` and could not be a
	--- `Desc` however right the code was. The written values are what the parameter is checked
	--- against, the way a declared shape types a constructor where it is passed.
	---@param node integer the argument
	---@param wanted lye.Type?
	---@param depth integer
	---@param isLenient boolean?
	---@return boolean
	local function literalFits(node, wanted, depth, isLenient)
		if wanted == nil then return true end
		if depth > 8 then return false end
		local kind = wanted:kind()
		if kind == KIND.any or kind == KIND.unknown or kind == KIND.table then return true end
		if kind == KIND.union or kind == KIND.intersection then
			for index = 1, wanted:memberCount() do
				if literalFits(node, wanted:memberAt(index), depth + 1, isLenient) then return true end
			end
			return false
		end
		-- Only a shape gives a constructor a place for each written value. Anything else — a
		-- number parameter handed `{}`, a callable — is the ordinary comparison's to answer.
		-- The value's own reading, not the contextualized one: what this check adds is the literal
		-- the writer chose, and a callback keeps the signature its body gave it.
		if kind ~= KIND.object and kind ~= KIND.class and kind ~= KIND.array then
			local actual = infer.at(inferCtx, node)
			return actual ~= nil and mismatch(wanted, actual, "value", isLenient) == nil
		end
		if parsed:kind(node) ~= AST_KIND.table then
			local actual = infer.at(inferCtx, node)
			return actual ~= nil and mismatch(wanted, actual, "value", isLenient) == nil
		end
		local indexed = (kind == KIND.object or kind == KIND.class) and wanted:indexed() or nil
		local elementWanted = kind == KIND.array and wanted:element() or nil
		if elementWanted == nil and indexed ~= nil
		and (indexed.key == "integer" or indexed.key == "number") then
			elementWanted = indexed.type
		end
		-- Positional entries: a list's elements, or the integer signature a class gives them.
		local elements = parsed:elementCount(node)
		if elements > 0 and elementWanted == nil then return false end
		for index = 1, elements do
			local value = parsed:elementAt(node, index)
			if value ~= nil and not literalFits(value, elementWanted, depth + 1, isLenient) then
				return false
			end
		end
		-- Named fields: what the shape declares, or a string signature it gives every name.
		local named = kind == KIND.object or kind == KIND.class
		local maps = parsed:mapCount(node)
		if maps > 0 and not named and indexed == nil then return false end
		---@type table<string, boolean>
		local written = {}
		for index = 1, maps do
			local name = parsed:mapName(node, index)
			local value = parsed:mapValue(node, index)
			if name ~= nil then
				written[name] = true
				if value ~= nil then
					local fieldWanted
					if named then fieldWanted = types.fieldOf(wanted, name) end
					if fieldWanted == nil and indexed ~= nil
					and (indexed.key == "string" or indexed.key == "any") then
						fieldWanted = indexed.type
					end
					if fieldWanted ~= nil
					and not literalFits(value, fieldWanted, depth + 1, isLenient) then
						return false
					end
				end
			end
		end
		-- A declared shape requires every field it writes without nil, and a class's missing fields
		-- are the comparison's own report. A field the literal leaves out is not a value this check
		-- can call satisfied.
		if kind == KIND.object then
			for index = 1, wanted:fieldCount() do
				local name, fieldWanted = wanted:fieldAt(index)
				if written[name] == nil and not types.isOptionalParameter(fieldWanted) then
					return false
				end
			end
		end
		return true
	end

	---@param signature lye.analyzer.Signature?
	---@param calleeType lye.Type?
	---@param params (lye.Type?)[]
	---@param receiver lye.Type?
	local function receiverParamOf(signature, calleeType, params, receiver)
		if not receiver then return false end
		-- A method declaration's own parameters were already built without `self`, so its first
		-- parameter is an argument the caller writes even when it is the receiver's type.
		local declaration = signature and signature.declaration
		local name = declaration and declaration:name()
		if name and name:find(":", 1, true) then
			return false
		end
		-- The workspace index builds a method's parameters without `self`: the receiver is
		-- already accounted for, so the first written argument is the first parameter.
		if calleeType and calleeType:implicitSelf() then return false end
		if calleeType and calleeType:isMethod() then return true end
		-- A callable that spells its receiver says so, which is what keeps a `:` call through a
		-- union or optional receiver from checking its first argument against `self`.
		if calleeType and calleeType:isReceiverParam() then return true end
		-- A definition file writes a library method as a plain function whose first parameter is
		-- the subject: `function string.find(s, pattern, …)` is read as `s:find(pattern, …)`. A
		-- `:` call fills that parameter with its receiver even when the receiver's type is not
		-- narrowed yet. Asking whether it fits here shifted every argument one parameter left and
		-- checked the caller's third argument against the second one.
		if signature and signature.declaration == nil then return true end
		local first = params[1]
		if first == nil then return true end
		local annotation = signature and signature.params and signature.params[1]
		if annotation and annotation.name == "self" then return true end
		-- A library method is often declared as a plain function whose first parameter is the
		-- subject: `string.find(s, pattern, …)` reads `s:find(pattern, …)` with `s` as receiver.
		-- A union of shapes is not one: `function App:go(route)` is called with a route, and a
		-- route is not the app, however loosely one table shape is checked against another. A
		-- union of values still can be: `string.find` takes `s: string|number` and `s:find(…)`
		-- hands it the string the method was read from.
		local firstKind = first:kind()
		if firstKind == KIND.union or firstKind == KIND.intersection then
			local structured = false
			for index = 1, first:memberCount() do
				local memberKind = first:memberAt(index):kind()
				if memberKind == KIND.object or memberKind == KIND.class or memberKind == KIND.array
				or memberKind == KIND.fn then
					structured = true
					break
				end
			end
			if structured then return false end
		end
		return types.mismatch(first, receiver, "argument 1") == nil
	end

	--- The first argument that cannot be what its parameter says, so the caller can decide whether
	--- another shape of the same call accepts what this one did not.
	---@param node integer
	---@param params (lye.Type?)[]
	---@param receiver lye.Type? the value a `:` call passes, which fills the first parameter
	---@param variadic lye.Type? what an argument past the named ones has to be
	---@param receiverParam boolean? whether `params[1]` is an explicit `self`
	---@param isLenient boolean? whether the parameters came from a body rather than a signature
	---@return integer? nodeIdx the argument, or the receiver, that cannot be what it is
	---@return lye.Type? wanted
	---@return lye.Type? actual
	---@return string? reason why the value cannot be what the parameter says
	---@param bindings table<string, lye.Type>? what this call bound its generic names to
	local function firstMismatch(node, params, receiver, variadic, receiverParam, isLenient, bindings)
		-- A `:` call passes the receiver as its first argument. A definition may spell that
		-- parameter (`fun(self: P, x: number)`) or leave it implicit, as `function P:add(x)` does;
		-- an implicit receiver is not one of the parameters the caller writes, so it only shifts.
		local shift = 0
		if receiver then
			if receiverParam then
				local wanted = params[1]
				if wanted == nil then
					shift = 1
				else
					-- A class's receiver may be a union or optional: any member is the value the
					-- method was found on, which is a lookup question rather than an argument's.
					-- A parameter of value types is still compared — `text:find(…)` on a `string?`
					-- is a nil that the call must not hide.
					local receiverKind = receiver:kind()
					local classReceiver = wanted:kind() == KIND.class
						and (receiverKind == KIND.union or receiverKind == KIND["nil"])
					if not classReceiver then
						local reason = mismatch(wanted, receiver, "argument 1", isLenient)
						if reason then
							return parsed:target(node), wanted, receiver, reason
						end
					end
					shift = 1
				end
			else
				-- The signature's parameters already leave the receiver out; the written arguments
				-- start at the first one.
				shift = 0
			end
		end
		local argCount = parsed:argCount(node)
		for index = 1, argCount do
			local argIdx = parsed:argAt(node, index)
			-- An argument past the named parameters is one of the `...` a signature declares, and
			-- what that accepts is what it says: `f(1, {})` is wrong for `---@param ... number`.
			local wanted = params[index + shift]
			if not wanted and variadic and index + shift > #params then wanted = variadic end
			if wanted then
				local actual = argumentAt(argIdx)
				-- A tuple written as a list keeps what each position holds. `m[1]` written down is
				-- the value the constructor put there, not what every later write makes the list
				-- hold: `{ "a", pageA }` reads its name first.
				if parsed:kind(argIdx) == AST_KIND.index and parsed:field(argIdx) == nil then
					local targetIdx = parsed:target(argIdx)
					local keyIdx = parsed:key(argIdx)
					local written
					if keyIdx ~= nil and parsed:kind(keyIdx) == AST_KIND.number then
						local value = parsed:value(keyIdx)
						if type(value) == "number" then written = value end
					end
					if targetIdx ~= nil and written ~= nil then
						local positional = types.tupleAt(infer.at(inferCtx, targetIdx), written)
						if positional ~= nil then actual = positional end
					end
				end
				-- A function literal is typed from the signature it is passed to, and that happened
				-- while the arguments that bind the signature's generics were still settling: the
				-- comparator of `table.sort(list, function(a, b) …)` holds the declaration's `T`
				-- after the list's element type gave it a value. What this call bound is what those
				-- parameters stand for, so the literal is compared with them substituted.
				if bindings ~= nil and parsed:kind(argIdx) == AST_KIND["function"] then
					local substituted = types.substitute(actual, bindings)
					if substituted ~= nil then actual = substituted end
				end
				local reason = mismatch(wanted, actual, "argument " .. (index + shift), isLenient)
				-- A constructor passed as an argument is typed where it is written: the literals
				-- in it widened in the table's own type, so a shape check may fail on a field the
				-- written value does satisfy. A field the shape requires and the literal omits is
				-- still the check's report.
				if reason and not reason:find(" is missing ", 1, true)
				and parsed:kind(argIdx) == AST_KIND.table
				and literalFits(argIdx, wanted, 1, isLenient) then
					reason = nil
				end
				if reason then
					return argIdx, wanted, actual, reason
				end
			end
		end
	end

	--- Whether a call fits one overload shape, arity included. `firstMismatch` only asks about the
	--- arguments a shape declares, so a no-argument shape would otherwise accept any extra ones,
	--- and a shape whose call leaves out a required parameter would accept the call too.
	---@param node integer
	---@param shape lye.Type
	---@param receiver lye.Type?
	local function fitsOverload(node, shape, receiver)
		local receiverParam = receiver ~= nil and shape:isMethod()
		local params = shape:params()
		local variadic = shape:variadic()
		if firstMismatch(node, params, receiver, variadic, receiverParam) then return false end
		local occupied = receiverParam and 1 or 0
		local count = parsed:argCount(node) + occupied
		if not variadic and count > #params then return false end
		-- An argument the call leaves out still has to be one the shape lets it leave out. A
		-- last argument that expands may supply any of them, so only a written-out call asks.
		if not ast.trailingExpands(parsed, node) then
			for index = count + 1, #params do
				local wanted = params[index]
				if wanted ~= nil and not types.isOptionalParameter(wanted) then return false end
			end
		end
		return true
	end

	--- Whether the value is `any`, or a union one of whose members is: TypeScript's rule lets it
	--- be passed anywhere, so the type check below never reports it.
	---@param held lye.Type?
	local function anyValue(held)
		if not held then return false end
		local kind = held:kind()
		if kind == KIND.any then return true end
		if kind == KIND.union then
			for index = 1, held:memberCount() do
				if anyValue(held:memberAt(index)) then return true end
			end
		end
		return false
	end

	--- Report each `any` argument whose parameter named something else. The call itself is allowed
	--- — `any` is assignable everywhere — and this is the `unsafe-any` policy's finding, kept off
	--- by `directives` until a workspace gives the code a severity.
	---@param node integer
	---@param params (lye.Type?)[]
	---@param receiver lye.Type? the value a `:` call passes
	---@param variadic lye.Type?
	---@param receiverParam boolean? whether `params[1]` is an explicit `self`
	local function checkAnyArgs(node, params, receiver, variadic, receiverParam)
		-- The receiver is not reported here: a call through a method of `any` is already the call
		-- check's use of it, and two findings on one expression say the same thing.
		local shift = receiver and receiverParam and 1 or 0
		local argCount = parsed:argCount(node)
		for index = 1, argCount do
			local wanted = params[index + shift]
			if not wanted and variadic and index + shift > #params then wanted = variadic end
			if wanted then
				local argIdx = parsed:argAt(node, index)
				local actual = argumentAt(argIdx)
				if anyValue(actual) and not anyValue(wanted) then
					diagnostic.add(self, diagnostic.UNSAFE_ANY,
						parsed:start(argIdx), parsed:stop(argIdx), 3, "unsafe-any")
				end
			end
		end
	end

	--- The parameter annotations in the order a caller writes them. A `:` method's `self` is the
	--- receiver, not an argument; a definition's own parameters are its annotation list in order.
	---@param signature lye.analyzer.Signature
	---@return (lye.doc.Annotation?)[]
	local function callerParams(signature)
		local declaration = signature.declaration
		local valueIdx = declaration and declaration:valueIndex()
		local paramCount = valueIdx and parsed:parameterCount(valueIdx) or -1
		if declaration ~= nil and valueIdx ~= nil and paramCount >= 0 then
			local byName = {}
			for _, annotation in ipairs(signature.params or {}) do
				if annotation.name ~= "..." and byName[annotation.name] == nil then
					byName[annotation.name] = annotation
				end
			end
			local name = declaration:name()
			local method = name ~= nil and name:find(":", 1, true) ~= nil
			local list = {}
			for index = 1, paramCount do
				local param = parsed:declarationAt(parsed:parameterIdAt(valueIdx, index))
				if not (method and param:name() == "self") then list[#list + 1] = byName[param:name()] end
			end
			return list
		end
		local list = {}
		for _, annotation in ipairs(signature.params or {}) do
			if annotation.name ~= "..." then list[#list + 1] = annotation end
		end
		return list
	end

	--- Whether a `---@param` promises that the argument is always passed. `?`, `|nil`, `any` and
	--- `unknown` say it may be left out, and a parameter nobody annotated is not this check's to
	--- demand.
	---@param annotation lye.doc.Annotation?
	local function requiredParam(annotation)
		if annotation == nil or annotation.type == nil then return false end
		local held = typeOfText(annotation.type)
		if held == nil then return false end
		return not types.isOptionalParameter(held)
	end

	--- Whether the callable takes any number of arguments after its named ones.
	---@param signature lye.analyzer.Signature?
	---@param variadic lye.Type?
	local function hasVararg(signature, variadic)
		if variadic ~= nil then return true end
		for _, annotation in ipairs(signature and signature.params or {}) do
			if annotation.name == "..." then return true end
		end
		local declaration = signature and signature.declaration
		local valueIdx = declaration and declaration:valueIndex()
		return valueIdx ~= nil and parsed:is(valueIdx, AST_FLAG.VARIADIC)
	end

	--- A call has to pass a value for every parameter the annotations require, and a function
	--- with no `...` cannot take more than the parameters it declares. The count is skipped when
	--- the last argument expands: how many values it gives back is not written here.
	---@param node integer
	---@param label string
	---@param written (lye.doc.Annotation?)[]
	---@param count integer how many positional parameters the callable takes
	---@param variadic boolean
	---@param padded integer how many positions the receiver fills
	local function checkArity(node, label, written, count, variadic, padded)
		-- A receiver only fills a position when the parameter list carries that position.
		if padded > count then padded = 0 end
		if ast.trailingExpands(parsed, node) then return end
		local passedCount = parsed:argCount(node)
		local start, stop = parsed:start(node), parsed:stop(node)
		if passedCount + padded > count and not variadic then
			local message = string.format("`%s` expects %d arguments, but this call passes %d",
				label, count - padded, passedCount)
			diagnostic.add(self, message, start, stop, 2, "too-many-arguments")
			return
		end
		local passed = passedCount + padded
		for position = passed + 1, #written do
			local annotation = written[position]
			if requiredParam(annotation) then
				---@cast annotation lye.doc.Annotation
				local name = annotation.name or ("argument " .. position)
				diagnostic.add(self, string.format("`%s` is missing argument `%s`", label, name),
					start, stop, 2, "missing-argument")
				return
			end
		end
	end

	--- The type an `---@overload` text writes, with its own variables read as unknown: a call with
	--- nothing yet bound to `T` checks against `unknown`, not against the variable itself.
	---@param text string|lye.Type a shape, or the text a declaration wrote it as
	---@return lye.Type?
	local function overloadShape(text)
		-- A declaration carries the shape as a type; a signature carries the text it was written
		-- as. Both spellings say what a call may look like instead of the first signature.
		if types.isType(text) then return text end
		local shape = parseType(text, resolve)
		if not shape then return nil end
		local generics = types.booleanMapOf(shape:generics())
		if generics and next(generics) then
			local unknown = {}
			for name in pairs(generics) do unknown[name] = types.UNKNOWN_TYPE end
			shape = types.substitute(shape, unknown)
		end
		return shape
	end

	--- Whether one of the `---@overload` shapes accepts the call. The arity check is skipped for
	--- a call the declaration wrote a shape for.
	---@param node integer
	---@param overloads (string|lye.Type)[]?
	---@param receiver lye.Type?
	---@return boolean
	local function fitsAnyOverload(node, overloads, receiver)
		for _, text in ipairs(overloads or {}) do
			local shape = overloadShape(text)
			if shape and shape:kind() == KIND.fn and fitsOverload(node, shape, receiver) then return true end
		end
		return false
	end

	--- Bind a callable's generic names from the arguments of one call, then substitute them into
	--- the parameters the call is checked against. `table.sort(list, cb)` makes `T` the list's
	--- element type before the comparator is read, so it is compared with `fun(a: number, b:
	--- number)`. A name no argument binds is permissive — it is what this call would infer, not a
	--- parameter the writer declared `unknown`. A contextually typed callback is the value bound
	--- here, so its unannotated parameters are read from the target rather than refused.
	---@param generics table<string, boolean>
	---@param constraints table<string, string>?
	---@param params (lye.Type?)[]
	---@param variadic lye.Type?
	---@param node integer
	---@param receiverParam boolean? whether `params[1]` is a receiver the call does not write
	---@return (lye.Type?)[]
	---@return lye.Type?
	---@return table<string, lye.Type> bindings what each generic name stands for in this call
	local function bindCallGenerics(generics, constraints, params, variadic, node, receiverParam)
		---@type table<string, lye.Type>
		local bindings = {}
		local shift = receiverParam and 1 or 0
		local argCount = parsed:argCount(node)
		for index = 1, argCount do
			local wanted = params[index + shift]
			local argIdx = parsed:argAt(node, index)
			local actual = wanted and argumentAt(argIdx) or nil
			-- A settled unknown is not evidence for a type variable: it does not say what `T` is,
			-- and binding it would replace the parameter's shape with the unknown it was handed,
			-- hiding the report that shape owes. The name is left to the constraint/permissive
			-- fill below, so `ipairs(u)` with `u: unknown` still says `expects table, got unknown`.
			if wanted and actual and not types.isSettledUnknown(actual) then
				infer.bindArgument(inferCtx, wanted, actual, argIdx, generics, nil, bindings)
			end
		end
		for name in pairs(generics) do
			local limit = constraints and constraints[name]
			---@type lye.Type?
			local limitType = limit and typeOfText(limit) or nil
			local bound = bindings[name]
			if limitType ~= nil then
				-- What the call bound still has to be what the name is limited to: `---@generic
				-- T: number` given `"s"` keeps the constraint so the argument is reported, while
				-- an argument that fits keeps its own (narrower) value.
				if bound == nil or not types.satisfies(bound, limitType) then
					bindings[name] = limitType
				end
			elseif bound == nil then
				bindings[name] = types.ANY_TYPE
			end
		end
		---@type (lye.Type?)[]
		local out = {}
		for index, param in ipairs(params) do
			if param then out[index] = types.substitute(param, bindings) end
		end
		return out, variadic and types.substitute(variadic, bindings) or nil, bindings
	end

	--- Report the arguments that cannot be what the parameters say they are. A call that fits one of
	--- the declaration's `---@overload` shapes is not reported at all: `debug.getinfo(1, "S")` and
	--- `collectgarbage("count")` are calls to functions written with overloads, and checking them
	--- against the first signature alone reports every one of them.
	---@param node integer
	---@param name string? what the call is written with, for the message a mismatch is reported in
	---@param params (lye.Type?)[]
	---@param overloads (string|lye.Type)[]?
	---@param receiver lye.Type?
	---@param variadic lye.Type?
	---@param receiverParam boolean?
	---@param isLenient boolean? whether the parameters came from a body rather than a signature
	---@param bindings table<string, lye.Type>? what this call bound its generic names to
	local function checkArgs(node, name, params, overloads, receiver, variadic, receiverParam, isLenient, bindings)
		local blame, wanted, actual, reason =
		firstMismatch(node, params, receiver, variadic, receiverParam, isLenient, bindings)
		local fits = false
		for _, written in ipairs(overloads or {}) do
			-- A declaration carries the shapes as types; a signature carries the text it was
			-- written as. Either says what a call may look like instead of the first signature.
			local shape = overloadShape(written)
			if shape and shape:kind() == KIND.fn and fitsOverload(node, shape, receiver) then
				fits = true
				break
			end
		end
		-- An `any` argument never makes the type check blame the call, so it is reported here
		-- rather than where a mismatch is. A call that fits one of the declaration's own shapes
		-- is not reported: the shape it fits is the promise it kept.
		if not fits then checkAnyArgs(node, params, receiver, variadic, receiverParam) end
		if not blame or fits then return end

		-- The label is a string built by walking the call's name, and a call that fits its
		-- parameters never needs one: it is written where the diagnostic it belongs to is.
		local label = name or callLabel(parsed, node)
		if reason and not reason:find(" is missing ", 1, true) then reason = nil end
		local message = reason
		if not message then
			---@cast wanted lye.Type
			---@cast actual lye.Type
			message = string.format("%s expects %s, got %s", label,
			types.display(wanted), types.display(actual))
		end
		---@cast message string
		diagnostic.add(self, message, parsed:start(blame), parsed:stop(blame), 1, "type")
	end

	-- What a call's result is worth is asked once for the whole document rather than per call.
	local used, bounds = unparentedUses(parsed), numericForBounds(parsed)
	--- A generic list call is also a write: a `push(xs, "a")` declared with a list of `T` and a
	--- value of `T` puts a string where `xs` says its elements are numbers. Each argument fits its
	--- own parameter, so what is checked is the list's own element type against the value.
	---@param node integer
	---@param name string?
	local function checkGenericList(node, name)
		local offending = infer.genericListMismatch(inferCtx, node)
		if not offending then return end
		local label = name or callLabel(parsed, node)
		diagnostic.add(self, string.format("%s expects %s, got %s", label,
			types.display(offending.wanted), types.display(offending.actual)),
			parsed:start(offending.arg), parsed:stop(offending.arg), 1, "type")
	end
	for at = 1, parsed:kindCount(AST_KIND.call) do
		local node = parsed:kindAt(AST_KIND.call, at)
		local start, stop = parsed:start(node), parsed:stop(node)
		if not (reused and reused(start, stop)) then
				do
				local signature, calleeType, byName = signatureOfCall(node)
				-- The name the call is written with, when it is one: the label a mismatch is reported
				-- under, built only where one is reported.
				local callee = parsed:callee(node)
				local name = byName and callee or nil
				-- The value a method call is written on, which the callee receives first: a `:` call passes it, a
				-- `__call` metamethod is handed it, and a `.` call passes nothing extra.
				local targetIdx = parsed:target(node)
				-- Read the receiver where the call is rather than from what typing cached for the
				-- node: a field predicate adds its facts once typing has settled, and they narrow
				-- the value a method call is written on. A prefix is read through its variable,
				-- which is the flow those facts reach.
				local target = targetIdx and argumentAt(targetIdx)
				local callable = target and types.metamethod(target, "__call")
				local receiver = (parsed:is(node, AST_FLAG.METHOD) or callable) and target or nil
				-- `s?.:lower()` skips the call when `s` is nil, so the method is called on a value
				-- that is there. The result stays optional, but the receiver a check sees is the
				-- present part rather than the nil the safe access allows.
				if receiver ~= nil and parsed:inSafeChain(node) then
					local present = types.excludeType(receiver, types.NIL_TYPE)
					if present ~= nil then receiver = present end
				end
				if signature then
					local params, returned, variadic = typesOf(signature)
					if byName and returned then returns[callee] = returned end
					local receiverParam = receiverParamOf(signature, calleeType, params, receiver)
					local signatureGenerics = signature.generics
					---@type table<string, lye.Type>?
					local bindings
					if signatureGenerics ~= nil and next(signatureGenerics) ~= nil then
						params, variadic, bindings = bindCallGenerics(signatureGenerics, signature.constraints,
							params, variadic, node, receiverParam)
					end
					checkArgs(node, name, params, signature.overloads, receiver, variadic, receiverParam, nil, bindings)
					-- A definition's method writes its subject as the first parameter, so a `:`
					-- call fills it whatever the receiver's own type says. A callable whose
					-- parameters already leave the receiver out — `file:seek(whence?, offset?)` in
					-- the definitions — has no position left for it to fill, unless the signature
					-- writes that parameter itself: `---@param self ffi.cb* function cb:free()`.
					local implicit = calleeType ~= nil and calleeType:implicitSelf()
					local annotation = signature.params and signature.params[1]
					local writesSelf = annotation ~= nil and annotation.name == "self"
					local padded = (receiverParam
						or (receiver ~= nil and signature.declaration == nil
							and (not implicit or writesSelf))) and 1 or 0
					if not fitsAnyOverload(node, signature.overloads, receiver) then
						checkArity(node, name or callLabel(parsed, node), callerParams(signature),
							#params, hasVararg(signature, variadic), padded)
					end
					local hasGenerics = signature.generics ~= nil and next(signature.generics) ~= nil
					if not hasGenerics then
						for _, text in ipairs(signature.overloads or {}) do
							if text:find("<", 1, true) then
								hasGenerics = true
								break
							end
						end
					end
					if hasGenerics then checkGenericList(node, name) end
				elseif calleeType and types.isFn(calleeType) and not types.isAnyFn(calleeType) then
					-- A callable nothing annotated, such as a method declared in this document: its own type is all
					-- there is to check against, and a parameter of the signature's own is bound by this very call.
					-- Its parameters are the ones the body's own uses gave it, which the writer did not promise,
					-- so a value nothing is known about is passed along rather than reported.
					local soft = inferCtx.softCallees
					if not (soft and soft[calleeType]) then
						local params = calleeType:params()
						local variadic = calleeType:variadic()
						local generics = types.booleanMapOf(calleeType:generics())
						local receiverParam = receiverParamOf(nil, calleeType, params, receiver)
						---@type table<string, lye.Type>?
						local bindings
						if generics and next(generics) then
							params, variadic, bindings = bindCallGenerics(generics, calleeType:constraints(),
								params, variadic, node, receiverParam)
						end
						checkArgs(node, name, params, calleeType:overloads(), receiver, variadic,
						receiverParam, calleeType:hasInferredParams(), bindings)
						local calleeGenerics = types.booleanMapOf(calleeType:generics())
						if calleeGenerics and next(calleeGenerics) then checkGenericList(node, name) end
					end
					-- The arity of a callable nothing wrote down is not checked: an inferred
					-- parameter list is often the one the body uses, not the one a caller must fill.
				end
				-- What the declaration said about calling it: an old call, or one whose result nobody
				-- reads. A `---@deprecated` on a class field is kept beside the class, so it is asked
				-- of the value the call is written on as well as of the callable itself.
				local deprecated = (signature and signature.deprecated)
				or (calleeType ~= nil and calleeType:isDeprecated())
				if not deprecated then
					-- `api.old(1)` writes the call on an index node, whose field names the member; the
					-- type to ask is the value that index was read from, not the callable itself.
					local field = parsed:field(node)
					local owner = target
					if field == nil and targetIdx ~= nil and parsed:kind(targetIdx) == AST_KIND.index then
						local read = parsed:field(targetIdx)
						if read then
							field = read
							local base = parsed:target(targetIdx)
							owner = base and infer.at(inferCtx, base) or nil
						end
					end
					if field ~= nil and owner ~= nil then
						deprecated = types.deprecatedField(owner, field)
					end
				end
				local label
				if deprecated or (signature and signature.nodiscard)
				or (calleeType ~= nil and calleeType:isNodiscard()) then
					label = name or callLabel(parsed, node)
				end
				if deprecated then
					diagnostic.add(self, string.format("%s is deprecated", label), start, stop, 3, "deprecated")
				end
				if label and ((signature and signature.nodiscard)
				or (calleeType ~= nil and calleeType:isNodiscard()))
				and discardedCall(parsed, node, used, bounds) then
					diagnostic.add(self, string.format("the result of %s is discarded", label),
					start, stop, 2, "discard")
				end
			end
		end
	end
end

--- The types a definition file wrote inline — `function f(n: number): string` — folded into
--- the signature its annotations gave it. A parameter the annotations already typed keeps that
--- type: the annotation is the older, louder spelling, and two of them disagreeing is not this
--- reader's to settle.
---@param params lye.doc.Annotation[]
---@param returned lye.doc.Annotation?
---@param generics table<string, boolean>
---@param constraints table<string, string>
---@param tree lye.Tree
---@param body integer a function node
---@return lye.doc.Annotation[]
---@return lye.doc.Annotation?
local function withInline(params, returned, generics, constraints, tree, body)
	--- A parameter written `pc?: integer` may be left out: the marker belongs to the type, and a
	--- signature is bracketed first, the way `---@param pc?` is read.
	---@param param lye.Declaration
	local function writtenTypeOf(param)
		---@type string?
		local written = param:inlineType()
		if not written or written == "" then return nil end
		if not param:isOptional() then return written end
		local signature = written:match("^fun%s*%(") or written:match("^fn%s*%(")
		return signature and ("(" .. written .. ")?") or (written .. "?")
	end

	local paramCount = tree:parameterCount(body)
	for index = 1, paramCount do
		local param = tree:declarationAt(tree:parameterIdAt(body, index))
		local written = writtenTypeOf(param)
		if written then
			local name = param:name()
			local found
			for _, annotation in ipairs(params) do
				if annotation.name == name then found = annotation end
			end
			if found then
				found.type = found.type or written
			else
				params[#params + 1] = { tag = "param", name = name, type = written }
			end
		end
	end
	local variadic = tree:inlineVariadic(body)
	if variadic then
		-- The `...` a signature declares is written the same way a named parameter is, and the
		-- reader that builds the signature looks for it by that name.
		params[#params + 1] = { tag = "param", name = "...", type = variadic }
	end
	local written = tree:inlineGenerics(body)
	if written then
		local inner = written:match("^%s*<(.+)>%s*$")
		for _, part in ipairs(doc.classes.splitList(inner or "")) do
			local name, constraint = part:match("^%s*([%a_][%w_]*)%s*:%s*(.*)$")
			if name then
				generics[name] = false
				constraints[name] = constraint
			else
				name = part:match("^%s*([%a_][%w_]*)%s*$")
				if name then generics[name] = false end
			end
		end
	end
	local returns = tree:inlineReturns(body)
	if returns and not returned then
		returned = { tag = "return", type = returns }
	end
	return params, returned
end

--- The position a parameter annotation list gives a name: a call passes its arguments in that
--- order, and `...` takes no position of its own.
---@param annotations lye.doc.Annotation[]
---@param name string
local function parameterIndex(annotations, name)
	local position = 0
	for _, annotation in ipairs(annotations) do
		if annotation.name ~= "..." then
			position += 1
			if annotation.name == name then return position end
		end
	end
end

--- A declaration's predicates with the position of the parameter each names. A predicate is
--- written against parameter names, while a call through a field or a method has only the
--- callable's positional parameters, so the name is resolved here, once per callable, rather
--- than at every call site. A predicate naming no parameter of the callable says nothing a
--- call can use and is left out.
---@param annotations lye.doc.Annotation[]
---@param predicates lye.analyzer.Predicate[]?
local function indexedPredicates(annotations, predicates)
	if predicates == nil or #predicates == 0 then return nil end
	local indexed = {}
	for _, predicate in ipairs(predicates) do
		local position = parameterIndex(annotations, predicate.param)
		if position then
			indexed[#indexed + 1] = {
				param = predicate.param, index = position,
				type = predicate.type, negated = predicate.negated,
			}
		end
	end
	if #indexed == 0 then return nil end
	return indexed
end

-- The field names a prepared prelude's callables give predicates to, by prelude. The definitions
-- are one object read by every document, so the scan is done once for all of them.
---@type table<lye.analyzer.Prelude, table<string, boolean>>
local preparedPredicateFields = setmetatable({}, { __mode = "k" })

--- Everything a set of definition files says, gathered once so a document can be analysed
--- against it without reparsing them on every keystroke.
---@param sources table<string, string> definition text by name
---@return lye.analyzer.Prelude
local function prelude(sources)
	local prepared = {
		classes = {}, aliases = {}, signatures = {}, returns = {}, returnsSpread = {},
		globals = {}, fields = {}, globalNames = {}, globalTypes = {},
	}
	-- Field functions are gathered first: a class has to exist before one is added to it.
	---@type table<string, table<string, lye.analyzer.ClassField>>
	local classFields = {}
	-- A type the definitions write can name a class another definition file declares. Every
	-- class has to be merged before any of those types is built: building one early caches it, and
	-- the cache keeps the unresolved spelling — which is how `ffi.ptr<ffi.cdata*>` read as a name
	-- nothing stood for when `string.buffer` was read before `ffi`.
	---@type { parsed: lye.Tree, file: lye.doc.File, drafted: lye.Declaration, name: string }[]
	local pendingGlobals = {}
	---@type { name: string, text: string }[]
	local pendingReturns = {}
	-- The table each class describes, by the name it is written under: `math = {}` is a global the
	-- document can read, and a local still names the receiver of `function file:close()`.
	---@type table<string, string>
	local backing = {}
	for _, source in pairs(sources) do
		-- Every file here describes a library: the definitions a document is read through have no
		-- bodies, and may write their types inline.
		---@type lye.Tree
		local parsed = Parser.new(source, nil, true):parse()
		local file = doc.parse(source, parsed.tokens)
		---@cast file lye.doc.File
		local namespace = doc.classes.read(file)

		-- The link between a class and the table it describes is read from the first line after the
		-- class's annotations, since nothing states it and the library's names do not match.
		for _, annotation in ipairs(file.annotations) do
			if annotation.tag == "class" then
				-- Read from the text rather than the name the doc reader took: a class may be
				-- written `file*`, and the name it hands over drops the marker that makes it one.
				local className = (annotation.text or annotation.name or ""):match("^([^%s:<]+)")
				local globalName, localName
				for line in source:sub(annotation.stop + 1):gmatch("([^\n]*)\n") do
					if not line:match("^%s*$") and not line:match("^%s*%-%-") then
						globalName = line:match("^%s*([%w_%.]+)%s*=%s*{%s*}%s*$")
						localName = line:match("^%s*local%s+([%w_%.]+)%s*=%s*{%s*}%s*$")
						break
					end
				end
				if className and (globalName or localName) then
					backing[globalName or localName] = className
					if globalName then prepared.globals[globalName] = className end
				end
			end
		end

		for name, class in pairs(namespace.classes) do
			prepared.classes[name] = doc.classes.merged(prepared.classes[name], class)
		end
		for name, alias in pairs(namespace.aliases) do
			prepared.aliases[name] = prepared.aliases[name] or alias
		end
		-- `arg = {}` and `_VERSION = "Lua 5.1"` are globals too, and a definition file writes
		-- them as plain assignments rather than as declarations. A `---@type` above one of them is
		-- the type the global has, read the same way a declaration's is: `arg` is the command line
		-- the definitions say it is, not a value nothing is known about.
		for _, assignment in ipairs(collectAssignments(parsed)) do
			prepared.globalNames[assignment.name] = true
			if not assignment.name:find("[%.:]") then
				local drafted = syntheticDeclaration(-1, {
					name = assignment.name, start = assignment.at, stop = assignment.stop,
					depth = 0, anchorIdx = assignment.anchorIdx, valueIdx = assignment.valueIdx,
					position = 1, qualifier = "global", tree = parsed,
				})
				pendingGlobals[#pendingGlobals + 1] = {
					parsed = parsed, file = file, drafted = drafted, name = assignment.name,
				}
			end
		end
		for index = 1, parsed:declarationCount() do
			local declaration = parsed:declarationAt(index)
			local name = declaration:name() --[[@as string]]
			-- `function math.floor()` is a field of the table `math` describes, so it belongs to
			-- the class that table is.
			local globalName, field = name:match("^([%w_]+)[%.:]([%w_]+)$")
			local owner = globalName and backing[globalName]
			if owner and not classFields[owner] then classFields[owner] = {} end
			local params, returned, generics, constraints, predicates, overloads, flags =
			signatureOf(parsed, file, declaration:start(), declaration:anchorIndex())
			---@cast overloads string[]
			---@cast flags table<string, boolean>
			-- A definition file may write its types inline — `function f(x: number): string` — and
			-- the definitions a document is read through are read the same way.
			local valueIdx = declaration:valueIndex()
			if valueIdx and parsed:is(valueIdx, AST_FLAG.FUNCTION) then
				params, returned = withInline(params, returned, generics, constraints, parsed, valueIdx)
			end
			if owner and field then
				classFields[owner][field] = {
					isFunction = declaration:isFunction() or (valueIdx ~= nil and parsed:kind(valueIdx) == AST_KIND["function"]),
					isMethod = valueIdx ~= nil and parsed:is(valueIdx, AST_FLAG.METHOD),
					params = params, returns = returned, generics = generics, constraints = constraints,
					predicates = predicates, overloads = overloads,
					doc = documentationOf(parsed, declaration:anchorIndex()),
					deprecated = flags.deprecated, nodiscard = flags.nodiscard, async = flags.async,
				}
			end
			if declaration:qualifier() == "global" then
				prepared.globalNames[name] = true
			end
			if #params > 0 or returned or #predicates > 0 or #overloads > 0
			or flags.deprecated or flags.nodiscard or flags.async then
				-- A global the definitions declare, remembered by name: the signatures are reached through the
				-- document's own table, so a pass asking whether a name is known cannot iterate it.
				if not name:find("[%.:]") then
					prepared.globalNames[name] = true
				end
				prepared.signatures[name] = {
					params = params, returns = returned, generics = generics,
					constraints = constraints, predicates = predicates, overloads = overloads,
					values = annotationValues(returned),
					doc = documentationOf(parsed, declaration:anchorIndex()),
					deprecated = flags.deprecated, nodiscard = flags.nodiscard, async = flags.async,
				}
				if returned and returned.type and not next(generics) then
					-- A generic return is known only once the arguments are, so it is left out: a recorded `T` would
					-- be cached as the answer and never revisited. The call is bound at the call site instead.
					local spread = returned.type:sub(-3) == "..."
					local bare = returned.type:gsub("%.%.%.$", "")
					pendingReturns[#pendingReturns + 1] = { name = name, text = bare }
					-- `---@return integer ...` gives that type to every name of `local a, b, c = f()`,
					-- not only to the first: the later positions need to know it is a spread.
					if spread then prepared.returnsSpread[name] = true end
				end
			end
		end
	end

	local resolveAll = doc.classes.resolver(prepared)
	for _, entry in ipairs(pendingGlobals) do
		local held = declaredTypeFor(entry.parsed, entry.file, entry.drafted, resolveAll)
		if held ~= nil then prepared.globalTypes[entry.name] = held end
	end
	for _, entry in ipairs(pendingReturns) do
		prepared.returns[entry.name] = types.parse(entry.text, resolveAll)
	end
	for className, fields in pairs(classFields) do
		---@cast className string
		for field, entry in pairs(fields) do
			---@cast field string
			if entry.isFunction then
				-- A generic in a stdlib signature is a variable the call binds: keeping `T` here
				-- is what lets `table.sort(list, fn)` hand `fn` the element type of `list`.
				local local_ = withGenerics(entry.generics, entry.constraints, resolveAll, true)
				local params, isVariadic, variadic = {}, false, nil
				for _, annotation in ipairs(entry.params) do
					if annotation.name == "..." then
						isVariadic = true
						variadic = annotation.type and parseType(annotation.type, local_) or nil
					else
						params[#params + 1] = annotation.type
						and parseType(annotation.type, local_) or types.UNKNOWN_TYPE
					end
				end
				local returned = entry.returns and entry.returns.type
				local bare = returned and (returned:gsub("%.%.%.$", "")) or nil
				local fnType = types.fn(params,
				(bare and parseType(bare, local_)) or types.ANY_TYPE, isVariadic, nil, variadic)
				-- A definition method can name several results (`buf:reserve` gives a pointer and
				-- a length); the call sites take the second and later from `values`.
				local writtenValues = annotationValues(entry.returns) or {}
				if #writtenValues > 0 then
					local values = {}
					for index, text in ipairs(writtenValues) do
						local value = text:gsub("%.%.%.$", "")
						values[index] = parseType(value, local_) or types.UNKNOWN_TYPE
						if text:sub(-3) == "..." then fnType:setFlag(FLAG.SPREAD, true) end
					end
					fnType:setValues(values)
					fnType:setReturns(values[1])
				end
				fnType:setGenerics(entry.generics)
				fnType:setConstraints(entry.constraints)
				-- A definition declared with `:` leaves its receiver out of the parameters the way a
				-- workspace method does; a `:` call must not fill a parameter it never named.
				fnType:setFlag(FLAG.IMPLICIT_SELF, entry.isMethod == true)
				-- A definition writes a library method as a plain function whose first parameter is
				-- the subject: `function string.find(s, pattern)` is read as `s:find(pattern)`. The
				-- receiver fills that parameter, and a predicate about a later one has to be read
				-- from the argument at the position the receiver shifted.
				fnType:setFlag(FLAG.RECEIVER, entry.isMethod ~= true)
				-- A definition may state what a call proves about one of its arguments, and a
				-- call through the field needs that as much as a plain call does.
				fnType:setPredicates(indexedPredicates(entry.params, entry.predicates))
				-- The markers a call site acts on travel with the callable, whether it was reached
				-- by name or through the class field it is stored as.
				fnType:setFlag(FLAG.DEPRECATED, entry.deprecated == true)
				fnType:setFlag(FLAG.NODISCARD, entry.nodiscard == true)
				fnType:setFlag(FLAG.ASYNC, entry.async == true)
				-- The overloads a definition writes are call shapes, and their returns are what a
				-- matching call gets: `file:read("*a")` is a string even though the primary return
				-- is `any`, because the mode decided it. Kept on the callable so an analysis can
				-- select one at the call site without re-reading the definition.
				if entry.overloads and #entry.overloads > 0 then
					local shapes = {}
					for _, written in ipairs(entry.overloads) do
						local shape = parseType(written, resolveAll)
						if shape and shape:kind() == KIND.fn then shapes[#shapes + 1] = shape end
					end
					if #shapes > 0 then fnType:setOverloads(shapes) end
				end
				doc.classes.evolve(prepared, className, field, fnType)
				-- The annotations stay reachable from the type they built, so a call through the field is checked
				-- and bound exactly as a call to a named function is.
				prepared.fields[fnType] = entry
			end
		end
	end

	return prepared
end

--- The metamethods Lua has, and how many arguments each is handed besides the value it was found
--- on. A `table` entry may be a table rather than a function, which `__index` allows.
local METAMETHODS = {
	__index = { arity = 1, table = true }, __newindex = { arity = 1, table = true },
	__add = { arity = 2 }, __sub = { arity = 2 }, __mul = { arity = 2 }, __div = { arity = 2 },
	__mod = { arity = 2 }, __pow = { arity = 2 }, __idiv = { arity = 2 }, __concat = { arity = 2 },
	__eq = { arity = 2 }, __lt = { arity = 2 }, __le = { arity = 2 }, __band = { arity = 2 },
	__bor = { arity = 2 }, __bxor = { arity = 2 }, __shl = { arity = 2 }, __shr = { arity = 2 },
	__call = { arity = nil, table = false },
	__unm = { arity = 1 }, __len = { arity = 1 }, __bnot = { arity = 1 }, __tostring = { arity = 1 },
	-- Accepted but not wired to anything: LuaJIT ignores `__len` for tables and has no `__pairs`, and
	-- the bitwise operators are Lua 5.3, so a metatable may name them without the engine asking.
	__pairs = { arity = 1 }, __gc = { arity = 1 }, __close = { arity = 1 },
	__metatable = { value = true }, __mode = { value = true }, __name = { value = true },
}

--- The type a table declares for one of its fields, or nil when it declares none. The
--- difference matters: a class answers `mutable` for a field it never heard of, and that is not
--- a signature anyone wrote down.
--- A `---@type` rather than a `---@return`: the return is the same written either way, and the
--- reader is a function a caller outside this one reaches through a local.
---@type fun(held: lye.Type?, field: string): lye.Type?
local function declaredField(held, field)
	if not held then return nil end
	if held:kind() == KIND.union then
		for index = 1, held:memberCount() do
			local found = declaredField(held:memberAt(index), field)
			if found then return found end
		end
		return nil
	end
	-- A pointer reads and writes the fields of what it points at: `p.x` is the struct's field,
	-- and a write through the pointer lands in the same place.
	if held:kind() == KIND.class and held:name() == "ffi.ptr" and held:argCount() > 0 then
		local found = declaredField(held:argAt(1), field)
		if found then return found end
	end
	local found = held:field(field)
	if found then return found end
	-- A class that declares an index signature says every other string field is that type, and a
	-- write to one is as sound as a read: `---@field [string] any` is how a proxy table says it
	-- holds arbitrary keys, and `t.answer = 1` is a write the proxy's `__newindex` computes.
	local indexed = held:indexed()
	if indexed and (indexed.key == "string" or indexed.key == "any") then return indexed.type end
	return nil
end

--- A field only the class's parents declare, when a method written here shadows it.
---@param held lye.Type?
---@param field string
local function inheritedField(held, field)
	if not held then return nil end
	if held:kind() == KIND.union then
		for index = 1, held:memberCount() do
			local found = inheritedField(held:memberAt(index), field)
			if found then return found end
		end
		return nil
	end
	if held:kind() ~= KIND.class then return nil end
	for index = 1, held:parentCount() do
		local parent = held:parentAt(index)
		local found = declaredField(parent, field) or inheritedField(parent, field)
		if found then return found end
	end
end

--- Whether a write may give this class a field. A class the document declares is the program's
--- own type and grows as its code writes it. A class a plugin declared — a cdef's struct — is a
--- promise about a layout, and a class the definitions declare is a library's: neither grows.
---@param held lye.Type
---@return boolean
local function learnableClass(held)
	if not held:flag(FLAG.FROM_DOCUMENT) then return false end
	local raw = held:raw()
	return raw == nil or not (type(raw) == "table" and raw.sealed)
end

--- Whether a class itself declares a field: a `---@field` above it, or an index signature that
--- already says what every field of it is. A field a write learned is present on the type but not
--- declared, so a later write joins it rather than being refused or replacing it.
---@param held lye.Type
---@param field string
---@return boolean
local function declaredOnClass(held, field)
	local indexed = held:indexed()
	if indexed and (indexed.key == "string" or indexed.key == "any") then return true end
	local raw = held:raw()
	if type(raw) ~= "table" then return false end
	local fields = raw.fields
	if type(fields) ~= "table" then return false end
	for _, declared in ipairs(fields) do
		if type(declared) == "table" and declared.name == field then return true end
	end
	return false
end

--- `local x = assert(expr)` holds `expr`'s own type with the falsy values removed. The
--- declaration was typed before the expression settled, and what refinement reached belongs to the
--- call, not to the copy the declaration kept. Read it once more once typing has finished, so a
--- read of the name and an inline use of the same expression agree — and a value still being
--- worked out stays the placeholder it is rather than settling as unknown.
---@param variables lye.analyzer.Variable[]
---@param inferCtx lye.infer.Context
---@param only table<lye.analyzer.Variable, boolean>? the names typed this run; a reused item's
--- names were seeded and their nodes are not read again here
function analyzer.refreshAssertValues(variables, inferCtx, only)
	for _, variable in ipairs(variables) do
		if only == nil or only[variable] then
			local declaration = variable.declaration
			local valueIdx = declaration:valueIndex()
			local fresh = valueIdx and infer.assertResult(inferCtx, valueIdx) or nil
			if fresh ~= nil then
				local position = declaration:valuePosition() or 1
				if position > 1 then fresh = infer.valuesAt(inferCtx, valueIdx, position) end
				variable.initializer = fresh
				if deps then shadow.touch(variable) end
			end
			for _, assignment in ipairs(variable.assignments) do
				local written = assignment.valueIdx
				if written == valueIdx then
					if fresh ~= nil then assignment.type = fresh end
				else
					local asserted = written and infer.assertResult(inferCtx, written) or nil
					if asserted ~= nil then
						local position = assignment.valuePosition or 1
						assignment.type = position > 1
							and infer.valuesAt(inferCtx, written, position) or asserted
					end
				end
			end
		end
	end
end

--- A metatable is a table of metamethods, and Lua has a fixed list of them. Everything Lua will
--- ask it for has to be a function of the shape the operation calls it with, or the metatable
--- promises something the engine cannot do — which is worth saying before it happens at runtime.
---@param self lye.analyzer.Result
---@param parsed lye.Tree
---@param metatable lye.Type?
---@param held lye.Type? the value the metatable is being set on
---@param nodeIdx integer the argument, so a fault is reported where it was written
local function checkMetatable(self, parsed, metatable, held, nodeIdx)
	if not metatable then return end
	local metatableKind = metatable:kind()
	if metatableKind ~= KIND.object and metatableKind ~= KIND.class then return end
	local start, stop = parsed:start(nodeIdx), parsed:stop(nodeIdx)
	for index = 1, metatable:fieldCount() do
		local name, fieldType = metatable:fieldAt(index)
		if name:sub(1, 2) == "__" then
			local known = METAMETHODS[name]
			local report, severity = nil, 1
			if not known then
				-- A hint, not an error: a metatable is a table like any other, and a library may keep its own key
				-- in one. Lua will never ask for it, which is worth knowing and is not a mistake.
				report, severity = string.format("`%s` is not a metamethod Lua has", name), 3
			elseif not known.value then
				-- Whether a metamethod is a function of the right shape is the `lye.Metatable` constraint's
				-- business. This checks what the annotation cannot know: the value it is being set on.
				local isFunction = fieldType:kind() == KIND.fn
				if isFunction and known.arity and held then
					-- The value the metatable is set on is the first argument the engine passes.
					-- The second is the other operand of an expression written later, so it is not
					-- this call's to compare. A method written with `:` does not name its receiver
					-- at all, and one that names the metatable's own class is a promise about the
					-- values that constructor makes: the fields it adds after `setmetatable` are
					-- not on the literal yet.
					local wanted = not fieldType:implicitSelf() and fieldType:paramCount() >= 1
						and fieldType:paramAt(1) or nil
					if wanted ~= nil and wanted ~= metatable and types.mismatch(wanted, held, name) then
						report = string.format("`%s` takes %s as argument 1, but it is set on %s",
							name, types.display(wanted), types.display(held))
					end
				end
			end
			if report then
				self.diagnostics[#self.diagnostics + 1] = {
					message = report, severity = severity, code = "metamethod",
					start = start, stop = stop,
				}
			end
		end
	end
end

--- A write whose base or value is still a placeholder is worth one more round: the round that
--- follows retypes the document and may settle it. A write that still waits after a round has
--- already retyped everything will not settle by being asked again, so it does not keep the
--- settle loop alive. Without this a single write through an untyped parameter ran the loop to its
--- cap on every document, retyping it three times for the same answer. Keyed by the analysis it
--- belongs to; the keys are weak, so a result that leaves keeps nothing.
---@type table<lye.analyzer.Result, table<integer, boolean>>
local shapeWaitsByResult = setmetatable({}, { __mode = "k" })

--- Whether every type a walk from `held` reaches is settled. A mutable placeholder is the only
--- type a later pass rewrites in place (`types.promote` refuses anything else), and the interface
--- hook publishes the module type while the checks are about to read it: an interface holding one
--- is not published early, because a check could promote it after the caller serialized it. An
--- `unknown` or `any` that is not a placeholder is a final answer, so it does not hold the module
--- back. Conservative by design — a false answer only delays the publication to the unit's end.
---@param held lye.Type?
---@return boolean
function analyzer.interfaceSettled(held)
	if held == nil then return true end
	---@type lye.Type[]
	local pending = { held }
	local seen = {}
	local walked = 0
	while walked < #pending do
		walked += 1
		local current = pending[walked]
		local key = current:key()
		if not seen[key] then
			seen[key] = true
			if current:isMutable() then return false end
			---@param value unknown
			local function push(value)
				---@type lye.Type?
				local nextType = types.asType(value)
				if nextType then pending[#pending + 1] = nextType end
			end
			-- Every slot is asked whatever the kind is: the read is a row field, and a walk that
			-- dispatches on the kind would have to enumerate the kinds that carry each slot. A
			-- slot the kind does not use reads nil, which `push` ignores.
			push(current:element())
			push(current:object())
			push(current:indexKey())
			push(current:check())
			push(current:extends())
			push(current:thenType())
			push(current:elseType())
			push(current:source())
			push(current:mappedValue())
			push(current:left())
			push(current:right())
			push(current:returns())
			push(current:variadic())
			push(current:metatable())
			local indexed = current:indexed()
			if indexed then
				push(indexed.keyType)
				push(indexed.type)
			end
			local fieldCount = current:fieldCount()
			for index = 1, fieldCount do
				local _, fieldType = current:fieldAt(index)
				push(fieldType)
			end
			local memberCount = current:memberCount()
			for index = 1, memberCount do push(current:memberAt(index)) end
			local paramCount = current:paramCount()
			for index = 1, paramCount do push(current:paramAt(index)) end
			local valueCount = current:valueCount()
			for index = 1, valueCount do push(current:valueAt(index)) end
			local overloadCount = current:overloadCount()
			for index = 1, overloadCount do push(current:overloadAt(index)) end
			local argCount = current:argCount()
			for index = 1, argCount do push(current:argAt(index)) end
			local parentCount = current:parentCount()
			for index = 1, parentCount do push(current:parentAt(index)) end
			local partCount = current:partCount()
			for index = 1, partCount do push(current:partAt(index)) end
		end
	end
	return true
end

--- Apply one indexed write to a shape it may grow: an inferred list takes the value into its
--- element, an inferred table into its index signature. `word` is the key's kind as a signature
--- names it, `key` the key's own type, `value` the widened value and `literalValue` the literal it
--- was before widening. A module function rather than a closure per write: one made inside the
--- write loop was the costliest trace abort of a check.
---@param held lye.Type
---@param word string
---@param key lye.Type?
---@param value lye.Type
---@param literalValue lye.Type?
---@return boolean changed
local function applyIndexWrite(held, word, key, value, literalValue)
	local kind = held:kind()
	if kind == KIND.array and held:isInferred() then
		local element = held:element()
		local nextType = types.combine(element, value)
		-- The literals the constructor wrote are kept for a declared element union, and a write
		-- that stores a non-literal opens the set: the list is no longer made only of them.
		if literalValue ~= nil and not held:isLiteralIndexedPoisoned() then
			local literalIndexed = types.asType(held:literalIndexed())
			held:setLiteralIndexed(literalIndexed ~= nil
				and types.combine(literalIndexed, literalValue) or literalValue)
		else
			held:setLiteralIndexed(nil)
			held:setFlag(FLAG.LIT_INDEXED_POISONED, true)
		end
		if nextType == element then return false end
		held:setElement(nextType)
		-- A write makes the list one type at every position again: what was written at one
		-- index is no longer the value the constructor put there.
		held:setPositions(nil)
		return true
	end
	if kind ~= KIND.object or not held:isInferred() then return false end
	local previous = held:indexed()
	-- An integer key written into a string-keyed table is another key of the same map, not
	-- the end that makes it a list: keeping the string signature is what `pairs` and a
	-- bracket read report.
	local indexedKey = word
	if previous and previous.key ~= word
	and (previous.key == "string" or word == "string") then
		indexedKey = "string"
	end
	local nextType = previous ~= nil and types.combine(previous.type, value) or value
	-- The literal the write stored is kept beside the widened signature while every write
	-- is a literal: a declared map `table<string, integer|false>` promises those values,
	-- and the values written are what has to fit it. A non-literal write opens the set.
	if literalValue ~= nil and not held:isLiteralIndexedPoisoned() then
		local literalIndexed = types.asType(held:literalIndexed())
		if literalIndexed ~= nil then
			held:setLiteralIndexed(types.combine(literalIndexed, literalValue))
		else
			held:setLiteralIndexed(literalValue)
		end
	else
		held:setLiteralIndexed(nil)
		held:setFlag(FLAG.LIT_INDEXED_POISONED, true)
	end
	if previous ~= nil and previous.type == nextType and previous.key == indexedKey then return false end
	-- The key type is what a reader needs to see when the key is not one word: a union of
	-- keys has no single word of its own.
	held:setIndexed(indexedKey, indexedKey == word and key or nil, nextType)
	held:setPositions(nil)
	return true
end

---@param source string
---@param prepared lye.analyzer.Prelude? what the definitions declare
---@param elsewhere table<string, boolean|lye.Type>? what other files declare: the name alone as a typo guard, the type where a caller can build one
---@param modules (fun(name: string, at: integer?): lye.Type?)? what `require("name")` is, when the caller can
--- find the file: the analyzer reads the document it is given, and a module lives elsewhere
---@param resume lye.parser.Resume? what the previous parse of this document kept, when the
--- text before the change is unchanged — a keystroke then re-reads one statement, not the file
---@param cachedAnnotations lye.doc.File? annotations already parsed for a batch check
---@param isModuleOnly boolean? the document is read for what `require` gives back, so its own
--- diagnostics are nobody's to report and the passes that only build them are left out
---@param isDefinition boolean? the document declares a library rather than an implementation
---@param plugins lye.plugin.Spec[]? the plugins this document is read with; nil means the ones lye
--- ships, and an empty list means none. A plugin contributes classes, aliases and the types of the
--- calls and fields only it understands — the ffi dialect is one.
---@param report fun(message: string)? where a plugin's fault is written, when the caller has a log
---@param options lye.analyzer.Options? the document's URI, what the previous analysis kept, and
--- where the counters go. `incremental = false`, or `LYE_INCREMENTAL=0`, is the cold path: any
--- resume and the previous result are ignored.
local function analyze(source, prepared, elsewhere, modules, resume, cachedAnnotations, isModuleOnly,
	isDefinition, plugins, report, options)
	assert(type(source) == "string", "analyzer.analyze expects a string")

	local counters = options and options.counters
	local incremental = options and options.incremental
	if incremental == nil then incremental = os.getenv("LYE_INCREMENTAL") ~= "0" end
	if not incremental then
		-- The cold path, regardless of what the caller kept: no resume, and later no item reuse.
		resume = nil
	elseif not resume and options and options.previous and options.from then
		-- The caller did not derive one itself, so the previous tree and the edit's start say
		-- where a parse may carry on from.
		resume = Parser.resumeAt(options.previous.parser, options.from)
	end

	-- Timing is only collected when the caller hands a table over: the cold path must not pay an
	-- os.clock per phase. `mark` is a closure, but one the counters path asked for.
	---@type fun(name: string)
	local mark
	---@type number
	local started
	if counters then
		counters.parse, counters.annotations, counters.namespace, counters.scopes = 0, 0, 0, 0
		counters.typing, counters.typing2, counters.checks, counters.dedupe = 0, 0, 0, 0
		-- Counts, not seconds, for the three a timing mark prints: an item count, what was reused
		-- and what had to be looked at again. The timings live under the names that say so.
		counters.items, counters.reused, counters.retyped = 0, 0, 0
		counters.retypedItems, counters.rebased, counters.conservative = 0, 0, 0
		counters.invalidated = 0
		counters.itemsTime, counters.reuseTime = 0, 0
		-- Cache work: a parsed text reused, a resolver lookup reused, a namespace read kept.
		counters.typeHits, counters.typeMisses = 0, 0
		counters.namespaceReused = 0
		started = os.clock()
		---@type table<string, number>
		local collection = counters
		---@param name string
		function mark(name)
			collection[name] = os.clock() - started
			started = os.clock()
		end
	end
	---@type lye.Tree
	local parsed = Parser.new(source, resume, isDefinition):parse()
	if counters then mark("parse") end
	-- The declarations this analysis writes for statements the parser made no declaration for — an
	-- assignment or a table field written as a function, a global the program assigns. Their ids are
	-- negative so they never collide with a tree row, and one registry holds them all.
	local declarations = syntheticDeclarations(parsed)
	local annotations = cachedAnnotations or doc.parse(source, parsed.tokens)
	---@cast annotations lye.doc.File
	if counters then mark("annotations") end
	-- The manifest is what item reuse is decided from, so it is built before typing rather than
	-- after it: a keystroke asks which items changed before it knows what any of them mean.
	local itemTree = items.build(source, parsed, annotations, options and options.uri)
	if counters then mark("itemsBuild") end

	-- What other files declare, read once per name: the resolver reaches it directly, so the
	-- recording has to sit in that lookup rather than in this file's own fallback alone. It is
	-- index-only: a consumer may ask for a name, never iterate it.
	local declarationNames = {}
	local foreignNames = {}
	-- A name is read many times while a document is typed, and the table it is read from is
	-- usually a chain of layers rather than a plain map. One memo per analysis keeps a name from
	-- walking that chain on every read; nothing writes to `elsewhere` while this analysis runs.
	local missing = {}
	local foreign = {}
	---@param name string
	local function foreignLookup(name)
		local held = foreign[name]
		if held == nil then
			held = (elsewhere and elsewhere[name]) or missing
			foreign[name] = held
		end
		if held == missing then return nil end
		return held --[[@as boolean|lye.Type]]
	end
	---@param _ table<unknown, unknown>
	---@param name string
	local function elsewhereAt(_, name)
		local held = foreignLookup(name)
		local found = types.isType(held)
		if found then declarationNames[name] = true end
		foreignNames[name] = found
		return held
	end
	local elsewhereProxy
	if elsewhere then
		elsewhereProxy = setmetatable({}, { __index = elsewhereAt })
	end
	-- The names `require` is handed, recorded even when the callback has no answer for them, and
	-- the answers themselves: a module's type says what its exported functions prove, and asking
	-- the callback again to read it would make it do its work twice.
	local requiredModules = {}
	---@type table<string, lye.Type>
	local moduleTypes = {}
	-- The platform comparisons are read against: what the caller named, and the host when it named
	-- nothing. Its digest is part of the reuse key, because a branch that was inactive under one
	-- target may be active under another. Built before the closures below so they capture this
	-- value rather than a result that does not exist yet.
	---@type lye.platform.State
	local platformState = require("lye-analyzer.platform").state(options and options.target)

	-- What this file declares, so a class name or an alias in an annotation means what it says. The
	-- classes and aliases of one annotation digest are read once and shared; the tables a resolver
	-- writes to while it works — `evolved` and `built` — are this analysis's own, so a method or a
	-- class type one analysis grows is never handed to the next.
	local annotationDigest = reuse.annotationsDigest(source, annotations)
	local namespace, namespaceReused = memo.namespace(annotations, annotationDigest, prepared)
	-- Methods declared in other files are part of their classes. The caller that read the
	-- workspace hands them over; this analysis seeds them before a class type is built, so a
	-- reader in one file sees a method another file declares. A method declared here replaces the
	-- seeded placeholder below.
	if options and options.methods then
		local evolved = namespace.evolved
		if not evolved then
			evolved = {}
			namespace.evolved = evolved
		end
		for className, fields in pairs(options.methods) do
			local held = evolved[className]
			if not held then
				held = {}
				evolved[className] = held
			end
			for method, fn in pairs(fields) do
				if held[method] == nil then held[method] = fn end
			end
		end
	end
	if counters then counters.namespaceReused = namespaceReused and 1 or 0 end
	---@param node lye.Node
	local function calledName(node) return callName(parsed, node:index()) end

	-- What the plugins this document is read with contribute to its types. The ffi plugin is what
	-- turns an `ffi.cdef` block into classes and aliases, so a workspace that turns it off reads
	-- the same file without them. The annotations are merged before the namespace is resolved;
	-- `attach` is called afterwards with the resolver, so a contributed type and a declared one
	-- agree about what a name means.
	local specs = plugins or defaultPlugins()
	local contributions = plugin.types(specs, {
		uri = options and options.uri, root = options and options.root,
		source = source, text = source, parsed = parsed, annotations = annotations,
		callName = calledName, moduleOf = modules,
	}, report or function() end)
	local pluginDiagnostics = {}
	local contributedDeclarations = false
	for _, contribution in ipairs(contributions) do
		local contributed = contribution.types
		---@cast contributed lye.analyzer.Contribution
		local files = contributed.annotations or {}
		if #files > 0 and not contributedDeclarations then
			-- A contribution writes into the namespace by assignment, so it gets tables of its own
			-- rather than the shared read of this document's annotations.
			contributedDeclarations = true
			memo.writable(namespace)
		end
		for _, file in ipairs(files) do
			local from = doc.classes.read(file)
			---@cast from lye.doc.Namespace
			for name, class in pairs(from.classes) do
				-- A class a plugin declared is not a class the program builds: a member a cdef's
				-- struct did not declare is a mistake, not a field a write adds.
				class.sealed = true
				-- A block that only referred to a name writes a class for it with no members — the
				-- layout belongs to the block that defined it, and the reference landing on top
				-- threw that away: `struct termios` mentioned by a function declaration in a third
				-- cdef read as having no fields at all.
				local held = namespace.classes[name]
				if not held or #class.fields > 0 then namespace.classes[name] = class end
			end
			for name, alias in pairs(from.aliases) do namespace.aliases[name] = alias end
		end
		for _, entry in ipairs(contributed.diagnostics or {}) do
			pluginDiagnostics[#pluginDiagnostics + 1] = entry
		end
	end

	-- What the previous analysis can answer without looking at this text again: a keystroke inside a
	-- function leaves the annotations, the module-level skeleton, the plugins, the declarations and
	-- the module answers where they were.
	local reuseEnabled = options ~= nil and options.reuse == true
	---@type lye.analyzer.Result?
	local previous
	if incremental and reuseEnabled and options then previous = options.previous or nil end
	if previous and not (previous.parser and previous.parser.source and previous.items) then previous = nil end
	local previousKeys = previous and previous.keys or nil
	local pluginsDigest = reuse.pluginsDigest(specs)
	local fixedWorld = previous ~= nil and previousKeys ~= nil
	and previousKeys.annotations == annotationDigest
	and previousKeys.plugins == pluginsDigest
	and previousKeys.declarationsVersion == (options and options.declarationsVersion)
	and previousKeys.modulesVersion == (options and options.modulesVersion)
	and previousKeys.target == require("lye-analyzer.platform").digest(options and options.target)
	and previous.items.skeletonHash == itemTree.skeletonHash
	local region = previous and reuse.region(previous.parser.source, source) or nil
	local own = doc.classes.resolver(namespace, elsewhereProxy)
	if counters then mark("namespace") end
	-- A name this file does not declare may be one that another file does, and the caller is the
	-- one that can say so. When it hands over what the name *is* — the alias body, the class — that
	-- answer is used as it stands: `---@param t lye.Type` in one file means the same thing as it
	-- means in the file that declares it, and reading it as a bare name instead makes every argument
	-- of that parameter disagree with it.
	---@param text string
	---@return lye.Type?
	local function resolve(text)
		local found = own(text)
		if found then return found end
		local foreign = elsewhereProxy and elsewhereProxy[text]
		if types.isType(foreign) then return foreign end
	end
	-- Every parsed type is this analysis's own and is dropped with it: a table kept from an earlier
	-- analysis would share differently than a fresh reading, and `serial.write` writes by identity.
	-- The cache is keyed by the resolver, and a resolver is made per analysis.
	memo.bind(resolve, counters)

	-- What each plugin answers about this document, now that the namespace is complete. The ffi
	-- plugin's `ffi.new("Vec")`, `ffi.C` and callback signatures are all read here rather than by
	-- the analyzer, and a workspace that turns it off reads none of them.
	---@type lye.plugin.TypeProviders[]
	local providers = {}
	---@type table<integer, lye.Type>
	local callbackReturns = {}
	for _, contribution in ipairs(contributions) do
		local contributed = contribution.types
		---@cast contributed lye.analyzer.Contribution
		local attach = contributed.attach
		if attach then
			local provided = attach(resolve)
			if provided then
				table.insert(providers, provided)
				for index, returned in pairs(provided.callbackReturns or {}) do
					---@cast returned lye.Type
					if callbackReturns[index] == nil then callbackReturns[index] = returned end
				end
			end
		end
	end

	--- What a declaration's own annotation did not say, as a plugin that knows the construct does.
	---@param declaration lye.Declaration
	local function providerParameter(declaration)
		for _, provided in ipairs(providers) do
			if provided.parameter then
				local held = provided.parameter(declaration)
				---@cast held lye.Type?
				if held then return held end
			end
		end
	end

	--- What a call to a construct a plugin knows is worth; the first answer wins.
	---@param index integer a call node
	local function providerCall(index)
		local node = parsed:node(index)
		for _, provided in ipairs(providers) do
			if provided.call then
				local held = provided.call(node)
				---@cast held lye.Type?
				if held then return held end
			end
		end
	end

	-- Declared returns are needed while typing declarations, and a `@return` belongs to the
	-- declaration below it, so this is resolved from the annotations alone.
	local returns = {}
	---@cast returns table<string, lye.Type>
	if prepared then
		-- Reached rather than copied, like the namespace: a returned type the document does not
		-- name itself is read from what the definitions already built.
		setmetatable(returns, { __index = prepared.returns })
	end
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local _, returned, generics, constraints =
			signatureOf(parsed, annotations, declaration:start(), declaration:anchorIndex())
		if returned and returned.type then
			-- The return of a generic function is a type variable too: `@generic T` with
			-- `@return T` says the function returns whatever it was given.
			returns[declaration:name() --[[@as string]]] = parseType(returned.type,
			withGenerics(generics, constraints, resolve))
		end
	end

	if counters then mark("returnSetup") end
	-- `self` is the result this function builds; the closures above read the platform state
	-- directly rather than through it.
	local self = {
		parser = parsed, variables = {}, byStart = {}, diagnostics = {}, doc = annotations,
		signatureOfDeclaration = {},
		analysisId = nextAnalysisId,
		-- A definition file — one marked `---@meta`, or named `.d.lua` — declares a library: what it
		-- writes is the whole of a function, so the checks that read a body have nothing to read.
		isDefinition = isDefinition or (type(annotations) == "table" and annotations.isDefinition) or false,
		methodsComplete = options ~= nil and options.methods ~= nil,
		-- A condition is read through the same resolver as an annotation: a predicate names a type
		-- the flow solver has to be able to parse when it inverts the condition.
		resolve = resolve,
	}
	nextAnalysisId += 1
	---@cast self lye.analyzer.Result
	self.platformState = platformState
	-- What plugins answer about this document after it is typed: `ffi.C`, a call that names a C
	-- type, a callback's parameters. Kept on the result because a field read is asked long after
	-- the analysis returns.
	self.providers = providers
	-- A contribution's problems were collected with their offsets already mapped into the
	-- document, so they are added to this list here rather than where they were found.
	for _, problem in ipairs(pluginDiagnostics) do
		self.diagnostics[#self.diagnostics + 1] = problem
	end

	-- A name an annotation writes has to mean something: the definitions, this file's classes and
	-- aliases, its generics and the names other files declare are what a name may be. What other
	-- files declare is read through this table rather than copied into it: a batch has a few
	-- thousand such names, and the copy was paid once per analysis.
	-- The unknown-name check reads this table too, and a name an open buffer adds there changes
	-- what the module came to. It goes through the recording lookup for the same reason the type
	-- resolver does: a persisted module answer has to be keyed by every name it asked for.
	---@param _ table<string, unknown>
	---@param name string
	local function declaredAt(_, name) return elsewhereAt(_, name) end
	local declared = elsewhere and setmetatable({}, { __index = declaredAt }) or {}
	-- `annotations` is the parsed doc file; the annotations themselves are on it. Reading it as the
	-- list silently sees nothing at all.
	---@type lye.doc.Annotation[]
	local list = annotations.annotations

	--- `---@class Box<T>` and `---@alias List<T> T[]` carry their parameters in front of the type,
	--- in brackets. They are names a file may use, not part of what it says.
	---@param text string
	---@return string? params the text between the brackets
	---@return string rest what follows them
	local function splitParams(text)
		if text:sub(1, 1) ~= "<" then return nil, text end
		local depth = 0
		for index = 1, #text do
			local char = text:sub(index, index)
			if char == "<" then
				depth += 1
			elseif char == ">" then
				depth -= 1
				if depth == 0 then return text:sub(2, index - 1), text:sub(index + 1) end
			end
		end
		return nil, text
	end

	for _, annotation in ipairs(list) do
		if annotation.tag == "generic" then
			if annotation.name then declared[annotation.name] = true end
			-- `---@generic T: table, V` limits each name; the names are what may be used.
			for word in (annotation.text or ""):gmatch("[%a_][%w_]*") do declared[word] = true end
		elseif annotation.tag == "class" or annotation.tag == "alias" then
			local params = splitParams(annotation.typeText or "")
			for _, name in ipairs(doc.classes.readParams(params or "")) do declared[name] = true end
		end
		-- A signature may declare parameters of its own — `fn<T>(x: T) -> T` — and those names are
		-- declared by the signature, not typos in the file.
		for angle in (annotation.typeText or ""):gmatch("[%a_]+%s*<([^<>]*)>") do
			for word in angle:gmatch("[%a_][%w_]*") do declared[word] = true end
		end
	end
	-- A declaration may write its generics in front of its own parameter list — `function f<T>(x: T)`
	-- — and they are declared the same way, by the declaration rather than by an annotation.
	for index = 1, parsed:declarationCount() do
		local valueIdx = parsed:declarationAt(index):valueIndex()
		local written = valueIdx and parsed:inlineGenerics(valueIdx) or ""
		for word in written:gmatch("[%a_][%w_]*") do
			declared[word] = true
		end
	end
	-- Which annotations say something about a type, and where in what they write the type is: a
	-- parent after a colon, a cast's direction, a generic's limit, or an `is` proof.
	local MEANS_A_TYPE = {
		param = true, field = true, ["return"] = true, type = true, cast = true, as = true,
		overload = true,
		alias = true, class = true,
	}

	-- The names an annotation writes that mean nothing here, filled in by `unknownName` as a type
	-- is read: one closure asks for the whole document rather than one per annotation.
	---@type string[]?
	local missing
	---@param name string
	---@return lye.Type?
	local function unknownName(name)
		-- `Box<string>` and `lye.Metatable<table>` are the class they name, and a trailing `*` is the
		-- `file*` marker. What is left has to look like a name: a description is prose, not a typo.
		local base = (name:match("^([^<]+)") or name):gsub("%s+$", "")
		-- `handle*` is a class whose name carries the marker, and `file*` a class named
		-- `file`, so both spellings are the name the file may have declared.
		local bare = (base:gsub("%*$", ""))
		local isName = bare:match("^[%a_][%w_%.]*$") ~= nil
		if isName and not (namespace.classes[base] or namespace.aliases[base] or declared[base]
		or namespace.classes[bare] or namespace.aliases[bare] or declared[bare]) then
			missing = missing or {}
			missing[#missing + 1] = name
		end
		return nil
	end

	--- Whether the text written for a parameter is a value rather than a type: a number, a quoted
	--- string or a boolean, which is what a `const` parameter is given. An expression of literals
	--- counts, since `"a" .. "b"` is one string and `5 + 2` one number.
	---@param text string
	---@param kind string? the kind it has to be, `number` among them
	local function isValue(text, kind)
		local found = types.literalKind(text)
		return found ~= nil and (kind == nil or kind == found)
	end

	-- A `const` parameter takes a value, and what is written for it has to be one: `F<string, 5>`
	-- is what the marker asks for and `F<string, number>` is what it exists to refuse.
	local validationDiagnostics = {}
	-- A keystroke inside a body leaves every annotation where it was. The findings they produced
	-- are still the findings; only their offsets moved.
	local validationCopied = false
	if fixedWorld and previous and previous.validationDiagnostics and region then
		local candidate = {}
		local ok = true
		for _, entry in ipairs(previous.validationDiagnostics) do
			local start = entry.start
			local stop = entry.stop or start
			if start <= region.oldStop and stop >= region.oldStart then
				ok = false
				break
			end
			if start >= region.oldStop + 1 then
				start += region.delta
				stop += region.delta
			end
			candidate[#candidate + 1] = {
				message = entry.message, severity = entry.severity, start = start, stop = stop,
			}
		end
		if ok then
			validationDiagnostics = candidate
			validationCopied = true
		end
	end
	if not validationCopied then
		for _, annotation in ipairs(list) do
			local written = annotation.typeText
			---@type integer?
			local from = annotation.typeStart
			if written and from and MEANS_A_TYPE[annotation.tag] then
				for owner, argsText in written:gmatch("([%a_][%w_%.]*)%s*<([^<>]*)>") do
					---@cast owner string
					---@cast argsText string
					local held = namespace.classes[owner] or namespace.aliases[owner]
					local consts = held and held.consts
					if consts and next(consts) then
						local args = doc.classes.splitList(argsText)
						local argsAt = source:find(argsText, from, true)
						for index, param in ipairs(held.params or {}) do
							local given = args[index]
							if consts[param] and given and not isValue(given, held.constraints and held.constraints[param]) then
								local at = argsAt and source:find(given, argsAt, true)
								validationDiagnostics[#validationDiagnostics + 1] = {
									message = string.format(
									"`%s` is a const parameter, so it takes a literal %s rather than `%s`",
									param, (held.constraints and held.constraints[param]) or "value", given),
									start = at or annotation.start, stop = at and (at + #given - 1) or annotation.stop,
									severity = 1, code = "annotation",
								}
							end
						end
					end
				end
			end
		end

		for _, annotation in ipairs(list) do
			local written = annotation.typeText
			---@type integer?
			local from = annotation.typeStart
			if written and MEANS_A_TYPE[annotation.tag] then
				if annotation.tag == "class" or annotation.tag == "alias" then
					local _, rest = splitParams(written)
					if rest ~= written then
						if from then from = source:find(rest, from, true) else from = nil end
						written = rest
					end
				end
				if annotation.tag == "class" then
					local colon = written and written:find(":", 1, true)
					if colon then
						local rest = (written:sub(colon + 1):gsub("^%s+", ""))
						if from then from = source:find(rest, from, true) else from = nil end
						written = rest
					end
				elseif annotation.tag == "field"
				and (annotation.name == "private" or annotation.name == "protected"
				or annotation.name == "public") then
					-- `---@field private balance number`: the field's own name sits between the
					-- visibility and the type, so the type is what follows it.
					local rest = written and written:match("^%s*[%w_%.]+%s+(.*)$")
					if rest and from then from = source:find(rest, from, true) else from = nil end
					written = rest
				elseif annotation.tag == "cast" then
					-- `---@cast name +T`: the name comes first and the type follows the marker, so the
					-- name is stepped over here rather than read as a type nothing declares.
					local rest = written and written:match("^%s*[%w_%.]+%s+(.*)$")
					if rest then rest = (rest:gsub("^%s*[%+%-!%?]%s*", "")) end
					if rest and from then from = source:find(rest, from, true) else from = nil end
					written = rest
				elseif annotation.tag == "return" and written:find(" is ", 1, true) then
					written = nil
				end
			else
				written = nil
			end
			if written and written ~= "" and from then
				missing = nil
				types.parse(written, unknownName)
				---@type string[]
				local unknowns = missing or {}
				for _, name in ipairs(unknowns) do
					local at = source:find(name, from, true)
					validationDiagnostics[#validationDiagnostics + 1] = {
						message = string.format("unknown type `%s`", name),
						start = at or annotation.start, stop = at and (at + #name - 1) or annotation.stop,
						severity = 1, code = "annotation",
					}
				end
			end
		end

		if counters then mark("validation") end
	end
	for _, entry in ipairs(validationDiagnostics) do
		self.diagnostics[#self.diagnostics + 1] = entry
	end
	self.validationDiagnostics = validationDiagnostics

	---@type lye.infer.Context
	local inferCtx
	---@param name string
	---@param offset integer
	local function typeOfName(name, offset)
		local variable = lookupIn(scopeAt(self, offset), name, offset)
		if not variable then return types.mutable() end
		return typeAt(self, variable, offset)
	end

	-- The definitions' signatures are the floor: this file's own declarations land on top.
	---@type table<string, lye.analyzer.Signature>
	local signatures = {}
	if prepared then
		setmetatable(signatures, { __index = prepared.signatures })
	end
	-- The flow solver reads a condition's predicate through the signature, and a read may be typed
	-- as soon as an assignment is, which is before the checks are done.
	self.signatures = signatures
	-- The bodies that cannot come back are read from the statements alone, so they are known
	-- before any signature is built: a callable whose body always raises is `never` from the start.
	narrow.raisingOf(self)
	-- What a call is checked and bound against: the name it uses where it names one, and otherwise
	-- the annotations that built the type the callee holds.
	---@type table<lye.Type, lye.analyzer.Signature>
	local fieldSignatures = (prepared and prepared.fields) or {}
	-- A parameter belongs to the nearest function declared above it, which is what lets its
	-- `@param` type reach it. Declarations arrive in source order. A map keyed by a declaration
	-- uses its integer id: a tree row is positive, a synthetic this file writes is negative.
	---@type table<integer, integer>
	local paramOwner = {}
	---@type table<integer, lye.analyzer.Signature>
	local signatureOfDecl = {}
	---@type table<integer, boolean>
	local annotatedBodies = {}
	---@type table<integer, integer>
	local bodyOwner = {}
	-- The parameters a function declares, in order. A signature built from them has the arity the
	-- function has, so a call with the wrong number of arguments can be seen.
	---@type table<integer, integer[]>
	local declaredParams = {}
	-- An annotation may introduce a function through an assignment rather than a declaration:
	-- `decodeString = function(src, i)` with `---@param` above it is how a forward-declared local
	-- or a module field is written. The statement is not in `parsed.declarations`, so it is read
	-- as the function body it assigns, and its parameters join the owner map like any other.
	for at = 1, parsed:kindCount(AST_KIND.assignment) do
		local node = parsed:kindAt(AST_KIND.assignment, at)
		local valueIdx = parsed:valueIndex(node)
		if valueIdx and parsed:kind(valueIdx) == AST_KIND["function"] then
			local targetIdx = parsed:target(node)
			local name = targetIdx and writtenNameOf(parsed, targetIdx) or ""
			local synthetic = declarations:make({
				name = name, start = parsed:start(node), stop = parsed:stop(node), valueIdx = valueIdx,
				isFunction = true, anchorIdx = parsed:anchorIndex(node), depth = parsed:depth(node),
				qualifier = name:find("[%.:]") and "field" or "local",
			})
			local syntheticId = synthetic:index()
			local params, returned, generics, constraints, predicates, overloads, flags =
			signatureOf(parsed, annotations, synthetic:start(), synthetic:anchorIndex())
			---@cast overloads string[]
			---@cast flags table<string, boolean>
			if #params > 0 or returned or next(generics) or #predicates > 0 or #overloads > 0
			or flags.deprecated or flags.nodiscard or flags.async then
				bodyOwner[valueIdx] = syntheticId
				signatureOfDecl[syntheticId] = {
					params = params, returns = returned, generics = generics,
					constraints = constraints, predicates = predicates, overloads = overloads,
					values = annotationValues(returned),
					deprecated = flags.deprecated, nodiscard = flags.nodiscard, async = flags.async,
				}
				local list = {}
				local paramCount = parsed:parameterCount(valueIdx)
				for paramIndex = 1, paramCount do
					local param = parsed:parameterIdAt(valueIdx, paramIndex)
					list[#list + 1] = param
					paramOwner[param] = syntheticId
				end
				declaredParams[syntheticId] = list
				annotatedBodies[valueIdx] = true
			end
		end
	end
	-- A function written as a table field -- `open = function(n)` -- is how a handler table is built,
	-- and its `@param` block sits above the field name rather than above a declaration. The parser
	-- keeps the key token each field was written with, so the same block reader a declaration uses
	-- attaches there too.
	for tableAt = 1, parsed:kindCount(AST_KIND.table) do
		local tableId = parsed:kindAt(AST_KIND.table, tableAt)
		local mapCount = parsed:mapCount(tableId)
		for entry = 1, mapCount do
			local fieldName = parsed:mapName(tableId, entry) --[[@as string]]
			local valueIdx = parsed:mapValue(tableId, entry) --[[@as integer]]
			local anchorIdx = parsed:mapAnchor(tableId, entry)
			if parsed:kind(valueIdx) == AST_KIND["function"] and anchorIdx and not bodyOwner[valueIdx] then
				local synthetic = declarations:make({
					name = fieldName, start = parsed.tokens.arena[anchorIdx].start,
					stop = parsed:stop(valueIdx), valueIdx = valueIdx, isFunction = true,
					anchorIdx = anchorIdx, depth = parsed:depth(valueIdx), qualifier = "field",
				})
				local syntheticId = synthetic:index()
				local params, returned, generics, constraints, predicates, overloads, flags =
				signatureOf(parsed, annotations, synthetic:start(), synthetic:anchorIndex())
				---@cast overloads string[]
				---@cast flags table<string, boolean>
				if #params > 0 or returned or next(generics) or #predicates > 0 or #overloads > 0
				or flags.deprecated or flags.nodiscard or flags.async then
					bodyOwner[valueIdx] = syntheticId
					signatureOfDecl[syntheticId] = {
						params = params, returns = returned, generics = generics,
						constraints = constraints, predicates = predicates, overloads = overloads,
						values = annotationValues(returned),
						deprecated = flags.deprecated, nodiscard = flags.nodiscard, async = flags.async,
					}
					local list = {}
					local paramCount = parsed:parameterCount(valueIdx)
					for paramIndex = 1, paramCount do
						local param = parsed:parameterIdAt(valueIdx, paramIndex)
						list[#list + 1] = param
						paramOwner[param] = syntheticId
					end
					declaredParams[syntheticId] = list
					annotatedBodies[valueIdx] = true
				end
			end
		end
	end
	-- An annotated function returned from another function -- `return function(p, opts) ... end`
	-- -- has no declaration of its own, so its `@param` block would otherwise be read by nobody.
	-- The `return` that opens the statement is its anchor, exactly as a declaration's name is.
		do
		local tokens = parsed.tokens.arena
		local tokenCount = parsed.tokens.count
		local low, high, anchor = 1, tokenCount, nil
		for at = 1, parsed:kindCount(AST_KIND["function"]) do
			local index = parsed:kindAt(AST_KIND["function"], at)
			if not bodyOwner[index] then
				local start = parsed:start(index)
				low, high, anchor = 1, tokenCount, nil
				while low <= high do
					local mid = math.floor((low + high) / 2)
					if tokens[mid].start < start then
						anchor = mid
						low = mid + 1
					else
						high = mid - 1
					end
				end
				if anchor and parsed.tokens.texts[anchor] == "return" then
					local synthetic = declarations:make({
						name = "", start = start, stop = parsed:stop(index), valueIdx = index,
						isFunction = true, anchorIdx = anchor, depth = parsed:depth(index),
						qualifier = "local",
					})
					local syntheticId = synthetic:index()
					local params, returned, generics, constraints, predicates, overloads, flags =
					signatureOf(parsed, annotations, synthetic:start(), synthetic:anchorIndex())
					---@cast overloads string[]
					---@cast flags table<string, boolean>
					if #params > 0 or returned or next(generics) or #predicates > 0
					or #overloads > 0 or flags.deprecated or flags.nodiscard or flags.async then
						bodyOwner[index] = syntheticId
						signatureOfDecl[syntheticId] = {
							params = params, returns = returned, generics = generics,
							constraints = constraints, predicates = predicates, overloads = overloads,
							values = annotationValues(returned),
							deprecated = flags.deprecated, nodiscard = flags.nodiscard, async = flags.async,
						}
						local list = {}
						local paramCount = parsed:parameterCount(index)
						for paramIndex = 1, paramCount do
							local param = parsed:parameterIdAt(index, paramIndex)
							list[#list + 1] = param
							paramOwner[param] = syntheticId
						end
						declaredParams[syntheticId] = list
						annotatedBodies[index] = true
					end
				end
			end
		end
	end
	-- What a field said its function returns, for the bodies written for that field: a body that
	-- gives something else, or nothing at all, contradicts the type a caller was promised.
	local fieldReturns = {}
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local declarationId = index
		local name = declaration:name() --[[@as string]]
		local params, returned, generics, constraints, predicates, overloads, flags =
		signatureOf(parsed, annotations, declaration:start(), declaration:anchorIndex())
		---@cast overloads string[]
		---@cast flags table<string, boolean>
		local valueIdx = declaration:valueIndex()
		-- A definition file may write its types inline — `function f(x: number): string` — and
		-- the annotation is the whole of the function. A `---@meta` file read as a module is a
		-- definition in the same sense: it declares a library, so its parameters count even
		-- though the call that reads the module is not the prelude's.
		if (isDefinition or self.isDefinition) and valueIdx and parsed:is(valueIdx, AST_FLAG.FUNCTION) then
			params, returned = withInline(params, returned, generics, constraints, parsed, valueIdx)
		end
		if #params > 0 or returned or #predicates > 0 or #overloads > 0
		or flags.deprecated or flags.nodiscard or flags.async then
			signatures[name] = {
				params = params, returns = returned, generics = generics, constraints = constraints,
				predicates = predicates, overloads = overloads, declaration = declaration,
				values = annotationValues(returned),
				doc = documentationOf(parsed, declaration:anchorIndex()),
				deprecated = flags.deprecated, nodiscard = flags.nodiscard, async = flags.async,
			}
			-- `signatures` keeps one record per name, so a name declared in two sibling functions
			-- overwrites the first. A call is checked against the declaration visible where it is
			-- written, which is what this map answers.
			self.signatureOfDeclaration[declarationId] = signatures[name]
		end
		if declaration:isFunction() or (valueIdx and parsed:kind(valueIdx) == AST_KIND["function"]) then
			if #params > 0 or returned or next(generics) or #predicates > 0
			or flags.deprecated or flags.nodiscard or flags.async then
				signatureOfDecl[declarationId] = {
					params = params, returns = returned, generics = generics,
					constraints = constraints, predicates = predicates,
					overloads = overloads, values = annotationValues(returned),
					deprecated = flags.deprecated, nodiscard = flags.nodiscard, async = flags.async,
				}
				annotatedBodies[valueIdx] = true
			end
			-- The body names the declaration it belongs to, so an inferred return can reach the
			-- signature a `@param` built.
			if valueIdx then
				bodyOwner[valueIdx] = declarationId
				-- The parameters are the ones the body declares, and they belong to it alone: handing them to
				-- whichever declaration came last invented arguments for a function nobody called that way.
				local list = declaredParams[declarationId] or {}
				declaredParams[declarationId] = list
				local paramCount = parsed:parameterCount(valueIdx)
				for at = 1, paramCount do
					local param = parsed:parameterIdAt(valueIdx, at)
					list[#list + 1] = param
					paramOwner[param] = declarationId
				end
			end
		end
	end

	if counters then mark("signatureSetup") end
	--- The parameters of a function, in order, typed by the `@param` that names them. One with no
	--- annotation is `any`: the arity is known even when the type is not.
	---@param declarationId integer
	---@param signature { params: lye.doc.Annotation[] }?
	---@param resolve fun(text: string): lye.Type?
	---@return lye.Type[] params
	---@return boolean isVariadic
	local function paramsFor(declarationId, signature, resolve)
		-- `resolve` here is the caller's, already narrowed to the function's generic names.
		local params = {}
		local declaration = declarations:at(declarationId)
		-- `self` is the receiver a method is called with rather than an argument a caller writes, and
		-- only the colon form makes it implicit.
		local method = (declaration:name() or ""):find(":", 1, true) ~= nil
		for _, paramId in ipairs(declaredParams[declarationId] or {}) do
			local paramName = parsed:declarationAt(paramId):name() --[[@as string]]
			if not (method and paramName == "self") then
				local found = paramTypeOf(signature and signature.params, paramName, resolve)
				params[#params + 1] = found or types.ANY_TYPE
			end
		end
		local valueIdx = declaration:valueIndex()
		return params, valueIdx ~= nil and parsed:is(valueIdx, AST_FLAG.VARIADIC)
	end

	--- The parameters a call is checked against, in order. A signature this document declares is
	--- read from the declaration, so a parameter no annotation names still holds its place —
	--- `function parseBinary(self, min, flag)` with two `@param`s had its `1` checked against the
	--- `boolean`. One from a definition file answers with the `@param` list alone, which is what
	--- those files write their parameters as.
	---@param signature lye.analyzer.Signature
	---@param resolve fun(text: string): lye.Type?
	---@return (lye.Type?)[]
	local function positionalParams(signature, resolve)
		local declaration = signature.declaration
		local declarationId = declaration and declaration:index()
		if declarationId and declaredParams[declarationId] then
			return paramsFor(declarationId, signature, resolve)
		end
		local params = {}
		for _, annotation in ipairs(signature.params) do
			-- `...` is not a positional parameter: it accepts every argument past the named ones,
			-- and putting it here made a method receiver look like the variadic itself.
			if annotation.name ~= "..." then
				params[#params + 1] = annotation.type and parseType(annotation.type, resolve)
			end
		end
		return params
	end

	--- The type a function's own annotations give it. A declaration with no annotation keeps the
	--- permissive callable, so only what was written down is enforced.
	---@param declaration lye.Declaration|lye.analyzer.SyntheticDeclaration
	---@param signature lye.analyzer.Signature
	---@param bodyIdx integer? the function whose body settles a result the signature leaves out
	local function signatureTypeOf(declaration, signature, bodyIdx)
		-- A signature that writes its parameters but no result leaves the result to the body, and
		-- the callable the body is typed into is the one a field reads: what the body settles is
		-- read through it. A second callable would keep the placeholder the body never fills.
		if bodyIdx and signature.returns == nil and signature.values == nil then
			local bodyCallable = inferCtx.fnTypes[bodyIdx]
			if bodyCallable then return bodyCallable end
		end
		-- A signature declares its own variables, so its parameters and its result keep `T` as the
		-- variable a call binds: `---@generic T ---@return Box<T>` is a constructor that hands
		-- back a box of whatever it was given, not a box of unknown.
		local local_ = withGenerics(signature.generics, signature.constraints, resolve, true)
		local params, isVariadic = paramsFor(declaration:index(), signature, local_)
		local variadic
		for _, annotation in ipairs(signature.params) do
			if annotation.name == "..." then
				isVariadic = true
				variadic = annotation.type and parseType(annotation.type, local_) or nil
			end
		end
		-- A definition file writes it inline instead: `function f(...: string|number)`.
		local valueIdx = not variadic and declaration:valueIndex()
		local writtenVariadic = valueIdx and parsed:inlineVariadic(valueIdx) or nil
		if writtenVariadic then
			isVariadic = true
			variadic = parseType(writtenVariadic, local_) or nil
		end
		-- Every `---@return` line is a value after the one before it, and a line may itself name
		-- several after commas. `signature.values` is that list as written; a signature built
		-- without it still has the first line in `returns`.
		local written = signature.values
		---@type string?
		local returned
		-- `---@return T1, T2` and `---@return T...` spread: each returned value is that type.
		local isSpread = false
		if not written then
			local annotation = signature.returns
			if annotation then returned = annotation.type end
			if returned and returned:sub(-3) == "..." then
				returned = (returned:sub(1, -4):gsub("%s+$", ""))
				isSpread = true
			end
			---@type string[]?
			local split
			if returned then split = types.splitValues(returned) end
			written = split
		else
			local copy = {}
			for index, text in ipairs(written) do copy[index] = text end
			written = copy
			if written[#written] and written[#written]:sub(-3) == "..." then
				written[#written] = (written[#written]:sub(1, -4):gsub("%s+$", ""))
				if written[#written] == "" then written[#written] = nil end
				isSpread = true
			end
		end
		local values
		if written and #written > 1 then
			values = {}
			for index, text in ipairs(written) do
				values[index] = parseType(text, local_) or types.UNKNOWN_TYPE
			end
		end
		if written and written[1] then returned = written[1] end
		-- A signature that names its parameters but not its return promises nothing about one. A mutable
		-- unknown says exactly that, and the body's own return is promoted into it in place. A body
		-- that always raises is the one case the answer is already known: it hands nothing back, and
		-- seeding the callable with `never` keeps every copy of it agreeing with the body.
		local resolvedReturn
		if returned then
			resolvedReturn = parseType(returned, local_)
		else
			local valueIdx = declaration:valueIndex()
			local state = self.raising
			if valueIdx and state and state.bodies[valueIdx] then
				resolvedReturn = types.NEVER
			end
		end
		local fnType = types.fn(params, resolvedReturn or types.mutable(), isVariadic, isSpread, variadic)
		if values then fnType:setValues(values) end
		-- The variables the signature declares travel with it: a call binds them from the
		-- arguments, and a method of a generic class is not the class's variables.
		fnType:setGenerics(signature.generics)
		fnType:setConstraints(signature.constraints)
		-- What a call proves about one of its arguments travels with the callable too, with the
		-- position of the parameter it names: a call through a field has no declaration to ask,
		-- only the callable the field holds.
		fnType:setPredicates(indexedPredicates(signature.params, signature.predicates))
		-- What the declaration says about using it travels with the callable too, which is how a
		-- hover reads it and how a call site knows to report a deprecated or discarded use.
		-- A function whose first parameter is named `self` spells its receiver: a `:` call on a
		-- value of the class fills that position, and a reader of its type in another file has
		-- only this to tell it from a first argument that happens to fit the receiver.
		local bodyIdx = declaration:valueIndex()
		local firstName = bodyIdx ~= nil and parsed:parameterCount(bodyIdx) > 0
			and parsed:declarationAt(parsed:parameterIdAt(bodyIdx, 1)):name() or nil
		if firstName == "self" and not (declaration:name() or ""):find(":", 1, true) then
			fnType:setFlag(FLAG.RECEIVER, true)
		end
		fnType:setFlag(FLAG.DEPRECATED, signature.deprecated == true)
		fnType:setFlag(FLAG.NODISCARD, signature.nodiscard == true)
		fnType:setFlag(FLAG.ASYNC, signature.async == true)
		-- The shapes a call may take besides this one travel with the callable: `read("*a")`
		-- picks the shape that names the mode, and its return is the call's result.
		if signature.overloads and #signature.overloads > 0 then
			local shapes = {}
			for _, written in ipairs(signature.overloads) do
				local shape = parseType(written, local_)
				if shape and shape:kind() == KIND.fn then shapes[#shapes + 1] = shape end
			end
			if #shapes > 0 then fnType:setOverloads(shapes) end
		end
		return fnType
	end

	--- The signature a call is read against, and whether it came from a name. A name declared
	--- twice in sibling functions keeps only the last declaration in the name-keyed table, so the
	--- declaration the name resolves to here answers instead: `local function add(a, b, c)` in
	--- one function and `local function add(a, b)` in its sibling are two functions, and each
	--- call sees its own.
	---@param node integer
	---@param namedOnly boolean? stop before inferring the callee's type
	---@return lye.analyzer.Signature? signature
	---@return lye.Type? calleeType
	---@return boolean byName
	local function signatureOfCall(node, namedOnly)
		local callee = parsed:callee(node)
		local named
		if callee then
			named = signatures[callee]
			local start = parsed:start(node)
			local variable = lookupIn(scopeAt(self, start), callee, start)
			if variable ~= nil then
				local declaration = variable.declaration
				if declaration ~= nil then
					local owned = self.signatureOfDeclaration[declaration:index()]
					if owned ~= nil then
						named = owned
					elseif named ~= nil and named.declaration ~= nil
						and named.declaration:index() ~= declaration:index() then
						named = nil
					end
				end
				-- A signature reached through the definitions' table is a promise about the
				-- standard library's function. A local of the same name is a different function, so
				-- the promise is not about it: `local function assert(x) return 5 end` does not
				-- return its argument.
				if named ~= nil and rawget(signatures, callee) == nil
					and variable.qualifier ~= "global" then named = nil end
			end
		end
		if named then return named, nil, true end
		if namedOnly then return nil, nil, false end
		local calleeType = infer.calleeTypeOf(inferCtx, node)
		---@type lye.analyzer.Signature?
		local fromField = calleeType and fieldSignatures[calleeType]
		return fromField, calleeType, false
	end

	-- The loops in the document, so a control variable can find the one that declares it: a `for`
	-- declares its own names, and the innermost holding one is the containment rule `return` uses.
	local forNodes = {} ---@type integer[]
	for at = 1, parsed:kindCount(AST_KIND.forLoop) do
		forNodes[at] = parsed:kindAt(AST_KIND.forLoop, at)
	end
	local loopOwners = {} ---@type table<lye.analyzer.Variable, integer|false>
	---@param variable lye.analyzer.Variable
	local function loopOf(variable)
		local known = loopOwners[variable]
		if known ~= nil then return known ~= false and known or nil end
		local owner, ownerStart = nil, 0
		for index = 1, #forNodes do
			local id = forNodes[index]
			local start, stop = parsed:start(id), parsed:stop(id)
			if start <= variable.start and variable.start <= stop
			and (not owner or start > ownerStart) then
				owner, ownerStart = id, start
			end
		end
		loopOwners[variable] = owner or false
		return owner
	end

	-- `f --[[@as Vec]].x`: a cast inside an expression, which is how a value gets a type where no
	-- declaration carries one. The node ending just before it is typed as what it names.
	local inlineCasts = {}
	-- The node a cast follows ends on the line the cast is written on — anything further back is
	-- rejected by `sameLine`. So only nodes ending on a line that carries one are collected; a
	-- document with a cast per line then sorts a handful of nodes rather than every node it has,
	-- which is what an arena-wide sort cost on every analysis.
	local castLines = {}
	for _, annotation in ipairs(annotations.annotations or {}) do
		if annotation.tag == "as" or annotation.tag == "cast" then
			local lineStart = annotation.start
			while lineStart > 1 and source:byte(lineStart - 1) ~= 10 do lineStart -= 1 end
			castLines[#castLines + 1] = {
				from = lineStart,
				to = source:find("\n", annotation.start, true) or #source + 1,
			}
		end
	end
	---@type integer[]
	local byEnd
	if #castLines > 0 then
		byEnd = {}
		table.sort(castLines, function(left, right) return left.from < right.from end)
		for id = 1, parsed:nodeCount() do
			local stop = parsed:stop(id)
			-- The cast lines do not overlap, so the one containing this node is the last whose
			-- start is at or before the node's end. A binary search replaces a scan of every cast
			-- annotation for every node in the arena.
			local low, high, found = 1, #castLines, nil
			while low <= high do
				local middle = math.floor((low + high) / 2)
				local line = castLines[middle]
				if line.from <= stop then
					found = line
					low = middle + 1
				else
					high = middle - 1
				end
			end
			if found and stop <= found.to then byEnd[#byEnd + 1] = id end
		end
		---@param left integer
		---@param right integer
		local function byEndOrder(left, right)
			local stopA, stopB = parsed:stop(left), parsed:stop(right)
			if stopA ~= stopB then return stopA < stopB end
			return parsed:start(left) < parsed:start(right)
		end
		table.sort(byEnd, byEndOrder)
	end
	for _, annotation in ipairs(annotations.annotations or {}) do
		if annotation.tag == "as" or annotation.tag == "cast" then
			local lineStart = annotation.start
			while lineStart > 1 and source:byte(lineStart - 1) ~= 10 do lineStart -= 1 end
			local before = source:sub(lineStart, annotation.start - 1)
			-- Written after code on its line, so it is inside a statement rather than above one.
			if before:find("[^%s%-]") then
				local _, rest = (annotation.type or ""):match("^([%w_%.]+)%s*(.*)$")
				local written = annotation.tag == "as" and annotation.type or rest
				-- The marker is the whole difference between saying what a value is and saying what
				-- it is not. Dropping it made `raw ---@cast raw -nil` mean the value *is* nil, which
				-- is how a read that had already ruled nil out was reported as still possibly nil.
				local marker, wanted = (written or ""):match("^%s*([%+%-]?)%s*(.*)$")
				local held = wanted ~= "" and parseType(wanted, resolve)
				if held then
					-- The last expression ending at or before the cast: the value it was written
					-- after. A declaration or statement ends at the same place when the expression
					-- is its value, and a cast on the statement is a cast inference cannot read.
					local low, high = 1, #byEnd
					while low <= high do
						local mid = math.floor((low + high) / 2)
						if parsed:stop(byEnd[mid]) <= annotation.start then low = mid + 1 else high = mid - 1 end
					end
					-- The kinds here are the statement wrappers `castableKind` used to name. The
					-- test is written out because this function is at LuaJIT's upvalue limit.
					while high >= 1 do
						local kind = parsed:kind(byEnd[high])
						if kind ~= AST_KIND.localName and kind ~= AST_KIND.const
						and kind ~= AST_KIND.assignment and kind ~= AST_KIND.returnStmt
						and kind ~= AST_KIND.doBlock and kind ~= AST_KIND["if"]
						and kind ~= AST_KIND["while"] and kind ~= AST_KIND["repeat"]
						and kind ~= AST_KIND.forLoop and kind ~= AST_KIND.breakStmt
						and kind ~= AST_KIND.gotoStmt and kind ~= AST_KIND.label
						and kind ~= AST_KIND.chunk then break end
						high -= 1
					end
					local best = high >= 1 and byEnd[high] or nil
					-- A negative cast says what the expression is not, so what it is has to be read
					-- from the expression itself: it is kept to be applied against that.
					-- The expression it follows has to be on the same line: a `---@cast` written at the
					-- end of `else ---@cast source string` has no expression of its own, and the node
					-- that happens to end just before it belongs to the branch above.
					if best and sameLine(parsed, parsed:stop(best), annotation.start) then
						inlineCasts[best] = marker == "-" and { exclude = held } or held
					end
				end
			end
		end
	end

	if counters then mark("castSetup") end
	if counters then started = os.clock() end
	local root, byRecord, scopes = buildScopes(parsed)
	self.root = root
	self.scopes = scopes
	self.scopeById = { [root.id] = root }
	for index = 1, #scopes do
		-- The parser's records are dense, so the scope id is the record id plus one.
		self.scopeById[scopes[index].id] = scopes[index]
	end
	-- The standard library's tables, typed as the classes the definitions describe, so `math.floor`
	-- reads a field of `mathlib`. They must exist before the rounds or `math` resolves to nothing.
	if prepared then
		for globalName, className in pairs(prepared.globals) do
			-- `-1` so the read rule finds it before any declaration: a name the definitions put in
			-- the environment is in scope from the top of the file.
			local declared = self.root.variables[globalName]
			if not declared then
				declared = {}
				self.root.variables[globalName] = declared
			end
			local classType = resolve(className)
			if classType and #declared == 0 then
				-- A name the definitions put in the environment has no statement in this file, so
				-- it gets the synthetic declaration an assigned global gets. A reader that follows a
				-- name to its declaration (`package.loaded[...]` asks what `package` was declared
				-- as) found none and the whole check failed.
				declared[1] = {
					name = globalName, qualifier = "global", start = -1, stop = -1,
					declaration = declarations:make({
						name = globalName, start = -1, stop = -1, depth = 0, qualifier = "global",
					}),
					scope = self.root, declared = classType, initializer = classType,
					assignments = {}, references = {},
				}
			end
		end
		-- A global the definitions typed with an annotation rather than a class: `---@type string[]`
		-- above `arg = {}` says the command line is a list of strings. A class-backed global was
		-- seeded above, so this only fills the ones nothing else described.
		for globalName, held in pairs(prepared.globalTypes) do
			local declared = self.root.variables[globalName]
			if not declared then
				declared = {}
				self.root.variables[globalName] = declared
			end
			if #declared == 0 then
				declared[1] = {
					name = globalName, qualifier = "global", start = -1, stop = -1,
					declaration = declarations:make({
						name = globalName, start = -1, stop = -1, depth = 0, qualifier = "global",
					}),
					scope = self.root, declared = held, initializer = held,
					assignments = {}, references = {},
				}
			end
		end
	end

	if counters then mark("scopeTree") end
	-- Every write to a named field, so a read after one can see what was put there. The value is
	-- typed when the read asks, since the write is often below the first pass that types it.
	self.fieldWrites = {}
	for at = 1, parsed:kindCount(AST_KIND.assignment) do
		local node = parsed:kindAt(AST_KIND.assignment, at)
		local targetIdx = parsed:target(node)
		if targetIdx and parsed:kind(targetIdx) == AST_KIND.index then
			local field = parsed:field(targetIdx)
			local baseIdx = parsed:target(targetIdx)
			if field and baseIdx then
				local base = writtenNameOf(parsed, baseIdx)
				if base then
					local key = base .. "." .. field
					local list = self.fieldWrites[key]
					if not list then
						list = {}
						self.fieldWrites[key] = list
					end
					local start, stop = parsed:start(node), parsed:stop(node)
					---@type lye.doc.FieldWrite
					list[#list + 1] = {
						at = start, stop = stop, valueIdx = parsed:valueIndex(node),
						scope = scopeAt(self, start), scopeId = scopeAt(self, start).id, file = self,
						fileId = self.analysisId,
					}
				end
			end
		end
	end
	if counters then mark("fieldWrites") end
	-- The list itself, not the file it was parsed into: a `---@cast` is read from there.
	-- A call through a field narrows what its declaration says it does, but the field's type is
	-- only known after typing: the pass that adds those facts is run below, once the types have
	-- settled.
	local settlePredicateCalls = narrow.collect(parsed, byRecord, signatures, resolve,
		annotations.annotations, root, self)
	if counters then mark("scopes") end
	inferCtx = infer.context(parsed, typeOfName, returns, function(base, baseName, field, offset)
		return fieldTypeAt(self, base, baseName, field, offset)
	end, modules and infer.moduleLookupOf(modules, platformState, requiredModules, moduleTypes) or nil,
		providerCall)
	-- The record refinement is driven by. It starts here because a node's first read is what the
	-- record is for; the session closes when the analysis returns.
	inferCtx.shadow = shadow.newSession(self)
	-- A standard name is only the standard library's where the file does not declare its own: a
	-- `local function assert` is the one that runs, and inference must not read its call as the
	-- builtin's.
	---@param name string
	---@param offset integer
	inferCtx.isBuiltin = function(name, offset)
		local variable = lookupIn(scopeAt(self, offset), name, offset)
		return variable == nil or variable.qualifier == "global"
	end
	inferCtx.returnsSpread = prepared and prepared.returnsSpread
	inferCtx.casts = inlineCasts
	-- A platform comparison that settles an expression folds it to the arm that runs. The fold is
	-- found before typing, so the type of `jit.os == "Windows" ? a : b` is the arm this target runs.
	inferCtx.foldedArm = function(node) return platformState.folded and platformState.folded[node] end
	inferCtx.foldedLiterals = {}
	self.inferCtx = inferCtx

	-- An empty table has no shape of its own, and a function that expects one gives it that shape:
	--
	--     local out = {}
	--     add(out, ...)          -- add expects Entry[]
	--     for _, entry in ipairs(out) do entry.name end
	--
	-- The shape is a constraint, not an annotation: it is only taken when the table had none, and
	-- a later call that wants a different shape is a mismatch against the type it now has. It is
	-- applied before typing so `ipairs` sees the element type on its first walk.
	---@type lye.reuse.Plan
	local plan
	---@type fun(from: integer, to: integer): lye.analyzer.Item?
	local ownerItemAt
	local function evolveUnknownTables()
		---@param node integer
		---@return (lye.Type?)[]? params
		---@return lye.Type? variadic
		---@return table<string, boolean>? generics
		local function parametersOf(node)
			-- A named call only: its signature is in the table the analyzer built. A method or a
			-- field call would have to infer the receiver, and inferring before typing caches the
			-- mutable placeholders this pass exists to avoid.
			local signature = signatureOfCall(node, true)
			if not signature then return nil end
			local params, variadic = {}, nil
			for _, annotation in ipairs(signature.params or {}) do
				if annotation.name == "..." then
					variadic = annotation.type and parseType(annotation.type, resolve) or nil
				else
					params[#params + 1] = annotation.type
					and parseType(annotation.type, resolve) or types.UNKNOWN_TYPE
				end
			end
			return params, variadic, signature.generics
		end

		--- The first write into each table this document makes. A table already written into
		--- has a shape the source shows; a parameter it is passed to afterwards only says how
		--- that shape is read, and taking the parameter's word would replace the literal's own
		--- shape — a list of the loop element's class where the constructor wrote its fields.
		---@type table<lye.analyzer.Variable, integer>
		local writtenAt = {}
		-- `writeStart` is the assignment the note is for; the closure is made once rather than per
		-- assignment, which was a function the trace compiler could not record in this loop.
		local writeStart = 0
		---@param targetIdx integer?
		local function note(targetIdx)
			if not targetIdx or parsed:kind(targetIdx) ~= AST_KIND.index then return end
			local baseIdx = parsed:target(targetIdx)
			if not baseIdx then return end
			local name = writtenNameOf(parsed, baseIdx)
			if not name then return end
			local baseStart = parsed:start(baseIdx)
			local variable = lookupIn(scopeAt(self, baseStart), name, baseStart)
			if not variable then return end
			local held = writtenAt[variable]
			if held == nil or writeStart < held then writtenAt[variable] = writeStart end
		end
		for at = 1, parsed:kindCount(AST_KIND.assignment) do
			local node = parsed:kindAt(AST_KIND.assignment, at)
			writeStart = parsed:start(node)
			local targetCount = parsed:targetCount(node)
			if targetCount > 0 then
				for position = 1, targetCount do note(parsed:targetAt(node, position)) end
			else
				note(parsed:target(node))
			end
		end

		for at = 1, parsed:kindCount(AST_KIND.call) do
			local node = parsed:kindAt(AST_KIND.call, at)
			local start, stop = parsed:start(node), parsed:stop(node)
			local owner = ownerItemAt(start, stop)
			if not (owner and plan and plan.clean[owner.id]) then
				local params, variadic, generics = parametersOf(node)
				if params then
					local argCount = parsed:argCount(node)
					for index = 1, argCount do
						local argIdx = parsed:argAt(node, index)
						local wanted = params[index]
						if not wanted and variadic and index > #params then wanted = variadic end
						local wantedKind = wanted and wanted:kind()
						if wantedKind and (wantedKind == KIND.array or wantedKind == KIND.object
						or wantedKind == KIND.class)
						and not (wanted and types.mentions(wanted, generics)) then
							local callee = parsed:kind(argIdx) == AST_KIND.prefix and parsed:callee(argIdx) or nil
							if callee then
								local argStart = parsed:start(argIdx)
								local variable = lookupIn(scopeAt(self, argStart), callee, argStart)
								-- A clean item's shape was applied when its body was typed and is carried in
								-- its cached result; only a body being typed again can take a new one.
								local owner = variable and ownerItemAt(variable.start, variable.stop or variable.start)
								if variable and not (owner and plan and plan.clean[owner.id])
								and not variable.declared and not variable.evolvedType
								and not (writtenAt[variable] and writtenAt[variable] < start) then
									local valueIdx = variable.declaration:valueIndex()
									local isEmpty = valueIdx ~= nil and parsed:kind(valueIdx) == AST_KIND.table
									and parsed:mapCount(valueIdx) <= 0
									and parsed:elementCount(valueIdx) <= 0
									if isEmpty then
										variable.evolvedType = wanted
										if deps then shadow.touch(variable) end
									end
								end
							end
						end
					end
				end
			end
		end
	end

	-- The items of this text, in source order. A class or alias item is an annotation span and a
	-- function item is a statement, so at the top level they do not overlap: one bisection finds
	-- the item a node or a diagnostic belongs to.
	local allItems = {}
	for _, item in pairs(itemTree.items) do allItems[#allItems + 1] = item end
	table.sort(allItems, function(left, right)
		if left.start ~= right.start then return left.start < right.start end
		return left.stop < right.stop
	end)
	---@param from integer
	---@param to integer
	function ownerItemAt(from, to)
		local low, high, index = 1, #allItems, 0
		while low <= high do
			local mid = math.floor((low + high) / 2)
			if allItems[mid].start <= from then
				index = mid
				low = mid + 1
			else
				high = mid - 1
			end
		end
		local item = allItems[index]
		if item and item.start <= from and to <= item.stop then return item end
		return nil
	end

	-- What a cache key is allowed to depend on. The resolver here does not record the names it
	-- reads: asking whether `Remote` changed is not the analysis resolving it.
	---@param text string
	local function digestResolve(text)
		local found = types.asType(own(text))
		if found ~= nil then return found end
		return types.asType(foreignLookup(text))
	end

	local topDeclarations, moduleTables, assignedGlobals = {}, {}, {}
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		if declaration:depth() == 0 then
			local name = declaration:name() --[[@as string]]
			topDeclarations[name] = index
			if declaration:initializer() == "table" then moduleTables[name] = true end
		end
	end
	-- A top-level statement that assigns a name without declaring it writes a global. What such a
	-- global holds is the module-level code itself, so an item reading it depends on that code.
	local moduleAssignParts = {}
	local topLevel = {}
	for index = 1, parsed:topLevelCount() do topLevel[parsed:topLevelAt(index)] = true end
	for id = 1, parsed:nodeCount() do
		if topLevel[id] and parsed:kind(id) == AST_KIND.assignment then
			local targetIdx = parsed:target(id)
			local written = targetIdx and writtenNameOf(parsed, targetIdx)
			if written and not written:find("[%.:]") then
				assignedGlobals[written] = true
				moduleAssignParts[#moduleAssignParts + 1] = source:sub(parsed:start(id), parsed:stop(id))
			end
		end
	end
	table.sort(moduleAssignParts)
	local moduleAssignDigest = rapidhash.hex(table.concat(moduleAssignParts, "\0"))

	local declarationDigests = {}
	---@param name string
	local function declarationDigest(name)
		local held = declarationDigests[name]
		if held ~= nil then return held end
		local declarationId = topDeclarations[name]
		if not declarationId then
			declarationDigests[name] = ""
			return ""
		end
		local start, stop = parsed:start(declarationId), parsed:stop(declarationId)
		local from = items.annotationStart(source, annotations.annotations or {}, start)
		local valueIdx = parsed:valueIndex(declarationId)
		local to = valueIdx and math.max(parsed:stop(valueIdx), stop) or stop
		held = rapidhash.hex(source:sub(from, to))
		declarationDigests[name] = held
		return held
	end

	-- A plain name a function assigns: the declaration's own text does not move, so a reader of
	-- the name sees the new value only through the writes. The assignments' text, in source
	-- order, is what such a reader depends on; a same-length replacement inside a writer's body
	-- then still dirties the reader even though every span rebases cleanly.
	---@type table<string, string[]>
	local moduleWrites = {}
	for at = 1, parsed:kindCount(AST_KIND.assignment) do
		local node = parsed:kindAt(AST_KIND.assignment, at)
		local from, to = parsed:start(node), parsed:stop(node)
		-- Every target, not only the last one the tree links: `a, b = 1, 2` writes both names.
		local targetCount = parsed:targetCount(node)
		if targetCount > 0 then
			for position = 1, targetCount do
				addModuleWrite(moduleWrites, source,
					writtenNameOf(parsed, parsed:targetAt(node, position)), from, to)
			end
		else
			local only = parsed:target(node)
			if only then addModuleWrite(moduleWrites, source, writtenNameOf(parsed, only), from, to) end
		end
	end
	---@type table<string, string>
	local moduleWriteDigests = {}
	---@param name string
	local function moduleWriteDigest(name)
		local cached = moduleWriteDigests[name]
		if cached then return cached end
		local parts = moduleWrites[name]
		local held = parts and rapidhash.hex(table.concat(parts, "\0")) or ""
		moduleWriteDigests[name] = held
		return held
	end

	local nameToItem = {}
	for _, item in pairs(itemTree.items) do
		if item.kind == "function" then
			nameToItem[item.name] = item
			local dotted = item.name:gsub(":", ".")
			if dotted ~= item.name then nameToItem[dotted] = item end
		end
	end

	---@type table<string, string>
	local globalDigests = {}
	---@param name string
	local function globalDigest(name)
		local cached = globalDigests[name]
		if cached then return cached end
		local className = prepared and prepared.globals and prepared.globals[name]
		local found = className and digestResolve(className) or digestResolve(name)
		local held = found and types.display(found) or (className or "nil")
		globalDigests[name] = held
		return held
	end

	---@type table<string, string>
	local moduleDigests = {}
	---@param name string
	local function moduleDigest(name)
		local cached = moduleDigests[name]
		if cached then return cached end
		---@type lye.Type?
		local answer
		local lookup = modules
		if lookup then
			---@cast lookup fun(name: string): lye.Type?
			answer = lookup(name)
		end
		---@type string
		local held = "nil"
		if answer then held = types.display(answer) end
		moduleDigests[name] = held
		return held
	end

	if counters then mark("reuseSetup") end
	-- The digests of the previous text were taken when it was analysed. They cannot be read off
	-- `previous.parser` now: a resumed parse overwrites the arrays it carried, so the tree a
	-- previous result names is partly this text's by the time this analysis begins.
	local keys = {
		code = reuse.codeDigest(parsed),
		annotations = annotationDigest,
		plugins = pluginsDigest,
		declarationsVersion = options and options.declarationsVersion,
		modulesVersion = options and options.modulesVersion,
		target = self.platformState.digest,
	}
	-- Neither a moved skeleton, a changed declaration namespace nor a new parse problem invalidates
	-- every item by itself. Item IDs name declarations structurally, the body and signature hashes
	-- say what an item reads, and the dependency digest says which of those answers moved. An item
	-- whose own text and readers are untouched is reused, and the dirty manifest item covers the
	-- statements themselves.
	local forceDirty = false
	local sameCode = previousKeys ~= nil and previousKeys.code == keys.code
	local worldStable = fixedWorld
	local reuseCtx = {
		counters = counters,
		source = source, parsed = parsed, annotations = annotations, tree = itemTree,
		sameCode = sameCode,
		digestResolve = digestResolve,
		namespaceDigest = reuse.namespaceDigest(source, annotations),
		pluginsDigest = pluginsDigest,
		worldStable = worldStable, previous = previous,
		nameToItem = nameToItem, declarationDigest = declarationDigest,
		writeDigest = moduleWriteDigest,
		globalDigest = globalDigest, moduleDigest = moduleDigest,
		assignedGlobals = assignedGlobals, moduleAssignDigest = moduleAssignDigest,
		forceDirty = forceDirty,
		allowRebase = options ~= nil and options.rebase == true,
	}
	if counters then counters.worldStable = worldStable and 1 or 0 end
	-- Assignments whose text the edit touched. Their write digest moves, so an item that reads
	-- one of the names they write cannot use the fast path.
	local changedWrites
	if region and previous then
		---@type table<string, boolean>
		local writes = {}
		changedWrites = writes
		local from, to = region.newStart, region.newStop
		---@param index integer?
		local function noteWrite(index)
			local written = index and writtenNameOf(parsed, index) or nil
			if written then
				writes[written] = true
				local root = written:match("^([%w_]+)")
				if root then writes[root] = true end
			end
		end
		for at = 1, parsed:kindCount(AST_KIND.assignment) do
			local node = parsed:kindAt(AST_KIND.assignment, at)
			if parsed:start(node) <= to and parsed:stop(node) >= from then
				local targetCount = parsed:targetCount(node)
				if targetCount > 0 then
					for position = 1, targetCount do noteWrite(parsed:targetAt(node, position)) end
				else
					noteWrite(parsed:target(node))
				end
			end
		end
	end
	reuseCtx.changedWrites = changedWrites
	-- A replacement keeps every offset where it was; an insertion or deletion moves them, and a
	-- dirty item's inference can then read a seeded dependency at a different arena position.
	-- Only same-length replacements are carried over until that is proven not to matter.
	if region and region.delta ~= 0 and not (options and options.rebase) then
		forceDirty = true
		reuseCtx.forceDirty = true
	end
	local reuseStart = counters and os.clock() or nil
	---@type lye.reuse.Plan
	plan = reuse.plan(reuseCtx, previous, region or reuse.region(source, source))
	---@type { id: string, item: lye.analyzer.Item, old: lye.analyzer.Item, delta: integer, rebased: boolean? }[]
	local cleanList = {}
	for id, entry in pairs(plan.clean) do
		---@cast id string
		local item = itemTree.items[id]
		cleanList[#cleanList + 1] = {
			id = id, item = item, old = entry.old, delta = entry.delta, rebased = entry.rebased,
			splitRel = entry.splitRel, shift = entry.shift,
		}
	end
	table.sort(cleanList, function(left, right) return left.item.start < right.item.start end)
	if counters and reuseStart then counters.reusePlan = os.clock() - reuseStart; reuseStart = os.clock() end
	--- Where a cached offset relative to the item lands in this parse. An edit inside an item
	--- moves only the records after it; the records before it keep their offsets.
	---@param item lye.analyzer.Item
	---@param splitRel integer?
	---@param shift integer?
	---@param rel integer
	local function reusedStart(item, splitRel, shift, rel)
		if splitRel and rel >= splitRel then return item.start + rel + (shift or 0) end
		return item.start + rel
	end

	--- Whether every offset of a range belongs to an item whose cached result is being reused.
	--- Checks and typing skip those ranges; their results are copied, not recomputed.
	---@param from integer
	---@param to integer
	-- The cold path reuses no item, so no range is clean: the answer is `false` before the
	-- owner lookup that a warm edit needs. `next` on the empty table is a single step.
	local cleanAt = {}
	local function cleanSpan(from, to)
		if next(plan.clean) == nil then return false end
		local item = cleanAt[from]
		if item == nil then
			item = ownerItemAt(from, from) or false
			cleanAt[from] = item
		end
		return item ~= false and to <= item.stop and plan.clean[item.id] ~= nil
	end

	-- The nodes a check has to look at when most of the document is reused. Every check used to
	-- walk the whole arena and ask `reusedSpan` per node; a keystroke inside one function left
	-- fifteen document-sized walks doing nothing. The list is built once and shared.
	local NO_NODES = {} ---@type integer[]
	---@type integer[]?
	local dirtyNodes
	---@type table<integer, integer[]>?
	local dirtyByKind
	if previous and #cleanList > 0 then
		dirtyNodes, dirtyByKind = {}, {}
		for id = 1, parsed:nodeCount() do
			if not cleanSpan(parsed:start(id), parsed:stop(id)) then
				dirtyNodes[#dirtyNodes + 1] = id
				local kind = parsed:kind(id)
				local list = dirtyByKind[kind]
				if not list then
					list = {}
					dirtyByKind[kind] = list
				end
				list[#list + 1] = id
			end
		end

	end
	---@type fun(kind: integer): integer[]
	local nodesOfKind = kindLister(parsed, dirtyByKind, NO_NODES)

	-- Every arena index that starts at an offset, split by node kind and kept in parse order. A
	-- call shares its start with the prefix it is written on, and a chain of calls shares one
	-- start with all of them, so an offset alone does not name one node: a cached record carries
	-- the kind and the ordinal among nodes of that kind at the offset, and this maps it back.
	-- Only the two kinds a cached item names — a call's binding and a function's settled type —
	-- need a position map. Building it for every node in the document was the largest single cost
	-- of a keystroke; the parser's own per-kind lists are a fraction of the arena.
	local nodesAtStart, nodeOrdinals = {}, {}
	local ordinalAt = {}
	for _, kind in ipairs({ AST_KIND.call, AST_KIND["function"] }) do
		for at = 1, parsed:kindCount(kind) do
			local index = parsed:kindAt(kind, at)
			local start = parsed:start(index)
			local key = start .. "\0" .. kind
			local ordinal = (ordinalAt[key] or 0) + 1
			ordinalAt[key] = ordinal
			nodeOrdinals[index] = ordinal
			local byKind = nodesAtStart[start]
			if not byKind then
				byKind = {}
				nodesAtStart[start] = byKind
			end
			local list = byKind[kind]
			if not list then
				list = {}
				byKind[kind] = list
			end
			list[ordinal] = index
		end
	end
	if counters and reuseStart then counters.reuseNodes = os.clock() - reuseStart; reuseStart = os.clock() end
	--- The node of this parse a cached record names: the same kind at the same relative offset,
	--- in the same parse order among that kind.
	---@param start integer
	---@param kind integer
	---@param ordinal integer?
	---@return integer? index arena index of the node
	local function cachedNode(start, kind, ordinal)
		local byKind = nodesAtStart[start]
		local list = byKind and byKind[kind]
		return list and list[ordinal or 1]
	end

	-- Seed the callables and call bindings of the reused items before anything asks for them: a
	-- dirty caller has to see what the cached body returned, and the class a method evolved onto
	-- is built from the same callable.
	for _, entry in ipairs(cleanList) do
		local cache = entry.old.cache
		if cache then
			for _, record in ipairs(cache.callTypes or {}) do
				local index = cachedNode(reusedStart(entry.item, entry.splitRel, entry.shift, record.rel), AST_KIND.call, record.ordinal)
				if index and inferCtx.callTypes[index] == nil then
					inferCtx.callTypes[index] = reuse.copyType(record.type)
				end
			end
			for _, record in ipairs(cache.signatureInferred or {}) do
				local signature = signatures[record.name]
				if signature and signature.declaration
				and signature.declaration:start() == reusedStart(entry.item, entry.splitRel, entry.shift, record.rel) then
					signature.inferred = reuse.copyType(record.inferred)
					if record.inferredValues then
						local values = {}
						for position, value in ipairs(record.inferredValues) do
							values[position] = reuse.copyType(value)
						end
						signature.inferredValues = values
					end
				end
			end
		end
	end
	if counters and reuseStart then
		counters.reuseTime = os.clock() - reuseStart
		started = os.clock()
	end

	for at = 1, parsed:kindCount(AST_KIND["function"]) do
		local index = parsed:kindAt(AST_KIND["function"], at)
		local declarationId = bodyOwner[index]
		if declarationId then
			local declaration = declarations:at(declarationId)
			local signature = signatureOfDecl[declarationId]
			-- A declaration that says what it returns hands that to the function's type: the body
			-- implements the signature rather than replacing it. The signature is read through the
			-- same helper the declared type uses, so `---@return A, B` gives the function both
			-- values — read here as one text it gave a return nothing could compare against.
			if signature then
				inferCtx.fnTypes[index] = signatureTypeOf(declaration, signature)
			else
				inferCtx.fnTypes[index] = types.fn(
				paramsFor(declarationId, nil, resolve),
				types.mutable(),
				parsed:is(index, AST_FLAG.VARIADIC)
				)
			end
			-- The declaration's parameters are final: a method leaves `self` out, and the
			-- body walk must not put it back in.
			inferCtx.fnTypes[index]:setFlag(FLAG.PARAMS_FILLED, true)
		end
	end
	-- A reused item's callable is this analysis's own object, so a caller that narrows or promotes
	-- it cannot reach into the previous result. Only the settled return is carried over.
	for _, entry in ipairs(cleanList) do
		local cache = entry.old.cache
		if cache then
			for _, record in ipairs(cache.fnTypes or {}) do
				local index = cachedNode(reusedStart(entry.item, entry.splitRel, entry.shift, record.rel), AST_KIND["function"], record.ordinal)
				local held = index and inferCtx.fnTypes[index]
				local cached = record.type
				if held and cached then
					local heldReturns = held:returns()
					local cachedReturns = cached:returns()
					if types.isMutable(heldReturns) and cachedReturns then
						types.promote(heldReturns, cachedReturns)
					end
					local cachedValues = cached:values()
					if cachedValues then
						local values = {}
						for position, value in ipairs(cachedValues) do
							values[position] = reuse.copyType(value)
						end
						held:setValues(values)
					end
					held:setAlternatives(copyAlternatives(cached:alternatives()))
				end
			end
		end
	end

	-- Node indexes grouped by the top-level item that holds them. A nested function belongs to
	-- the item it was written in, so an item's cached body state is everything in its span.
	local itemBodyIndex = {}
	---@type table<string, integer[]>
	local fnIndexesByItem, callIndexesByItem, assignmentsByItem = {}, {}, {}
	---@type table<string, integer[]>
	local declarationsByItem = {}
	---@generic T
	---@param map table<string, T[]>
	---@param key string
	---@param value T
	local function push(map, key, value)
		local list = map[key]
		if not list then
			list = {}
			map[key] = list
		end
		list[#list + 1] = value
	end
	for index = 1, parsed:nodeCount() do
		local kind = parsed:kind(index)
		if kind == AST_KIND["function"] or kind == AST_KIND.call or kind == AST_KIND.assignment then
			local owner = ownerItemAt(parsed:start(index), parsed:stop(index))
			if owner then
				if kind == AST_KIND["function"] then
					push(fnIndexesByItem, owner.id, index)
				elseif kind == AST_KIND.call then
					push(callIndexesByItem, owner.id, index)
				else
					push(assignmentsByItem, owner.id, index)
				end
			end
		end
	end
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local valueIdx = declaration:valueIndex()
		if valueIdx and parsed:kind(valueIdx) == AST_KIND["function"] and declaration:depth() == 0 then
			local owner = ownerItemAt(declaration:start(), parsed:stop(valueIdx))
			if owner and owner.kind == "function" and owner.name == declaration:name() then
				itemBodyIndex[owner.id] = valueIdx
			end
		end
		local start, stop = declaration:start(), declaration:stop()
		local holder = ownerItemAt(start, stop)
		if holder then push(declarationsByItem, holder.id, index) end
	end

	if counters then mark("itemIndexes") end
	-- The class a table or constructor declaration gives its name to. A class is often spelled
	-- longer than the table that holds it — `---@class lde.Package` over `local Package = {}` —
	-- and the method written on `Package` belongs to `lde.Package`. A constructor's result is the
	-- same link: `---@class App` over `local App = wonderland.app()` makes `function App:view` a
	-- method of `App`, and `self` is the app. Only a class annotation counts: a `---@type` says
	-- what the table holds rather than that the table declares the class.
	local classOfTable = {}
	local written = annotations.annotations or {}
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local declaredName = declaration:name()
		local initializer = declaration:initializer()
		local spanStart = declaredName and not declaredName:find("[%.:]")
		and (initializer == "table" or initializer == "call")
		and annotationSpan(parsed, declaration:anchorIndex())
		if spanStart then
			local declarationStart = declaration:start()
			local low, high = 1, #written
			while low <= high do
				local mid = math.floor((low + high) / 2)
				if written[mid].start < declarationStart then low = mid + 1 else high = mid - 1 end
			end
			-- The class has to be the declaration's own: a `---@type App` in the block belongs to the
			-- declaration and stops the walk, while the fields of a class annotation are part of it.
			-- Prose describes whatever follows, so it is walked over rather than read as a decision.
			for index = high, 1, -1 do
				local annotation = written[index]
				if annotation.start < spanStart then break end
				local tag = annotation.tag
				if tag == "class" then
					local name = annotation.name or (annotation.text or ""):match("^([%w_%.]+)")
					-- The table and the class share their last segment: `---@class lde.Package`
					-- over `local Package = {}`. A class written for another name — `---@class
					-- VkApi` over `local vk = {}` — is still a type the workspace knows, but it is
					-- not this table's class.
					if name and namespace.classes[name] then classOfTable[declaredName] = name end
					break
				end
				if tag ~= "field" and tag ~= "private" and tag ~= "protected" and tag ~= "public"
				and tag ~= "unknown" and tag ~= "meta" and tag ~= "version" and tag ~= "see" then
					break
				end
			end
		end
	end

	-- A method written on a class is part of it: `function Foo:bar()` gives every `Foo` a `bar`
	-- that returns what the body returns. Done before typing so a call reads the finished class.
	-- The assignment form is the same method — `Foo.bar = function(...)` and `Table.__index =
	-- function(self, key)` are how a class's metamethods are written — so both are read here.
	---@param methodName string
	---@param owner string
	---@param valueIdx integer
	---@param declaration lye.Declaration|lye.analyzer.SyntheticDeclaration
	---@param annotated lye.analyzer.Signature? the signature the declaration wrote, when it wrote one
	local function evolveMethod(owner, methodName, valueIdx, declaration, annotated)
		-- The definitions are the signatures a document reads, including a document that *is* one
		-- of them — its text is what a client opens to show the definitions. The prelude's own
		-- field type is the one its annotations were kept beside, so it stays.
		local fromPrelude = prepared and prepared.evolved and prepared.evolved[owner]
		if fromPrelude and fromPrelude[methodName] then return end
		-- The annotations are the whole of a method where it has them: a `---@generic T` and a
		-- `---@return Box<T>` are what a caller binds against, and a body typed on its own says
		-- only what this one call returned. The body is the fallback for a method written without
		-- a signature, which is how most Lua is written.
		---@type lye.Type?
		local methodType
		-- `---@type fun(...)` is the whole callable, returns included. A signature built from
		-- `@param`/`@return` is the same promise written the long way; the body is the fallback.
		local written = declaredTypeFor(parsed, annotations, declaration, resolve)
		local isColonMethod = (declaration:name() or ""):find(":", 1, true) ~= nil
		if written and written:kind() == KIND.fn then
			methodType = written
		elseif annotated then
			methodType = signatureTypeOf(declaration, annotated, valueIdx)
			-- A `:` method's signature is written without its receiver: `paramsFor` leaves `self`
			-- out, so the callable's parameters are the ones a caller writes. Saying so is what
			-- keeps a `doc:apply(change)` call from shifting every argument one place when the
			-- receiver happens to fit the first parameter's type.
			if methodType and methodType:kind() == KIND.fn and isColonMethod then
				methodType:setFlag(FLAG.IMPLICIT_SELF, true)
			end
		else
			methodType = inferCtx.fnTypes[valueIdx] or infer.at(inferCtx, valueIdx)
		end
		-- A `:` method's value is called without its receiver, which is how `d.bark` reads: the
		-- implicit `self` is part of the body, not of the callable the field holds.
		if methodType and methodType:kind() == KIND.fn and not annotated
		and isColonMethod and methodType:paramCount() > 0 then
			local params = {}
			for index = 2, methodType:paramCount() do params[#params + 1] = methodType:paramAt(index) end
			local stripped = types.fn(params, methodType:returns(), methodType:isVariadic(),
			methodType:isSpread(), methodType:variadic())
			-- The body's own result list travels with the callable: the second value of a call
			-- through a method is as knowable as the first, and dropping the list made it
			-- `unknown` for every caller. Before the body settles there is no list to copy, so
			-- the callable the body does write belongs to is read instead.
			local bodyValues = methodType:values()
			if #bodyValues > 0 then stripped:setValues(bodyValues) else stripped:setValuesFrom(methodType) end
			stripped:setFlag(FLAG.IMPLICIT_SELF, true)
			methodType = stripped
		end
		if methodType and methodType:kind() == KIND.fn then
			doc.classes.evolve(namespace, owner, methodName, methodType)
		end
	end

	--- Put every method written in this document onto its class. Run before the typing rounds,
	--- while the class is built, and again after them, when an unannotated body has a result: the
	--- field a call site reads is the callable the body settled on, not the placeholder it was.
	local function evolveMethods()
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local valueIdx = declaration:valueIndex()
		if valueIdx then
			local className, methodName = methodNameOf(declaration:name() or "")
			-- Only the last segment names the method: `A.B.c` is a method of `A.B`.
			local owner = className and (namespace.classes[className] and className or classOfTable[className])
			if owner and methodName then
				---@cast owner string
				---@cast methodName string
				local annotated = signatureOfDecl[index]
				evolveMethod(owner, methodName, valueIdx, declaration, annotated)
			end
		end
	end
	for at = 1, parsed:kindCount(AST_KIND.assignment) do
		local node = parsed:kindAt(AST_KIND.assignment, at)
		local valueIdx = parsed:valueIndex(node)
		if valueIdx and parsed:kind(valueIdx) == AST_KIND["function"] then
			local targetIdx = parsed:target(node)
			local written = targetIdx and writtenNameOf(parsed, targetIdx)
			-- A name that is not there leaves both unset; `written and written:match(...)` would take
			-- only the first capture, since a value written with `and` is one value.
			if written then
				local className, methodName = methodNameOf(written)
				local owner = className and (namespace.classes[className] and className or classOfTable[className])
				if owner and methodName then
					---@cast owner string
					---@cast methodName string
					-- The assignment form has no declaration record, but the method still has a name:
					-- `Foo.bar = function(self, ...)` keeps its receiver because the written name uses
					-- `.`, while `Foo:bar = function(...)` does not.
					-- The assignment form has no declaration record, so the little a field function
					-- needs — its name, where it starts, and that it is written on a field — is here.
					local synthetic = declarations:make({
						name = written, start = parsed:start(node), stop = parsed:stop(node),
						depth = parsed:depth(node), qualifier = "field", valueIdx = valueIdx,
					})
					evolveMethod(owner, methodName, valueIdx, synthetic)
				end
			end
		end
	end
	end
	evolveMethods()
	if counters then mark("methods") end
	-- Declaration first, typing second. Every name is in scope before any initializer is
	-- typed, so `local v = t.foo` can resolve `t` even though it was declared earlier.
	---@type table<integer, lye.analyzer.Variable>
	local byDeclaration = {}
	for declarationId = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(declarationId)
		local qualifier = declaration:qualifier() --[[@as string]]
		if qualifier ~= "label" then
			local name = declaration:name() --[[@as string]]
			-- `function f()` is sugar for `f = function()`, so when a local `f` is in scope it
			-- writes that name rather than only declaring a global. The parse records it as a
			-- global declaration because it cannot see scopes; here it is one more write to the
			-- name the reader resolves at this offset, and the earlier declaration keeps every read.
			if qualifier == "global" and name and not name:find("[%.:]") then
				local existing = lookupIn(scopeAt(self, declaration:start()), name, declaration:start())
				local valueIdx = existing and declaration:valueIndex() or nil
				if existing and valueIdx then
					local list = existing.assignments
					list[#list + 1] = {
						at = declaration:start(), stop = declaration:stop(), valueIdx = valueIdx,
						type = types.mutable(), valuePosition = 1,
					}
				end
			end
			local explicit = false
			local declared = declaredTypeFor(parsed, annotations, declaration, resolve)
			---@type lye.analyzer.Variable?
			local receiver
			if declared then explicit = true end
			if not declared then
				-- Only annotations make a declared signature: an unannotated function is typed
				-- from its own body, which already carries the parameters and the inferred return.
				local mine = signatureOfDecl[declarationId]
				if mine then
					declared = signatureTypeOf(declaration, mine)
					explicit = true
				else
					local ownerId = paramOwner[declarationId]
					local owned = ownerId and signatureOfDecl[ownerId]
					-- A parameter of a generic function is that function's variable: inside `id`
					-- the value is `T`, not the unknown an unbound call site has to offer. The
					-- binding at a call replaces it, and the body is checked against the variable.
					declared = paramTypeOf(owned and owned.params, name,
					withGenerics(owned and owned.generics, owned and owned.constraints, resolve, true))
					if declared then explicit = true end
					-- `self` is the receiver, and a method is declared `function Foo:bar`, so the
					-- class is named right there. A generic class's receiver is that class with
					-- its own parameters: inside `Map:get` the value is `Map<K, V>`, so `self.data`
					-- holds `V` rather than the unknown a bare `Map` stands for.
					if not declared and name == "self" and ownerId then
						local ownerDecl = declarations:at(ownerId)
						local ownerStart, ownerName = ownerDecl:start(), ownerDecl:name() or ""
						local className = ownerName:match("^(.-)%s*:")
						if className then
							local params = namespace.classes[className]
							or (classOfTable[className] and namespace.classes[classOfTable[className]])
							-- A method is written on the table that holds its class, so the class
							-- may have another name: `function Lye:checkpoint` belongs to the
							-- `---@class lye.Server` declared over `local Lye = {}`.
							local typeName = params and params.name or className
							local text = typeName
							if params and #params.params > 0 then
								text = typeName .. "<" .. table.concat(params.params, ", ") .. ">"
							end
							-- Only a class this document declares types the receiver. A name the
							-- batch declares elsewhere is another file's class, and `local C = {}`
							-- here is a plain table that happens to share its spelling; resolving
							-- the bare name through `elsewhere` made an unrelated file's
							-- `---@class C` change this body's `self`.
							if params then
								declared = resolve(text)
								explicit = declared ~= nil
							end
							-- An unannotated table has no class to name, but the method is written
							-- on the table itself: `function obj:inc()` is handed `obj`, so the
							-- receiver is that name's type.
							if not declared then
								receiver = lookupIn(scopeAt(self, ownerStart), className, ownerStart)
							end
						end
					end
					-- A function literal handed to `ffi.cast` is called by C, so its parameters are the ones the
					-- header declares: `ptr` is a pointer rather than a Lua string. The plugin that knows
					-- the construct answers; a declaration that has its own annotation keeps it.
					if not declared then
						declared = providerParameter(declaration)
						explicit = declared ~= nil
					end
					-- A parameter with no `@param` is `any`: the arity is known, the type is not.
					-- A callback that is handed to a signature gets its parameters from that
					-- signature instead, which is what `explicit` leaves room for.
					if not declared and qualifier == "param" and not receiver then
						declared = types.ANY_TYPE
					end
				end
			end
			local declarationStart, declarationStop = declaration:start(), declaration:stop()
			local valueIdx = declaration:valueIndex()
			local variable = {
				declaration = declaration,
				name = name,
				qualifier = qualifier,
				start = declarationStart,
				-- Where the name comes into scope. `local function f` is sugar for declaring `f`
				-- and then assigning it, so its body reads the `f` being made; every other
				-- initializer is read in the scope above, where the name does not exist yet.
				visibleFrom = declaration:isFunction() and declarationStart
				or (valueIdx and parsed:stop(valueIdx) or declarationStop),
				stop = declarationStop,
				scope = scopeAt(self, declarationStart),
				declared = declared,
				receiver = receiver,
				declaredExplicit = explicit,
				initializer = types.mutable(),
				assignments = {},
				references = {},
			}
			self.variables[#self.variables + 1] = variable
			variable.id = #self.variables
			self.byStart[declarationStart] = variable
			byDeclaration[declarationId] = variable
			-- A class written above the local that defines its value names what the local is
			-- built into; the fields and methods below complete it, so the checks do not compare
			-- the initializer against the finished class. The second answer is asked again here
			-- rather than kept in a local: this loop is at LuaJIT's local-variable limit.
			if declared ~= nil and declared:kind() == KIND.class
			and select(2, declaredTypeFor(parsed, annotations, declaration, resolve)) then
				variable.declaredOwnClass = true
			end
			-- Every declaration is kept, not just the last: the scope is a list per name.
			local declared = variable.scope.variables[name]
			if not declared then
				declared = {}
				variable.scope.variables[name] = declared
			end
			declared[#declared + 1] = variable
		end
	end

	if counters then mark("declare") end
	-- `G = 5` at the top level declares a global without a declaration record, so nothing owned
	-- its type and every read below it was unknown. The assignment is the declaration: one
	-- variable per assigned global, in the root scope, whose type is the union of its writes.
	do
		---@type table<string, lye.analyzer.Variable>
		local globals = {}
		for _, assignment in ipairs(collectAssignments(parsed)) do
			local name = assignment.name
			if not name:find("[%.:]")
			and not lookupIn(scopeAt(self, assignment.at), name, assignment.at) then
				local variable = globals[name]
				if not variable then
					local declaration = declarations:make({
						name = name, start = -1, stop = -1, depth = 0, qualifier = "global",
					})
					variable = {
						declaration = declaration, name = name, qualifier = "global",
						start = -1, stop = -1, scope = self.root,
						-- An assigned global can be read before the assignment ran; unknown says
						-- nothing rather than the mutable placeholder every write would be
						-- absorbed by.
						initializer = types.UNKNOWN_TYPE,
						assignments = {}, references = {},
					}
					globals[name] = variable
					self.variables[#self.variables + 1] = variable
					variable.id = #self.variables
				end
				self.root.variables[name] = self.root.variables[name] or { variable }
				-- A lookup of the name before this point cached "not declared"; the name is now.
				local names = self.root.names
				if names then names[name] = nil end
			end
		end
	end
	-- Names taking one position each of a call's several results are tied to one answer:
	-- `local at, to = spanOf(...)` gives both from whichever `return` ran, so a condition on `at`
	-- says which answer `to` has. That is also what `local ok, value = pcall(f)` is: the value is
	-- the called function's only where the status is true, and the error object otherwise. The
	-- groups are read from the syntax alone; the answers themselves are asked when a read is
	-- narrowed, since by then the callee's body is known.
	self.correlations = nil
	for _, variable in ipairs(self.variables) do variable.correlations = nil end
	do
		---@type table<integer, table<integer, lye.analyzer.Variable>>
		local groups = {}
		---@param callIdx integer
		---@param position integer
		---@param variable lye.analyzer.Variable
		local function tie(callIdx, position, variable)
			local group = groups[callIdx]
			if not group then
				group = {}
				groups[callIdx] = group
			end
			group[position] = variable
		end
		for _, variable in ipairs(self.variables) do
			local declaration = variable.declaration
			local valueIdx = declaration:valueIndex()
			if valueIdx and parsed:kind(valueIdx) == AST_KIND.call
			and not (declaration:name() or ""):find("[%.:]") then
				tie(valueIdx, declaration:valuePosition() or 1, variable)
			end
		end
		for at = 1, parsed:kindCount(AST_KIND.assignment) do
			local node = parsed:kindAt(AST_KIND.assignment, at)
			local targetCount = parsed:targetCount(node)
			local valueCount = parsed:targetValueCount(node)
			if targetCount > 0 and valueCount > 0 then
				---@type table<integer, { variable: lye.analyzer.Variable, position: integer }[]>
				local written = {}
				local positionCount = parsed:targetPositionCount(node)
				local nodeStart = parsed:start(node)
				for index = 1, targetCount do
					local targetIdx = parsed:targetAt(node, index)
					local name = writtenNameOf(parsed, targetIdx)
					local valueIdx = parsed:targetValueAt(node, index)
					if name and not name:find("[%.:]") and parsed:kind(valueIdx) == AST_KIND.call then
						local variable = lookupIn(scopeAt(self, nodeStart), name, nodeStart)
						if variable then
							local list = written[valueIdx]
							if not list then
								list = {}
								written[valueIdx] = list
							end
							list[#list + 1] = {
								variable = variable,
								position = positionCount > 0 and parsed:targetPositionAt(node, index) or 1,
							}
						end
					end
				end
				for valueIdx, list in pairs(written) do
					if #list > 1 then
						for _, entry in ipairs(list) do
							tie(valueIdx, entry.position, entry.variable)
						end
					end
				end
			end
		end
		for callIdx, group in pairs(groups) do
			local size = 0
			for _ in pairs(group) do size += 1 end
			if size > 1 then
				local at = parsed:start(callIdx)
				---@type table<integer, lye.analyzer.Variable>
				local byPosition = {}
				for position, variable in pairs(group) do byPosition[position] = variable end
				for position, variable in pairs(group) do
					local entries = variable.correlations
					if not entries then
						entries = {}
						variable.correlations = entries
					end
					entries[#entries + 1] = {
						at = at, callIdx = callIdx, position = position, byPosition = byPosition,
					}
				end
			end
		end
	end

	-- Every name is in scope now; an empty table can take the shape the calls written below
	-- expect from it, before typing reads the table through `ipairs` and friends.
	evolveUnknownTables()
	if counters then mark("evolveTables") end

	-- Which item declares each variable: a local of a rooted item, or nothing for a module-level
	-- name. A name whose item is reused keeps what the previous analysis worked out; the rest are
	-- typed again.
	---@type table<string, lye.analyzer.Variable[]>
	local varsByItem = {}
	for _, variable in ipairs(self.variables) do
		local owner = ownerItemAt(variable.start, variable.stop or variable.start)
		if owner and owner.kind == "function" then push(varsByItem, owner.id, variable) end
	end
	---@param declarationId integer?
	local function annotatedReturns(declarationId)
		local signature = declarationId and signatureOfDecl[declarationId]
		return signature ~= nil and signature.returns ~= nil
	end
	-- What a reused item's body left in its names. The return of an unannotated callable is the
	-- one thing a dirty caller reads through a reused body, and it is promoted into the fresh
	-- callable this analysis built rather than shared, so a later invalidation can clear it.
	for _, entry in ipairs(cleanList) do
		local cache = entry.old.cache
		local variables = varsByItem[entry.item.id] or {}
		local byRelative = {}
		for _, variable in ipairs(variables) do
			byRelative[variable.declaration:start() - entry.item.start] = variable
		end
		for _, record in ipairs(cache and cache.variables or {}) do
			local mapped = record.rel
			local splitRel = entry.splitRel
			if splitRel and mapped >= splitRel then mapped += entry.shift or 0 end
			local variable = byRelative[mapped]
			if variable and variable.name == record.name then
				if record.initializer then variable.initializer = record.initializer end
				if record.evolvedType then variable.evolvedType = reuse.copyType(record.evolvedType) end
				for position, held in ipairs(record.assignments or {}) do
					local assignment = variable.assignments[position]
					if assignment then assignment.type = held end
				end
				local cached = record.declared
				if cached ~= nil then
					if variable.declared ~= nil and variable.declared:kind() == KIND.fn then
						local declaredReturns = variable.declared:returns()
						local cachedReturns = cached:returns()
						if types.isMutable(declaredReturns) and cachedReturns then
							types.promote(declaredReturns, cachedReturns)
						end
						local cachedValues = cached:values()
						if cachedValues then
							local values = {}
							for position, value in ipairs(cachedValues) do
								values[position] = reuse.copyType(value)
							end
							variable.declared:setValues(values)
						end
						variable.declared:setAlternatives(copyAlternatives(cached:alternatives()))
					elseif not variable.declaredExplicit then
						-- A loop variable is declared by the header rather than the parser: its
						-- fresh declaration has no type until the loop is typed, and a reused body
						-- is never typed again. A parameter nothing annotated is the same: its
						-- fresh declaration is `any` until the body's own uses say what it must
						-- be, and the cached answer is what that pass settled on.
						variable.declared = reuse.copyType(cached)
					end
				end
				if record.inferred ~= nil and not variable.declaredExplicit
					and not variable.isContextual then
					-- What the call sites handed the parameter last time. Kept apart from
					-- `declared`, because it is what the body reads and not a promise a call is
					-- checked against.
					variable.inferred = reuse.copyType(record.inferred)
				end
				if deps then shadow.touch(variable) end
			end
		end
	end

	if counters then mark("seedVars") end
	-- Forget what a reused item was seeded with, because something it reads changed. The callable
	-- objects are the ones the class this item evolved onto holds, so they are reset in place
	-- rather than replaced.
	---@param id string
	local function unseedItem(id)
		bumpFlowEpoch(self)
		for _, variable in ipairs(varsByItem[id] or {}) do
			variable.evolvedType = nil
			variable.inferred = nil
			variable.initializer = types.mutable()
			for _, assignment in ipairs(variable.assignments) do assignment.type = types.mutable() end
			if deps then shadow.touch(variable) end
			if variable.declared and types.isFn(variable.declared)
			and not annotatedReturns(variable.declaration:index()) then
				variable.declared:setReturns(types.mutable())
				variable.declared:setValues(nil)
				variable.declared:setAlternatives(nil)
			end
		end
		for _, index in ipairs(fnIndexesByItem[id] or {}) do
			local held = inferCtx.fnTypes[index]
			local declaration = bodyOwner[index]
			if held and not annotatedReturns(declaration) then
				held:setReturns(types.mutable())
				held:setValues(nil)
				held:setAlternatives(nil)
			end
		end
		for _, index in ipairs(callIndexesByItem[id] or {}) do inferCtx.callTypes[index] = nil end
		for _, declarationId in ipairs(declarationsByItem[id] or {}) do
			local declaration = declarations:at(declarationId)
			local name = declaration:name()
			local signature = name and signatures[name]
			if signature and signature.declaration == declaration then
				signature.inferred = nil
				signature.inferredValues = nil
			end
		end
	end

	--- The type of the table a name is a field of: `x` in `x.call`, `A.B` in `A.B.c`. A local,
	--- a global or a class all answer, and a dotted name is walked one field at a time.
	--- The written name's type, as a `---@type` for the reason `declaredField` gives.
	---@type fun(text: string, offset: integer): lye.Type?
	local function receiverTypeOf(text, offset)
		local variable = lookupIn(scopeAt(self, offset), text, offset)
		-- The variable first, the name second: what a name resolves to is what it was declared as, and
		-- the fall-through covers names nothing declares. Two branches, because `a or f(a)` does not narrow.
		if variable then
			local found = variable
			if found.declared then return found.declared end
			return typeAt(self, found, offset)
		end

		local held = resolve(text)
		if held or not text:find(".", 1, true) then return held end
		local head, rest = text:match("^([%w_]+)%.(.+)$")
		if not head or not rest then return nil end
		---@type lye.analyzer.Variable?
		local root = lookupIn(scopeAt(self, offset), head, offset)
		---@type lye.Type?
		local found
		if root then
			---@type lye.analyzer.Variable
			local held = root
			found = held.declared or typeAt(self, held, offset)
		else
			found = resolve(head)
		end
		for segment in rest:gmatch("[%w_]+") do
			---@cast segment string
			found = declaredField(found, segment)
		end
		return found
	end

	-- A field written onto a value is part of that value's shape, whether or not the writer called it
	-- a class. `local M = {}` given its functions below is how a Lua module is written — the whole
	-- of `string.buffer` in the definitions is written that way, and so is most Lua written by hand.
	-- Without this the table a `require` hands back has no fields at all, so `M.add` reads as nil
	-- and `M.` completes nothing.
	--
	-- It runs after every name is in scope, because the value a field is written on is looked up by
	-- name, and before the typing rounds, because the type it is given here is the one those rounds
	-- read: the literal's own table, not a copy.
	--- Whether the statement at `offset` has a `---@type` immediately above it. An annotated
	--- field assignment is a promise about the class table it writes, not just the literal value.
	--- When `stopOffset` names the statement's end, a `---@type` on the same line after it counts
	--- too: `declaredTypeFor` reads that spelling as the declaration's type, and a field left the
	--- inferred initializer has its literals widened by a later element write.
	---@param offset integer
	---@param stopOffset integer? the statement's end, for the trailing annotation
	local function hasTypeAnnotation(offset, stopOffset)
		local written = annotations.annotations or {}
		for index = #written, 1, -1 do
			local annotation = written[index]
			if annotation.stop < offset then
				-- The nearest annotation above decides the block: a `---@class` or `---@field`
				-- describes something else, and a type with code between it and the statement
				-- describes that code. Either way a trailing annotation may still be the
				-- statement's own, so this is not a final false when one may follow.
				if annotation.tag == "type" then
					-- A directive may sit between the type and the statement it describes.
					local between = source:sub(annotation.stop + 1, offset - 1)
					:gsub("%-%-%-@diagnostic[^\n]*", "")
					if between:match("^%s*$") then return true end
				end
				break
			end
		end
		if not stopOffset then return false end
		for index = 1, #written do
			local annotation = written[index]
			if annotation.start > stopOffset then
				if not sameLine(parsed, stopOffset, annotation.start) then return false end
				return annotation.tag == "type" or annotation.tag == "as"
			end
		end
		return false
	end

	--- The first byte of the statement a declaration opens: a function's name start leaves the
	--- `function` keyword between an annotation and the declaration it describes.
	---@param declaration lye.Declaration|lye.analyzer.SyntheticDeclaration
	local function statementStart(declaration)
		local anchorIdx = declaration:anchorIndex()
		local anchor = anchorIdx and parsed.tokens.arena[anchorIdx]
		return anchor and anchor.start or declaration:start()
	end

	--- Whether a value writes nothing to a shape: nil leaves the key absent, and a placeholder or
	--- an unknown is no evidence about what was stored.
	---@param value lye.Type?
	local function isWrittenValue(value)
		-- A settled unknown is still a value the write put there: the field exists and holds
		-- nothing this analysis can name, which is different from a write that has not settled.
		-- Dropping it made `types.FUNCTION = types.fn(...)` absent from the module's table when
		-- the callable's result was unknown, so a reader of the module found no field at all.
		if value == nil then return false end
		local kind = value:kind()
		return kind ~= KIND["nil"] and kind ~= KIND.void and not types.isMutable(value)
	end

	--- Write a value into one field of a shape the program built. The shape is the identity every
	--- reference shares, so a write through an alias, a parameter, a returned table or a closure
	--- lands where every reader looks. A field the constructor did not write becomes optional: a
	--- read the write does not dominate may see nil. The literal the constructor wrote goes away
	--- once the field is written, because the field is no longer that one value.
	---@param held lye.Type
	---@param field string
	---@param value lye.Type the widened value the field holds
	---@param entry lye.doc.FieldWrite?
	---@param literalValue lye.Type? the value before widening, when widening changed it
	local function putShapeField(held, field, value, entry, literalValue)
		if held:kind() ~= KIND.object or not held:isInferred() then return false end
		local previous = held:field(field)
		-- A metatable key is how the table answers reads, not a data field a reader may find nil:
		-- `Class.__index = Class` is the whole answer, and making it optional would break the
		-- metatable chain the checks follow.
		local nextType
		if previous ~= nil then
			nextType = types.combine(previous, value)
			-- Combining a union with a value it already holds builds a fresh row whose display is
			-- the union it came from. Keeping the old row makes the write idempotent: the settle
			-- round that applies it again finds the same field, so it does not retype the document
			-- for a change nobody can see.
			if nextType ~= previous and types.display(nextType) == types.display(previous) then
				nextType = previous
			end
		elseif field:sub(1, 2) == "__" then
			nextType = value
		else
			-- The constructor did not write the field, so it is there only because a write put it:
			-- a read the write does not dominate may see nil.
			nextType = types.union({ value, types.NIL_TYPE })
			local added = held:addedFields()
			if added == nil then
				added = {}
				held:setAddedFields(added)
			end
			added[field] = true
		end
		local changed = nextType ~= previous
		held:setField(field, nextType)
		-- The literal values written to a field are kept while every write is a literal: a
		-- declared field may name a literal union (`kind: "local"|"global"|"field"|"type"`), and
		-- the widened field cannot be compared with it. A write of a non-literal makes the set
		-- open, so the widened type is the only honest answer from then on.
		local widened = held:widenedFields()
		if literalValue ~= nil and not (widened and widened[field]) then
			local literals = held:literalFields()
			if literals == nil then
				literals = {}
				held:setLiteralFields(literals)
			end
			literals[field] = literals[field] ~= nil
				and types.combine(literals[field], literalValue) or literalValue
		else
			local literals = held:literalFields()
			if literals ~= nil then literals[field] = nil end
			if widened == nil then
				widened = {}
				held:setWidenedFields(widened)
			end
			widened[field] = true
		end
		if entry ~= nil then
			local writes = held:fieldWrites()
			if writes == nil then
				writes = {}
				held:setFieldWrites(writes)
			end
			local list = writes[field]
			if list == nil then
				list = {}
				writes[field] = list
			end
			local known = false
			for index = 1, #list do
				if list[index].at == entry.at and list[index].valueIdx == entry.valueIdx then known = true break end
			end
			if not known then
				-- The arena keeps this record for the life of the process, so it must not name the
				-- analysis or a scope: the ids are all a later read of this shape needs.
				list[#list + 1] = {
					at = entry.at, stop = entry.stop, valueIdx = entry.valueIdx,
					valuePosition = entry.valuePosition, scopeId = entry.scopeId,
					fileId = self.analysisId, type = entry.type,
				}
			end
		end
		return changed
	end

	---@param base lye.Type
	---@param field string
	---@param value lye.Type
	---@param entry lye.doc.FieldWrite?
	---@param literalValue lye.Type?
	local function putShapeFieldEverywhere(base, field, value, entry, literalValue)
		local changed = false
		if base:kind() == KIND.union then
			for index = 1, base:memberCount() do
				if putShapeField(base:memberAt(index), field, value, entry, literalValue) then changed = true end
			end
		elseif putShapeField(base, field, value, entry, literalValue) then
			changed = true
		end
		return changed
	end

	--- A write to `base.field`. The base expression is typed where it is written, and the type it
	--- answers with is the shape every name holding the same table shares.
	---@param baseIdx integer
	---@param field string
	---@param valueIdx integer?
	---@param valuePosition integer?
	---@param at integer
	---@param stop integer?
	---@param targetIdx integer?
	---@param valueType lye.Type? overrides the value read, for an annotated write
	---@return boolean changed
	---@return boolean? pending a base or a value the round could not settle yet
	local function writeShapeField(baseIdx, field, valueIdx, valuePosition, at, stop, targetIdx, valueType)
		-- The base was typed in the first pass, while the table it names was still a placeholder;
		-- asking again is what lets a write through a parameter or a returned table find its shape.
		if inferCtx.cache[baseIdx] ~= nil then inferCtx.cache[baseIdx] = nil end
		if valueIdx and inferCtx.cache[valueIdx] ~= nil then inferCtx.cache[valueIdx] = nil end
		local base = infer.at(inferCtx, baseIdx)
		if base == nil or types.isMutable(base) then
			local waits = shapeWaitsByResult[self]
			if not waits then
				waits = {}
				shapeWaitsByResult[self] = waits
			end
			if targetIdx ~= nil then
				if waits[targetIdx] then return false end
				waits[targetIdx] = true
			end
			return false, true
		end
		local value = valueType
		if value == nil then
			if valueIdx == nil then return false end
			value = infer.valuesAt(inferCtx, valueIdx, valuePosition or 1)
		end
		local pending = false
		if value ~= nil and types.isMutable(value) then
			-- The write happened; only its value is still a placeholder. The field is present, and
			-- a settled unknown says what can be said about it until the value settles. The field
			-- matters: `types.FUNCTION = types.fn(...)` is how a module exposes the callable, and
			-- dropping the write left a reader of the module with no field at all. One more round
			-- is worth it only while the field is new; after that the write is banked.
			if base:kind() == KIND.object and base:field(field) == nil then pending = true end
			value = types.UNKNOWN_TYPE
		end
		if not isWrittenValue(value) then return false, pending end
		---@cast value lye.Type
		local literalValue = value
		value = types.widenLiteral(value)
		if value == literalValue then literalValue = nil end
		---@type lye.doc.FieldWrite
		local entry = {
			at = at, stop = stop, valueIdx = valueIdx, valuePosition = valuePosition or 1,
			scope = scopeAt(self, at), scopeId = scopeAt(self, at).id, file = self,
			fileId = self.analysisId, type = valueType,
		}
		return putShapeFieldEverywhere(base, field, value, entry, literalValue), pending
	end

	--- A write through a computed key. It says what the table holds at that key, which is what a
	--- read of any key of the same family answers.
	---@param baseIdx integer
	---@param keyIdx integer
	---@param valueIdx integer?
	---@param valuePosition integer?
	---@param at integer
	---@param stop integer?
	---@param valueType lye.Type?
	local function writeShapeIndex(baseIdx, keyIdx, valueIdx, valuePosition, at, stop, valueType)
		if inferCtx.cache[baseIdx] ~= nil then inferCtx.cache[baseIdx] = nil end
		if keyIdx and inferCtx.cache[keyIdx] ~= nil then inferCtx.cache[keyIdx] = nil end
		if valueIdx and inferCtx.cache[valueIdx] ~= nil then inferCtx.cache[valueIdx] = nil end
		local base = infer.at(inferCtx, baseIdx)
		if base == nil or types.isMutable(base) then return false, true end
		local key = infer.at(inferCtx, keyIdx)
		-- What the key *is*, not what its type is called: a string value written as a key is a
		-- string, and a number is what an annotation writes as `integer`. An unknown says nothing.
		local word
		if key then
			local keyKind = key:kind()
			if keyKind ~= KIND.unknown and keyKind ~= KIND.any then
				if types.satisfies(key, types.NUMBER) then
					word = "integer"
				elseif types.satisfies(key, types.STRING) then
					word = "string"
				else
					word = KIND_NAME[keyKind]
				end
			end
		end
		if word == nil or word == "nil" or word == "void" then return false end
		local value = valueType
		if value == nil then
			if valueIdx == nil then return false end
			value = infer.valuesAt(inferCtx, valueIdx, valuePosition or 1)
		end
		if value ~= nil and types.isMutable(value) then return false, true end
		if not isWrittenValue(value) then return false end
		---@cast value lye.Type
		local literalValue = value
		value = types.widenLiteral(value)
		if value == literalValue then literalValue = nil end
		-- Storing nil removes the key, so a value that may be nil leaves the value type without
		-- it: `map[k] = maybe` can only store the non-nil part, and the key may simply be absent.
		local present = types.excludeType(value, types.NIL_TYPE)
		if present ~= nil then
			value = present
			if literalValue ~= nil then literalValue = types.excludeType(literalValue, types.NIL_TYPE) end
		end
		if value == nil or value:kind() == KIND["nil"] then return false end
		local changed = false
		if base:kind() == KIND.union then
			for index = 1, base:memberCount() do
				if applyIndexWrite(base:memberAt(index), word, key, value, literalValue) then changed = true end
			end
		elseif applyIndexWrite(base, word, key, value, literalValue) then
			changed = true
		end
		return changed
	end

	--- Every field write the document makes, applied to the shape it writes. Run before the typing
	--- rounds and again after them: a write through a parameter or a returned table names a value
	--- only the rounds can settle.
	---@param onlyId string? one item, when an item was invalidated after the setup pass
	local function applyShapeWrites(onlyId)
		local changed, pending = false, false
		-- The writes to apply are read out of the parse tree once. The tree does not change while
		-- the document is analysed, and every settle round walked all of it to ask the same
		-- questions about the same targets again.
		local ops = self.shapeWrites
		if not ops then
			ops = {}
			for at = 1, parsed:kindCount(AST_KIND.assignment) do
				local node = parsed:kindAt(AST_KIND.assignment, at)
				local start, stop = parsed:start(node), parsed:stop(node)
				-- A statement with one target carries only that target; one with several carries the
				-- list. Position 0 stands for the single target, so both are one loop.
				local targetCount = parsed:targetCount(node)
				local positionCount = parsed:targetPositionCount(node)
				local onlyTarget = parsed:target(node)
				local first = targetCount > 0 and 1 or 0
				local last = targetCount > 0 and targetCount or 0
				for position = first, last do
					local targetIdx = position == 0 and onlyTarget or parsed:targetAt(node, position)
					local valueIdx, valuePosition
					if position == 0 then
						valueIdx = parsed:valueIndex(node)
						valuePosition = 1
					else
						valueIdx = positionCount > 0 and parsed:targetValueAt(node, position)
							or parsed:valueIndex(node)
						valuePosition = positionCount > 0 and parsed:targetPositionAt(node, position) or 1
					end
					if targetIdx ~= nil and parsed:kind(targetIdx) == AST_KIND.index then
						local baseIdx = parsed:target(targetIdx)
						if baseIdx then
							if parsed:is(targetIdx, AST_FLAG.DYNAMIC) then
								local keyIdx = parsed:key(targetIdx)
								if keyIdx then
									ops[#ops + 1] = {
										baseIdx = baseIdx, keyIdx = keyIdx, valueIdx = valueIdx,
										valuePosition = valuePosition, start = start, stop = stop,
										anchorIdx = parsed:anchorIndex(node),
									}
								end
							else
								local field = parsed:field(targetIdx)
								if field then
									ops[#ops + 1] = {
										baseIdx = baseIdx, field = field, valueIdx = valueIdx,
										valuePosition = valuePosition, start = start, stop = stop,
										targetIdx = targetIdx, anchorIdx = parsed:anchorIndex(node),
									}
								end
							end
						end
					end
				end
			end
			self.shapeWrites = ops
		end
		for index = 1, #ops do
			local op = ops[index]
			local nodeOwner = onlyId and ownerItemAt(op.start, op.stop)
			if not onlyId or (nodeOwner and nodeOwner.id == onlyId) then
				local wrote, waiting
				if op.field then
					-- A `---@type` written over the assignment says what the write stores; the
					-- literal behind it does not get to widen the field back to `table`.
					local annotatedType
					if op.targetIdx ~= nil and hasTypeAnnotation(op.start, op.stop) then
						local synthetic = declarations:make({
							name = "", start = op.start, stop = op.stop,
							depth = parsed:depth(op.targetIdx), qualifier = "field",
							valueIdx = op.valueIdx, anchorIdx = op.anchorIdx,
						})
						annotatedType = declaredTypeFor(parsed, annotations, synthetic, resolve)
					end
					wrote, waiting = writeShapeField(op.baseIdx, op.field, op.valueIdx,
						op.valuePosition, op.start, op.stop, op.targetIdx, annotatedType)
				else
					wrote, waiting = writeShapeIndex(op.baseIdx, op.keyIdx, op.valueIdx,
						op.valuePosition, op.start, op.stop)
				end
				if wrote then changed = true end
				if waiting then pending = true end
			end
		end
		return changed or pending
	end

	---@param written string the name as written, `M.field`, `M:field` or `A.B.field`
	---@param offset integer
	---@param fieldType lye.Type?
	---@param annotated boolean? whether a `---@type` is written directly above the assignment
	local function addTableField(written, offset, fieldType, annotated)
		if not fieldType then return end
		local base, field = written:match("^(.-)[%.:]([%w_]+)$")
		---@cast base string?
		---@cast field string?
		if not base or base == "" then return end
		---@cast field string
		local first, rest = base:match("^([%w_]+)%.?(.*)$")
		if not first or not rest then return end
		---@type lye.analyzer.Variable?
		local variable
		if first then variable = lookupIn(scopeAt(self, offset), first, offset) end
		-- An annotation governs the value: `---@type App local x = {}` is an App, and a method written on
		-- `x` belongs to App — which the class pass above has given it — not to the literal behind it.
		-- A `---@type` over a field assignment is different: it says the class table itself gains that
		-- field (`gl.clearColor = ...` is how an OpenGL entry point is installed).
		if variable and variable.declared then
			-- A class *table* gains the fields written on it; a value of the class does not. An
			-- instance `---@type T local t = {}` writes its own fields, and letting those writes
			-- evolve T made `t.a, t.n = f()` give the class the values in target order.
			local isClassTable = namespace.classes[first or ""] ~= nil or classOfTable[first or ""] ~= nil
			local declaredType = variable.declared
			if isClassTable and declaredType:kind() == KIND.class and base == first and rest == "" then
				-- A function assigned without an annotation is the body of a method; it is
				-- already added by the method pass, and its untyped parameters here would make
				-- the field look like an unknown callable. A value or an annotated assignment is
				-- a real field of the class table.
				-- A metatable key assigned on the class table (`C.__index = C`) is how an instance
				-- finds its methods; it is never a data field every instance must carry.
				local add = fieldType ~= nil and field:sub(1, 2) ~= "__"
				and (annotated or fieldType:kind() ~= KIND.fn)
				if add and declaredType:field(field) == nil then
					declaredType:setField(field, fieldType)
				end
			end
			return
		end
		local declaration = variable and variable.declaration
		-- A table this document builds gains the fields written on it. A local holding an
		-- annotated table — `local config = defaults` — answers with that annotation's type,
		-- which every other reader shares, so a write through the local must not change it.
		local valueIdx = declaration and declaration:valueIndex()
		local isTableLiteral = valueIdx ~= nil and parsed:kind(valueIdx) == AST_KIND.table
		---@type lye.Type?
		local held
		if isTableLiteral then
			held = infer.at(inferCtx, valueIdx)
		elseif not valueIdx then
			held = receiverTypeOf(base, offset)
		end
		for segment in rest:gmatch("[%w_]+") do
			---@cast segment string
			if held then held = types.indexResult(held, segment) end
		end
		if held and held:kind() == KIND.object then
			-- Two writes to one field are two possible values, the same way a variable's own
			-- assignments are. A `---@type` written over one of them is the promise about that
			-- write, so it replaces what the literal behind it said rather than joining it.
			local previous = held:field(field)
			held:setField(field, (not annotated and previous)
				and types.combine(previous, fieldType) or fieldType)
		end
	end

	-- A write that lands on a module-level table only: a write inside a reused item to a table
	-- the item owns is already in that item's cached type.
	---@param written string
	---@param offset integer
	local function writesModuleTable(written, offset)
		local root = written:match("^([%w_]+)[%.:]")
		if not root then return false end
		local variable = lookupIn(scopeAt(self, offset), root, offset)
		if not variable then return true end
		local owner = ownerItemAt(variable.start, variable.stop or variable.start)
		return owner == nil
	end

	-- The callable a `function M.f` declaration is read as at its call sites, by the body it
	-- implements. A call reads the declared field type, not the inferred body callable, so the
	-- body's answers have to be attached to this object for a destructured caller to see them.
	self.declaredMethodTypes = {}
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local valueIdx = declaration:valueIndex()
		if valueIdx then
			local name = declaration:name() --[[@as string]]
			local className, methodName = methodNameOf(name)
			if className and methodName and not namespace.classes[className] then
				local start, stop = declaration:start(), declaration:stop()
				local owner = ownerItemAt(start, stop)
				if not (owner and plan.clean[owner.id]) or writesModuleTable(name, start) then
					local methodType = hasTypeAnnotation(statementStart(declaration))
					and declaredTypeFor(parsed, annotations, declaration, resolve) or nil
					if not methodType and signatureOfDecl[index] then
						methodType = signatureTypeOf(declaration, signatureOfDecl[index], valueIdx)
					end
					if not methodType then
						methodType = inferCtx.fnTypes[valueIdx]
						or infer.at(inferCtx, valueIdx)
					end
					if methodType then self.declaredMethodTypes[valueIdx] = methodType end
					addTableField(name, start, methodType)
				end
			end
		end
	end
	--- What a table holds at a computed key, read off the writes to it. Run before the rounds, where a
	--- key a literal spells is known, and again after them, where a name is.
	---@param onlyId string? one item, when an item was invalidated after the setup pass
	local function recordIndexedWrites(onlyId)
		-- Every write to a field or a computed key lands on the shape its base expression names,
		-- wherever the table came from: the constructor, an alias, a parameter, a returned table
		-- or a closure. A write before the typing rounds says what a literal key holds; one after
		-- them says what a name holds.
		local changed = applyShapeWrites(onlyId)
		-- A call that hands a generic list parameter an empty table grows that table, the way
		-- `list[#list + 1] = value` grows one: `push(list, value)` for
		-- `---@generic T ---@param list T[] ---@param value T` makes the table a `T[]` from the
		-- call's other argument. Only a call with an empty table in it can grow anything, and the
		-- parse tree does not change while the document is analysed, so those calls are found once.
		-- The growth reads argument types, so it waits for the typing rounds: inferring a table
		-- literal here would cache the not-yet-settled shape the rest of the walk then reads.
		local growCalls = self.typingStarted and self.growCalls or nil
		if self.typingStarted and not growCalls then
			growCalls = {}
			for at = 1, parsed:kindCount(AST_KIND.call) do
				local node = parsed:kindAt(AST_KIND.call, at)
				local argCount = parsed:argCount(node)
				for index = 1, argCount do
					local argIdx = parsed:argAt(node, index)
					local empty = false
					if parsed:kind(argIdx) == AST_KIND.table then
						empty = true
					elseif parsed:kind(argIdx) == AST_KIND.prefix then
						local callee = parsed:callee(argIdx)
						local start = parsed:start(argIdx)
						local variable = callee and lookupIn(scopeAt(self, start), callee, start) or nil
						local declaration = variable and variable.declaration
						local valueIdx = declaration and declaration:valueIndex()
						-- Only a table the document inferred: an annotated list is a promise, and
						-- a write that breaks it is a check's business rather than something to
						-- fold into the promise.
						empty = variable ~= nil and valueIdx ~= nil
						and parsed:kind(valueIdx) == AST_KIND.table
						and variable.declared == nil and variable.evolvedType == nil
					end
					if empty then
						growCalls[#growCalls + 1] = node
						break
					end
				end
			end
			self.growCalls = growCalls
		end
		for _, node in ipairs(growCalls or {}) do
			local start, stop = parsed:start(node), parsed:stop(node)
			local nodeOwner = onlyId and ownerItemAt(start, stop)
			if (not onlyId or (nodeOwner and nodeOwner.id == onlyId))
			and infer.bindGenericLists(inferCtx, node) then
				changed = true
			end
		end
		return changed
	end

	recordIndexedWrites()

	for at = 1, parsed:kindCount(AST_KIND.assignment) do
		local node = parsed:kindAt(AST_KIND.assignment, at)
		local valueIdx = parsed:valueIndex(node)
		if valueIdx then
			local targetIdx = parsed:target(node)
			local written = targetIdx and writtenNameOf(parsed, targetIdx)
			if written and written:find("[%.:]") then
				local start, stop = parsed:start(node), parsed:stop(node)
				local owner = ownerItemAt(start, stop)
				if not (owner and plan.clean[owner.id]) or writesModuleTable(written, start) then
					local annotated = hasTypeAnnotation(start, stop)
					if annotated then
						-- The anchor is what finds the block above the statement: without it the
						-- `---@type` the write is annotated with was never read.
						local synthetic = declarations:make({
							name = written, start = start, stop = stop,
							depth = parsed:depth(node), qualifier = "field", valueIdx = valueIdx,
							anchorIdx = parsed:anchorIndex(node),
						})
						addTableField(written, start,
							declaredTypeFor(parsed, annotations, synthetic, resolve), true)
					else
						-- The write is typed where it is written, and the shape it names is the one
						-- every reference shares, so `a.f = v` through an alias lands on `t` too.
						if targetIdx ~= nil and parsed:kind(targetIdx) == AST_KIND.index then
							local field = parsed:field(targetIdx)
							local baseIdx = parsed:target(targetIdx)
							if field and baseIdx then
								writeShapeField(baseIdx, field, valueIdx, 1, start, stop, targetIdx)
							end
						end
					end
				end
			end
		end
	end

	if counters then mark("fieldShapes") end
	-- The table-shape effects of one item's code. An item that was reused at setup time had these
	-- skipped, so an item early cutoff invalidates has to have them applied before it is typed.
	---@param id string
	local function applyItemShapes(id)
		for _, declarationId in ipairs(declarationsByItem[id] or {}) do
			local declaration = declarations:at(declarationId)
			local valueIdx = declaration:valueIndex()
			if valueIdx then
				local className, methodName = (declaration:name() or ""):match("^([%w_%.]+)%s*[%.:]([%w_]+)$")
				if className and methodName and not namespace.classes[className] then
					local methodType = hasTypeAnnotation(statementStart(declaration))
					and declaredTypeFor(parsed, annotations, declaration, resolve) or nil
					if not methodType and signatureOfDecl[declarationId] then
						methodType = signatureTypeOf(declaration, signatureOfDecl[declarationId], valueIdx)
					end
					if not methodType then
						methodType = inferCtx.fnTypes[valueIdx]
						or infer.at(inferCtx, valueIdx)
					end
					if methodType then self.declaredMethodTypes[valueIdx] = methodType end
					addTableField(declaration:name() --[[@as string]], declaration:start(), methodType)
				end
			end
		end
		recordIndexedWrites(id)
		for _, index in ipairs(assignmentsByItem[id] or {}) do
			local valueIdx = parsed:valueIndex(index)
			if valueIdx then
				local targetIdx = parsed:target(index)
				local written = targetIdx and writtenNameOf(parsed, targetIdx)
				if written and written:find("[%.:]") then
					local start, stop = parsed:start(index), parsed:stop(index)
					if hasTypeAnnotation(start, stop) then
						local synthetic = declarations:make({
							name = written, start = start, stop = stop,
							depth = parsed:depth(index), qualifier = "field", valueIdx = valueIdx,
						})
						addTableField(written, start,
							declaredTypeFor(parsed, annotations, synthetic, resolve), true)
					else
						local targetCount = parsed:targetCount(index)
						if targetCount <= 0 then
							if targetIdx ~= nil and parsed:kind(targetIdx) == AST_KIND.index then
								local field = parsed:field(targetIdx)
								local baseIdx = parsed:target(targetIdx)
								if field and baseIdx then
									writeShapeField(baseIdx, field, valueIdx, 1, start, stop, targetIdx)
								end
							end
						else
							local positionCount = parsed:targetPositionCount(index)
							for position = 1, targetCount do
								local writeTarget = parsed:targetAt(index, position)
								if parsed:kind(writeTarget) == AST_KIND.index then
									local field = parsed:field(writeTarget)
									local baseIdx = parsed:target(writeTarget)
									if field and baseIdx then
										local valuePosition = positionCount > 0
											and parsed:targetPositionAt(index, position) or 1
										writeShapeField(baseIdx, field,
											parsed:targetValueAt(index, position), valuePosition,
											start, stop, writeTarget)
									end
								end
							end
						end
					end
				end
			end
		end
	end

	--- Whether a field is one this document's own method declaration put on a class. A method
	--- written on a class is part of that class, so reading the field back as a promise the body
	--- has to keep would make every method its own annotation.
	---@param held lye.Type?
	---@param field string
	local function declaredHere(held, field)
		local name = held and held:name()
		local class = name and namespace.classes[name]
		if not class then return false end
		-- A `---@field` is a promise the body has to keep, even though the class also grew the field from
		-- this very declaration. Only a field with nothing but the method behind it describes itself.
		for _, declared in ipairs(class.fields or {}) do
			if declared.name == field then return false end
		end
		local evolved = name and namespace.evolved and namespace.evolved[name]
		return evolved ~= nil and evolved[field] ~= nil
	end

	--- A function written for a field takes the field's type: the parameters it declares and the
	--- result it gives are the ones the field was annotated with. A field a reader typed should
	--- not have to be typed again on the body that fills it in.
	---@param name string the name it is written for, `x.call` or `x:call`
	---@param valueIdx integer the function itself
	---@param list integer[]? the parameters it declares, `self` first
	local function adoptFieldFunction(name, valueIdx, list)
		local base, field = name:match("^(.-)%s*[%.:]([%w_]+)$")
		if not (base and base ~= "" and list and list[1]) then return end
		---@cast base string
		---@cast field string

		local held = receiverTypeOf(base, parsed:start(valueIdx))
		local wanted
		if declaredHere(held, field) then
			-- The method declaration evolved the field from its own body. When a parent declares
			-- it as well, the parent's signature is what the body and its callers are written for.
			wanted = inheritedField(held, field)
			if not wanted then return end
		else
			wanted = declaredField(held, field)
		end
		if not wanted then
			-- `function Cache:put()` is a method of the class `Cache`, which is often a local whose own type
			-- is the table it was built from. The name is the class, so the field is looked for there first.
			held = resolve(base)
			wanted = declaredField(held, field)
		end
		-- A class carries the method it evolved from this very declaration, with the parameters nothing
		-- has typed yet. When a `---@field` says what the signature is, that promise is read instead.
		local className = held and held:name()
		local byHand = className and doc.classes.fieldsOf(namespace, className)[field]
		if byHand then wanted = parseType(byHand.type, resolve) or wanted end
		-- An optional method — `view fun(...)?` — says the app may leave it out, not that a body
		-- that fills it in has no signature: the parameters are the non-nil half.
		if wanted and wanted:kind() == KIND.union then wanted = types.excludeType(wanted, types.NIL_TYPE) end
		if not wanted or wanted:kind() ~= KIND.fn then return end

		-- Either side may spell the receiver out and the other leave it implicit, and a body may
		-- leave trailing parameters out: `function App:update(message)` writes no window and is
		-- called with one anyway. So the lists line up from the start once the receiver is
		-- accounted for; only a signature that spells the owner as its first parameter names one.
		-- A signature spells the receiver when its first parameter is the owner, or is named
		-- `self` whatever its type says: `fun(self: T, dt: number)` on a generic parent is the
		-- receiver written as the parent's type variable.
		local first = wanted:paramAt(1)
		local spellsReceiver = wanted:isMethod() or (held ~= nil and first ~= nil
			and first:kind() == KIND.class and held:kind() == KIND.class and types.satisfies(held, first))
		if not list then return end
		local shift = 0
		local firstName = parsed:declarationAt(list[1]):name()
		if firstName == "self" then
			-- A method's body carries the receiver: a signature that spells it lines up on it,
			-- one that leaves it out starts a parameter earlier.
			shift = spellsReceiver and 0 or -1
		elseif spellsReceiver then
			-- A dot function's body has no receiver, so a signature that spells one shifts by it.
			shift = 1
		end
		if #list + shift > wanted:paramCount() then return end

		local bodyType = inferCtx.fnTypes[valueIdx]
		local params = {}
		for index, paramId in ipairs(list) do
			local paramType = wanted:paramAt(index + shift)
			local paramName = parsed:declarationAt(paramId):name()
			-- A parent writes the receiver as the parent, because that is where the method field
			-- is declared. The body is written for the class that extends it, so `self` is that
			-- class: `---@class App: lupa.App` must read `self.time` on its own fields.
			if paramName == "self" and held and held:kind() == KIND.class then
				paramType = held
			end
			local variable = byDeclaration[paramId]
			if variable and paramType and not variable.declaredExplicit then
				variable.declared = paramType
				variable.isContextual = true
				if deps then shadow.touch(variable) end
			end
			-- The body's callable keeps its own convention for the receiver: one built from the
			-- body lists every parameter it declares and drops a `:` method's `self` once, where the
			-- method is put on its class (`evolveMethod`); one built from a `---@param` signature
			-- is already without it, and says so. Leaving `self` out of the first kind dropped it
			-- twice, and every argument of `App:update(a, b, c)` was checked against the next one.
			if paramName ~= "self" or not (bodyType and bodyType:implicitSelf()) then
				params[#params + 1] = paramType or types.ANY_TYPE
			end
		end

		local fnType = inferCtx.fnTypes[valueIdx]
		local wantedReturns = wanted:returns()
		if fnType then
			fnType:setParams(params)
			-- A field wrote this signature, so a call is checked against it.
			fnType:setFlag(FLAG.HAS_INFERRED_PARAMS, false)
			-- The field's word on the result stands, the way a `@return` does.
			if wantedReturns then fnType:setReturns(wantedReturns) end
		end
		if wantedReturns then fieldReturns[valueIdx] = wantedReturns end
		annotatedBodies[valueIdx] = true
	end

	if counters then mark("itemShapes") end
	-- `function x:call(y)` and `x.call = function(y)` are the same function written for the same
	-- field, so both are read the same way.
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local valueIdx = declaration:valueIndex()
		if valueIdx and parsed:kind(valueIdx) == AST_KIND["function"] then
			adoptFieldFunction(declaration:name() or "", valueIdx, functionParameters(parsed, valueIdx))
		end
	end
	-- A `---@return` on a function written for a table field (`function messages.reset`) is a
	-- promise too. It has no class field to adopt it from, so keep it here for the body check.
	---@type table<integer, lye.Type>
	local annotationReturns = {}
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local valueIdx = declaration:valueIndex()
		local name = declaration:name()
		local signature = signatureOfDecl[index]
		if valueIdx and parsed:kind(valueIdx) == AST_KIND["function"] and signature and signature.returns
			and name and name:find("[%.:]")
			and not fieldReturns[valueIdx] then
			local fnType = signatureTypeOf(declaration, signature)
			local returned = fnType and fnType:returns()
			if returned then annotationReturns[valueIdx] = returned end
		end
	end
	--- Give the parameters of a function body the types a written signature says they have.
	---@param held lye.Type?
	---@param list integer[]?
	local function applyFunctionType(held, list)
		if not held or held:kind() ~= KIND.fn or not list then return end
		-- A `:` method's body carries `self` as its first parameter while a signature may write that
		-- receiver itself or leave it out. A dot function or an assignment leaves the receiver out of
		-- the body, so the signature may hold one parameter more than the function does. A method's
		-- own `---@param` lines leave the receiver out of the signature, so its body holds one more:
		-- without the shift `message` read the type of the parameter after it.
		local shift = 0
		if held:paramCount() == #list + 1 then
			shift = 1
		elseif held:paramCount() == #list - 1 and parsed:declarationAt(list[1]):name() == "self" then
			shift = -1
		end
		-- A function may declare more parameters than the signature names: the caller passes only
		-- the ones the signature has, and the rest are nil. `---@type fun(a: number): number` over
		-- `function(a, b)` types `a` and leaves `b` alone rather than giving up on the body.
		-- A name the signature declares for itself stands for what it is limited to inside the body:
		-- `---@type fn<T: string>(t: T)` takes a string, so `t` is a string rather than a bare `T`.
		---@type table<string, lye.Type>
		local limits = {}
		local generics = held:generics()
		local constraints = held:constraints()
		if generics then
			---@cast generics table<string, boolean>
			for name in pairs(generics) do
				---@cast name string
				---@type string?
				local constraint
				if constraints then constraint = constraints[name] end
				---@type lye.Type
				local limit = types.UNKNOWN_TYPE
				if constraint then limit = parseType(constraint, resolve) or types.UNKNOWN_TYPE end
				limits[name] = limit
			end
		end
		for index, paramId in ipairs(list) do
			local variable = byDeclaration[paramId]
			local paramType = index + shift >= 1 and held:paramAt(index + shift) or nil
			if paramType and next(limits) then
				---@cast paramType lye.Type
				paramType = types.substitute(paramType, limits)
			end
			if variable and paramType and (variable.declared == nil or variable.declared == types.ANY_TYPE) then
				variable.declared = paramType
				variable.isContextual = true
				if deps then shadow.touch(variable) end
			end
		end
	end

	-- A function assigned to a value whose type was written down takes that type's parameters, so the
	-- body's own `x` is a number rather than the `any` an unannotated parameter starts as. A
	-- function's own `---@param`/`---@return` lines are not such a type: the parameters they name are
	-- declared already, and one they leave out holds only the `any` placeholder. Applying that
	-- marked the parameter as typed by a signature, so its body was never read for one, and adding
	-- a `---@return` turned `limit` in `#list >= limit` from `number|string` into `any`.
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		local valueIdx = declaration:valueIndex()
		local owner = byDeclaration[index]
		local isFunction = valueIdx ~= nil and parsed:kind(valueIdx) == AST_KIND["function"]
		if isFunction and not (signatureOfDecl[index]
			and declaredTypeFor(parsed, annotations, declaration, resolve) == nil) then
			applyFunctionType(owner and owner.declared, functionParameters(parsed, valueIdx))
		end
	end
	for at = 1, parsed:kindCount(AST_KIND.assignment) do
		local node = parsed:kindAt(AST_KIND.assignment, at)
		local valueIdx = parsed:valueIndex(node)
		if valueIdx and parsed:kind(valueIdx) == AST_KIND["function"] then
			local targetIdx = parsed:target(node)
			local name = targetIdx and writtenNameOf(parsed, targetIdx) or ""
			local synthetic = declarations:make({
				name = name, start = parsed:start(node), stop = parsed:stop(node), valueIdx = valueIdx,
				isFunction = true, anchorIdx = parsed:anchorIndex(node), depth = parsed:depth(node),
				qualifier = name:find("[%.:]") and "field" or "local",
			})
			applyFunctionType(declaredTypeFor(parsed, annotations, synthetic, resolve), functionParameters(parsed, valueIdx))
		end
	end

	-- The assignment form is not a declaration, so the parameters are the function's own and the
	-- name comes from the target: `x.call = function(y)` is read exactly like `function x:call(y)`.
	for at = 1, parsed:kindCount(AST_KIND.assignment) do
		local node = parsed:kindAt(AST_KIND.assignment, at)
		local valueIdx = parsed:valueIndex(node)
		if valueIdx and parsed:kind(valueIdx) == AST_KIND["function"] then
			local targetIdx = parsed:target(node)
			local written = targetIdx and writtenNameOf(parsed, targetIdx)
			if written then adoptFieldFunction(written, valueIdx, functionParameters(parsed, valueIdx)) end
		end
	end

	if counters then mark("fieldFuncs") end
	-- Collected now that names are in scope. The target belongs to the name as it resolves where the
	-- assignment is written: a map from name to declaration hands `x = ...` to the last `x` declared.
	local assignments = collectAssignments(parsed)
	for _, assignment in ipairs(assignments) do
		local variable = lookupIn(scopeAt(self, assignment.at), assignment.name, assignment.at)
		if variable then
			local list = variable.assignments
			-- The type starts as a mutable unknown because typing one assignment can read the variable it
			-- writes: `current = current.parent` asks for `current` while its own type is still being worked out.
			list[#list + 1] = {
				at = assignment.at, stop = assignment.stop, valueIdx = assignment.valueIdx,
				type = types.mutable(), valuePosition = assignment.valuePosition,
				op = assignment.op, targetIdx = assignment.targetIdx,
			}
		end
	end
	-- The arena emits a statement after the expressions it holds, so a write inside a function
	-- literal is listed before the write whose value that literal is. A read sees the writes in
	-- source order, which is what the running type and the bisection both assume.
	for _, variable in ipairs(self.variables) do
		local list = variable.assignments
		if #list > 1 then
			table.sort(list, function(left, right)
				if left.at ~= right.at then return left.at < right.at end
				return (left.valueIdx or 0) < (right.valueIdx or 0)
			end)
		end
	end
	-- Which function a `return` belongs to: the innermost function whose span holds it. Functions nest
	-- properly, and the walk back covers a literal that closed before the statement.
	local functionNodes, returnsOf = {}, {}
	for at = 1, parsed:kindCount(AST_KIND["function"]) do
		functionNodes[at] = parsed:kindAt(AST_KIND["function"], at)
	end
	for at = 1, parsed:kindCount(AST_KIND.returnStmt) do
		local node = parsed:kindAt(AST_KIND.returnStmt, at)
		local nodeStart, nodeStop = parsed:start(node), parsed:stop(node)
		local owner, ownerStart = nil, 0
		for index = 1, #functionNodes do
			local body = functionNodes[index]
			local bodyStart, bodyStop = parsed:start(body), parsed:stop(body)
			if bodyStart <= nodeStart and bodyStop >= nodeStop then
				if not owner or bodyStart > ownerStart then owner, ownerStart = body, bodyStart end
			end
		end
		if owner then
			local list = returnsOf[owner]
			if not list then
				list = {}
				returnsOf[owner] = list
			end
			list[#list + 1] = node
		end
	end

	if counters then mark("assignments") end
	-- A branch a platform comparison proves cannot run is left out of the analysis the way Rust's
	-- `cfg` leaves it out: its diagnostics are not reported, its requires are not resolved, and
	-- its writes do not reach a later read. The branch is simply not part of this target, not
	-- unreachable code.
	self.platformState:find(parsed, root, self)
	self.inactive = self.platformState.ranges
	-- The function each parameter belongs to, by declaration id. Typing asks this per parameter,
	-- and the parse already lists them.
	---@type table<integer, integer>
	local functionOfParam = {}
	for at = 1, #functionNodes do
		local body = functionNodes[at]
		local paramCount = parsed:parameterCount(body)
		for index = 1, paramCount do
			functionOfParam[parsed:parameterIdAt(body, index)] = body
		end
	end
	local typingCtx = {
		tree = parsed, self = self, inferCtx = inferCtx, signatures = signatures,
		lookupIn = lookupIn, scopeAt = scopeAt, typeAt = typeAt,
		returns = returns, resolve = resolve, typeOfText = typeOfText, fieldReturns = fieldReturns,
		annotationReturns = annotationReturns,
		loopOf = loopOf, signatureOfCall = signatureOfCall, returnsOf = returnsOf,
		bodyOwner = bodyOwner, annotatedBodies = annotatedBodies, checkMetatable = checkMetatable, signatureOfDecl = signatureOfDecl,
		byDeclaration = byDeclaration, paramOwner = paramOwner, declaredParams = declaredParams,
		functionOfParam = functionOfParam, counters = counters,
		raises = typing.raisesOf(self),
		declaredMethodTypes = self.declaredMethodTypes,
		---@param id integer
		declarationAt = function(id) return declarations:at(id) end,
	}
	---@cast typingCtx lye.analyzer.WorkingTypingContext
	---@param index integer
	local function inferredValuesOf(index) return typing.inferredValuesOf(typingCtx, index) end
	---@param index integer
	local function inferredReturnOf(index) return typing.inferredReturnOf(typingCtx, index) end

	if counters then mark("typingSetup") end
	-- The names a dirty item declares are the ones typed this time; a reused item's were seeded.
	---@type table<lye.analyzer.Variable, boolean>
	local only = {}
	if next(plan.clean) == nil then
		-- Nothing was reused: every name is typed, and the item lookup below is skipped.
		for _, variable in ipairs(self.variables) do only[variable] = true end
	else
		for _, variable in ipairs(self.variables) do
			local owner = ownerItemAt(variable.start, variable.stop or variable.start)
			if not owner or plan.dirty[owner.id] or not plan.clean[owner.id] then only[variable] = true end
		end
	end
	---@type fun(): boolean?
	local learnReceiverFields
	---@param label string
	---@param subset table<lye.analyzer.Variable, boolean>
	local function typeVariables(label, subset)
		if counters then counters["tyFrom_" .. label] = (counters["tyFrom_" .. label] or 0) + 1 end
		if not next(subset) then return end
		if counters then started = os.clock() end
		bumpFlowEpoch(self)
		typing.typeAll(typingCtx, subset, cleanSpan, label == "settle" and "settle" or nil)
		if counters then
			counters.typing += os.clock() - started
			started = os.clock()
		end
		-- A second walk settles what the first could not: a value read before its type was known is
		-- left a placeholder, and the pass that typed it has to read it again. Only the names holding
		-- one are read again — everything else settled, and walking it finds nothing.
		if typingCtx.pending then
			---@type table<lye.analyzer.Variable, boolean>
			local pending = {}
			for variable in pairs(subset) do
				if variable.pending then
					variable.pending = nil
					pending[variable] = true
				end
			end
			typingCtx.pending = nil
			if next(pending) then
				typing.typeAll(typingCtx, pending, cleanSpan, "secondRead")
				if counters then
					counters.typing2 += os.clock() - started
					started = os.clock()
				end
			end
		end
		-- The receiver's fields are learned after every walk: a later round rebuilds the type a
		-- `setmetatable` call gives its instance, and the field written in the constructor has to
		-- be on the type that round produced.
		if learnReceiverFields then learnReceiverFields() end
		bumpFlowEpoch(self)
	end
	types.enableDisplayCache()
	-- The diagnostics the typing rounds write are kept apart from the checks': a shape that was
	-- still being built can report a promise it has not filled yet, and the settle below retypes
	-- against the completed shapes and rebuilds them.
	local typingDiagnosticsFrom = #self.diagnostics + 1
	self.typingStarted = true
	typeVariables("first", only)
	-- A class learns the fields its own code writes through the receiver. `local self =
	-- setmetatable({}, Counter); self.count = 0` in the constructor and `self.x = ...` in a
	-- method are how a Lua class declares its data, and the type the receiver carries is the
	-- class or the instance the metatable built. The field is added before the refinement round
	-- so a read typed while it was unknown is read again and sees what the write put there.
	--
	-- `Package.Config = ...` and `Thing.version = "1.0"` are the same declaration written on the
	-- class's table rather than through `self`, and a value of the class may be given one too.
	learnReceiverFields = function()
		if next(only) == nil then return false end
		--- Whether a class stands for one this document declares itself. The class a batch
		--- declares is one handle every analysis reads, so a write here would add the field for
		--- another file too — and whether that file ran before or after this one decided what it
		--- saw. The name is asked rather than the declaration's table identity: a handle can be
		--- made again for the same row, so comparing handles or the tables they reach is not
		--- something an analysis may rely on.
		---@param held lye.Type
		---@return boolean
		local function declaresClass(held)
			local raw = held:raw()
			local name = type(raw) == "table" and raw.name or nil
			if name == nil then return false end
			if rawget(namespace.classes, name) ~= nil then return true end
			-- A class written with the `file*` marker is kept under the bare name.
			local bare = name:gsub("%*$", "")
			return bare ~= name and rawget(namespace.classes, bare) ~= nil
		end
		--- Fields already seen by this round, keyed by the row's identity rather than by the
		--- handle: the same row may be reached through a handle made again, and a write's type
		--- must not depend on which one was held.
		---@type table<integer, table<integer, table<string, boolean>>>
		local learned = {}
		local added = false
		---@param held lye.Type
		---@param field string
		---@param value lye.Type
		local function put(held, field, value)
			-- A field this analysis adds to a type another file declares is this analysis's own:
			-- the handle is shared by every analysis of the batch, and the field is read here
			-- during typing and checks. Save what it was, so the class can be put back when the
			-- analysis is done and which file ran first cannot change what another file sees.
			-- A journal, not a map keyed by the handle: one row may be reached through several
			-- handles, and restoring walks it backwards so the earliest value wins.
			if held:kind() == KIND.class and not declaresClass(held) then
				local journal = self.learnedAway
				if journal == nil then
					journal = {}
					self.learnedAway = journal
				end
				local count = #journal + 1
				journal[count] = { held = held, field = field, had = held:field(field) }
			end
			local arenaIndex, rowId = held:identity()
			local byRow = learned[arenaIndex]
			if not byRow then
				byRow = {}
				learned[arenaIndex] = byRow
			end
			local seen = byRow[rowId]
			if not seen then
				seen = {}
				byRow[rowId] = seen
			end
			if seen[field] then
				local previous = held:field(field)
				held:setField(field, types.combine(previous or value, value))
			else
				seen[field] = true
				added = true
				held:setField(field, value)
			end
		end
		--- A field an instance is given is a field its class's methods read as `self.x`, so the
		--- table a method is declared on learns it too. That table is what an implicit `self`
		--- has inside `function Class:get()`, and it is the `__index` the instance reads through.
		---@param held lye.Type
		---@param field string
		---@param value lye.Type
		---@param isOptional boolean? a write outside the constructor leaves instances without it
		local function learn(held, field, value, isOptional)
			local heldKind = held:kind()
			if heldKind == KIND.class and isOptional then
				-- A field the class's code writes is there once the write runs, not before: the
				-- object it is assigned to exists first, so a value without the field is still
				-- that class. Only a `---@field` declaration makes a field required — and a
				-- constructor, which gives every instance it makes the field at once.
				value = types.union({ value, types.NIL_TYPE })
			end
			put(held, field, value)
			if heldKind ~= KIND.object then return end
			local metatable = held:metatable()
			if not metatable then return end
			local metatableKind = metatable:kind()
			if metatableKind ~= KIND.object and metatableKind ~= KIND.class then return end
			local index = metatable:field("__index")
			local prototype = index or metatable
			local prototypeKind = prototype:kind()
			if prototype == held or (prototypeKind ~= KIND.object and prototypeKind ~= KIND.class) then return end
			if declaredField(prototype, field) then return end
			put(prototype, field, value)
		end
		-- The functions that hand out the objects they build: one that attaches a metatable with
		-- `setmetatable`, or that returns the table it made. A field written there is on every
		-- instance a class's own constructor makes, so a method reads it as the value.
		---@type table<integer, boolean>
		local constructors = {}
		for at = 1, parsed:kindCount(AST_KIND.call) do
			local node = parsed:kindAt(AST_KIND.call, at)
			local callee = parsed:callee(node)
			if callee == "setmetatable" then
				local span = functionAt(self, parsed:start(node))
				local owner = span and span.id
				if owner and returnsOf[owner] then constructors[owner] = true end
			end
		end
		for at = 1, parsed:kindCount(AST_KIND.returnStmt) do
			local node = parsed:kindAt(AST_KIND.returnStmt, at)
			local first = parsed:childCount(node) > 0 and parsed:childAt(node, 1) or nil
			if first then
				local span = functionAt(self, parsed:start(node))
				local owner = span and span.id
				if owner then
					local kind = parsed:kind(first)
					if kind == AST_KIND.table then
						constructors[owner] = true
					elseif kind == AST_KIND.prefix then
						-- `return made`: the local it names was given a table here, which is the
						-- constructor handing out the object it built.
						local name = parsed:callee(first)
						local variable = name
							and lookupIn(scopeAt(self, parsed:start(first)), name, parsed:start(first))
						local declaration = variable and variable.declaration
						local valueIdx = declaration and declaration:valueIndex()
						if valueIdx and (parsed:kind(valueIdx) == AST_KIND.table
							or parsed:callee(valueIdx) == "setmetatable") then
							constructors[owner] = true
						end
					end
				end
			end
		end
		--- Whether a write runs unconditionally when the module loads: not in a function, and
		--- not under a branch or a loop. A field such a write gives a class is there on every
		--- value that reads through the class's `__index`, so it is not optional.
		---@param start integer
		---@return boolean
		local function unconditionalAtLoad(start)
			if functionAt(self, start) ~= nil then return false end
			local scope = scopeAt(self, start)
			while scope ~= nil and scope ~= self.root do
				if scope.branch ~= nil or scope.isLoop or scope.conditionIdx ~= nil then
					return false
				end
				scope = scope.parent
			end
			return scope == self.root
		end
		---@type { held: lye.Type, field: string, value: lye.Type, isConstructor: boolean }[]
		local writes = {}
		for at = 1, parsed:kindCount(AST_KIND.assignment) do
			local node = parsed:kindAt(AST_KIND.assignment, at)
			local start, stop = parsed:start(node), parsed:stop(node)
			if not (cleanSpan and cleanSpan(start, stop)) then
				local targetCount = parsed:targetCount(node)
				local positionCount = parsed:targetPositionCount(node)
				local onlyTarget = parsed:target(node)
				local first = targetCount > 0 and 1 or 0
				local last = targetCount > 0 and targetCount or 0
				for position = first, last do
					local targetIdx = position == 0 and onlyTarget or parsed:targetAt(node, position)
					local field, baseIdx
					if targetIdx ~= nil and parsed:kind(targetIdx) == AST_KIND.index then
						field = parsed:field(targetIdx)
						baseIdx = parsed:target(targetIdx)
					end
					if field and not parsed:is(targetIdx, AST_FLAG.DYNAMIC) and field:sub(1, 2) ~= "__" then
						---@cast field string
						local base = baseIdx and writtenNameOf(parsed, baseIdx)
						if base ~= nil then
							local held = receiverTypeOf(base, start)
							local heldKind = held and held:kind()
							-- A class's own table and a value of that class are one type: a write to
							-- either adds the field, unless the class already says what it is. An
							-- object is still only its `self`: a table a program builds grows
							-- through its own shape, which the write pass records.
							if held and ((heldKind == KIND.class and learnableClass(held))
								or (base == "self" and heldKind == KIND.object)) then
								-- A field the class declares is the class's promise and the write is
								-- checked against it. A field learned from an earlier write is not
								-- declared: this write joins it, as two writes to a name do.
								local declared = (heldKind == KIND.class and declaredOnClass(held, field))
									or (heldKind ~= KIND.class and declaredField(held, field) ~= nil)
								if not declared and not inheritedField(held, field) then
									local newindex = types.metamethod(held, "__newindex")
									-- A `__newindex` function computes the write, so there is no field
									-- to learn; a table there is where the write lands instead.
									if not (newindex and types.isFn(newindex)) then
										local valueIdx, valuePosition
										if position == 0 then
											valueIdx = parsed:valueIndex(node)
											valuePosition = 1
										else
											valueIdx = positionCount > 0
												and parsed:targetValueAt(node, position) or parsed:valueIndex(node)
											valuePosition = positionCount > 0
												and parsed:targetPositionAt(node, position) or 1
										end
										local value = valueIdx and infer.valuesAt(inferCtx, valueIdx, valuePosition)
										if value then
											local span = functionAt(self, start)
											local isConstructor = span ~= nil and span.id ~= nil
												and constructors[span.id] == true
											-- A top-level write of a value other than nil makes the field
											-- definite on the class; one under a branch or loop, or
											-- one that writes nil, leaves it optional.
											if not isConstructor and span == nil
											and classOfTable[base] ~= nil
											and value:kind() ~= KIND["nil"] and unconditionalAtLoad(start) then
												-- Only the class's own table: a write through an
												-- instance value (`first.done = true`) is per-instance
												-- data and keeps the existing optional rule.
												isConstructor = true
											end
											writes[#writes + 1] = {
												held = held --[[@as lye.Type]], field = field,
												value = types.widenLiteral(value),
												isConstructor = isConstructor,
											}
										end
									end
								end
							end
						end
					end
				end
			end
		end
		-- A table literal gives a value the keys it writes, exactly as later writes would:
		-- `---@type S local s = { batch = "b", token = "t" }` is an `S` carrying `token`. A key the
		-- class does not declare joins it as an optional field, since another value of the class
		-- may have been built without it.
		for _, variable in ipairs(self.variables) do
			local held = variable.declared
			if held and held:kind() == KIND.class and learnableClass(held) then
				local valueIdx = variable.declaration:valueIndex()
				if valueIdx and parsed:kind(valueIdx) == AST_KIND.table
					and not (cleanSpan and cleanSpan(parsed:start(valueIdx), parsed:stop(valueIdx))) then
					for mapIndex = 1, parsed:mapCount(valueIdx) do
						local field = parsed:mapName(valueIdx, mapIndex)
						if field and field:sub(1, 2) ~= "__"
							and not declaredOnClass(held, field) and not inheritedField(held, field) then
							local value = infer.at(inferCtx, parsed:mapValue(valueIdx, mapIndex))
							if value then
								writes[#writes + 1] = {
									held = held, field = field, value = types.widenLiteral(value),
									isConstructor = false,
								}
							end
						end
					end
				end
			end
		end
		-- A constructor's table literal writes the instance's fields: `setmetatable({ x = x }, C)`
		-- is how most Lua classes give their objects data, and a method reading `self.x` through
		-- the class's `__index` has to see them. The keys go on the class (or the table its
		-- `__index` names), the same way a `self.x = …` write in the constructor does.
		for at = 1, parsed:kindCount(AST_KIND.call) do
			local node = parsed:kindAt(AST_KIND.call, at)
			local start = parsed:start(node)
			if parsed:callee(node) == "setmetatable" and parsed:argCount(node) >= 2
				and not (cleanSpan and cleanSpan(start, parsed:stop(node))) then
				local literal = parsed:argAt(node, 1)
				if parsed:kind(literal) == AST_KIND.table then
					local metatableIdx = parsed:argAt(node, 2)
					-- The type whose fields this instance has: the class itself, or the table its
					-- `__index` names. A class from another file is not learnable, and a declared
					-- shape is that file's promise.
					local metatableType = infer.at(inferCtx, metatableIdx)
					local prototype
					if metatableType then
						local metatableKind = metatableType:kind()
						if metatableKind == KIND.class then
							if learnableClass(metatableType) then prototype = metatableType end
						elseif metatableKind == KIND.object then
							local index = metatableType:field("__index")
							if index then
								local indexKind = index:kind()
								if indexKind == KIND.class then
									if learnableClass(index) then prototype = index end
								elseif indexKind == KIND.object and index:isInferred() then
									prototype = index
								end
							end
						end
					end
					-- An annotated class is declared over its table, so the metatable may be typed
					-- as that table rather than the class. The class is the instance's type and
					-- holds the declared fields, so the class is what the keys are checked and
					-- learned against.
					local written = writtenNameOf(parsed, metatableIdx)
					local owner = written and classOfTable[written] or nil
					if not owner and written then
						-- A blank line between the class's last `---@field` and its table keeps the
						-- declaration out of `classOfTable`, but the class is still the table's:
						-- `---@class lye.AnalysisCache` over `local AnalysisCache = {}` shares the
						-- last segment. The class, not the table, owns the fields.
						local segment = written:match("([%w_]+)$") or written
						for className in pairs(namespace.classes) do
							if className == written
								or (className:match("%.([%w_]+)$") or className) == segment then
								owner = className
								break
							end
						end
					end
					if owner then
						local owned = resolve(owner)
						if owned and owned:kind() == KIND.class then prototype = owned end
					end
					if prototype ~= nil then
						---@cast prototype lye.Type
						local prototypeKind = prototype:kind()
						local span = functionAt(self, start)
						local isConstructor = span ~= nil and span.id ~= nil
							and constructors[span.id] == true
						if not isConstructor and span == nil then
							isConstructor = unconditionalAtLoad(start)
						end
						for mapIndex = 1, parsed:mapCount(literal) do
							local field = parsed:mapName(literal, mapIndex)
							if field and field:sub(1, 2) ~= "__"
								and not (prototypeKind == KIND.class and declaredOnClass(prototype, field))
								and prototype:field(field) == nil and not inheritedField(prototype, field) then
								local value = infer.at(inferCtx, parsed:mapValue(literal, mapIndex))
								if value then
									writes[#writes + 1] = {
										held = prototype, field = field, value = types.widenLiteral(value),
										isConstructor = isConstructor,
									}
								end
							end
						end
					end
				end
			end
		end
		-- A learned field is required only when every write that adds it is a constructor write:
		-- any instance built another way may not have it, so the read stays optional there.
		-- A field is optional when a write outside a constructor adds it. The mark is keyed by the
		-- row's identity, the same way the round's seen fields are: the handle for a row may be
		-- made again, and which one a write was read through must not change this.
		---@type table<integer, table<integer, table<string, boolean>>>
		local optional = {}
		for _, write in ipairs(writes) do
			if not write.isConstructor and write.held:kind() == KIND.class then
				local arenaIndex, rowId = write.held:identity()
				local byRow = optional[arenaIndex]
				if not byRow then
					byRow = {}
					optional[arenaIndex] = byRow
				end
				local fields = byRow[rowId]
				if not fields then
					fields = {}
					byRow[rowId] = fields
				end
				fields[write.field] = true
			end
		end
		for _, write in ipairs(writes) do
			local arenaIndex, rowId = write.held:identity()
			local byRow = optional[arenaIndex]
			local fields = byRow and byRow[rowId]
			local isOptional = fields ~= nil and fields[write.field] == true
			learn(write.held, write.field, write.value, isOptional)
		end
		return added
	end
	-- What an unannotated parameter holds, from its callers and its body. The first pass has the
	-- argument types needed to answer it, and the second types the bodies with the answer. With
	-- every item reused there is no name to read again, so both passes are skipped.
	local inferredParams, contextual = false, false
	if next(only) ~= nil then
		local phase = counters and os.clock() or 0
		inferredParams = typing.inferParameters(typingCtx, only, cleanSpan)
		if counters then counters.inferParams = os.clock() - phase; phase = os.clock() end
		-- A callback written straight into a call is typed by the signature it is handed to. That is
		-- a second round: the argument that binds a generic comes first, and the body it gives types
		-- to is typed again so `a < b` sees the element type rather than the `any` it started as.
		contextual = typing.contextualize(typingCtx, only, cleanSpan)
		if counters then counters.contextual = os.clock() - phase end
		if inferredParams or contextual then
			typeVariables("inferredParams", only)
		end
		-- A callback can be written inside a callback: a plugin's `setup` is a field of the call's
		-- table, and an action inside it is another call whose table holds the message maker. The
		-- outer signature arrives a pass before the inner one can be read from the body it typed,
		-- so the walk is repeated while it still changes something.
		for _ = 1, 3 do
			if not typing.contextualize(typingCtx, only, cleanSpan) then break end
			typeVariables("contextual", only)
		end
	end
	-- Binding a generic method after its callback body settled, or a call typed before its
	-- callee's body did, can change a callable a later declaration already read. A pass or two
	-- reads those declarations against the new answers.
	for _ = 1, 2 do
		if not typingCtx.callsChanged then break end
		typingCtx.callsChanged = nil
		typeVariables("callsChanged", only)
	end

	-- Early cutoff: a dirty item whose result hash did not move leaves its dependents' cached
	-- results valid. One that moved invalidates only the items reading it — which then have to be
	-- typed, and may move something they export in turn.
	local reverseDeps = {}
	for id, item in pairs(itemTree.items) do
		for dependency in pairs(item.deps.items or {}) do
			local list = reverseDeps[dependency]
			if not list then
				list = {}
				reverseDeps[dependency] = list
			end
			list[id] = true
		end
	end
	---@param id string
	local function itemResultHash(id)
		local item = itemTree.items[id]
		local bodyIdx = itemBodyIndex[id]
		local fnType = bodyIdx and inferCtx.fnTypes[bodyIdx] or nil
		local exports
		if item.kind == "function" then
			for _, index in ipairs(assignmentsByItem[id] or {}) do
				local valueIdx = parsed:valueIndex(index)
				if valueIdx then
					local targetIdx = parsed:target(index)
					local written = targetIdx and writtenNameOf(parsed, targetIdx)
					local base = written and written:match("^([%w_]+)[%.:]")
					if base and (moduleTables[base] or assignedGlobals[base]) then
						exports = exports or {}
						local held = infer.at(inferCtx, valueIdx)
						exports[written] = held and types.display(held) or "?"
					end
				end
			end
		end
		return reuse.resultHash(item, fnType, exports)
	end

	if previous then
		local evaluated = {}
		for id in pairs(plan.dirty) do evaluated[id] = false end
		while true do
			local newly = {}
			for id in pairs(plan.dirty) do
				---@cast id string
				if evaluated[id] == false then
					evaluated[id] = true
					local oldItem = previous.items.items[id]
					local oldHash = oldItem and oldItem.cache and oldItem.cache.resultHash
					if oldHash ~= itemResultHash(id) then
						for dependent in pairs(reverseDeps[id] or {}) do
							---@cast dependent string
							if plan.clean[dependent] then
								plan.clean[dependent] = nil
								plan.dirty[dependent] = true
								evaluated[dependent] = false
								unseedItem(dependent)
								applyItemShapes(dependent)
								if counters then counters.invalidated += 1 end
								newly[#newly + 1] = dependent
							end
						end
					end
				end
			end
			if #newly == 0 then break end
			local subset = {}
			for _, id in ipairs(newly) do
				for _, variable in ipairs(varsByItem[id] or {}) do subset[variable] = true end
			end
			typeVariables("earlyCutoff", subset)
		end
	end
	-- The last typing walk may be the one that gave a `setmetatable` instance its final shape, so
	-- the receiver's fields are learned once more and the reads left as placeholders are read
	-- again against the completed type. Refine runs even when no receiver learned a field: a read
	-- worked out while the value it reads was still a placeholder cached an answer that is not
	-- that value's type, and the walk that settled the value has already run. Refine only visits
	-- reads still holding a placeholder, so it costs nothing when nothing is left unsettled.
	if learnReceiverFields then learnReceiverFields() end
	infer.refine(inferCtx, returns, "final")
	-- A method written without a signature evolved onto its class before the body was typed, so
	-- the field that class carries still names the placeholder result the body started with. The
	-- callable is the one the body settled on now: a caller reads its results through the class.
	evolveMethods()
	-- The names a multi-value call bound were typed from the call's values while the callee could
	-- still be a placeholder: the second and later values are read again now that a method field
	-- names its results, so `local ok, found = self:lookup(...)` is the method's second value and
	-- not unknown. Only a position the first pass left unknown is rewritten.
	for _, variable in ipairs(self.variables) do
		local declaration = variable.declaration
		local valueIdx = declaration:valueIndex()
		local position = declaration:valuePosition() or 1
		if position > 1 and valueIdx then
			if parsed:kind(valueIdx) == AST_KIND.call and parsed:is(valueIdx, AST_FLAG.METHOD) then
				local fresh = infer.valuesAt(inferCtx, valueIdx, position)
				if fresh and fresh:kind() ~= KIND.unknown then
					variable.initializer = fresh
					for _, assignment in ipairs(variable.assignments) do
						if assignment.valueIdx == valueIdx then assignment.type = fresh end
					end
					if deps then shadow.touch(variable) end
				end
			end
		end
	end
	-- A field written through a parameter, a returned table or a closure names a shape only the
	-- typing rounds can settle. The write lands on the shape every reference shares, and a read
	-- typed before it landed cached the field as it was then, so the read cache is dropped and the
	-- names are typed once more against the completed shapes. The constructor shapes themselves
	-- stay: they are the identity the writes are on, and rebuilding one would leave its fields
	-- behind. The pass is idempotent: the round after it finds nothing new and stops.
	---@param onlySet table<lye.analyzer.Variable, boolean>
	local function settleShapeWrites(onlySet)
		-- The writes recorded before this point were applied once already; a wait counts from the
		-- first round that retypes after it, so a write that waits again in the next round is known
		-- to be past the retype and stops the loop.
		shapeWaitsByResult[self] = nil
		for _ = 1, 3 do
			if not recordIndexedWrites() then break end
			-- A report made while a shape was still growing is not the shape's answer: the names
			-- are typed again against the completed one, and the round writes its diagnostics anew.
			for index = #self.diagnostics, typingDiagnosticsFrom, -1 do self.diagnostics[index] = nil end
			---@type table<integer, lye.Type>
			local cache = inferCtx.cache
			local nodeCount = parsed:nodeCount()
			for index, _cached in pairs(cache) do
				if index < 1 or index > nodeCount or parsed:kind(index) ~= AST_KIND.table then
					cache[index] = nil
				end
			end
			inferCtx.mutableSet = nil
			inferCtx.narrowed = nil
			bumpFlowEpoch(self)
			typeVariables("settle", onlySet)
			if learnReceiverFields then learnReceiverFields() end
			infer.refine(inferCtx, returns, "settle")
			evolveMethods()
			-- A shape's rendering changed, and the cache of rendered types was built before it: the
			-- checks that report the shape read the text again rather than the one it used to have.
			types.enableDisplayCache()
		end
	end
	settleShapeWrites(only)
	-- A callback handed a list a loop filled was typed before the list had elements: its generic
	-- was unbound and its parameters left open. The completed shapes bind it now, so those
	-- callbacks are typed against them and the names read once more. Only a document where a
	-- generic was left unbound pays for this.
	if typingCtx.unboundGenerics then
		typingCtx.unboundGenerics = nil
		if typing.contextualize(typingCtx, only, cleanSpan) then typeVariables("contextual", only) end
	end
	typing.claimLoopVariables(typingCtx)
	-- A loop over a table with no known element type yields an unknown, and leaving that as a
	-- mutable placeholder would let the body use it without a word. Once both typing rounds have
	-- run, what is still unknown is an answer.
	for _, variable in ipairs(self.variables) do
		if variable.qualifier == "loop" and not variable.declared then
			local held = variable.initializer
			if not held or held:kind() == KIND.unknown then
				variable.declared = types.UNKNOWN_TYPE
				if deps then shadow.touch(variable) end
			end
		end
	end
	-- What a call through a field proves is known now that the types have settled: the callable the
	-- field holds carries the predicates its declaration wrote. The field's name decides which
	-- calls are worth asking about — a name no predicate-bearing callable uses cannot narrow
	-- anything — so a document whose types declare none pays a scan of the names, not a lookup per
	-- call.
	---@type table<string, boolean>
	local predicateFields = {}
	---@param field string?
	---@param held lye.Type?
	local function notePredicate(field, held)
		if field and types.isType(held) and held:kind() == KIND.fn and held:predicates() then
			predicateFields[field] = true
		end
	end
	---@param name string
	---@param predicates lye.analyzer.Predicate[]?
	local function notePredicateName(name, predicates)
		if predicates ~= nil and #predicates > 0 then
			local field = name:match("[%.:]([%w_]+)$")
			if field then predicateFields[field] = true end
		end
	end
	for name, signature in pairs(signatures) do
		notePredicateName(name --[[@as string]], signature.predicates)
	end
	-- A function written as an assignment or a table field (`t.truthy = function(value)` and
	-- `{ truthy = function(value) }`) is in no `signatures` entry: its declaration is the one the
	-- block above the field wrote, and that name is what a call reads it through.
	for declarationId, signature in pairs(signatureOfDecl) do
		local name = declarations:at(declarationId):name()
		if name and signature.predicates and #signature.predicates > 0 then
			local field = name:match("[%.:]([%w_]+)$")
			predicateFields[field or name] = true
		end
	end
	if prepared then
		local known = preparedPredicateFields[prepared]
		if not known then
			known = {}
			for name, signature in pairs(prepared.signatures or {}) do
				if signature.predicates ~= nil and #signature.predicates > 0 then
					local field = (name --[[@as string]]):match("[%.:]([%w_]+)$")
					if field then known[field] = true end
				end
			end
			for _, fields in pairs(prepared.evolved or {}) do
				---@cast fields table<string, lye.Type>
				for field, held in pairs(fields) do
					if types.isType(held) and held:kind() == KIND.fn and held:predicates() then
						known[field] = true
					end
				end
			end
			preparedPredicateFields[prepared] = known
		end
		for field in pairs(known) do predicateFields[field] = true end
	end
	if options and options.methods then
		for _, fields in pairs(options.methods) do
			for field, held in pairs(fields) do notePredicate(field, held) end
		end
	end
	-- A module is a table this analysis did not build, so its fields are read from the answer it
	-- gave: that is where a function another file exports carries its predicates.
	---@param held lye.Type?
	---@param seen table<lye.Type, boolean>
	local function noteModulePredicates(held, seen)
		if not types.isType(held) or seen[held] then return end
		seen[held] = true
		local kind = held:kind()
		if kind ~= KIND.object and kind ~= KIND.class then return end
		for index = 1, held:fieldCount() do
			local field, fieldType = held:fieldAt(index)
			notePredicate(field, fieldType)
		end
		for index = 1, held:parentCount() do noteModulePredicates(held:parentAt(index), seen) end
		noteModulePredicates(held:metatable(), seen)
	end
	for _, held in pairs(moduleTypes) do
		noteModulePredicates(held, {})
	end
	if next(predicateFields) ~= nil then
		settlePredicateCalls(function(node)
			local targetIdx = parsed:target(node)
			local field = parsed:field(node)
			if not field and targetIdx then field = parsed:field(targetIdx) end
			if not field or not predicateFields[field] then return nil end
			local calleeType = infer.calleeTypeOf(inferCtx, node)
			if not calleeType or calleeType:kind() ~= KIND.fn then return nil end
			local predicates = calleeType:predicates()
			if not predicates or #predicates == 0 then return nil end
			return predicates, calleeType
		end)
		-- The facts exist now, and a branch narrowed while typing was read without them: the flow
		-- caches compare this epoch and rebuild rather than keep the answer they had. The per-name
		-- fact caches were read before these facts were added, so their version moves too.
		self.factsVersion = (self.factsVersion or 0) + 1
		bumpFlowEpoch(self)
		-- What typing read for a node is cached by node, and a name built out of a read
		-- (`local built = result.portfile`) had that read's type stored at its declaration, both
		-- from before these facts. The names are typed once more against the facts in hand, so
		-- what a later read of them holds is the narrowed value. A table literal keeps its cache:
		-- its shape is the constructor's identity, and rebuilding it would leave the fields
		-- written through it behind.
		for index, _cached in pairs(inferCtx.cache) do
			if index < 1 or index > parsed:nodeCount() or parsed:kind(index) ~= AST_KIND.table then
				inferCtx.cache[index] = nil
			end
		end
		inferCtx.mutableSet = nil
		inferCtx.narrowed = nil
		-- This round writes the typing diagnostics again, like the shape-settling round does.
		for index = #self.diagnostics, typingDiagnosticsFrom, -1 do self.diagnostics[index] = nil end
		typeVariables("predicates", only)
		infer.refine(inferCtx, returns, "predicates")
		evolveMethods()
	end
	analyzer.refreshAssertValues(self.variables, inferCtx, only)
	-- The name's value changed under the flow caches built while typing: they compare the epoch
	-- and rebuild, so a read of the name in the checks sees what the declaration holds now.
	bumpFlowEpoch(self)
	local ctx = {
		prepared = prepared,
		tree = parsed, self = self, signatures = signatures, returns = returns,
		resolve = resolve, inferCtx = inferCtx, callbackReturns = callbackReturns, assignments = assignments,
		byDeclaration = byDeclaration,
		signatureOfDecl = signatureOfDecl, paramOwner = paramOwner,
		---@param id integer
		declarationAt = function(id) return declarations:at(id) end,
		receiverTypeOf = receiverTypeOf, declaredHere = declaredHere, functionNodes = functionNodes, bodyOwner = bodyOwner, annotatedBodies = annotatedBodies,
		functionAt = functionAt,
		inferredValuesOf = inferredValuesOf, inferredReturnOf = inferredReturnOf,
		typingContext = typingCtx,
		signatureTypeOf = signatureTypeOf,
		scopeAt = scopeAt, lookupIn = lookupIn, declaredField = declaredField,
		inheritedField = inheritedField,
		typeAt = analyzer.typeAt,
		checkTypes = {},
		arithmetic = ARITHMETIC,
		reusedSpan = cleanSpan,
		nodes = dirtyNodes, nodesOf = nodesOfKind,
		counters = counters,
	}
	---@cast ctx lye.analyzer.CheckContext
	if counters then started = os.clock() end
	-- The type tables are settled by now. A cache across the whole checks phase turns the many
	-- repeated renderings of the same large type into one; `promote` invalidates it if a mutable
	-- placeholder changes underneath it.
	types.enableDisplayCache()
	-- What `require("this.file")` is, read once typing has settled and published before the
	-- checks: a dependent file waits only for what its own analysis reads, and the interface is
	-- final now. `moduleExport` is idempotent, so the check list calling it again is a no-op.
	checks.moduleExport(ctx)
	-- A plugin whose answer a dependent file needs publishes it on the interface now that the
	-- module's type is final: the ffi plugin's `ffi.cdef` functions reach a file that requires
	-- this one through `ffi.C`, the one C namespace LuaJIT keeps for the whole process.
	if self.module ~= nil then
		for _, provided in ipairs(providers) do
			if provided.publishModule then provided.publishModule(self.module) end
		end
	end
	-- Whether the interface a dependent file would read is final. A type holding a placeholder,
	-- an `unknown` or an `any` may be rewritten in place by a later read, and the caller publishes
	-- the interface at the hook before the checks run: only a settled graph is safe to publish.
	self.isModuleSettled = analyzer.interfaceSettled(self.module)
	if options and options.onTyped then options.onTyped(self) end
	if not isModuleOnly then
		-- `strictMismatch` walks the same shape pair once per field checked against it; every
		-- type is settled now, so one walk per pair serves the whole checks phase.
		types.enableStrictMemo()
		checks.report(ctx)
		if counters then
			counters.checkReport = os.clock() - started
			started = os.clock()
		end
		checkCalls(self, parsed, signatureOfCall, returns, resolve, inferCtx, source, positionalParams, cleanSpan)
		if counters then counters.checkCalls = os.clock() - started end
	end
	types.disableStrictMemo()
	types.disableDisplayCache()
	if counters then mark("checks") end
	-- What each call was bound to, by node: a generic result is settled per call, and a reader
	-- asking what `f()` is — a completion after `f().` — has no other way to that answer.
	self.callTypes = inferCtx.callTypes
	self.signatures = signatures
	self.returns = returns

	-- What a reused item reported last time: its checks did not run now, so their diagnostics are
	-- copied with the item's own delta and deduped against everything the global checks said again.
	for id in pairs(plan.clean) do
		local entry = plan.clean[id]
		---@cast id string
		local item = itemTree.items[id]
		local cache = entry.old.cache
		if cache then
			for _, record in ipairs(cache.diagnostics) do
				self.diagnostics[#self.diagnostics + 1] = {
					message = record.message,
					start = reusedStart(item, entry.splitRel, entry.shift, record.relStart),
					stop = reusedStart(item, entry.splitRel, entry.shift, record.relStop),
					severity = record.severity, code = record.code,
				}
			end
		end
	end

	-- A contradiction proves a region dead, so nothing it does is worth reporting. The ranges are
	-- gathered during reads and merged here, once: scanning them for every diagnostic made the
	-- work per report depend on how many contradictions had been found, and a cached result asked
	-- about the same read again and again grew the list without bound.
	local deadRanges = self.unreachable
	if deadRanges and #deadRanges > 0 then
		table.sort(deadRanges, function(left, right) return left.from < right.from end)
		local merged = {}
		for _, range in ipairs(deadRanges) do
			local last = merged[#merged]
			if last and range.from <= last.stop then
				if range.stop > last.stop then last.stop = range.stop end
			else
				merged[#merged + 1] = { from = range.from, stop = range.stop }
			end
		end
		self.unreachable = merged
		local kept = {}
		for _, entry in ipairs(self.diagnostics) do
			local low, high = 1, #merged
			while low <= high do
				local mid = math.floor((low + high) / 2)
				if merged[mid].from <= entry.start then low = mid + 1 else high = mid - 1 end
			end
			local range = merged[high]
			if not (range and entry.start <= range.stop) then kept[#kept + 1] = entry end
		end
		self.diagnostics = kept
	end

	-- Typing runs twice, so a check that reports while typing would see the same fault twice and a
	-- reader should be told about it once. The order is by position: a reader and a diff both want
	-- the list in the order the file is written, and a reused item's copied findings take their
	-- place among the recomputed ones.
	local seen, unique = {}, {}
	for _, entry in ipairs(self.diagnostics) do
		local key = string.format("%d:%d:%s", entry.start, entry.stop or entry.start, entry.message)
		if not seen[key] then
			seen[key] = true
			unique[#unique + 1] = entry
		end
	end
	table.sort(unique, function(left, right)
		if left.start ~= right.start then return left.start < right.start end
		local leftStop, rightStop = left.stop or left.start, right.stop or right.start
		if leftStop ~= rightStop then return leftStop < rightStop end
		if left.message ~= right.message then return left.message < right.message end
		return (left.severity or 1) < (right.severity or 1)
	end)
	self.diagnostics = unique
	if counters then mark("dedupe") end

	-- What this analysis kept for each item, index-free: offsets relative to the item, structural
	-- names and ordinals. The next edit maps them onto its own parse rather than trusting an arena.
	---@type table<string, lye.analyzer.Diagnostic[]>
	local diagnosticsByItem = {}
	for _, entry in ipairs(self.diagnostics) do
		local owner = ownerItemAt(entry.start, entry.stop or entry.start)
		if owner then push(diagnosticsByItem, owner.id, entry) end
	end
	local captureStart = counters and os.clock() or nil
	for id in pairs(itemTree.items) do
		local item = itemTree.items[id]
		---@cast id string
		local meta = plan.meta[id]
		local cache = {
			signatureDigest = meta and meta.signatureDigest or reuse.signatureDigest(item),
			depsHash = meta and meta.depsHash or reuse.depsHash(reuseCtx, item),
			resultHash = itemResultHash(id),
			variables = {}, fnTypes = {}, callTypes = {}, signatureInferred = {}, diagnostics = {},
		}
		for _, variable in ipairs(varsByItem[id] or {}) do
			local record = {
				name = variable.name, rel = variable.declaration:start() - item.start,
				declared = variable.declared, initializer = variable.initializer,
				inferred = variable.inferred,
				evolvedType = variable.evolvedType, assignments = {},
			}
			for position, assignment in ipairs(variable.assignments) do
				record.assignments[position] = assignment.type
			end
			cache.variables[#cache.variables + 1] = record
		end
		for _, index in ipairs(fnIndexesByItem[id] or {}) do
			local held = inferCtx.fnTypes[index]
			if held then
				cache.fnTypes[#cache.fnTypes + 1] = {
					rel = parsed:start(index) - item.start, ordinal = nodeOrdinals[index], type = held,
				}
			end
		end
		for _, index in ipairs(callIndexesByItem[id] or {}) do
			local held = inferCtx.callTypes[index]
			if held then
				cache.callTypes[#cache.callTypes + 1] = {
					rel = parsed:start(index) - item.start, ordinal = nodeOrdinals[index], type = held,
				}
			end
		end
		for _, declarationId in ipairs(declarationsByItem[id] or {}) do
			local declaration = declarations:at(declarationId)
			local name = declaration:name()
			local signature = name and signatures[name]
			if signature and signature.declaration == declaration
			and (signature.inferred ~= nil or signature.inferredValues ~= nil) then
				cache.signatureInferred[#cache.signatureInferred + 1] = {
					name = name, rel = declaration:start() - item.start,
					inferred = signature.inferred, inferredValues = signature.inferredValues,
				}
			end
		end
		for _, entry in ipairs(diagnosticsByItem[id] or {}) do
			-- Whether a local is read is the one finding that other items can change: a module-level
			-- name's readers live wherever they are called from. It is cheap to run again, so it is
			-- never cached.
			if entry.message:sub(1, 13) ~= "unused local `" then
				cache.diagnostics[#cache.diagnostics + 1] = {
					message = entry.message, relStart = entry.start - item.start,
					relStop = (entry.stop or entry.start) - item.start, severity = entry.severity,
					code = entry.code,
				}
			end
		end
		item.cache = cache
	end
	if counters then
		counters.itemsTime = captureStart and (os.clock() - captureStart) or 0
	end

	self.items = itemTree
	self.keys = keys
	-- Names this analysis resolved elsewhere, and the modules it asked for: what a module cache
	-- keys a dependent by, so a body edit that changes neither keeps its entry.
	self.declarationNames = declarationNames
	self.foreignNames = foreignNames
	self.requiredModules = requiredModules

	-- Which items were carried over, and how much work the edit actually left. `retyped` is a
	-- count of the items looked at again, not the time: a caller printing it wants to know one
	-- edit touched one function.
	self.reused = {}
	local reusedCount, retypedCount, rebasedCount = 0, 0, 0
	for id in pairs(plan.clean) do
		self.reused[id] = true
		reusedCount += 1
	end
	for _ in pairs(plan.dirty) do retypedCount += 1 end
	for _, entry in ipairs(cleanList) do
		if plan.clean[entry.id] and entry.rebased then rebasedCount += 1 end
	end
	if counters then
		counters.items = #allItems + 1
		counters.reused = reusedCount
		counters.retyped = retypedCount
		counters.retypedItems = retypedCount
		counters.rebased = rebasedCount
		counters.conservative = plan.conservative
	end
	self.counters = counters
	if counters then mark("finalize") end
	shadow.finishSession(inferCtx ~= nil and inferCtx.shadow or nil)
	-- The fields this analysis learned on a type another file declares were read while it ran.
	-- Put the type back now, so a later analysis of the same batch starts from what the
	-- declarations say rather than from what this file happened to write. The journal is walked
	-- backwards: a field written in several rounds restores each time to the value it had before
	-- that write, and the first write leaves the declaration as it was. No handle is used as a
	-- table key here — a row's handle can be made again, and the row is what the write changed.
	local learnedAway = self.learnedAway
	if learnedAway then
		for index = #learnedAway, 1, -1 do
			local entry = learnedAway[index]
			if entry.had ~= nil then
				entry.held:setField(entry.field, entry.had)
			else
				entry.held:removeField(entry.field)
			end
		end
		self.learnedAway = nil
	end

	return self
end

--- Everything visible at an offset, innermost first.
---@param self lye.analyzer.Result
---@param offset integer
---@return lye.analyzer.Variable[]
local function visibleAt(self, offset)
	local out, seen, n = {}, {}, 0
	local scope = scopeAt(self, offset)
	while scope do
		for name, declared in pairs(scope.variables) do
			if not seen[name] then
				-- The nearest declaration of the name that has been reached: the same rule a read
				-- follows, so what is offered here is what the name means.
				for index = #declared, 1, -1 do
					if declared[index].start <= offset then
						seen[name] = true
						n += 1
						out[n] = declared[index]
						break
					end
				end
			end
		end
		scope = scope.parent
	end
	return out
end

---@param self lye.analyzer.Result
---@param name string
---@param offset integer
function lookupAt(self, name, offset)
	return lookupIn(scopeAt(self, offset), name, offset)
end

analyzer.declaredTypeFor = declaredTypeFor
analyzer.fieldTypeAt = fieldTypeAt
analyzer.typeAt = typeAt
analyzer.prelude = prelude
analyzer.analyze = analyze
analyzer.visibleAt = visibleAt
analyzer.lookupAt = lookupAt

return analyzer
