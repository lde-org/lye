--[[
	The literal values a position accepts: the members of `"foo" | "bar"` where a parameter, a field
	or a typed name wants one of them.
]]

local json = require("lye-json")
local analyzer = require("lye-engine")
local AST_KIND = require("lye-parser.ast").KIND
local TYPE_KIND = require("lye-types").KIND
local KIND = require("lye-lexer").KIND
local syntax = require("lye.language.semantic_map")
local positions = require("lye.language.positions")

local ENUM_MEMBER = 20

local ESCAPES = { ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\0"] = "\\000" }

local completionLiterals = {}

---@param held integer
---@param strings table<string, boolean>
---@param numbers table<string, boolean>
local function collect(held, strings, numbers)
	local body = analyzer.aliasBody(held)
	if body then return collect(body, strings, numbers) end
	if analyzer.isKind(held, TYPE_KIND.union) then
		for index = 1, analyzer.memberCount(held) do
			collect(analyzer.memberAt(held, index), strings, numbers)
		end
	elseif analyzer.isKind(held, TYPE_KIND.stringLiteral) then
		local value = analyzer.stringValueOf(held)
		if value then strings[value] = true end
	elseif analyzer.isKind(held, TYPE_KIND.numberLiteral) then
		numbers[analyzer.display(held)] = true
	end
end

---@param values table<string, boolean>
---@return string[]
local function sorted(values)
	---@type string[]
	local out = {}
	for value in pairs(values) do out[#out + 1] = value end
	table.sort(out)
	return out
end

---@param value string
---@param quote string
---@return string
local function escaped(value, quote)
	return (value:gsub("[%z\\\r\n\"']", function(char)
		if char == quote then return "\\" .. char end
		return ESCAPES[char] or char
	end))
end

--- The call whose argument list the `(` or `,` at `delimiter` belongs to, and which argument
--- follows it. A delimiter inside an argument, such as a table's comma, belongs to that argument.
---@param tree lye.Tree
---@param delimiter integer
---@return integer? call
---@return integer? argument
local function argumentAfter(tree, delimiter)
	local call = syntax.callAt(tree, delimiter)
	while call and (tree:kind(call) ~= AST_KIND.call or tree:stop(call) < delimiter) do
		call = tree:parent(call)
	end
	if not call then return nil end
	local target = tree:target(call)
	if target and tree:stop(target) >= delimiter then return nil end
	local written = 0
	for index = 1, tree:argCount(call) do
		local argument = tree:argAt(call, index)
		if tree:start(argument) > delimiter then break end
		if tree:stop(argument) >= delimiter then return nil end
		written = index
	end
	return call, written + 1
end

--- The types wanted of the string node at `node`.
---@param names lye.engine.Result
---@param node integer
---@param offset integer
---@return integer[]
local function wantedOfString(names, node, offset)
	local tree = names.parser
	local parent = tree:parent(node)
	if parent and tree:kind(parent) == AST_KIND.call then
		for index = 1, tree:argCount(parent) do
			if tree:argAt(parent, index) == node then
				return syntax.expectedArguments(names, parent, index, offset)
			end
		end
	end
	local expected = syntax.expectedTypeOf(names, node, offset)
	return expected and { expected } or {}
end

--- The items for the literals a cursor may choose from, and whether it is at the start of a call
--- argument, where any other expression fits as well.
---@param server lye.Server
---@param names lye.engine.Result
---@param source string
---@param lineIndex lye.framework.LineIndex
---@param cursor integer the byte the cursor is before, one past the end at the end of the text
---@return lye.lsp.Item[] items
---@return boolean isArgument
function completionLiterals.at(server, names, source, lineIndex, cursor)
	local tree = names.parser
	---@type lye.lsp.Item[]
	local items = json.array()
	---@type table<string, boolean>, table<string, boolean>
	local strings, numbers = {}, {}

	---@param label string
	---@param from integer
	---@param to integer
	---@param text string
	---@param filter string
	local function offer(label, from, to, text, filter)
		items[#items + 1] = {
			label = label, kind = ENUM_MEMBER, sortText = "!" .. label, filterText = filter,
			textEdit = { range = positions.toRange(server, source, lineIndex, from, to), newText = text },
		}
	end

	local token = cursor > 1 and syntax.tokenAt(tree, cursor - 1) or nil
	if token and token.kind == KIND.string then
		local start, stop = token.start, token.stop
		local quote = source:sub(start, start)
		if quote ~= '"' and quote ~= "'" then return items, false end
		-- A string that was only opened runs on to the next quote of the file, or to its end.
		local isClosed = stop > start and source:sub(stop, stop) == quote
			and not source:sub(start, stop):find("\n", 1, true)
		if isClosed and cursor > stop then return items, false end
		local node = syntax.nodeAt(names, start, true)
		if not node or tree:kind(node) ~= AST_KIND.string then return items, false end
		for _, wanted in ipairs(wantedOfString(names, node, start)) do collect(wanted, strings, numbers) end
		local to = isClosed and stop - 1 or cursor - 1
		for _, value in ipairs(sorted(strings)) do
			local text = escaped(value, quote)
			offer(value, start + 1, to, isClosed and text or text .. quote, text)
		end
		return items, false
	end

	local from = cursor
	while from > 1 and source:sub(from - 1, from - 1):match("[%w_]") do from = from - 1 end
	if source:sub(from, from):match("%d") and from < cursor then return items, false end
	local delimiter = from - 1
	while delimiter > 1 and source:sub(delimiter, delimiter):match("%s") do delimiter = delimiter - 1 end
	local written = delimiter >= 1 and source:sub(delimiter, delimiter) or ""
	if written ~= "(" and written ~= "," then return items, false end
	-- The same byte in a comment or a string is part of that token.
	local opening = syntax.tokenAt(tree, delimiter)
	if not opening or opening.kind ~= KIND.symbol then return items, false end
	local call, argument = argumentAfter(tree, delimiter)
	if not call or not argument then return items, false end
	for _, wanted in ipairs(syntax.expectedArguments(names, call, argument, delimiter)) do
		collect(wanted, strings, numbers)
	end
	for _, value in ipairs(sorted(strings)) do
		local text = '"' .. escaped(value, '"') .. '"'
		offer(text, from, cursor - 1, text, from < cursor and value or text)
	end
	for _, value in ipairs(sorted(numbers)) do offer(value, from, cursor - 1, value, value) end
	return items, true
end

return completionLiterals
