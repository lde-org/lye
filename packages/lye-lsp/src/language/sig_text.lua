--[[
	sigText helpers.
]]

local ast = require("lye-parser.ast")
local AST_KIND = ast.KIND
local AST_FLAG = ast.FLAG
local types = require("lye-types")
local engineTypes = require("lye-engine")
local TYPE_KIND = types.KIND
local syntax = require("lye-lsp.language.semantic_map")

local sigText = {}
--- Whether a signature has a parameter its callee invokes before returning. A hover shows the
--- declaration form for such a function, because the modifier belongs to the parameter's name.
---@param signature lye.engine.Signature?
---@return boolean
function sigText.hasNoescape(signature)
	if not signature then return false end
	for _, annotation in ipairs(signature.params or {}) do
		if annotation.noescape then return true end
	end
	return false
end

---@param signature lye.engine.Signature? the signature to write
---@param name string? the name it is called under, when the caller shows one
---@param result integer? what this call actually gives, when an overload decided it
---@return string
function sigText.signatureText(signature, name, result)
	if not signature then return "" end
	-- A generic callable reads as the callable type itself: `fn<T>(function, any, ...) -> ...`.
	-- The type variables stay in the header, and parameter names are dropped because the head
	-- no longer names the specific function.
	local genericNames
	if signature.generics then
		local names = {}
		for generic in pairs(signature.generics) do names[#names + 1] = generic end
		table.sort(names)
		if #names > 0 then genericNames = names end
	end
	local parts = {}
	for _, annotation in ipairs(signature.params) do
		local held = annotation.type or "any"
		local param = annotation.name
		if genericNames then
			-- The header shows types, not declarations: an optional marker is redundant on a type
			-- that already includes nil (`---@param arg1? any` is `any`), and the header form has
			-- always spelled it without one.
			local bare = held:match("^(.-)%?$")
			if bare == "any" or bare == "unknown" then held = bare end
			if param == "..." then parts[#parts + 1] = "..."
			else parts[#parts + 1] = held end
		else
			if annotation.noescape and param and param ~= "" then param = "noescape " .. param end
			parts[#parts + 1] = (param and param ~= "") and (param .. ": " .. held) or held
		end
	end
	-- Every value it gives back: `fn(...) -> lye.doc.Class?, string[]` is what a caller writing
	-- `local class, args = resolve(ns, text)` reads, and naming only the first was the complaint.
	-- A call whose overload selected its return shows that answer rather than the primary `any`.
	local returned
	if result and not engineTypes.isMutable(result) and not engineTypes.isUnknown(result) then
		returned = engineTypes.display(result)
	else
		returned = signature.values and table.concat(signature.values, ", ")
		or (signature.returns and signature.returns.type)
		---@type integer[]?
		local inferred = signature.inferredValues
		if not returned and inferred and #inferred > 0 then
			local values = {}
			for _, value in ipairs(inferred) do values[#values + 1] = engineTypes.display(value) end
			returned = table.concat(values, ", ")
		end
	end
	if genericNames then
		return "fn<" .. table.concat(genericNames, ", ") .. ">("
			.. table.concat(parts, ", ") .. ")"
			.. (returned and (" -> " .. returned) or "")
	end
	return (name or "") .. "(" .. table.concat(parts, ", ") .. ")"
	.. (returned and (" -> " .. returned) or "")
end

--- The signature behind whatever sits at an offset: a name the definitions declare, a field read off
--- a standard library table, or a method of a class this document declares. It is how a hover finds
--- the documentation a call carries.
---@param names lye.engine.Result
---@param node integer
---@param offset integer
---@return lye.engine.Signature?
function sigText.signatureFor(names, node, offset)
	local tree = names.parser
	local signatures = names.signatures or {}
	-- A field of the FFI namespace `ffi.load` gives back is a C function with no declaration in
	-- any document. It is answered as the function type itself (`fn(...)`), not as a call
	-- signature invented from the C declaration.
	local target = tree:target(node)
	local base = target and syntax.typeOfExpression(names, target, offset)
	-- `s?.lower()` only runs when `s` is not nil: the access reads the truthy member, so a
	-- `string?` receiver is the `string` whose `lower` this is.
	if base and tree:is(node, AST_FLAG.SAFE) then base = engineTypes.narrowTruthy(base) end
	if base and engineTypes.ownerOf(base) == "ffi.namespace" then return nil end
	local callee = tree:callee(node)
	if callee and signatures[callee] then return signatures[callee] end
	-- `math.floor(...)` is a call whose callee is `math`: the field is on the node it targets, and
	-- that node carries the signature.
	if tree:kind(node) == AST_KIND.call and tree:target(node) and not tree:field(node) then
		return sigText.signatureFor(names, assert(tree:target(node)), offset)
	end
	local field = tree:field(node)
	if not field then return nil end

	-- A member of a named type is the function its class declares, with the prose written above
	-- it, in whichever file that is. The function type the field holds carries neither.
	local owner = base and engineTypes.ownerOf(base) or nil
	if owner then
		local declared = engineTypes.memberSignature(names, owner, field)
		if declared then return declared end
	end

	-- A field: the type it holds is the identity the definitions recorded it under. Only a
	-- computed key has an expression of its own; a literal field on a call or an index node is
	-- read through `fieldTypeAt` below, where a guarded receiver is narrowed before the read.
	local held
	if tree:kind(node) == AST_KIND.index and tree:key(node) then
		held = syntax.typeOfExpression(names, tree:key(node) or node, offset)
	end
	if not held then
		if base then
			local baseName = target and tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
			held = engineTypes.fieldTypeAt(names, base, baseName, field, offset)
		end
	end
	return held and engineTypes.definitionSignature(held) or nil
end

--- The name a hover writes a signature under. A receiver written as a plain name keeps it:
--- `math.floor`, `b:build`. Any other receiver is an expression whose text says nothing its type
--- does not — `b:add():add():build()` is a `Builder`'s `build` — so the member reads under its
--- type's name, or alone when the type has none.
---@param names lye.engine.Result
---@param node integer
---@param offset integer
---@param source string
---@return string
function sigText.labelFor(names, node, offset, source)
	local tree = names.parser
	local access = node
	if tree:kind(node) == AST_KIND.call and not tree:field(node) and tree:target(node) then
		access = assert(tree:target(node))
	end
	local field = tree:field(access)
	local target = tree:target(access)
	if not field or not target or tree:kind(target) == AST_KIND.prefix then
		return syntax.writtenName(names, node, source)
	end
	local separator = tree:is(access, AST_FLAG.METHOD) and ":" or "."
	local base = syntax.typeOfExpression(names, target, offset)
	if base and tree:is(access, AST_FLAG.SAFE) then base = engineTypes.narrowTruthy(base) end
	local owner = base and engineTypes.ownerOf(base) or nil
	return owner and (owner .. separator .. field) or field
end

--- The documentation a completion item carries: the prose above the declaration it offers, from
--- the definitions or from this document.
---@param signature lye.engine.Signature?
---@return lye.lsp.MarkupContent?
function sigText.documentationItem(signature)
	local doc = signature and signature.doc
	if not doc then return nil end
	return { kind = "markdown", value = doc }
end

--- What a name reads as, from the type behind it rather than from the syntax it was written
--- with: a global holding a table is a namespace, a name holding a function is a function. It is
--- what colours a reference and what picks a completion icon, so the two never disagree.
---@param names lye.engine.Result
---@param name string
---@param offset integer
---@param at integer? the node's start, when the analysis already recorded the name there
---@return string?

return sigText
