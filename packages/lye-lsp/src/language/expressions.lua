--[[
	expressions helpers.
]]

local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local analyzer = require("lye-analyzer")
local infer = require("lye-analyzer.infer")
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND

local expressions = {}
---@param result lye.analyzer.Result
---@param idx integer?
---@param offset integer
---@return lye.Type?
function expressions.typeOfExpression(result, idx, offset)
	if not idx then return nil end
	local tree = result.parser
	local kind = tree:kind(idx)
	-- A group is the expression it holds: `(s:gsub("%s+", "")):gsub(...)` calls `gsub` on the string
	-- the inner call returned, and `("a b"):gsub(...)` on a string literal.
	if kind == AST_KIND.prefix then
		local group = tree:group(idx)
		if group then return expressions.typeOfExpression(result, group, offset) end
		local callee = tree:callee(idx)
		local variable = callee
			and (result.byStart and result.byStart[tree:start(idx)]
			or analyzer.lookupAt(result, callee, offset))
		return variable and analyzer.typeAt(result, variable, offset) or nil
	end
	if kind == AST_KIND.string then return types.base("string") end
	if kind == AST_KIND.index then
		local target = tree:target(idx)
		local field = target and tree:field(idx)
		if field then
			local base = expressions.typeOfExpression(result, target, offset)
			if base then
				-- Through the analyzer rather than the type alone, so what the environment arranges is
				-- applied as well: a string reads the `string` table's fields, which is what makes
				-- `s.upper` the function it is rather than the string a bare index of one gives.
				local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
				return analyzer.fieldTypeAt(result, base, baseName, field, offset)
			end
		end
	end
	if kind == AST_KIND.binary then
		-- A value written as an expression is still a value: `(s or ""):lower()` calls a method on
		-- what the `or` gave. Only `prefix`, `index`, `call` and a literal were read here, so a
		-- grouped `or` — the shape a writer reaches for exactly when a value may be absent —
		-- resolved to nothing at all.
		local left = expressions.typeOfExpression(result, tree:left(idx), offset)
		local right = expressions.typeOfExpression(result, tree:right(idx), offset)
		if left and right then return types.binaryResult(tree:op(idx) or "", left, right) end
		return nil
	end
	if kind == AST_KIND.call then
		-- A generic result belongs to the call rather than to the function, so the analyzer's
		-- binding is read first and the callee's own return type is the fallback.
		local bound = result.callTypes and result.callTypes[idx]
		if bound then return bound end
		local target = tree:target(idx)
		local field = tree:field(idx)
		if field and target then
			local base = expressions.typeOfExpression(result, target, offset)
			-- The analyzer's answer, so a string receiver gives the function the `string` table
			-- holds: `s:sub(2):upper()` is a string either way, and reading the field off the type
			-- alone gives back the string for both halves of the chain.
			local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
			if base then
				local called = analyzer.fieldTypeAt(result, base, baseName, field, offset)
				if called then
					if types.isFn(called) then return called:returns() end
				end
			end
		else
			-- A dotted call keeps its field on the node it targets, so what is being called is that
			-- field rather than the name the call itself carries: `string.gsub(s, " ", "-")` is
			-- read off the `string` table, and `string.gsub(s, " ", "-"):upper()` of its result.
			if target and tree:kind(target) == AST_KIND.index and tree:field(target) then
				local base = expressions.typeOfExpression(result, tree:target(target), offset)
				local owner = tree:target(target)
				local baseName = owner and tree:kind(owner) == AST_KIND.prefix and tree:callee(owner) or nil
				if base then
					local fieldName = assert(tree:field(target))
					local called = analyzer.fieldTypeAt(result, base, baseName, fieldName, offset)
					if called then
						if types.isFn(called) then return called:returns() end
					end
				end
			else
				local callee = tree:callee(idx)
				---@type lye.analyzer.Variable?
				local variable = callee and analyzer.lookupAt(result, callee, offset)
				if variable then
					local called = analyzer.typeAt(result, variable, offset)
					if types.isFn(called) then return called:returns() end
				end
			end
		end
	end
end

--- The function a call's field holds, rather than the value the call returns. Hovering the name
--- of `queue:submit` is asking what `submit` is, and a void method otherwise looked like its `any`
--- result.
---@param result lye.analyzer.Result
---@param node integer
---@param offset integer
function expressions.fieldTypeOf(result, node, offset)
	local tree = result.parser
	if tree:kind(node) ~= AST_KIND.call then return nil end
	local field = tree:field(node)
	local target = tree:target(node)
	if not field or not target then return nil end
	local base = expressions.typeOfExpression(result, target, offset)
	if not base then return nil end
	local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
	return analyzer.fieldTypeAt(result, base, baseName, field, offset)
end

--- The key of a table field written at an offset: the table node, the field name, and the token
--- span of the key. A hover over `type` in `{ type = "open" }` is asking about the field the
--- table's expected type declares, not about the word.
---@param result lye.analyzer.Result
---@param offset integer
---@return integer? tableIdx
---@return string? fieldName
---@return integer? from
---@return integer? to
function expressions.tableKeyAt(result, offset)
	local tree = result.parser
	for index = 1, tree:kindCount(AST_KIND.table) do
		local tableIdx = tree:kindAt(AST_KIND.table, index)
		local count = tree:mapCount(tableIdx)
		for at = 1, count do
			local tokenIdx = tree:mapAnchor(tableIdx, at)
			local token = tokenIdx and tree.tokens.arena[tokenIdx]
			if token and offset >= token.start and offset <= token.stop then
				return tableIdx, tree:mapName(tableIdx, at), token.start, token.stop
			end
		end
	end
end

--- The declaration a value's own index belongs to, by the value it initializes.
---@param result lye.analyzer.Result
---@param idx integer
function expressions.declarationVariableOf(result, idx)
	local tree = result.parser
	for at = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(at)
		if declaration:valueIndex() == idx then return result.byStart[declaration:start()] end
	end
end

--- The type a value is written to become. A table handed to a call takes the parameter's type, a
--- table written as a result takes the return's, and one assigned to a typed name is that type:
--- this is what the fields a writer leaves out are checked against, read here for the hover.
---@param result lye.analyzer.Result
---@param idx integer
---@param offset integer
---@param seen table<integer, boolean>? the values already walked, so a self-nesting table ends
function expressions.expectedTypeOf(result, idx, offset, seen)
	local tree = result.parser
	local parent = tree:parent(idx)
	if not parent then return nil end
	seen = seen or {}
	if seen[idx] then return nil end
	seen[idx] = true
	local parentKind = tree:kind(parent)

	if parentKind == AST_KIND.table then
		---@type string?
		local fieldName
		for at = 1, tree:mapCount(parent) do
			if tree:mapValue(parent, at) == idx then fieldName = tree:mapName(parent, at) break end
		end
		if not fieldName then return nil end
		local expected = expressions.expectedTypeOf(result, parent, offset, seen)
		return expected and types.fieldOf(expected, fieldName)
	end

	if parentKind == AST_KIND.localName then
		local variable = expressions.declarationVariableOf(result, idx)
		if not variable then return nil end
		local held = variable.declared
		if held == nil or held:is(TYPE_KIND.any) or types.isMutable(held) then
			held = analyzer.typeAt(result, variable, offset)
		end
		return held
	end

	if parentKind == AST_KIND.returnStmt then
		local fn = tree:parent(parent)
		while fn and tree:kind(fn) ~= AST_KIND["function"] do fn = tree:parent(fn) end
		local variable = fn and expressions.declarationVariableOf(result, fn)
		if not variable then return nil end
		local held = analyzer.typeAt(result, variable, offset)
		if held and types.isFn(held) then return held:returns() end
		return nil
	end

	if parentKind == AST_KIND.call then
		local position
		for at = 1, tree:argCount(parent) do
			if tree:argAt(parent, at) == idx then position = at break end
		end
		if not position or not result.inferCtx then return nil end
		local inferCtx = result.inferCtx
		local callee = infer.calleeTypeOf(inferCtx, parent)
		if not callee or not types.isFn(callee) then return nil end
		local shift = 0
		if tree:is(parent, AST_FLAG.METHOD) then
			local target = tree:target(parent)
			local receiver = target and infer.at(inferCtx, target)
			local first = callee:paramAt(1)
			if first and receiver and types.satisfies(receiver, first) then shift = 1 end
		end
		local wanted = callee:paramAt(position + shift)
		if not wanted and callee:isVariadic() and position + shift > callee:paramCount() then
			wanted = callee:variadic()
		end
		return wanted
	end

	if parentKind == AST_KIND.assignment then
		local target = tree:target(parent)
		if not target then return nil end
		local targetKind = tree:kind(target)
		if targetKind == AST_KIND.index and tree:field(target) then
			local base = expressions.typeOfExpression(result, tree:target(target), offset)
			return base and types.fieldOf(base, assert(tree:field(target)))
		end
		if targetKind == AST_KIND.prefix and tree:callee(target) then
			local variable = analyzer.lookupAt(result, assert(tree:callee(target)), offset)
			return variable and analyzer.typeAt(result, variable, offset)
		end
	end
end

--- The one member of a union a table's discriminant names. A message is a union of kinds; the
--- table written with `type = "open"` is the `OpenMessage`, and its hover points at that class's
--- field rather than at all of them.
---@param expected lye.Type?
---@param result lye.analyzer.Result
---@param idx integer
---@param offset integer
function expressions.narrowByDiscriminant(expected, result, idx, offset)
	if not expected or not expected:is(TYPE_KIND.union) then return expected end
	local written = (result.inferCtx and infer.at(result.inferCtx, idx)) or expressions.typeOfExpression(result, idx, offset)
	-- The constructor widens `type` to the family a mutable field has, but the literal it wrote is
	-- kept beside it and is what names the member: `take({ type = "b" })` is `probe.B`.
	local literalFields = written and written:literalFields()
	local discriminant = written and ((literalFields and literalFields.type)
		or types.fieldOf(written, "type"))
	if not discriminant then return expected end
	for index = 1, expected:memberCount() do
		local member = expected:memberAt(index)
		local wanted = types.fieldOf(member, "type")
		if wanted and types.display(wanted) == types.display(discriminant) then return member end
	end
	return expected
end

--- The line an offset is on, in a document read from disk, numbered as a reader counts them.
---@param location lye.DefinitionLocation
---@param uri string
---@param text string

return expressions
