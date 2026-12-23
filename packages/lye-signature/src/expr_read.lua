--[[
	Reading skeleton expression-pool roots: the kind, child, text and list of a root-local
	node, and the module a required expression names.
]]

local columns = require("lye-skeleton.columns")
local exprKinds = require("lye-skeleton.expr")

local EXPR = exprKinds.EXPR
local reads = {}

---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
function reads.kindAt(skeleton, root, node)
	return skeleton.pool.kind[root + node - 1]
end

---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param column "a"|"b"|"c"
---@return integer
function reads.childAt(skeleton, root, node, column)
	local columnPool = skeleton.pool[column] --[[@as ffi.array<ffi.uint32_t>]]
	local operand = columnPool[root + node - 1]
	if operand == 0 then return 0 end
	return operand - root + 1
end

---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return string?
function reads.textAt(skeleton, root, node)
	local id = skeleton.pool.text[root + node - 1]
	if id == 0 then return nil end
	return skeleton.strings[id]
end

---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param index integer
---@return integer
function reads.listAt(skeleton, root, node, index)
	local pool = skeleton.pool
	local start = pool.listStart[root + node - 1]
	return pool.listValues[start + index - 1] - root + 1
end

---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
function reads.listLength(skeleton, root, node)
	return skeleton.pool.listLen[root + node - 1]
end

--- How many of a table literal's entries were written with an integer key. They come first.
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
function reads.keyedCount(skeleton, root, node)
	return skeleton.pool.refIndex[root + node - 1]
end

--- The field name of a table literal's entry, or "" for a position. An integer key's name is its
--- decimal text, as a shape spells it.
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param index integer
---@return string
function reads.entryName(skeleton, root, node, index)
	local pool = skeleton.pool
	local id = pool.listNames[pool.namesStart[root + node - 1] + index - 1]
	return id ~= 0 and skeleton.strings[id] or ""
end

---@param ws lye.sig.Workspace
---@param file integer
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param base integer
---@return string?
function reads.requiredNameAt(ws, file, skeleton, root, base)
	if base == 0 then return nil end
	local kind = reads.kindAt(skeleton, root, base)
	if kind == EXPR.name then
		local text = reads.textAt(skeleton, root, base)
		local index = text and (ws.files[file] --[[@as lye.sig.File]]).localByName[text]
		if index and index <= columns.fileLocalCount(skeleton)
			and columns.fileLocalValueKind(skeleton, index) == "require" then
			return columns.fileLocalRequireName(skeleton, index)
		end
		return nil
	end
	if kind ~= EXPR.call then return nil end
	local callee = reads.childAt(skeleton, root, base, "a")
	if callee == 0 or reads.kindAt(skeleton, root, callee) ~= EXPR.name then return nil end
	if reads.textAt(skeleton, root, callee) ~= "require" then return nil end
	local first = reads.listAt(skeleton, root, base, 1)
	if first == 0 or reads.kindAt(skeleton, root, first) ~= EXPR.stringLiteral then return nil end
	return reads.textAt(skeleton, root, first)
end

return reads
