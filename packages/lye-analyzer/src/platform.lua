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
]]

local ast = require("lye-parser.ast")
local dead = require("lye-analyzer.dead")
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

--- A branch a platform comparison proved cannot run.
---@class lye.platform.Inactive
---@field from integer where the branch body starts
---@field stop integer where it stops
---@field scope lye.analyzer.Scope the scope of the branch body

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
---@return table<string, { at: integer, scopeStart: integer, scopeStop: integer, valueIdx: integer, isConst: boolean }[]> constants
---@return table<string, integer[]> assignments
local function constantNames(tree)
	local constants, assignments = {}, {}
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
---@param constants table<string, { at: integer, scopeStart: integer, scopeStop: integer, valueIdx: integer, isConst: boolean }[]>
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
---@param constants table<string, { at: integer, scopeStart: integer, scopeStop: integer, valueIdx: integer, isConst: boolean }[]>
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
---@param root lye.analyzer.Scope
---@param target lye.Target
---@return lye.platform.Inactive[] ranges
---@return table<integer, integer> folded the arm that runs, by expression node index
function platform.inactive(tree, root, target)
	local out = {}
	local constants, assignments = constantNames(tree)
	-- A `repeat` condition is tested after its body, so it says nothing about the first pass:
	-- only `while` conditions are proof that the body never runs.
	local whileConditions = {}
	for node = 1, tree:nodeCount() do
		if tree:kind(node) == NODE_KIND["while"] then
			local conditionIdx = tree:condition(node)
			if conditionIdx then whileConditions[conditionIdx] = true end
		end
	end

	---@param clause lye.analyzer.Scope
	---@param truth boolean?
	local function record(clause, truth)
		clause.platformTruth = truth
		if truth == false then
			out[#out + 1] = { from = clause.start, stop = clause.stop, scope = clause }
		end
	end

	---@param group lye.analyzer.Scope[]
	local function classify(group)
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
				local evaluated, isPlatform = truthAt(tree, clause.conditionIdx, target, constants, assignments)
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
			record(clause, truth)
		end
	end

	---@param scope lye.analyzer.Scope
	local function walk(scope)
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
				classify(group)
				for _, clause in ipairs(group) do walk(clause) end
				index = nextIndex
			else
				if child.conditionIdx and not child.isLoop and whileConditions[child.conditionIdx] then
					local truth, isPlatform = truthAt(tree, child.conditionIdx, target, constants, assignments)
					if isPlatform and truth == false then record(child, false) end
				end
				walk(child)
				index += 1
			end
		end
	end
	walk(root)

	-- A platform comparison decides an expression too, the way a Rust `cfg` decides more than a
	-- statement: the arm of a `?:` or of a short-circuit operator that the target cannot reach is
	-- not part of the program. The arm is recorded as dead, so its findings are not reported and
	-- its `require`s are not resolved, and the node is folded to the arm that runs, so the
	-- expression's type is that arm's rather than a union with a value nothing can produce.
	local folded = {} ---@type table<integer, integer>
	---@param node integer
	---@param active integer?
	---@param inactive integer?
	local function decide(node, active, inactive)
		if active then folded[node] = active end
		if inactive then
			-- The whole arm is dead for this target, not only the scope holding it: the file's own
			-- scope is enough bookkeeping, and the range is what the report filters on.
			out[#out + 1] = { from = tree:start(inactive), stop = tree:stop(inactive), scope = root }
		end
	end

	---@param idx integer?
	---@return boolean? truth
	---@return boolean isPlatform
	local function expressionTruth(idx)
		return truthAt(tree, idx, target, constants, assignments)
	end

	for node = 1, tree:nodeCount() do
		local kind = tree:kind(node)
		if kind == NODE_KIND.ternary then
			local truth, isPlatform = expressionTruth(tree:left(node))
			if isPlatform and truth ~= nil then
				if truth then
					decide(node, tree:right(node), tree:alternative(node))
				else
					decide(node, tree:alternative(node), tree:right(node))
				end
			end
		elseif kind == NODE_KIND.binary then
			local op = tree:op(node)
			local left, right = tree:left(node), tree:right(node)
			local isAnd = op == "and" or op == "&&"
			local isOr = op == "or" or op == "||"
			if left and right and (isAnd or isOr) then
				local truth, isPlatform = expressionTruth(left)
				if isPlatform and truth ~= nil then
					-- `a and b` is `a` when `a` is falsy and `b` otherwise; `a or b` the other way.
					if isAnd == truth then decide(node, right) else decide(node, left, right) end
				elseif isOr and tree:kind(left) == NODE_KIND.binary then
					-- `cond and a or b` is how Lua writes a ternary. With the condition settled,
					-- the arm it does not pick is inactive and the expression is the arm it picks.
					local innerOp = tree:op(left)
					local condition, thenArm = tree:left(left), tree:right(left)
					if (innerOp == "and" or innerOp == "&&") and condition and thenArm then
						local decided, isCondition = expressionTruth(condition)
						if isCondition and decided ~= nil then
							if decided then
								decide(node, thenArm, right)
							else
								decide(node, right, thenArm)
							end
						end
					end
				end
			end
		end
	end

	return out, folded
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
---@param root lye.analyzer.Scope
---@param result lye.analyzer.Result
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
