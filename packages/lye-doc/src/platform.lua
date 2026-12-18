--[[
	The platform a comparison is read against.

	`jit.os` and `ffi.os` name the platform LuaJIT runs on, and `jit.arch`/`ffi.arch` its
	processor. A comparison of one of those against a string literal is a fact the analyzer can
	know before the program runs: a branch that compares the host against another platform cannot
	run. This module evaluates such expressions, so a branch can be left out of the analysis the
	way a Rust `cfg` branch is, and reads the target a workspace named in `lye.json` instead of
	the host when one is set.

	Only the comparison is constant. The declared type of `jit.os` stays the union of the
	platform names, because a value read from it is still whichever one the host chose.

	This walk runs before the skeleton is built (`skeleton.foldTree`), because the folded tree is
	what the skeleton's expression pool and the lowerer are built from. Lowering's condition facts
	(`lye-lower.conditions`) are indexed by lowered slots and emitted IR, so they cannot answer
	before lowering; deriving platform guards from them would require a full unfolded skeleton and
	lowering pass just to rebuild the skeleton folded. The predicate tables and condition reading
	live here once and both paths share the same `jit.os`/`jit.arch`/`ffi.os`/`ffi.arch` facts.
]]

local ast = require("lye-parser.ast")
local dead = require("lye-doc.dead")
local NODE_KIND = ast.KIND

local platform = {}

-- What the engine this analysis runs on reports. The default target is the host: a project that
-- says nothing in `lye.json` is being read where it runs, which is what every other inference
-- already assumes.
local HOST_OS, HOST_ARCH
do
	local ok, jitlib = pcall(require, "jit")
	if ok and type(jitlib) == "table" then
		if type(jitlib.os) == "string" then HOST_OS = jitlib.os end
		if type(jitlib.arch) == "string" then HOST_ARCH = jitlib.arch end
	end
end

---@class lye.Target
---@field os string? the platform `jit.os` and `ffi.os` name
---@field arch string? the processor `jit.arch` and `ffi.arch` name

---@alias lye.doc.PlatformConstant { at: integer, scopeStart: integer, scopeStop: integer, valueIdx: integer, isConst: boolean }

---@class lye.doc.PlatformScope
---@field id integer
---@field start integer
---@field stop integer
---@field depth integer
---@field branch string?
---@field conditionIdx integer?
---@field isLoop boolean?
---@field children lye.doc.PlatformScope[]
---@field platformTruth boolean?

--- A branch a platform comparison proved cannot run.
---@class lye.platform.Inactive
---@field from integer where the branch body starts
---@field stop integer where it stops
---@field scope lye.doc.PlatformScope the scope of the branch body

--- The target an analysis reads comparisons against: what the caller named, and the host for
--- what it did not.
---@param written lye.Target?
---@return lye.Target
function platform.target(written)
	local osName = type(written) == "table" and written.os or nil
	local archName = type(written) == "table" and written.arch or nil
	return {
		os = type(osName) == "string" and osName or HOST_OS,
		arch = type(archName) == "string" and archName or HOST_ARCH,
	}
end

--- A stable digest of what an analysis compared against, for cache keys: two answers read
--- against different platforms are different answers.
---@param written lye.Target?
---@return string
function platform.digest(written)
	local target = platform.target(written)
	return (target.os or "") .. "\0" .. (target.arch or "")
end

---@param byte integer
---@return boolean
local function isWordByte(byte)
	return byte == 95 or (byte >= 48 and byte <= 57)
		or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122)
end

local SELECTOR_WORDS = { "os", "arch" }

--- Whether a source can contain a platform selector at all: every selector names a field
--- `os` or `arch`, so a text with neither as a standalone word cannot fold or derive anything.
---@param source string?
---@return boolean
function platform.hasSelectorSource(source)
	if type(source) ~= "string" then return true end
	for _, name in ipairs(SELECTOR_WORDS) do
		local at = 1
		while true do
			local found = source:find(name, at, true)
			if not found then break end
			local before = found > 1 and source:byte(found - 1) or 0
			local after = found + #name <= #source and source:byte(found + #name) or 0
			if not isWordByte(before) and not isWordByte(after) then return true end
			at = found + 1
		end
	end
	return false
end

--- The value a platform selector names, and whether the expression is one at all. `jit.os`,
--- `ffi.os`, `jit.arch` and `ffi.arch` are the constants the definitions declare; a comparison
--- of anything else is not a platform test.
---@param tree lye.Tree
---@param idx integer
---@param target lye.Target
---@return string? value
---@return boolean isSelector
local function selectorValue(tree, idx, target)
	if tree:kind(idx) ~= NODE_KIND.index then return nil, false end
	local field = tree:field(idx)
	if field ~= "os" and field ~= "arch" then return nil, false end
	local base = tree:target(idx)
	if not base or tree:kind(base) ~= NODE_KIND.prefix or tree:group(base) then return nil, false end
	local callee = tree:callee(base)
	if callee ~= "jit" and callee ~= "ffi" then return nil, false end
	return target[field], true
end

--- The text a string literal spells, when the expression is one.
---@param tree lye.Tree
---@param idx integer
---@return string? value
local function stringValue(tree, idx)
	if tree:kind(idx) ~= NODE_KIND.string then return nil end
	local value = tree:value(idx)
	return type(value) == "string" and value or nil
end


--- The innermost parse scope holding an offset. The records are emitted in the order they open,
--- which is source order, so one bisection finds the innermost that has not closed yet.
---@param tree lye.Tree
---@param offset integer
---@return lye.Scope? scope
local function scopeAtOffset(tree, offset)
	local low, high = 1, tree:scopeCount()
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if tree:scopeAt(mid):start() <= offset then low = mid + 1 else high = mid - 1 end
	end
	for index = high, 1, -1 do
		local scope = tree:scopeAt(index)
		if scope:stop() >= offset then return scope end
	end
end

--- The plain name an assignment target writes, or nil when it writes a field or a key. Only a
--- plain name can shadow the constant a condition reads.
---@param tree lye.Tree
---@param idx integer
---@return string? name
local function writtenName(tree, idx)
	if tree:kind(idx) ~= NODE_KIND.prefix then return nil end
	return tree:callee(idx)
end

--- Where each name could be a constant condition, and when it was written. A `local ok = x ~= nil`
--- holds the condition its declaration gave until a later write puts something else there; a
--- `const` keeps it for good. The declaration is only a candidate where its own scope covers the
--- read, which is what makes a shadowed name answer with its own declaration.
---@param tree lye.Tree
---@return table<string, lye.doc.PlatformConstant[]> constants
---@return table<string, integer[]> assignments
local function constantNames(tree)
	---@type table<string, lye.doc.PlatformConstant[]>
	local constants = {}
	---@type table<string, integer[]>
	local assignments = {}
	for id = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(id)
		local valueIdx = declaration:valueIndex()
		local name = declaration:name()
		if valueIdx and name then
			local scope = scopeAtOffset(tree, declaration:start())
			local list = constants[name]
			if not list then
				list = {}
				constants[name] = list
			end
			list[#list + 1] = {
				at = declaration:start(),
				scopeStart = scope and scope:start() or 1,
				scopeStop = scope and scope:stop() or math.huge,
				valueIdx = valueIdx,
				isConst = declaration:isConst(),
			}
		end
	end
	for node = 1, tree:nodeCount() do
		if tree:kind(node) == NODE_KIND.assignment then
			local count = tree:targetCount(node)
			if count > 0 then
				for index = 1, count do
					local name = writtenName(tree, tree:targetAt(node, index))
					if name then
						local list = assignments[name]
						if not list then
							list = {}
							assignments[name] = list
						end
						list[#list + 1] = tree:start(node)
					end
				end
			else
				local target = tree:target(node)
				local name = target and writtenName(tree, target) or nil
				if name then
					local list = assignments[name]
					if not list then
						list = {}
						assignments[name] = list
					end
					list[#list + 1] = tree:start(node)
				end
			end
		end
	end
	return constants, assignments
end

--- The initializer a name holds at an offset, when the name is still the constant its declaration
--- made.
---@param tree lye.Tree
---@param constants table<string, lye.doc.PlatformConstant[]>
---@param assignments table<string, integer[]>
---@param name string
---@param offset integer
---@return integer? valueIdx
local function constantAt(tree, constants, assignments, name, offset)
	local list = constants[name]
	if not list then return nil end
	local found
	for _, entry in ipairs(list) do
		if entry.at <= offset and entry.scopeStart <= offset and entry.scopeStop >= offset then
			if not found or entry.at > found.at then found = entry end
		end
	end
	if not found then return nil end
	if not found.isConst then
		for _, at in ipairs(assignments[name] or {}) do
			if at > found.at and at <= offset then return nil end
		end
	end
	return found.valueIdx
end

--- The truth of a condition, when the platform decides it. A comparison against a platform
--- selector and a string literal is read directly; `not`, `and` and `or` keep their meaning in
--- Lua, and a name with a constant initializer is followed to the expression it was given. A
--- form this cannot decide answers nil, which leaves the branch active: a comparison the
--- analysis cannot settle is not evidence that it is false.
---@param tree lye.Tree
---@param idx integer?
---@param target lye.Target
---@param constants table<string, lye.doc.PlatformConstant[]>
---@param assignments table<string, integer[]>
---@param seen table<integer, boolean>?
---@return boolean? truth
---@return boolean isPlatform whether a platform comparison took part in the answer
local function truthAt(tree, idx, target, constants, assignments, seen)
	if not idx then return nil, false end
	seen = seen or {}
	if seen[idx] then return nil, false end
	seen[idx] = true
	local kind = tree:kind(idx)
	if kind == NODE_KIND.literal then
		local text = tree:text(idx)
		if text == "true" then return true, false end
		if text == "false" then return false, false end
		return nil, false
	end
	if kind == NODE_KIND.unary then
		local op = tree:op(idx)
		if op == "not" or op == "!" then
			local held, isPlatform = truthAt(tree, tree:operand(idx), target, constants, assignments, seen)
			if held ~= nil then return not held, isPlatform end
		end
		return nil, false
	end
	if kind == NODE_KIND.binary then
		local op = tree:op(idx)
		local left, right = tree:left(idx), tree:right(idx)
		if not left or not right then return nil, false end
		if op == "and" or op == "&&" then
			local leftTruth, leftPlatform = truthAt(tree, left, target, constants, assignments, seen)
			local rightTruth, rightPlatform = truthAt(tree, right, target, constants, assignments, seen)
			local isPlatform = leftPlatform or rightPlatform
			if leftTruth == false then return false, leftPlatform end
			if rightTruth == false then return false, rightPlatform end
			if leftTruth == true and rightTruth == true then return true, isPlatform end
			return nil, isPlatform
		end
		if op == "or" or op == "||" then
			local leftTruth, leftPlatform = truthAt(tree, left, target, constants, assignments, seen)
			local rightTruth, rightPlatform = truthAt(tree, right, target, constants, assignments, seen)
			local isPlatform = leftPlatform or rightPlatform
			if leftTruth == true then return true, leftPlatform end
			if rightTruth == true then return true, rightPlatform end
			if leftTruth == false and rightTruth == false then return false, isPlatform end
			return nil, isPlatform
		end
		if op == "==" or op == "~=" or op == "!=" then
			local isEqual = op == "=="
			local leftValue, leftIsSelector = selectorValue(tree, left, target)
			local rightValue, rightIsSelector = selectorValue(tree, right, target)
			local platformValue, literal
			if leftIsSelector then
				literal = stringValue(tree, right)
				if literal ~= nil then platformValue = leftValue end
			elseif rightIsSelector then
				literal = stringValue(tree, left)
				if literal ~= nil then platformValue = rightValue end
			end
			if platformValue == nil or literal == nil then return nil, true end
			return (platformValue == literal) == isEqual, true
		end
		return nil, false
	end
	if kind == NODE_KIND.prefix then
		local group = tree:group(idx)
		if group then return truthAt(tree, group, target, constants, assignments, seen) end
		local name = tree:callee(idx)
		if not name then return nil, false end
		local valueIdx = constantAt(tree, constants, assignments, name, tree:start(idx))
		if not valueIdx then return nil, false end
		return truthAt(tree, valueIdx, target, constants, assignments, seen)
	end
	return nil, false
end

---@class lye.platform.Assumption
---@field condition integer the condition expression node
---@field truth boolean the truth the path requires of it

---@class lye.platform.GuardExpr
---@field kind "all"|"none"|"assume"|"and"|"or"
---@field left lye.platform.GuardExpr?
---@field right lye.platform.GuardExpr?
---@field assumption lye.platform.Assumption?

---@class lye.platform.GuardRule
---@field argument integer 1-based argument index of the guard-registering call
---@field truth boolean condition value for which the registrar invokes the callback

---@class lye.platform.Guard
---@field tree lye.Tree
---@field constants table<string, lye.doc.PlatformConstant[]>
---@field assignments table<string, integer[]>
---@field expr lye.platform.GuardExpr the condition for reaching the offset

---@class lye.platform.GuardWalk
---@field tree lye.Tree
---@field offset integer
---@field constants table<string, lye.doc.PlatformConstant[]>
---@field assignments table<string, integer[]>
---@field expr lye.platform.GuardExpr
---@field resolve (fun(tree: lye.Tree, call: integer): lye.platform.GuardRule?)?

--- A reachability condition is kept as a shared expression tree instead of its disjunctive
--- normal form. Independent branches multiply in normal form, so a file with many ordinary
--- `if` statements before a require could build an exponentially large path list.
---@type lye.platform.GuardExpr
local GUARD_ALL = { kind = "all" }
---@type lye.platform.GuardExpr
local GUARD_NONE = { kind = "none" }

---@param condition integer
---@param truth boolean
---@return lye.platform.GuardExpr
local function guardAssume(condition, truth)
	return { kind = "assume", assumption = { condition = condition, truth = truth } }
end

---@param assumption lye.platform.Assumption
---@return lye.platform.GuardExpr
local function guardAssumeRule(assumption)
	return { kind = "assume", assumption = assumption }
end

---@param left lye.platform.GuardExpr
---@param right lye.platform.GuardExpr
---@return lye.platform.GuardExpr
local function guardAnd(left, right)
	if left == GUARD_NONE or right == GUARD_NONE then return GUARD_NONE end
	if left == GUARD_ALL then return right end
	if right == GUARD_ALL then return left end
	return { kind = "and", left = left, right = right }
end

---@param left lye.platform.GuardExpr
---@param right lye.platform.GuardExpr
---@return lye.platform.GuardExpr
local function guardOr(left, right)
	if left == GUARD_ALL or right == GUARD_ALL then return GUARD_ALL end
	if left == GUARD_NONE then return right end
	if right == GUARD_NONE then return left end
	return { kind = "or", left = left, right = right }
end

---@param paths lye.platform.GuardExpr
---@param extra lye.platform.Assumption[]
---@return lye.platform.GuardExpr
local function extendGuardPaths(paths, extra)
	local out = paths
	for at = 1, #extra do out = guardAnd(out, guardAssumeRule(extra[at])) end
	return out
end

---@param tree lye.Tree
---@param node integer
---@return integer count
---@return fun(index: integer): integer get
local function statementBlock(tree, node)
	if node == 0 then
		---@type integer[]
		local list = {}
		for index = 1, tree:statementCount() do
			local id = tree:statementAt(index)
			if tree:depth(id) == 0 then list[#list + 1] = id end
		end
		return #list, function(index) return assert(list[index]) end
	end
	return tree:bodyCount(node), function(index) return tree:bodyAt(node, index) end
end

---@param tree lye.Tree
---@param node integer
---@param branch string
---@param which integer?
---@return integer count
---@return fun(index: integer): integer get
local function ifBranchBlock(tree, node, branch, which)
	if branch == "then" then
		return tree:thenBodyCount(node), function(index) return tree:thenBodyAt(node, index) end
	end
	if branch == "elseif" then
		local at = which or 1
		return tree:elseIfBodyCount(node, at),
			function(index) return tree:elseIfBodyAt(node, at, index) end
	end
	return tree:elseBodyCount(node), function(index) return tree:elseBodyAt(node, index) end
end

---@param tree lye.Tree
---@param count integer
---@param get fun(index: integer): integer
---@param offset integer
---@return integer? index
local function statementAtOffset(tree, count, get, offset)
	for index = 1, count do
		local node = get(index)
		if tree:start(node) <= offset and offset <= tree:stop(node) then return index end
	end
end

local statementExits

---@param tree lye.Tree
---@param count integer
---@param get fun(index: integer): integer
---@return boolean exits
local function branchListExits(tree, count, get)
	for index = 1, count do
		if statementExits(tree, get(index)) then return true end
	end
	return false
end

--- Whether a statement always leaves its block (or raises) before the next statement.
---@param tree lye.Tree
---@param node integer
---@return boolean exits
function statementExits(tree, node)
	local kind = tree:kind(node)
	if kind == NODE_KIND.returnStmt or kind == NODE_KIND.breakStmt then return true end
	if kind == NODE_KIND.call then
		local callee = tree:calleeId(node)
		if callee == ast.STR.error then return true end
		if callee == ast.STR.assert and tree:argCount(node) >= 1 then
			local first = tree:argAt(node, 1)
			if tree:kind(first) == NODE_KIND.literal then
				local text = tree:text(first)
				if text == "false" or text == "nil" then return true end
			end
		end
	end
	if kind == NODE_KIND.doBlock then
		local count, get = statementBlock(tree, node)
		return branchListExits(tree, count, get)
	end
	if kind == NODE_KIND["if"] then
		local count, get = ifBranchBlock(tree, node, "then")
		if not branchListExits(tree, count, get) then return false end
		for at = 1, tree:elseIfCount(node) do
			local n, branch = ifBranchBlock(tree, node, "elseif", at)
			if not branchListExits(tree, n, branch) then return false end
		end
		if tree:elseStart(node) == nil then return false end
		local n, branch = ifBranchBlock(tree, node, "else")
		return branchListExits(tree, n, branch)
	end
	return false
end

---@param tree lye.Tree
---@param statement integer
---@param paths lye.platform.GuardExpr
---@return lye.platform.GuardExpr
local function pathsAfterIf(tree, statement, paths)
	local conditions = {}
	local exits = {}
	local first = tree:condition(statement)
	if first then
		conditions[#conditions + 1] = first
		local count, get = ifBranchBlock(tree, statement, "then")
		exits[#exits + 1] = branchListExits(tree, count, get)
	end
	for at = 1, tree:elseIfCount(statement) do
		local condition = tree:elseIfCondition(statement, at)
		if condition then
			conditions[#conditions + 1] = condition
			local count, get = ifBranchBlock(tree, statement, "elseif", at)
			exits[#exits + 1] = branchListExits(tree, count, get)
		end
	end
	local restExits = false
	if tree:elseStart(statement) ~= nil then
		local count, get = ifBranchBlock(tree, statement, "else")
		restExits = branchListExits(tree, count, get)
	end
	-- Reaching the statement after the if: a falling-through arm reaches it with its conditions;
	-- an arm that leaves the block contributes nothing. Build the expression backwards so every
	-- branch shares the suffix instead of copying it.
	local reach = restExits and GUARD_NONE or GUARD_ALL
	for index = #conditions, 1, -1 do
		local condition = assert(conditions[index])
		if exits[index] then
			if reach ~= GUARD_NONE then
				reach = guardAnd(guardAssume(condition, false), reach)
			end
		else
			reach = guardOr(guardAssume(condition, true), reach)
		end
	end
	if reach == GUARD_ALL then return paths end
	return guardAnd(paths, reach)
end

local guardWalkBlock, guardDescend

---@param ctx lye.platform.GuardWalk
---@param count integer
---@param get fun(index: integer): integer
function guardWalkBlock(ctx, count, get)
	local tree = ctx.tree
	for index = 1, count do
		local statement = get(index)
		local start, stop = tree:start(statement), tree:stop(statement)
		if start <= ctx.offset and ctx.offset <= stop then
			guardDescend(ctx, statement)
			return
		end
		if stop < ctx.offset then
			local kind = tree:kind(statement)
			if kind == NODE_KIND["if"] then
				ctx.expr = pathsAfterIf(tree, statement, ctx.expr)
			elseif statementExits(tree, statement) then
				ctx.expr = GUARD_NONE
			end
		else
			return
		end
	end
end

--- The condition a registrar guards its callback with. A function declaration carrying
--- `---@guard parameter truth` returns a callable whose function-literal arguments run only when
--- the named parameter has that truth value. The resolver reads the guard from that declaration.
---@param ctx lye.platform.GuardWalk
---@param fn integer
---@return lye.platform.Assumption?
local function callbackGuard(ctx, fn)
	local tree = ctx.tree
	if ctx.resolve == nil then return nil end
	local node = tree:parent(fn)
	while node ~= nil and node ~= 0 do
		if tree:kind(node) == NODE_KIND.call then
			local isArgument = false
			for index = 1, tree:argCount(node) do
				if tree:argAt(node, index) == fn then isArgument = true break end
			end
			local callee = tree:target(node)
			if isArgument and callee ~= nil and tree:kind(callee) == NODE_KIND.call then
				local rule = ctx.resolve(tree, callee)
				if rule ~= nil and tree:argCount(callee) >= rule.argument then
					return { condition = tree:argAt(callee, rule.argument), truth = rule.truth }
				end
			end
		end
		node = tree:parent(node)
	end
end

---@param ctx lye.platform.GuardWalk
---@param statement integer
function guardDescend(ctx, statement)
	local tree = ctx.tree
	local kind = tree:kind(statement)
	if kind == NODE_KIND["if"] then
		local count, get = ifBranchBlock(tree, statement, "then")
		if statementAtOffset(tree, count, get, ctx.offset) then
			ctx.expr = extendGuardPaths(ctx.expr,
				{ { condition = assert(tree:condition(statement)), truth = true } })
			guardWalkBlock(ctx, count, get)
			return
		end
		local conditions = {}
		local first = tree:condition(statement)
		if first then conditions[#conditions + 1] = first end
		for at = 1, tree:elseIfCount(statement) do
			local condition = tree:elseIfCondition(statement, at)
			local n, branch = ifBranchBlock(tree, statement, "elseif", at)
			if condition and statementAtOffset(tree, n, branch, ctx.offset) then
				local extra = {}
				for index = 1, #conditions do
					extra[#extra + 1] = { condition = assert(conditions[index]), truth = false }
				end
				extra[#extra + 1] = { condition = condition, truth = true }
				ctx.expr = extendGuardPaths(ctx.expr, extra)
				guardWalkBlock(ctx, n, branch)
				return
			end
			if condition then conditions[#conditions + 1] = condition end
		end
		if tree:elseStart(statement) ~= nil then
			local n, branch = ifBranchBlock(tree, statement, "else")
			if statementAtOffset(tree, n, branch, ctx.offset) then
				local extra = {}
				for index = 1, #conditions do
					extra[#extra + 1] = { condition = assert(conditions[index]), truth = false }
				end
				ctx.expr = extendGuardPaths(ctx.expr, extra)
				guardWalkBlock(ctx, n, branch)
				return
			end
		end
		return
	end
	if kind == NODE_KIND["function"] or kind == NODE_KIND.doBlock or kind == NODE_KIND["while"]
		or kind == NODE_KIND["repeat"] or kind == NODE_KIND.forLoop then
		local count, get = statementBlock(tree, statement)
		if count > 0 then guardWalkBlock(ctx, count, get) end
		return
	end
	-- A function literal nested in an initializer holds statements of its own: descend into the
	-- innermost function whose span covers the offset so its own guards are read too.
	local found, span = 0, math.huge
	for index = 1, tree:kindCount(NODE_KIND["function"]) do
		local fn = tree:kindAt(NODE_KIND["function"], index)
		if tree:start(fn) >= tree:start(statement) and tree:stop(fn) <= tree:stop(statement)
			and tree:start(fn) <= ctx.offset and ctx.offset <= tree:stop(fn) then
			local width = tree:stop(fn) - tree:start(fn)
			if width < span then found, span = fn, width end
		end
	end
	if found ~= 0 then
		local assumption = callbackGuard(ctx, found)
		if assumption ~= nil then ctx.expr = extendGuardPaths(ctx.expr, { assumption }) end
		local count, get = statementBlock(tree, found)
		if count > 0 then guardWalkBlock(ctx, count, get) end
	end
end

--- The platform assumptions for reaching an offset, as a shared expression of conjunctions and
--- disjunctions over condition truth values. Branch scopes give the condition of the arm, and
--- an arm that returns or raises leaves its negated condition on the statements after the `if`.
--- A condition the platform cannot decide is simply satisfied by every candidate target.
---@param tree lye.Tree
---@param offset integer
---@param resolve (fun(tree: lye.Tree, call: integer): lye.platform.GuardRule?)?
---@return lye.platform.Guard?
function platform.guardAt(tree, offset, resolve)
	if not platform.hasSelectorSource(tree.source) then return nil end
	local constants, assignments = constantNames(tree)
	---@type lye.platform.GuardWalk
	local ctx = {
		tree = tree, offset = offset, constants = constants, assignments = assignments,
		expr = GUARD_ALL, resolve = resolve,
	}
	local count, get = statementBlock(tree, 0)
	guardWalkBlock(ctx, count, get)
	return {
		tree = tree, constants = constants, assignments = assignments, expr = ctx.expr,
	}
end

--- Whether a candidate platform target can reach a guarded offset.
---@param guard lye.platform.Guard?
---@param target lye.Target
---@return boolean allowed
function platform.guardAllows(guard, target)
	if guard == nil then return true end
	local written = platform.target(target)
	---@type table<lye.platform.GuardExpr, boolean>
	local memo = {}
	---@param expr lye.platform.GuardExpr
	---@return boolean
	local function evaluate(expr)
		if expr == GUARD_ALL then return true end
		if expr == GUARD_NONE then return false end
		local cached = memo[expr]
		if cached ~= nil then return cached end
		local result
		if expr.kind == "assume" then
			local held = assert(expr.assumption)
			local truth = truthAt(guard.tree, held.condition, written, guard.constants, guard.assignments)
			result = truth == nil or truth == held.truth
		elseif expr.kind == "and" then
			result = evaluate(assert(expr.left)) and evaluate(assert(expr.right))
		else
			result = evaluate(assert(expr.left)) or evaluate(assert(expr.right))
		end
		memo[expr] = result
		return result
	end
	return evaluate(guard.expr)
end

--- Whether an offset is inside one of the inactive regions.
---@param ranges lye.platform.Inactive[]
---@param offset integer
---@return boolean
function platform.covers(ranges, offset)
	for _, range in ipairs(ranges) do
		if offset >= range.from and offset <= range.stop then return true end
	end
	return false
end

--- The inactive branches of a parser tree, wrapped into the scope objects the analyzer's
--- platform pass reads. The pass was written over analyzer scopes (`children`, `branch`,
--- `conditionIdx`); a parser tree carries the same scopes in its own arena, so they are wrapped
--- once here rather than making every consumer grow a second platform implementation.
---@param tree lye.Tree
---@param target lye.Target?
---@return lye.platform.Inactive[] ranges
---@return table<integer, integer> folded
function platform.inactiveForTree(tree, target)
	if not platform.hasSelectorSource(tree.source) then return {}, {} end
	local count = tree:scopeCount()
	---@type lye.doc.PlatformScope[]
	local rows = {}
	for index = 1, count do
		local scope = tree:scopeAt(index)
		rows[index] = {
			id = index, start = scope:start(), stop = scope:stop(), depth = scope:depth(),
			branch = scope:branch(), conditionIdx = scope:conditionIndex(), children = {},
		}
	end
	table.sort(rows, function(left, right)
		if left.start ~= right.start then return left.start < right.start end
		return left.depth < right.depth
	end)
	-- The parser records only the scopes that can decide something (a branch, a loop, a
	-- function); the analyzer pass is handed a root scope that owns them.
	---@type lye.doc.PlatformScope
	local root = { id = 0, start = 1, stop = math.huge, depth = 0, branch = nil, conditionIdx = 0, children = {} }
	local stack = { [0] = root }
	for _, row in ipairs(rows) do
		local depth = row.depth
		for at = depth, 1, -1 do stack[at] = nil end
		local parent = stack[depth - 1] or root
		parent.children[#parent.children + 1] = row
		stack[depth] = row
	end
	return platform.inactive(tree, root, platform.target(target))
end

-- The derivation walk is module level: a closure per tree captures it, and a recorded JIT trace
-- keeps the old tree alive. The state is set for one call.
---@type lye.Tree
local deriveTree
---@type table<string, boolean>
local deriveDerived
---@type lye.Target
local deriveTarget
---@type table<string, lye.doc.PlatformConstant[]>
local deriveConstants
---@param idx integer?
---@param seen table<integer, boolean>?
---@return boolean
local function derives(idx, seen)
	if not idx or idx == 0 then return false end
	seen = seen or {}
	if seen[idx] then return false end
	seen[idx] = true
	local _, isSelector = selectorValue(deriveTree, idx, deriveTarget)
	if isSelector then return true end
	local kind = deriveTree:kind(idx)
	if kind == NODE_KIND.prefix then
		local name = deriveTree:callee(idx)
		return name ~= nil and deriveDerived[name] == true
	elseif kind == NODE_KIND.unary then
		return derives(deriveTree:operand(idx), seen)
	elseif kind == NODE_KIND.binary then
		return derives(deriveTree:left(idx), seen) or derives(deriveTree:right(idx), seen)
	end
	return false
end

--- Run the derivation fixed point on the state `platform.derivedNames` installed.
local function deriveRun()
	local derived, constants = deriveDerived, deriveConstants
	local changed = true
	while changed do
		changed = false
		for name, entries in pairs(constants) do
			if derived[name] == nil then
				for index = 1, #entries do
					if derives(entries[index].valueIdx) then
						derived[name] = true
						changed = true
						break
					end
				end
			end
		end
	end
end

--- The names whose constant initializer derives from a platform selector, directly
--- (`local p = jit.os`) or through another such name (`local q = p`). The selector vocabulary is
--- exactly `jit.os`, `jit.arch`, `ffi.os` and `ffi.arch`: those are the terms a comparison can be
--- decided from (the field words are `os` and `arch`; the base words are `jit` and `ffi`). A fold
--- can only appear for a comparison that reads one of these names or a selector term.
---@param tree lye.Tree
---@param target lye.Target?
---@return table<string, boolean> names
function platform.derivedNames(tree, target)
	if not platform.hasSelectorSource(tree.source) then return {} end
	local targetValues = platform.target(target)
	local constants = constantNames(tree)
	local derived = {}
	deriveTree, deriveDerived, deriveTarget = tree, derived, targetValues
	deriveConstants = constants
	local ok, err = pcall(deriveRun)
	deriveTree = nil --[[@as lye.Tree]]
	deriveDerived = nil --[[@as table<string, boolean>]]
	deriveTarget = nil --[[@as lye.Target]]
	deriveConstants = nil --[[@as table<string, lye.doc.PlatformConstant[]> ]]
	if not ok then error(err, 0) end
	return derived
end

--- The branches a platform comparison proves cannot run, and the truth each clause was given.
--- An `if`/`elseif`/`else` group is decided in order: a clause after one that is statically
--- true cannot run, and a clause after conditions that are statically false is reached exactly
--- when its own condition holds. A `while` body whose condition is statically false never runs.
--- A clause whose truth cannot be decided stays active.
---
--- The truth is recorded on the scope as `platformTruth`, which the flow solver reads: an
--- inactive clause contributes no write to a later read, and a statically true clause means
--- there is no path that skips the whole `if`.
---
--- The same comparison decides expressions: the arm of a `?:` or of a short-circuit operator that
--- cannot run is a range of its own, and each decided expression node is folded to the arm it
--- runs. A node is in the second result only when its arms answer differently.
---@param tree lye.Tree
---@param root lye.doc.PlatformScope
---@param target lye.Target
---@return lye.platform.Inactive[] ranges
---@return table<integer, integer> folded the arm that runs, by expression node index
-- The branch walk lives at module level: per-call closures capture the tree, and a recorded trace
-- keeps the old tree alive for the process. The state is set for one `inactive` call.
---@type lye.Tree
local inactiveTree
---@type lye.platform.Inactive[]
local inactiveOut
---@type table<string, lye.doc.PlatformConstant[]>
local inactiveConstants
---@type table<string, integer[]>
local inactiveAssignments
---@type lye.Target
local inactiveTarget
---@type table<integer, boolean>
local inactiveWhile
---@type lye.doc.PlatformScope
local inactiveRoot
---@type table<integer, integer>
local inactiveFolded

---@param clause lye.doc.PlatformScope
---@param truth boolean?
local function inactiveRecord(clause, truth)
	clause.platformTruth = truth
	if truth == false then
		inactiveOut[#inactiveOut + 1] = { from = clause.start, stop = clause.stop, scope = clause }
	end
end

---@param group lye.doc.PlatformScope[]
local function inactiveClassify(group)
	local isReachable = true
	local isTaken = false
	for _, clause in ipairs(group) do
		local truth
		if clause.branch == "else" then
			if isTaken then
				truth = false
			elseif isReachable then
				truth = true
			end
		else
			local evaluated, isPlatform = truthAt(inactiveTree, clause.conditionIdx,
				inactiveTarget, inactiveConstants, inactiveAssignments)
			if not isPlatform then evaluated = nil end
			if evaluated == false then
				truth = false
			elseif isTaken then
				truth = false
			elseif isReachable then
				truth = evaluated
			end
			if evaluated == true then isTaken = true end
			if evaluated ~= false then isReachable = false end
		end
		inactiveRecord(clause, truth)
	end
end

---@param scope lye.doc.PlatformScope
local function inactiveWalk(scope)
	local children = scope.children
	local index = 1
	while index <= #children do
		local child = children[index]
		if child.branch then
			-- The clauses of one `if` are siblings in order: then, elseif…, else.
			local group = {}
			local nextIndex = index
			while nextIndex <= #children do
				local candidate = children[nextIndex]
				local branch = candidate.branch
				if not branch or (branch == "then" and #group > 0) then break end
				if branch ~= "then" and branch ~= "elseif" and branch ~= "else" then break end
				group[#group + 1] = candidate
				nextIndex += 1
				if branch == "else" then break end
			end
			inactiveClassify(group)
			for _, clause in ipairs(group) do inactiveWalk(clause) end
			index = nextIndex
		else
			if child.conditionIdx and not child.isLoop and inactiveWhile[child.conditionIdx] then
				local truth, isPlatform = truthAt(inactiveTree, child.conditionIdx,
					inactiveTarget, inactiveConstants, inactiveAssignments)
				if isPlatform and truth == false then inactiveRecord(child, false) end
			end
			inactiveWalk(child)
			index += 1
		end
	end
end

---@param node integer
---@param active integer?
---@param inactive integer?
local function inactiveDecide(node, active, inactive)
	if active then
		inactiveFolded[node] = active
	end
	if inactive then
		inactiveOut[#inactiveOut + 1] = {
			from = inactiveTree:start(inactive), stop = inactiveTree:stop(inactive), scope = inactiveRoot,
		}
	end
end

---@param idx integer?
---@return boolean? truth
---@return boolean isPlatform
local function inactiveExpressionTruth(idx)
	return truthAt(inactiveTree, idx, inactiveTarget, inactiveConstants, inactiveAssignments)
end

--- Run the branch walk and the expression folds on the state `platform.inactive` installed.
local function inactiveRun()
	inactiveWalk(inactiveRoot)

	-- A platform comparison decides an expression too, the way a Rust `cfg` decides more than a
	-- statement: the arm of a `?:` or of a short-circuit operator that the target cannot reach is
	-- not part of the program. The arm is recorded as dead, so its findings are not reported and
	-- its `require`s are not resolved, and the node is inactiveFolded to the arm that runs, so the
	-- expression's type is that arm's rather than a union with a value nothing can produce.

	for node = 1, inactiveTree:nodeCount() do
		local kind = inactiveTree:kind(node)
		if kind == NODE_KIND.ternary then
			local truth, isPlatform = inactiveExpressionTruth(inactiveTree:left(node))
			if isPlatform and truth ~= nil then
				if truth then
					inactiveDecide(node, inactiveTree:right(node), inactiveTree:alternative(node))
				else
					inactiveDecide(node, inactiveTree:alternative(node), inactiveTree:right(node))
				end
			end
		elseif kind == NODE_KIND.binary then
			local op = inactiveTree:op(node)
			local left, right = inactiveTree:left(node), inactiveTree:right(node)
			local isAnd = op == "and" or op == "&&"
			local isOr = op == "or" or op == "||"
			if left and right and (isAnd or isOr) then
				local truth, isPlatform = inactiveExpressionTruth(left)
				if isPlatform and truth ~= nil then
					-- `a and b` is `a` when `a` is falsy and `b` otherwise; `a or b` the other way.
					if isAnd == truth then inactiveDecide(node, right) else inactiveDecide(node, left, right) end
				elseif isOr and inactiveTree:kind(left) == NODE_KIND.binary then
					-- `cond and a or b` is how Lua writes a ternary. With the condition settled,
					-- the arm it does not pick is inactive and the expression is the arm it picks.
					local innerOp = inactiveTree:op(left)
					local condition, thenArm = inactiveTree:left(left), inactiveTree:right(left)
					if (innerOp == "and" or innerOp == "&&") and condition and thenArm then
						local decided, isCondition = inactiveExpressionTruth(condition)
						if isCondition and decided ~= nil then
							if decided then
								inactiveDecide(node, thenArm, right)
							else
								inactiveDecide(node, right, thenArm)
							end
						end
					end
				end
			end
		end
	end
	-- A fold inside a longer and/or chain is only usable when the chain root is inactiveFolded too.
	-- Otherwise the enclosing chain would carry a boolean arm (`false`/`true`) this target can
	-- never produce. The whole `cond and a or b` idiom folds at its root and keeps its arm.
	for nodeIndex in pairs(inactiveFolded) do
		local node = assert(nodeIndex)
		local parent = inactiveTree:parent(node)
		local drop = false
		while parent and parent ~= 0 and inactiveTree:kind(parent) == NODE_KIND.binary do
			local op = inactiveTree:op(parent)
			if (op == "and" or op == "&&" or op == "or" or op == "||") and inactiveFolded[parent] == nil then
				drop = true
				break
			end
			parent = inactiveTree:parent(parent)
		end
		if drop then inactiveFolded[node] = nil end
	end

	inactiveTree = nil --[[@as lye.Tree]]
	inactiveOut = nil --[[@as lye.platform.Inactive[] ]]
	inactiveConstants = nil --[[@as table<string, lye.doc.PlatformConstant[]> ]]
	inactiveAssignments = nil --[[@as table<string, integer[]> ]]
	inactiveTarget = nil --[[@as lye.Target]]
	inactiveWhile = nil --[[@as table<integer, boolean>]]
	inactiveRoot = nil --[[@as lye.doc.PlatformScope]]
	inactiveFolded = nil --[[@as table<integer, integer>]]
end


---@param tree lye.Tree
---@param root lye.doc.PlatformScope
---@param target lye.Target
---@return lye.platform.Inactive[] ranges
---@return table<integer, integer> folded
function platform.inactive(tree, root, target)
	---@type lye.platform.Inactive[]
	local out = {}
	local constants, assignments = constantNames(tree)
	-- A `repeat` condition is tested after its body, so it says nothing about the first pass:
	-- only `while` conditions are proof that the body never runs.
	---@type table<integer, boolean>
	local whileConditions = {}
	for node = 1, tree:nodeCount() do
		if tree:kind(node) == NODE_KIND["while"] then
			local conditionIdx = tree:condition(node)
			if conditionIdx then whileConditions[conditionIdx] = true end
		end
	end

	inactiveTree, inactiveOut = tree, out
	inactiveConstants, inactiveAssignments = constants, assignments
	inactiveTarget, inactiveWhile, inactiveRoot = target, whileConditions, root
	---@type table<integer, integer>
	local folded = {}
	inactiveFolded = folded
	local ok, err = pcall(inactiveRun)
	inactiveTree = nil --[[@as lye.Tree]]
	inactiveOut = nil --[[@as lye.platform.Inactive[] ]]
	inactiveConstants = nil --[[@as table<string, lye.doc.PlatformConstant[]> ]]
	inactiveAssignments = nil --[[@as table<string, integer[]> ]]
	inactiveTarget = nil --[[@as lye.Target]]
	inactiveWhile = nil --[[@as table<integer, boolean>]]
	inactiveRoot = nil --[[@as lye.doc.PlatformScope]]
	inactiveFolded = nil --[[@as table<integer, integer>]]
	if not ok then error(err, 0) end
	return out, folded
end

--- Fold the expression arms this target cannot run into the arm it does, before the skeleton
--- and the lowerer read the tree. The node keeps its own span and parent so editor features can
--- still map the source; only the expression shape is replaced. The inactive ranges are kept for
--- the file-diagnostic pass, which skips the `require`s inside them.
---@param tree lye.Tree
---@param target lye.Target?
---@return { ranges: lye.platform.Inactive[], folded: table<integer, integer>, digest: string, foldedLiterals: table<string, boolean> }
function platform.prepareTree(tree, target)
	local written = platform.target(target)
	local digest = platform.digest(written)
	local record = tree --[[@as { platformPlan: { ranges: lye.platform.Inactive[], folded: table<integer, integer>, digest: string, foldedLiterals: table<string, boolean> }? }]]
	local held = record.platformPlan
	if held ~= nil and held.digest == digest then return held end
	local ranges, folded = platform.inactiveForTree(tree, written)
	local columns, values = tree.columns, tree.values
	local STRIDE = ast.STRIDE
	local literals = {}
	local skip = {}
	local deadRoots
	---@param node integer
	local function markDead(node)
		if node ~= 0 then
			if deadRoots == nil then deadRoots = {} end
			deadRoots[node] = true
		end
	end
	-- Folds nest (`a ? b : c ? d : e`); apply the inner ones first so an outer fold copies an
	-- already-folded arm rather than the shape the inner decision replaces.
	---@type integer[]
	local order = {}
	for node in pairs(folded) do order[#order + 1] = node end
	table.sort(order)
	for orderIndex = 1, #order do
		local node = assert(order[orderIndex])
		local active = assert(folded[node])
		local kind = tree:kind(node)
		local dead
		if kind == NODE_KIND.ternary then
			dead = active == tree:right(node) and tree:alternative(node) or tree:right(node)
		else
			dead = active == tree:left(node) and tree:right(node) or tree:left(node)
		end
		markDead(assert(dead))
		if tree:kind(active) == NODE_KIND.string then
			local spelled = tree:value(active)
			if type(spelled) == "string" then literals[spelled] = true end
		end
	end
	-- A dead arm's operands and inner expressions are not in the structural child slice: an
	-- expression's children live in the kind's columns. Every descendant has its parent column,
	-- so mark the subtree from the parent chain before the folds copy any columns.
	if deadRoots ~= nil then
		local deadState = {}
		local path = {}
		for node = 1, tree:nodeCount() do
			local at, top = node, 0
			while at ~= 0 and deadState[at] == nil and not deadRoots[at] do
				top = top + 1
				path[top] = at
				at = tree:parent(at) or 0
			end
			local isDead = at ~= 0 and (deadRoots[at] == true or deadState[at] == true)
			if at ~= 0 and deadRoots[at] then deadState[at] = true end
			for index = top, 1, -1 do deadState[path[index]] = isDead end
			if isDead then skip[node] = true end
		end
	end
	for orderIndex = 1, #order do
		local node = assert(order[orderIndex])
		local active = assert(folded[node])
		local base, source = node * STRIDE, active * STRIDE
		for column = 0, STRIDE - 1 do
			if column ~= ast.COLUMN.parent and column ~= ast.COLUMN.start
				and column ~= ast.COLUMN.stop and column ~= ast.COLUMN.depth then
				columns[base + column] = columns[source + column]
			end
		end
		values[node] = values[active]
		-- A folded name keeps the declaration the written name resolved to. The binding column
		-- is not one of the copied shape columns, and without it a read of a loop/function
		-- parameter becomes an undefined global.
		tree.binding[node] = tree.binding[active]
		skip[active] = true
	end
	local plan = { ranges = ranges, folded = folded, digest = digest, foldedLiterals = literals }
	record.platformPlan = plan
	tree.platformSkipNodes = skip
	return plan
end

--- What one analysis reads platform comparisons against: the target, its digest for the reuse
--- key, and the inactive branches found once the names are in scope.
---@class lye.platform.State
---@field target lye.Target
---@field digest string
---@field ranges lye.platform.Inactive[]
---@field folded table<integer, integer> the arm each expression node runs, by node index
local State = {}
State.__index = State

---@param written lye.Target?
---@return lye.platform.State
function platform.state(written)
	local target = platform.target(written)
	return setmetatable({
		target = target, digest = platform.digest(target), ranges = {}, folded = {},
	}, State)
end

--- Find the branches this target cannot run. Called once, after the names are in scope and before
--- the typing rounds, so a `require` in an inactive branch is not resolved. The ranges are handed
--- to the same bookkeeping a contradiction uses, which is what keeps their findings out of the
--- report.
---@param tree lye.Tree
---@param root lye.doc.PlatformScope
---@param result { deadScopes: table<integer, { from: integer, stop: integer }[]>?, unreachable: { from: integer, stop: integer }[]? }
function State:find(tree, root, result)
	local ranges, folded = platform.inactive(tree, root, self.target)
	self.ranges, self.folded = ranges, folded
	for _, range in ipairs(self.ranges) do
		dead.mark(result, range.from, range.scope, range.stop)
	end
end

--- Whether an offset is inside an inactive branch.
---@param offset integer
---@return boolean
function State:covers(offset)
	return platform.covers(self.ranges, offset)
end

return platform
