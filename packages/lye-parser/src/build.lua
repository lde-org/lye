--[[
	Node emission, lists, declarations and scopes for the parser.

	These are the writes a parse makes: a row per node, a slice per list, a record per
	declaration or scope. Keeping them together is what lets the emitters talk about columns and
	the grammar stay about syntax.
]]

local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")

local T = lexer.KIND
local COLUMN = ast.COLUMN
local STRIDE = ast.STRIDE
local C_PARENT = COLUMN.parent

local build = {}

--- Emit a node into the tree. The kind is an integer and the fields are written by the setters
--- around this call, so no per-node table is made.
---
--- The operands are emitted before the node that contains them, and the three arguments are the
--- only children that are re-parented here: a ternary has three, and any longer list is adopted
--- afterwards. Nothing is auto-parented from the current stack: the child lists are explicit, so
--- there is one mechanism, not two.
---
--- The row is written through the tree's cached columns instead of through `Tree:add` and
--- `Tree:setParent`: this is the call every node makes, and the method calls were most of it.
---@param kind integer
---@param start integer
---@param stop integer
---@param child1 integer? idx of a node this one contains, which is re-parented to it
---@param child2 integer?
---@param child3 integer?
---@param self lye.parser.Parser
---@return lye.NodeId
function build.emit(self, kind, start, stop, child1, child2, child3)
	local tree = self.tree
	local id = tree.count + 1
	if id > tree.capacity then
		ast.growNodes(tree, id)
		self.columns = tree.columns
	end
	tree.count = id
	local columns = self.columns
	local base = id * STRIDE
	columns[base + COLUMN.kind] = kind
	columns[base + COLUMN.start] = start
	columns[base + COLUMN.stop] = stop
	columns[base + COLUMN.depth] = self.depth
	if child1 and child1 > 0 then columns[child1 * STRIDE + C_PARENT] = id end
	if child2 and child2 > 0 then columns[child2 * STRIDE + C_PARENT] = id end
	if child3 and child3 > 0 then columns[child3 * STRIDE + C_PARENT] = id end
	return id --[[@as lye.NodeId]]
end

--- Re-parent a list of already-emitted nodes onto one that contains them. The list becomes the
--- parent's children, in the order it is given.
---@param parentIdx integer
---@param childIdxs integer[]
---@param self lye.parser.Parser
---@return nil
function build.adopt(self, parentIdx, childIdxs)
	self.tree:setChildren(parentIdx, childIdxs)
end

--- A call's arguments are its children too, so both columns name one list: a suffix builds one
--- slice and one parent walk instead of two of each. Every reader asks by column, never by slice
--- identity, so the two reads see the same list either way.
---@param self lye.parser.Parser
---@param id integer
---@param values integer[]
---@return nil
function build.setArgumentsAndChildren(self, id, values)
	local tree = self.tree
	local slice = tree:newSlice(values)
	local columns = tree.columns
	local base = id * STRIDE
	columns[base + COLUMN.d] = slice
	columns[base + COLUMN.child] = slice
	local parent = COLUMN.parent
	for index = 1, #values do
		columns[values[index] * STRIDE + parent] = id
	end
end

--- The initializer is read after the name, so the kind is recorded afterwards. The declaration
--- row is writable for exactly this window; once `parse` returns it is immutable.
---@param self lye.parser.Parser
---@param index integer
---@param kind string?
---@param valueIdx integer?
---@return nil
function build.setInitializer(self, index, kind, valueIdx)
	self.tree:setDeclarationInitializer(index, kind, valueIdx)
end

--- Make a declaration visible to name resolution from here on, until the scope that holds it
--- closes. The previous binding of the name is remembered on a stack, so a local that shadows an
--- outer one restores it when its scope ends. This is the parser's scope tracking, not a second
--- pass: a name is resolved with one integer-keyed table read while the grammar reads it.
---@param self lye.parser.Parser
---@param nameId integer the interned name
---@param declaration integer
local function activateName(self, nameId, declaration)
	local count = self.boundCount + 1
	self.boundCount = count
	local names = self.names
	self.boundNames[count] = nameId
	local previous = names[nameId]
	self.boundPrevious[count] = previous or 0
	names[nameId] = declaration
end

--- Make a declaration visible, reading its interned name from its row. Every declaration site
--- uses this, so the name text is not carried beside the id.
---@param self lye.parser.Parser
---@param declaration integer
---@return nil
function build.activateDeclaration(self, declaration)
	local row = self.tree.declarations[declaration]
	activateName(self, row.name, declaration)
end

--- Drop every activation made since `count` and restore the bindings they shadowed. Called when
--- a scope closes, so the cost is one step per declaration the scope held, not per name node.
---@param self lye.parser.Parser
---@param count integer
local function unbindTo(self, count)
	local names, boundNames, previous = self.names, self.boundNames, self.boundPrevious
	for at = self.boundCount, count + 1, -1 do
		local prior = previous[at] --[[@as integer ]]
		local nameId = boundNames[at] --[[@as integer ]]
		names[nameId] = prior ~= 0 and prior or nil
		boundNames[at] = nil
		previous[at] = nil
	end
	self.boundCount = count
end

--- Link a new declaration into the chain of the function being parsed. `popFunction` walks the
--- chain, so a function stamps only its own declarations and never re-walks a nested function's.
--- A declaration outside every function belongs to the chunk and stays unlinked.
---@param self lye.parser.Parser
---@param id integer
local function linkDeclaration(self, id)
	local depth = self.functionDepth
	if depth == 0 then return end
	local links = self.declarationLinks
	local tail = self.functionTails[depth]
	if tail == 0 then
		self.functionHeads[depth] = id
	else
		links[tail] = id
	end
	links[id] = 0
	self.functionTails[depth] = id
end

---@param self lye.parser.Parser
---@param name string
---@param qualifier lye.parser.Qualifier
---@param token integer token index
---@param isFunction boolean?
---@param position integer? which name of its statement this is, so a type naming `A, B` above two names is read one type per name
---@return integer
function build.declare(self, name, qualifier, token, isFunction, position)
	local id = self.tree:addDeclaration(name, qualifier, self.starts[token], self.stops[token],
		self.depth, isFunction, position)
	linkDeclaration(self, id)
	-- The initializer is parsed *after* the name, so the kind is recorded later by
	-- `setInitializer` via the id returned here.
	if isFunction then self.tree:setDeclarationInitializer(id, "function", nil) end
	self.lastDeclaration = id
	return id
end

--- A declaration whose span is not a token's, such as the name of a bare arrow function, which is
--- read as an expression and then declared from that expression's span.
---@param self lye.parser.Parser
---@param name string
---@param qualifier lye.parser.Qualifier
---@param start integer
---@param stop integer
---@param isFunction boolean?
---@param position integer?
---@return integer
function build.declareAt(self, name, qualifier, start, stop, isFunction, position)
	local id = self.tree:addDeclaration(name, qualifier, start, stop, self.depth, isFunction,
		position)
	linkDeclaration(self, id)
	if isFunction then self.tree:setDeclarationInitializer(id, "function", nil) end
	self.lastDeclaration = id
	return id
end

---@param self lye.parser.Parser
---@param start integer
---@param conditionIdx integer?
---@param isLoop boolean?
---@return integer the scope row
function build.pushScope(self, start, conditionIdx, isLoop)
	assert(start, "pushScope needs the scope's start offset")
	self.depth += 1
	-- The record is made where the scope opens and filled where it closes, so the list a reader
	-- gets is in source order: a flat list of post-order records was not, and every reader of it
	-- sorted two thousand scopes to put them back.
	local id = self.tree:addScope(start, conditionIdx, isLoop)
	self.tree:setScopeDepth(id, self.depth)
	self.scopeStarts[#self.scopeStarts + 1] = {
		start = start, conditionIdx = conditionIdx, scopeId = id, bindCount = self.boundCount,
	}
	return id
end

---@param self lye.parser.Parser
---@param stop integer
---@param kind string?
---@return nil
function build.popScope(self, stop, kind)
	local frame = self.scopeStarts[#self.scopeStarts]
	self.scopeStarts[#self.scopeStarts] = nil
	if frame then
		unbindTo(self, frame.bindCount)
		self.tree:closeScope(frame.scopeId, stop, kind)
	end
	self.depth -= 1
end

---@param self lye.parser.Parser
---@return boolean
function build.isBlockEnd(self)
	local token = self.index
	local kind = self.kinds[token]
	if kind == T.eof then return true end
	if kind ~= T.keyword then return false end
	local text = self.texts[token]
	return text == "end" or text == "else" or text == "elseif" or text == "until"
end

--- Open a function: its declaration chain starts empty, and every declaration made before the
--- matching `popFunction` is linked into it. A nested function links its own declarations, so
--- each declaration is stamped exactly once, when its function node is emitted.
---@param self lye.parser.Parser
---@return nil
function build.pushFunction(self)
	local depth = self.functionDepth + 1
	self.functionDepth = depth
	self.functionHeads[depth] = 0
	self.functionTails[depth] = 0
end

--- Stamp the declarations linked to this function with its node. The chain holds only this
--- function's declarations, so the walk is linear in the declarations it owns.
---@param self lye.parser.Parser
---@param node integer
---@return nil
function build.popFunction(self, node)
	local depth = self.functionDepth
	local declarations = self.tree.declarations
	local links = self.declarationLinks
	local id = self.functionHeads[depth]
	while id ~= 0 do
		declarations[id].functionNode = node
		id = links[id]
	end
	self.functionHeads[depth] = nil
	self.functionTails[depth] = nil
	self.functionDepth = depth - 1
end

return build
