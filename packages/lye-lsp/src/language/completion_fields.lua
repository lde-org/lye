--[[
	The fields a value carries: its own, its parents', and both sides of a union, with the access
	prefix a receiver was written with.
]]

local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local analyzer = require("lye-analyzer")
local tokensLegend = require("lye-lsp.language.tokens_legend")
local syntax = require("lye-lsp.language.names")

--- Collect everything a value carries into one table: its own fields, its parents', and both
--- sides of a union. A field the class keeps to itself is left out, since reading one is reported.
---@param held lye.Type
---@param out table<string, lye.Type>
---@param result lye.analyzer.Result?
---@param offset integer?
local function collectFields(held, out, result, offset)
	if held:is(TYPE_KIND.class) or held:is(TYPE_KIND.object) then
		-- A class carries who may read each field; a shape has no visibility and reads as public.
		local visibility = types.stringMapOf(held:visibility())
		for index = 1, held:fieldCount() do
			local name, field = held:fieldAt(index)
			if not out[name] and (visibility == nil or visibility[name] ~= "private") then out[name] = field end
		end
		for index = 1, held:parentCount() do collectFields(held:parentAt(index), out, result, offset) end
	elseif held:is(TYPE_KIND.union) then
		for index = 1, held:memberCount() do collectFields(held:memberAt(index), out, result, offset) end
	elseif result and offset then
		-- A value of a base type reads the library of the same name: `s:lower()` is `string.lower`.
		-- That library is a global the definitions declare, so it is read the way any other name is
		-- — the class the prelude holds is the annotations as written, not a type with fields.
		-- Without this a method on a string, the commonest receiver there is, completed to nothing
		-- while `math.floor` resolved, because `math` is a class of its own.
		-- A string value is a string: `local s = "Hello"` reads `string`'s fields the way a name
		-- declared `string` does, and its variant is `extern` rather than `string`.
		local libraryName = types.stringValueOf(held) and "string" or tokensLegend.KIND_NAME[held:kind()]
		---@type lye.analyzer.Variable?
		local variable = analyzer.lookupAt(result, libraryName, offset)
		---@type lye.Type?
		local library = variable and analyzer.typeAt(result, variable, offset)
		if library and library ~= held then collectFields(library, out, result, offset) end
	end
end

local completionFields = {}

--- Everything a value carries, by name.
---@param type lye.Type
---@param result lye.analyzer.Result
---@param offset integer
function completionFields.fieldsOf(type, result, offset)
	local out = {}
	collectFields(type, out, result, offset)
	return out
end

--- The value a `.` or `:` was written after, and the name typed after it so far. The arena
--- already knows: `math.` is an index whose field failed to parse, and `table.inse` one whose
--- field is half written, so nothing is recovered by looking at the text.
---@param result lye.analyzer.Result
---@param source string
---@param offset integer where the cursor is
--- No access at the offset means no values at all: every result is present only where one was
--- found, and the caller tests the target before reading any of them.
---@return integer? target arena index of the value
---@return string? prefix what has been typed of the field name
---@return boolean? isMethod
---@return integer? keyFrom where the key text starts, when it has to be rewritten
---@return string? quote the quote a rewritten key is written with
function completionFields.accessAt(result, source, offset)
	local tree = result.parser
	local found
	for node = 1, tree:nodeCount() do
		-- `t["` names no field in the tree, and an `index` or a method call is what has one. The node spans
		-- its arguments — an unterminated call spans the file — so the field decides, not the node.
		local kind = tree:kind(node)
		local isAccess = kind == AST_KIND.index and not tree:is(node, AST_FLAG.DYNAMIC)
			or (kind == AST_KIND.call and tree:is(node, AST_FLAG.METHOD))
		local target = tree:target(node)
		if target and isAccess then
			-- The field starts after the `.` or `:` that follows the value it is read on.
			local targetStop = syntax.valueStop(result, target)
			local fieldStart = syntax.fieldStartAt(source, targetStop)
			local upToCursor = source:sub(targetStop, offset - 1)
			if fieldStart <= offset and not upToCursor:find("\n", 1, true) then
				local field = tree:field(node)
				local fieldStop = field and (fieldStart + #field) or fieldStart
				if offset <= fieldStop + 1 and (not found or fieldStart > found.start) then
					local typed = field and field:sub(1, math.max(offset - fieldStart, 0)) or ""
					found = {
						target = target, prefix = typed,
						isMethod = tree:is(node, AST_FLAG.METHOD), start = fieldStart,
					}
				end
			end
		elseif target and kind == AST_KIND.index and tree:is(node, AST_FLAG.DYNAMIC) then
			-- `t["…` being typed: the parser has no field name for it, so what has been written
			-- of the key is the text between the bracket and the cursor. Only a quoted key is a
			-- field name — `t[i]` reads one the writer named elsewhere.
			local keyStart = syntax.fieldStartAt(source, syntax.valueStop(result, target))
			if keyStart <= offset and (not found or keyStart > found.start) then
				local typed = source:sub(keyStart, offset - 1)
				local opening = typed:sub(1, 1)
				local quote, name
				if opening == '"' or opening == "'" then
					local rest = typed:sub(2)
					if rest:sub(-1) == opening and not rest:sub(1, -2):find(opening, 1, true) then
						-- The key is written and closed: the list is what the table holds, and
						-- choosing from it replaces the key rather than being inserted into it.
						quote, name = opening, ""
					elseif not rest:find(opening, 1, true) then
						quote, name = opening, rest
					end
				elseif typed == "" then
					-- Just the bracket: the field is about to be named, and a name only fits here
					-- as a string.
					quote, name = '"', ""
				end
				if name and not name:find("\n") then
					found = {
						target = target, prefix = name, isMethod = false, start = keyStart,
						keyFrom = opening == "" and offset or keyStart, quote = quote,
					}
				end
			end
		end
	end
	if found then return found.target, found.prefix, found.isMethod, found.keyFrom, found.quote end
end

--- The primitives an annotation may name, which no file declares.

return completionFields
