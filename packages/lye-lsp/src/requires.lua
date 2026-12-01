--[[
	Why a `require` that names no module is not always a fault.

	A plain `require` that finds nothing is reported where it is written, because the value it
	hands back is an unknown nothing can be done with. Two shapes are different: a module loaded
	for its side effect under `pcall`/`xpcall`, and a `require` lexically inside a function literal
	handed to one of them. The failure is caught there at runtime, so the call is not a fault and
	the value it would have been is an `unknown` the writer chose to accept.
]]

local ast = require("lye-parser.ast")
local NODE_KIND, STR = ast.KIND, ast.STR

local requires = {}

--- Whether a call's failure is caught by a `pcall`/`xpcall` around it: either the call itself is
--- forwarded to the protected function (`pcall(require, "name")`), or it is written inside a
--- function literal that is the protected call's first argument.
--- Whether a function literal is the protected call's first argument: the literal itself is
--- handed to `pcall`/`xpcall`, so everything written inside it runs under that call.
---@param tree lye.Tree
---@param fn integer
---@return boolean
local function isProtectedLiteral(tree, fn)
	local call = tree:parent(fn)
	if not call or tree:kind(call) ~= NODE_KIND.call then return false end
	local calleeId = tree:calleeId(call)
	if calleeId ~= STR.pcall and calleeId ~= STR.xpcall then return false end
	return tree:argCount(call) >= 1 and tree:argAt(call, 1) == fn
end

---@param tree lye.Tree
---@param callIdx integer
---@return boolean
function requires.isGuarded(tree, callIdx)
	-- `pcall(require("x"))` and `pcall(require, "x")`: the call itself is the guarded value.
	local node = callIdx
	while node do
		local parent = tree:parent(node)
		if not parent then break end
		if tree:kind(parent) == NODE_KIND.call then
			local calleeId = tree:calleeId(parent)
			if (calleeId == STR.pcall or calleeId == STR.xpcall)
				and tree:kind(node) == NODE_KIND.call and tree:calleeId(node) == STR.require
				and tree:argCount(parent) >= 1 and tree:argAt(parent, 1) == node then
				return true
			end
		end
		node = parent
	end
	-- A body's statements are not parented to the function literal that holds them, so the
	-- literals covering the call are found by span instead. Every enclosing literal is asked: a
	-- `require` inside a closure written inside the protected literal is lexically inside it too.
	local offset = tree:start(callIdx)
	for index = 1, tree:kindCount(NODE_KIND["function"]) do
		local fn = tree:kindAt(NODE_KIND["function"], index)
		if tree:start(fn) <= offset and offset <= tree:stop(fn) and isProtectedLiteral(tree, fn) then
			return true
		end
	end
	return false
end

return requires
