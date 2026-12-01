--[[
	sigText helpers.
]]

local ast = require("lye-parser.ast")
local AST_KIND = ast.KIND
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local preludeModule = require("lye-lsp.language.prelude")
local PRELUDE = preludeModule.PRELUDE
local expressions = require("lye-lsp.language.expressions")

local sigText = {}
---@param signature lye.analyzer.Signature? the signature to write
---@param name string? the name it is called under, when the caller shows one
---@param result lye.Type? what this call actually gives, when an overload decided it
---@return string
function sigText.signatureText(signature, name, result)
	if not signature then return "" end
	local parts = {}
	for _, annotation in ipairs(signature.params) do
		local held = annotation.type or "any"
		local param = annotation.name
		parts[#parts + 1] = (param and param ~= "") and (param .. ": " .. held) or held
	end
	-- Every value it gives back: `fn(...) -> lye.doc.Class?, string[]` is what a caller writing
	-- `local class, args = resolve(ns, text)` reads, and naming only the first was the complaint.
	-- A call whose overload selected its return shows that answer rather than the primary `any`.
	local returned
	if result and not types.isMutable(result) and not result:is(TYPE_KIND.unknown) then
		returned = types.display(result)
	else
		returned = signature.values and table.concat(signature.values, ", ")
		or (signature.returns and signature.returns.type)
		---@type lye.Type[]?
		local inferred = signature.inferredValues
		if not returned and inferred and #inferred > 0 then
			local values = {}
			for _, value in ipairs(inferred) do values[#values + 1] = types.display(value) end
			returned = table.concat(values, ", ")
		end
	end
	return (name or "") .. "(" .. table.concat(parts, ", ") .. ")"
	.. (returned and (" -> " .. returned) or "")
end

--- The signature behind whatever sits at an offset: a name the definitions declare, a field read off
--- a standard library table, or a method of a class this document declares. It is how a hover finds
--- the documentation a call carries.
---@param names lye.analyzer.Result
---@param node integer
---@param offset integer
function sigText.signatureFor(names, node, offset)
	local tree = names.parser
	local signatures = names.signatures or {}
	local callee = tree:callee(node)
	if callee and signatures[callee] then return signatures[callee] end
	-- `math.floor(...)` is a call whose callee is `math`: the field is on the node it targets, and
	-- that node carries the signature.
	if tree:kind(node) == AST_KIND.call and tree:target(node) and not tree:field(node) then
		return sigText.signatureFor(names, assert(tree:target(node)), offset)
	end
	local field = tree:field(node)
	if not field then return nil end

	-- A field: the type it holds is the identity the definitions recorded it under. Only an index
	-- node has a key expression; a call node's `index` is its own arena position, and asking that
	-- read the call's result instead of the field it calls.
	local held
	if tree:kind(node) == AST_KIND.index then
		held = expressions.typeOfExpression(names, tree:key(node) or node, offset)
	end
	if not held then
		local base = expressions.typeOfExpression(names, tree:target(node), offset)
		if base then held = types.indexResult(base, field) end
	end
	if held and PRELUDE.fields[held] then return PRELUDE.fields[held] end

	-- A method of a class this document declares is keyed by the name it was declared under, and a
	-- method of a *string* is keyed under `string`: a string reads that table's fields, which is
	-- what Lua arranges with the string metatable, so `s:sub(2)` is `string.sub(s, 2)`.
	local owner = types.ownerOf(expressions.typeOfExpression(names, tree:target(node), offset))
	if owner then
		return signatures[owner .. "." .. field] or signatures[owner .. ":" .. field]
	end
end

--- The documentation a completion item carries: the prose above the declaration it offers, from
--- the definitions or from this document.
---@param signature lye.analyzer.Signature?
---@return lye.lsp.MarkupContent?
function sigText.documentationItem(signature)
	local doc = signature and signature.doc
	if not doc then return nil end
	return { kind = "markdown", value = doc }
end

--- What a name reads as, from the type behind it rather than from the syntax it was written
--- with: a global holding a table is a namespace, a name holding a function is a function. It is
--- what colours a reference and what picks a completion icon, so the two never disagree.
---@param names lye.analyzer.Result
---@param name string
---@param offset integer
---@param at integer? the node's start, when the analysis already recorded the name there
---@return string?

return sigText
