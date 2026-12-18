--[[
	Code lens, links, monikers, type hierarchy and colours.
]]

local json = require("lye-json")
local Uri = require("lye-resolve.uri")
local analyzer = require("lye-engine")
local position = require("lye-framework.position")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local KIND = require("lye-lexer").KIND
local sourceMap = require("lye-lsp.language.source_map")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local definition = require("lye-lsp.language.definition")
local symbols = require("lye-lsp.language.symbols")
local positions = require("lye-lsp.language.positions")


local editing = {}

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.CodeLens[]
function editing.onCodeLens(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	local nameTable = server.names
	local names = nameTable and uri and nameTable[uri]
	if not document or not names then return json.array() end

	local out = json.array()
	local tree = names.parser
	for _, variable in ipairs(analyzer.variables(names)) do
		local declaration = variable.declaration
		local value = declaration:valueIndex()
		local isFunction = declaration:isFunction()
			or (value ~= nil and tree:kind(value) == AST_KIND["function"])
		local places = #variable.references
		if isFunction and places > 0 then
			local range = positions.toRange(server, document.text, document.lineIndex,
				declaration:start(), declaration:stop())
			local locations = json.array()
			for _, at in ipairs(variable.references) do
				locations[#locations + 1] = {
					uri = uri,
					range = positions.toRange(server, document.text, document.lineIndex, at, at + #variable.name - 1),
				}
			end
			out[#out + 1] = {
				range = range,
				command = {
					title = places == 1 and "1 reference" or (places .. " references"),
					command = "lye.showReferences",
					arguments = { uri, range.start, locations },
				},
			}
		end
	end
	return out
end

--- Where a `require` string points: the file the module resolves to, when the workspace can say.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function editing.onDocumentLink(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	if not uri or not document then return json.array() end
	local names = views.featureNames(server, uri)
	if not names then return json.array() end
	local out = json.array()
	local tree = names.parser
	for at = 1, tree:kindCount(AST_KIND.call) do
		local node = tree:kindAt(AST_KIND.call, at)
		if tree:calleeId(node) == AST_STR.require and tree:argCount(node) >= 1 then
			local argument = tree:argAt(node, 1)
			local name = tree:value(argument)
			local start, stop = tree:start(argument), tree:stop(argument)
			if tree:kind(argument) == AST_KIND.string and type(name) == "string" and stop > start + 1 then
				local path = packages.moduleFile(server, name, uri)
				if path then
					out[#out + 1] = {
						range = positions.toRange(server, document.text, document.lineIndex, start + 1, stop - 1),
						target = Uri.fromPath(path),
						tooltip = path,
					}
				end
			end
		end
	end
	return out
end

--- The ranges an editor may edit together: the other places the same name is written in this
--- document. A word pattern is returned so a client can refuse a replacement that would not be
--- the same identifier.
---@param server lye.Server
---@param params lye.lsp.Params
---@return { ranges: lye.lsp.Range[], wordPattern: string }?
function editing.onLinkedEditingRange(server, params)
	-- Lua has no linked-editing construct. Identifier occurrences are renamed only by an explicit
	-- `textDocument/rename`; answering here made clients rename every occurrence while typing.
	return nil
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return { scheme: string, identifier: string, unique: string, kind: string }[]?
function editing.onMoniker(server, params)
	local target = symbols.symbolAt(server, params)
	if not target then return nil end
	local identifier = (target.kind == "field" and target.owner)
	and (target.owner .. "." .. target.name) or target.name
	return {
		{
			scheme = "lye",
			identifier = identifier,
			unique = string.format("lye:%s:%d", target.uri, target.start),
			kind = target.localScope and "local" or "export",
		},
	}
end


---@param server lye.Server
---@param name string
---@param uri string
---@return lye.lsp.HierarchyItem?
function editing.classItem(server, name, uri)
	local found = definition.targetOfType(server, name, uri)
	if not found then return nil end
	local range = definition.rangeIn(server, found)
	return {
		name = name, kind = 5, uri = found.uri,
		range = range, selectionRange = range, data = { name = name },
	}
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.HierarchyItem[]?
function editing.onPrepareTypeHierarchy(server, params)
	local target = symbols.symbolAt(server, params)
	if not target then return nil end
	local name = target.kind == "type" and target.name or target.owner or target.name
	if analyzer.classByName(target.uri, name) == 0 then return nil end
	local item = editing.classItem(server, name, target.uri)
	return item and { item } or nil
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.HierarchyItem[]
function editing.onTypeHierarchySupertypes(server, params)
	local item = params.item
	local data = item and item.data
	local name = data and data.name
	local uri = item and item.uri
	if not name or not uri then return json.array() end
	local engine = analyzer
	local id = engine.classByName(uri, name)
	if id == 0 then return json.array() end
	local out = json.array()
	for index = 1, engine.parentCount(id) do
		local parentName = engine.display(engine.parentAt(id, index))
		local item = editing.classItem(server, parentName, uri)
		if item then out[#out + 1] = item end
	end
	return out
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.HierarchyItem[]
function editing.onTypeHierarchySubtypes(server, params)
	local item = params.item
	local data = item and item.data
	local name = data and data.name
	local uri = item and item.uri
	if not name or not uri then return json.array() end
	local out = json.array()
	for _, otherName in ipairs(analyzer.subclassNames(uri, name)) do
		local item = editing.classItem(server, otherName, uri)
		if item then out[#out + 1] = item end
	end
	return out
end

--- A swatch for every colour literal the document writes: `0xff0000` and friends.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function editing.onDocumentColor(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	local analyses = server.analysis
	local parsed = analyses and uri and analyses[uri]
	if not uri or not document or not parsed then return json.array() end

	local view = packages.view(server, uri)
	local text, index = views.textOf(server, uri)
	if not view or not text or not index then return json.array() end
	local encoding = server.server.encoding
	local out = json.array()
	for at = 1, parsed.tokens.count do
		local token = parsed.tokens.arena[at]
		if token.kind == KIND.number then
			local written = parsed.tokens.texts[at]
			local digits = written and written:match("^0[xX](%x+)$") or nil
			if digits and (#digits == 6 or #digits == 8) then
				local hex = assert(digits)
				---@param from integer
				---@param to integer
				local function channel(from, to)
					return (tonumber(hex:sub(from, to), 16) or 0) / 255
				end
				local alpha = #digits == 8 and channel(1, 2) or 1
				local shift = #digits == 8 and 2 or 0
				local from, to = token.start, token.stop
				local source, sourceIndex = text, index
				if not view.map:isEmpty() then
					from, to = sourceMap.originalRange(view.map, from, to)
					source, sourceIndex = view.source, view.sourceIndex
				end
				local startLine, startCharacter = position.toPosition(source, sourceIndex, from, encoding)
				local stopLine, stopCharacter = position.toPosition(source, sourceIndex, to + 1, encoding)
				out[#out + 1] = {
					range = {
						start = { line = startLine, character = startCharacter },
						["end"] = { line = stopLine, character = stopCharacter },
					},
					color = {
						red = channel(1 + shift, 2 + shift),
						green = channel(3 + shift, 4 + shift),
						blue = channel(5 + shift, 6 + shift),
						alpha = alpha,
					},
				}
			end
		end
	end
	return out
end

--- The command a code lens runs: the reference list the lens was built from, handed back so a
--- client that asked for the count can show the places it came from.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function editing.onExecuteCommand(server, params)
	local arguments = params.arguments
	if params.command == "lye.showReferences" and arguments and arguments[3] then
		return arguments[3]
	end
	return nil
end


return editing
