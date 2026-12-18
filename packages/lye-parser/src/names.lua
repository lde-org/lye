--[[
	The name an expression is written as, and what a call is a call of.

	Leaf helpers: they read the node arena and nothing else, so every pass asks the same questions.
	Nodes are integer ids into the parse tree, and every answer is read through its methods.
]]

local ast = require("lye-parser.ast")
local KIND, FLAG, STR = ast.KIND, ast.FLAG, ast.STR

--- The name a plain assignment writes. Only `x = v` names the variable it changes: `t.foo = v`
--- and `t[k] = v` write into a table, and reading them as an assignment to `t` would make every
--- table that is filled in a union with what was put in it.
---@param tree lye.Tree
---@param targetIdx integer?
---@return string?
local function targetName(tree, targetIdx)
	if not targetIdx then return nil end
	if tree:kind(targetIdx) == KIND.prefix then return tree:callee(targetIdx) end
end

--- The name an expression is written as, when it is one: `x`, `A.B.c`. A call or a computed
--- index is not a name, and says nothing about which table a function is written for.
---@param tree lye.Tree
---@param idx integer?
---@return string?
local function writtenNameOf(tree, idx)
	if not idx then return nil end
	local kind = tree:kind(idx)
	if kind == KIND.prefix then return tree:callee(idx) end
	if kind == KIND.index then
		local field = tree:field(idx)
		if field then
			local base = writtenNameOf(tree, tree:target(idx))
			if base then return base .. "." .. field end
		end
	end
	return nil
end

--- The name a condition is about, and the field path of it when the condition reads fields. A
--- subject is an arena node: a name, a parenthesised expression, or fields of either. The path is
--- dotted — `a.b.c` is `a` with `"b.c"` — so a fact says what the whole read was about.
---@param tree lye.Tree
---@param idx integer? nil when the caller has no node to hand, which reads as nothing
---@return string? name
---@return string? field
local function readSubject(tree, idx)
	if not idx then return nil end
	local kind = tree:kind(idx)
	if kind == KIND.prefix then
		local group = tree:group(idx)
		if group then return readSubject(tree, group) end
		return tree:callee(idx)
	end
	if kind == KIND.index then
		local field = tree:field(idx)
		local target = tree:target(idx)
		-- `t["k"]` names the field `t.k` does: a key written as a string literal is not computed.
		if not field and tree:is(idx, FLAG.DYNAMIC) then
			local key = tree:key(idx)
			if key and tree:kind(key) == KIND.string then
				local value = tree:value(key)
				if type(value) == "string" then field = value end
			end
		end
		if field and target then
			local name, rest = readSubject(tree, target)
			if name then return name, rest and (rest .. "." .. field) or field end
		end
	end
end

--- The name a `type(x)` test is about, since the call is a node like any other.
---@param tree lye.Tree
---@param idx integer? nil when the caller has no node to hand, which reads as nothing
---@return string? name
---@return string? field
local function readTypeSubject(tree, idx)
	if not idx or tree:kind(idx) ~= KIND.call or tree:calleeId(idx) ~= STR.type then return nil end
	if tree:argCount(idx) < 1 then return nil end
	return readSubject(tree, tree:argAt(idx, 1))
end

--- The name a call is written with: `print`, `math.floor`, `ffi.cdef`. A call through a field
--- carries the field on the node it targets rather than on the call itself, so both halves are read
--- here rather than at every site that asks.
---@param tree lye.Tree
---@param node integer
---@return string?
local function callName(tree, node)
	if tree:kind(node) ~= KIND.call then return nil end
	local target = tree:target(node)
	local field = tree:field(node)
	if not field and target then field = tree:field(target) end
	if not field then return nil end
	local owner = writtenNameOf(tree, target and (tree:target(target) or node))
	return owner and (owner .. "." .. field) or field
end

local names = {}
names.targetName = targetName
names.writtenNameOf = writtenNameOf
names.readSubject = readSubject
names.readTypeSubject = readTypeSubject
names.callName = callName
return names
