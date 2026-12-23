--[[
	The shape a table literal hands to a `const` generic.

	The evaluator holds a literal as the table it makes: widened values, a list for its positions.
	A `const` generic takes what was written instead, so the literal's nodes are read again for the
	parameters that name one.
]]

local types = require("lye-types")
local exprRead = require("lye-signature.expr_read")
local exprKinds = require("lye-skeleton.expr")

local KIND = types.KIND
local EXPR = exprKinds.EXPR
local kindAt, listAt, listLength = exprRead.kindAt, exprRead.listAt, exprRead.listLength

---@class lye.sig.ConstArgument
local constArgument = {}

---@param store lye.types.Store
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param value integer[] the evaluated type of each node
---@param isTuple boolean whether a plain list keeps its positions
---@return integer
local function writtenShape(store, skeleton, root, node, value, isTuple)
	if kindAt(skeleton, root, node) ~= EXPR.table then return value[node] or store:anyType() end
	local length, keyed = listLength(skeleton, root, node), exprRead.keyedCount(skeleton, root, node)
	local fields, position, isList = {}, 0, keyed == 0 and length > 0
	for index = 1, length do
		if exprRead.entryName(skeleton, root, node, index) ~= "" then isList = false; break end
	end
	if isList and not isTuple then return value[node] or store:anyType() end
	for index = 1, length do
		local name = exprRead.entryName(skeleton, root, node, index)
		if name == "" then
			position = position + 1
			name = tostring(position)
		end
		local child = listAt(skeleton, root, node, index)
		fields[name] = child ~= 0 and writtenShape(store, skeleton, root, child, value, false) or store:anyType()
	end
	return store:object(fields, nil, 0)
end

--- One argument's type, with what was written kept wherever the parameter names a `const` generic:
--- at the top (`value: T`) or inside a shape (`spec: { inputs: T }`).
---@param store lye.types.Store
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@param value integer[]
---@param pattern integer
---@param consts table<string, boolean>
---@param isTuple boolean
---@return integer
local function argument(store, skeleton, root, node, value, pattern, consts, isTuple)
	local held = value[node] or store:anyType()
	if kindAt(skeleton, root, node) ~= EXPR.table then return held end
	local kind = store:kindOf(pattern)
	if kind == KIND.generic then
		if not consts[store:textOf(pattern) or ""] then return held end
		return writtenShape(store, skeleton, root, node, value, isTuple)
	end
	if kind == KIND.union then
		for index = 1, store:vecCount(1, pattern) do
			local kept = argument(store, skeleton, root, node, value, store:vecAt(1, pattern, index), consts, isTuple)
			if kept ~= held then return kept end
		end
		return held
	end
	if kind ~= KIND.object or store:kindOf(held) ~= KIND.object then return held end
	for index = 1, listLength(skeleton, root, node) do
		local name = exprRead.entryName(skeleton, root, node, index)
		local wanted = name ~= "" and store:fieldOf(pattern, name) or nil
		local child = listAt(skeleton, root, node, index)
		if wanted ~= nil and child ~= 0 then
			local before = value[child] or store:anyType()
			local kept = argument(store, skeleton, root, child, value, wanted, consts, false)
			if kept ~= before then held = store:withField(held, store:nameId(name), kept) end
		end
	end
	return held
end

--- Replace the arguments a `const` generic takes with what the call wrote.
---@param store lye.types.Store
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer the call
---@param value integer[] the evaluated type of each node
---@param signature integer
---@param argTypes integer[] replaced in place
---@param receiverCount integer the arguments before the written ones
---@return nil
function constArgument.keep(store, skeleton, root, node, value, signature, argTypes, receiverCount)
	if store:kindOf(signature) ~= KIND.fn then return end
	local consts = store:constsOf(signature)
	if consts == nil then return end
	for index = 1, listLength(skeleton, root, node) do
		local position = index + receiverCount
		if position > store:vecCount(1, signature) then return end
		local child = listAt(skeleton, root, node, index)
		if child ~= 0 then
			argTypes[position] = argument(store, skeleton, root, child, value,
				store:vecAt(1, signature, position), consts, true)
		end
	end
end

return constArgument
