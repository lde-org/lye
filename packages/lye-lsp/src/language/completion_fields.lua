--[[
	The fields a value carries: its own, its parents', and both sides of a union, with the access
	prefix a receiver was written with.
]]

local types = require("lye-types")
local TYPE_KIND = types.KIND
local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local analyzer = require("lye-engine")
local tokensLegend = require("lye-lsp.language.tokens_legend")
local syntax = require("lye-lsp.language.semantic_map")

--- Collect everything a value carries into one table: its own fields, its parents', and both
--- sides of a union. A field the class keeps to itself is left out, since reading one is reported.
---@param held integer
---@param out table<string, integer>
---@param result lye.engine.Result?
---@param offset integer?
local function collectFields(held, out, result, offset)
	if analyzer.isKind(held, TYPE_KIND.class) or analyzer.isKind(held, TYPE_KIND.object) then
		for index = 1, analyzer.fieldCount(held) do
			local name, field = analyzer.fieldAt(held, index)
			if analyzer.fieldVisibility(held, name) ~= "private" then
				local heldField = out[name]
				if heldField == nil then
					out[name] = field
				elseif heldField ~= field then
					-- Union members and parents may declare the same name. The member the walk
					-- visits first must not decide the type: the field is their union, which is
					-- canonical.
					out[name] = analyzer.union({ heldField, field }, 2)
				end
			end
		end
		for index = 1, analyzer.parentCount(held) do
			collectFields(analyzer.parentAt(held, index), out, result, offset)
		end
	elseif analyzer.isKind(held, TYPE_KIND.union) then
		for index = 1, analyzer.memberCount(held) do
			collectFields(analyzer.memberAt(held, index), out, result, offset)
		end
	elseif result and offset then
		local libraryName = analyzer.stringValueOf(held) and "string" or analyzer.kindName(held)
		local variable = analyzer.lookupAt(result, libraryName, offset)
		local library = variable and analyzer.typeAt(result, variable, offset)
			or (analyzer.globalType and analyzer.globalType(result, libraryName))
		if library and library ~= held then collectFields(library, out, result, offset) end
	end
end

local completionFields = {}

--- Everything a value carries, by name.
---@param type integer
---@param result lye.engine.Result
---@param offset integer
---@return table<string, integer>
function completionFields.fieldsOf(type, result, offset)
	local out = {}
	collectFields(type, out, result, offset)
	return out
end

--- The value a `.` or `:` was written after, and the name typed after it so far. The arena
--- already knows: `math.` is an index whose field failed to parse, and `table.inse` one whose
--- field is half written, so nothing is recovered by looking at the text.
--- No access at the offset means no values at all: every result is present only where one was
--- found, and the caller tests the target before reading any of them.
---@param result lye.engine.Result
---@param source string
---@param offset integer where the cursor is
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
