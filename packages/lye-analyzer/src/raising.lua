--[[
The function bodies that cannot come back.

A body whose every path ends in `error(...)` — or in a call to another such function — never
hands its caller a value. A call to one is a `never` call: what follows it cannot run, and a
guard that ends in one proves its name for the rest of the block.
]]

local ast = require("lye-parser.ast")
local NODE_KIND = ast.KIND
local names = require("lye-analyzer.names")
local callName = names.callName
local writtenNameOf = names.writtenNameOf

--- A body's raising status, worked out once per analysis. `byName` maps the written name a call
--- uses to the function node it names, so a call to another such function is found by name.
---@class lye.analyzer.Raising
---@field bodies table<integer, boolean> each function node whose body raises, once it was walked
---@field byName table<string, integer> the function node a written callee name names
---@field names table<string, boolean> the names of the bodies that raise
---@field visiting table<integer, boolean> the bodies being walked, so a cycle ends
---@field ownReturns table<integer, boolean> the bodies that write a `return` of their own

local raising = {}

--- The last statement of a body list, or nil when the list is absent or empty.
---@param tree lye.Tree
---@param id integer
local function bodyLast(tree, id)
	local count = tree:bodyCount(id)
	if count <= 0 then return nil end
	return tree:bodyAt(id, count)
end

--- Whether a declaration promises it never returns.
---@param signatures table<string, lye.analyzer.Signature>?
---@param called string
local function declaresNever(signatures, called)
	local signature = signatures and signatures[called]
	local written = signature and signature.returns and signature.returns.type
	return written ~= nil and (written:gsub("%s+", "")) == "never"
end

---@type fun(self: lye.analyzer.Result, fnNode: integer, state: lye.analyzer.Raising): boolean
local bodyOf

--- Whether the callable a call is written on says it never comes back. A required module's field
--- carries the result its own analysis settled, so `raise.raise(...)` is `never` across the module
--- boundary even though this document holds no body for it. The check is on the callable's result
--- rather than its name: the name belongs to another file, and this document's own signature map
--- never saw it.
---@param self lye.analyzer.Result
---@param node integer a call
---@return boolean
local function callableRaises(self, node)
	local inferCtx = self.inferCtx
	if inferCtx == nil then return false end
	-- Required lazily: `infer` is the module that reads bodies, and it is already loaded by the
	-- time an analysis asks this.
	local infer = require("lye-analyzer.infer")
	local types = require("lye-doc.type")
	local callee = infer.calleeTypeOf(inferCtx, node)
	if callee == nil then return false end
	---@param held lye.Type
	---@return boolean
	local function neverReturns(held)
		if not types.isFn(held) then return false end
		local returned = held:returns()
		return returned ~= nil and returned:kind() == types.KIND.never
	end
	if neverReturns(callee) then return true end
	if callee:kind() == types.KIND.union then
		for index = 1, callee:memberCount() do
			if neverReturns(callee:memberAt(index)) then return true end
		end
	end
	return false
end

--- Whether a statement always raises: a call that cannot come back, a `do` block whose last
--- statement does, or an `if` whose every clause does. A `return`, `break` or `goto` leaves
--- instead of raising, so none of them makes a body non-returning.
---@param self lye.analyzer.Result
---@param state lye.analyzer.Raising
---@param node integer?
local function statementRaises(self, state, node)
	if not node then return false end
	local tree = self.parser
	local kind = tree:kind(node)
	if kind == NODE_KIND.call then
		local called = callName(tree, node) or tree:callee(node)
		if called and (declaresNever(self.signatures, called) or raising.nameRaises(self, called)) then
			return true
		end
		return callableRaises(self, node)
	end
	if kind == NODE_KIND.doBlock then
		return statementRaises(self, state, bodyLast(tree, node))
	end
	if kind == NODE_KIND["if"] then
		-- Every clause has to raise, and the `if` is only a statement that cannot fall through
		-- when there is an `else` to hold the last of them.
		if tree:elseBodyCount(node) < 0 then return false end
		local thenCount = tree:thenBodyCount(node)
		if thenCount <= 0 or not statementRaises(self, state, tree:thenBodyAt(node, thenCount)) then
			return false
		end
		for clause = 1, tree:elseIfCount(node) do
			local count = tree:elseIfBodyCount(node, clause)
			if count <= 0 or not statementRaises(self, state, tree:elseIfBodyAt(node, clause, count)) then
				return false
			end
		end
		local elseCount = tree:elseBodyCount(node)
		return elseCount > 0 and statementRaises(self, state, tree:elseBodyAt(node, elseCount))
	end
	return false
end

--- Whether one function body raises, walked once and kept. A body being walked answers `false`
--- when it is reached again, which is what stops a cycle of functions that only call each other.
---@param self lye.analyzer.Result
---@param fnNode integer
---@param state lye.analyzer.Raising
---@return boolean
bodyOf = function(self, fnNode, state)
	local known = state.bodies[fnNode]
	if known ~= nil then return known end
	if state.visiting[fnNode] then return false end
	state.visiting[fnNode] = true
	-- A body that returns a value somewhere can come back, however its last statement ends: the
	-- `error(...)` below the returns is the path that does not, not the only path there is. An
	-- early return after an unconditional raise is unreachable, so this errs towards a body that
	-- can return rather than a call nothing can follow.
	local result = not (state.ownReturns and state.ownReturns[fnNode])
		and statementRaises(self, state, bodyLast(self.parser, fnNode))
	state.visiting[fnNode] = nil
	state.bodies[fnNode] = result
	return result
end

raising.bodyOf = bodyOf

--- Functions by where they start. A module function, not a closure in `raising.of`: a closure
--- there kept the function's locals open, and leaving it then needed an upvalue close the trace
--- compiler aborts on for every document.
---@param a { start: integer }
---@param b { start: integer }
local function startsFirst(a, b) return a.start < b.start end

--- The raising bodies of this document, worked out once. Every declaration that holds a function
--- and every assignment of a function literal to a name is a candidate: a local helper and a
--- module field like `M.raise` are both reached by the name a call writes.
---@param self lye.analyzer.Result
---@return lye.analyzer.Raising
function raising.of(self)
	local cached = self.raising
	if cached then return cached end
	local tree = self.parser
	---@type lye.analyzer.Raising
	local state = { bodies = {}, byName = {}, names = {}, visiting = {}, ownReturns = {} }
	self.raising = state
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local name = declaration:name()
		local valueIdx = declaration:valueIndex()
		if name and valueIdx and tree:kind(valueIdx) == NODE_KIND["function"] then
			state.byName[name] = valueIdx
		elseif name and valueIdx and tree:kind(valueIdx) == NODE_KIND.table then
			-- `local M = { raise = function(msg) error(msg, 0) end }` is a field function like
			-- `M.raise = …`; a call writes its name `M.raise`, so the name it is reached by is
			-- what the call has to find.
			local mapCount = tree:mapCount(valueIdx)
			for fieldIndex = 1, mapCount do
				local field = tree:mapName(valueIdx, fieldIndex)
				local fieldValue = tree:mapValue(valueIdx, fieldIndex)
				if field and fieldValue and tree:kind(fieldValue) == NODE_KIND["function"] then
					state.byName[name .. "." .. field] = fieldValue
				end
			end
		end
	end
	for at = 1, tree:kindCount(NODE_KIND.assignment) do
		local node = tree:kindAt(NODE_KIND.assignment, at)
		local valueIdx = tree:valueIndex(node)
		if valueIdx and tree:kind(valueIdx) == NODE_KIND["function"] then
			local targetIdx = tree:target(node)
			local name = targetIdx and writtenNameOf(tree, targetIdx) or nil
			if name then state.byName[name] = valueIdx end
		end
	end
	-- Which function writes each `return`: a function body's `never` says no path gives a value,
	-- so a `return` of its own (not a nested function's) means it can give one. The functions are
	-- sorted by where they start, and the nearest one whose span holds the `return` is the one it
	-- belongs to.
	---@type { node: integer, start: integer, stop: integer }[]
	local functionNodes = {}
	for at = 1, tree:kindCount(NODE_KIND["function"]) do
		local node = tree:kindAt(NODE_KIND["function"], at)
		functionNodes[#functionNodes + 1] = {
			node = node, start = tree:start(node), stop = tree:stop(node),
		}
	end
	table.sort(functionNodes, startsFirst)
	---@type table<integer, boolean>
	local ownReturns = state.ownReturns
	for at = 1, tree:kindCount(NODE_KIND.returnStmt) do
		local start = tree:start(tree:kindAt(NODE_KIND.returnStmt, at))
		local low, high, best = 1, #functionNodes, 0
		while low <= high do
			local mid = math.floor((low + high) / 2)
			if functionNodes[mid].start <= start then
				best = mid
				low = mid + 1
			else
				high = mid - 1
			end
		end
		for index = best, 1, -1 do
			local fn = functionNodes[index]
			if fn.stop >= start then
				ownReturns[fn.node] = true
				break
			end
		end
	end
	-- Every body, not only the named ones: an anonymous callback can raise too, and the return it
	-- infers is `never` like any other. Each walk is only the end of the body, not a full pass.
	for at = 1, tree:kindCount(NODE_KIND["function"]) do
		bodyOf(self, tree:kindAt(NODE_KIND["function"], at), state)
	end
	for name, fnNode in pairs(state.byName) do
		if state.bodies[fnNode] then state.names[name] = true end
	end
	return state
end

--- Whether a call of the function written under `called` cannot come back.
---@param self lye.analyzer.Result
---@param called string
---@return boolean
function raising.nameRaises(self, called)
	local state = raising.of(self)
	local fnNode = state.byName[called]
	if fnNode then return bodyOf(self, fnNode, state) end
	return state.names[called] == true
end

--- Whether one statement cannot come back: a call that never returns, a `do` block that ends in
--- one, or an `if` whose every clause does. The return inference asks this so a branch that
--- raises does not read as falling through to nil.
---@param self lye.analyzer.Result
---@param node integer
---@return boolean
function raising.raises(self, node)
	return statementRaises(self, raising.of(self), node)
end

return raising
