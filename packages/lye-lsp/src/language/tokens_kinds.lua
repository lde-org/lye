--[[
	What each byte of the lowered text reads as: declarations, inline signature words, and the
	names a call or index reaches.

	Two answers live here. `syntax` reads the parse and its binder alone — a name reads as the
	parameter, function or variable its declaration says, a field is a property, and a method call
	is a method — so it answers while the engine still owes the bodies. `types` only upgrades what
	the binder could not settle (a variable that holds a function, a class or a namespace; a
	property that holds a function) and runs once those bodies are checked. `collect` is the whole
	answer a record and the indexer store.
]]

local ast = require("lye-parser.ast")
local select = require("lye-engine")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local TYPE_KIND = require("lye-types").KIND
local syntax = require("lye-lsp.language.semantic_map")
local tokensLegend = require("lye-lsp.language.tokens_legend")

local tokenKinds = {}

--- The kinds the parse and its binder decide alone: what each name declares, the words of an
--- inline signature, the name a method call is written with, and which declaration a reference
--- resolves to. No type query is made, so no body has to be checked before this can answer.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param text string
---@param from integer? only fill kinds at or after this byte
---@param to integer? only fill kinds at or before this byte
---@return table<integer, string> kinds
---@return lye.engine.Result? names
---@return lye.doc.Annotation[] annotations
function tokenKinds.syntax(server, uri, result, text, from, to)
	---@type table<integer, string>
	local kinds = {}
	for index = 1, result:declarationCount() do
		local declaration = result:declarationAt(index)
		local qualifier = declaration:qualifier()
		local declarationStart = declaration:start()
		if qualifier ~= "label" and (from == nil or (declarationStart >= from and declarationStart <= to)) then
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
		if from ~= nil and (declaration:start() < from or declaration:start() > to) then goto continue end
		-- The parser records the span of an inline signature type beside the declaration; the
		-- shared class leaves it out, so it is named here where it is read.
		local typeStart, typeStop = declaration:inlineTypeStart(), declaration:inlineTypeStop()
		if typeStart and typeStop then
			tokensLegend.typeWords(text, typeStart, typeStop, asType)
		end
		::continue::
	end
	for node = 1, result:nodeCount() do
		local nodeStart = result:start(node)
		if from ~= nil and (nodeStart < from or nodeStart > to) then goto continueNode end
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
		::continueNode::
	end

	-- A closure that reads a local declared after it sees a global instead, which is nil and
	-- silent until it is indexed: read before the reference walk.
	---@type lye.engine.Result?
	local names = server.names[uri]
	local signatures = names and names.signatures or nil

	for node = 1, result:nodeCount() do
		local kind = result:kind(node)
		local start = result:start(node)
		if from ~= nil and (start < from or start > to) then goto continueUse end
		if kind == AST_KIND.prefix and result:callee(node) then
			-- The binder names the declaration a reference resolves to, so the kind is body-free
			-- even here. Resolving through the analyzer would ask the checker and check the body
			-- the name lives in, which is the cost this pass exists to avoid.
			if not kinds[start] then
				local callee = assert(result:callee(node))
				local declaration = result:bindingOf(node)
				local held = declaration ~= 0 and result:declaration(declaration) or nil
				if held ~= nil then
					kinds[start] = held:isFunction() and "function"
					or (held:qualifier() == "param" and "parameter" or "variable")
				elseif signatures ~= nil and signatures[callee] then
					-- A name the definitions declare has no variable in the document: `print` and
					-- `setmetatable` are known by their signatures alone.
					kinds[start] = "function"
				else
					kinds[start] = "variable"
				end
			end
		elseif kind == AST_KIND.index and result:field(node)
			and not result:is(node, AST_FLAG.DYNAMIC) then
			-- A field is a property until the type says it holds a function. The default comes
			-- from the tree, so the answer does not flip when the refinement runs.
			local field = assert(result:field(node))
			local fieldStart = result:stop(node) - #field + 1
			if not kinds[fieldStart] then kinds[fieldStart] = "property" end
		elseif kind == AST_KIND.call and result:is(node, AST_FLAG.METHOD) and result:field(node) then
			-- `s:sub(2)` calls the field its receiver holds, so the name is a method rather than a
			-- variable nothing declares, which is what left it uncoloured. Where the name starts
			-- comes from `syntax.valueStop`, not from the node's own span: a receiver written as
			-- an expression records only its opening `(`, so `(a or b):lower()` coloured a byte
			-- two past the bracket and left the name plain.
			local target = result:target(node)
			if target then
				local fieldStart = syntax.fieldStartAt(text, syntax.valueStop(result, target))
				if not kinds[fieldStart] then kinds[fieldStart] = "method" end
			end
		end
		::continueUse::
	end

	---@type lye.doc.Annotation[]
	local annotations = (names and names.doc and names.doc.annotations) or {}
	return kinds, names, annotations
end

--- The kinds only the types behind the names can add: a variable that holds a function, a class
--- or a namespace, and a property that holds a function. These are upgrades of what the binder
--- answered, never a different reading of the same name, so the positions and the settled kinds
--- of the syntax answer survive. Reading them reads the bodies the names came from, so a document
--- whose checks are owed answers `syntax` first and this once they are checked.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param kinds table<integer, string>
---@param from integer?
---@param to integer?
---@return nil
function tokenKinds.types(server, uri, result, kinds, from, to)
	---@type lye.engine.Result?
	local names = server.names[uri]
	if not names then return end
	for node = 1, result:nodeCount() do
		local kind = result:kind(node)
		local start = result:start(node)
		if from ~= nil and (start < from or start > to) then goto continueType end
		if kind == AST_KIND.prefix and result:callee(node) then
			local current = kinds[start]
			if current == nil or current == "variable" or current == "parameter" then
				local read = syntax.readAsName(names, assert(result:callee(node)), start, start)
				if read == nil then
					-- A global the definitions declare, like `print` or `getmetatable`, has no
					-- variable in the document and no signature of its own; the type the checker
					-- gave the reference still says it holds a function or a library table.
					local held = syntax.typeOfExpression(names, node, start)
					if held and select.isFn(held) then
						read = "function"
					elseif held and select.isKind(held, TYPE_KIND.class) then
						read = "namespace"
					end
				end
				-- A parameter whose type is a function keeps the colour it had before the split;
				-- the other upgrades are for a name that is not a parameter at all.
				local isUpgrade = read == "function" or read == "class" or read == "namespace"
				if current == "parameter" and read ~= "function" then isUpgrade = false end
				if isUpgrade then kinds[start] = read end
			end
		elseif kind == AST_KIND.index and result:field(node)
			and not result:is(node, AST_FLAG.DYNAMIC) then
			local field = assert(result:field(node))
			local fieldStart = result:stop(node) - #field + 1
			local current = kinds[fieldStart]
			if current == nil or current == "property" then
				-- What the analyzer worked out for the read itself: a string's field is the
				-- function that table holds, not the string a bare index of one gives.
				local held = syntax.typeOfExpression(names, node, start)
				if held and select.isFn(held) then kinds[fieldStart] = "function" end
			end
		end
		::continueType::
	end
end

--- The whole answer: the syntax pass, and the upgrades its names and fields can take.
---@param server lye.Server
---@param uri string
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param text string
---@param from integer?
---@param to integer?
---@return table<integer, string> kinds
---@return lye.engine.Result? names
---@return lye.doc.Annotation[] annotations
function tokenKinds.collect(server, uri, result, text, from, to)
	local kinds, names, annotations = tokenKinds.syntax(server, uri, result, text, from, to)
	tokenKinds.types(server, uri, result, kinds, from, to)
	return kinds, names, annotations
end

return tokenKinds
