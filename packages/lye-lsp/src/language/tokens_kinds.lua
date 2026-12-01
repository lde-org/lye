--[[
	What each byte of the lowered text reads as: declarations, inline signature words, and the
	names a call or index reaches.
]]

local ast = require("lye-parser.ast")
local types = require("lye-doc.type")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local syntax = require("lye-lsp.language.names")
local expressions = require("lye-lsp.language.expressions")
local tokensLegend = require("lye-lsp.language.tokens_legend")

local tokenKinds = {}

---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param text string
---@return table<integer, string> kinds
---@return lye.analyzer.Result? names
---@return lye.doc.Annotation[] annotations
function tokenKinds.collect(server, uri, result, text)
	---@type table<integer, string>
	local kinds = {}
	for index = 1, result:declarationCount() do
		local declaration = result:declarationAt(index)
		local qualifier = declaration:qualifier()
		if qualifier ~= "label" then
			local target = declaration:isFunction() and "function"
			or (qualifier == "param" and "parameter" or "variable")
			for at = declaration:start(), declaration:stop() do
				kinds[at] = target
			end
		end
	end

	-- A definition file writes its types where a reader sees them — `function f(n: number): string`
	-- — and they are types like any other: the word inside one reads as a type rather than as the
	-- variable it would be outside one. The span is what the parser kept beside the text.
	---@param at integer
	---@param stop integer
	---@param target string
	local function asType(at, stop, target)
		kinds[at] = target
	end
	for index = 1, result:declarationCount() do
		local declaration = result:declarationAt(index)
		-- The parser records the span of an inline signature type beside the declaration; the
		-- shared class leaves it out, so it is named here where it is read.
		local typeStart, typeStop = declaration:inlineTypeStart(), declaration:inlineTypeStop()
		if typeStart and typeStop then
			tokensLegend.typeWords(text, typeStart, typeStop, asType)
		end
	end
	for node = 1, result:nodeCount() do
		local variadicStart, variadicStop = result:inlineVariadicStart(node),
			result:inlineVariadicStop(node)
		if variadicStart and variadicStop then
			tokensLegend.typeWords(text, variadicStart, variadicStop, asType)
		end
		local returnsStart, returnsStop = result:inlineReturnsStart(node),
			result:inlineReturnsStop(node)
		if returnsStart and returnsStop then
			tokensLegend.typeWords(text, returnsStart, returnsStop, asType)
		end
	end

	-- Read before the emitters below: a closure that reads a local declared after it sees a
	-- global instead, which is nil and silent until it is indexed.
	---@type lye.analyzer.Result?
	local names = server.names[uri]
	---@type lye.doc.Annotation[]
	local annotations = (names and names.doc and names.doc.annotations) or {}

	-- A name that is not a declaration is a reference, and what it reads as comes from the type behind
	-- it. Colouring every reference as a variable is what left the whole standard library white.
	if names then
		for node = 1, result:nodeCount() do
			local kind = result:kind(node)
			local start, stop = result:start(node), result:stop(node)
			if kind == AST_KIND.prefix and result:callee(node) and not kinds[start] then
				local callee = assert(result:callee(node))
				local read = syntax.readAsName(names, callee, start, start)
				if read then kinds[start] = read end
			elseif kind == AST_KIND.index and result:field(node)
				and not result:is(node, AST_FLAG.DYNAMIC) then
				local field = assert(result:field(node))
				local fieldStart = stop - #field + 1
				if not kinds[fieldStart] then
					-- What the analyzer worked out for the read itself: a string's field is the
					-- function that table holds, not the string a bare index of one gives.
					local held = expressions.typeOfExpression(names, node, start)
					kinds[fieldStart] = held and types.isFn(held) and "function" or "property"
				end
			elseif kind == AST_KIND.call and result:is(node, AST_FLAG.METHOD)
				and result:field(node) then
				-- `s:sub(2)` calls the field its receiver holds, so the name is a method rather
				-- than a variable nothing declares, which is what left it uncoloured. Where the
				-- name starts comes from `syntax.valueStop`, not from the node's own span: a receiver
				-- written as an expression records only its opening `(`, so `(a or b):lower()`
				-- coloured a byte two past the bracket and left the name plain.
				local target = result:target(node)
				if target then
					local fieldStart = syntax.fieldStartAt(text, syntax.valueStop(result, target))
					if not kinds[fieldStart] then kinds[fieldStart] = "method" end
				end
			end
		end
	end


	return kinds, names, annotations
end

return tokenKinds
