--[[
	Call hierarchy prepare and incoming/outgoing calls.
]]

local json = require("lye-json")
local AST_KIND = require("lye-parser.ast").KIND
local analyzer = require("lye-engine")
local syntax = require("lye-lsp.language.semantic_map")
local positions = require("lye-lsp.language.positions")


local call_hierarchy = {}

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.HierarchyItem[]?
function call_hierarchy.onCallHierarchyPrepare(server, params)
	local uri, text, index, names, offset = positions.resolvePosition(server, params)
	local result = names and names.parser
	if not uri or not text or not index or not names or not result or not offset then return nil end

	local name = syntax.nameAt(result, offset)
	local variable = name and analyzer.lookupAt(names, name, offset)
	if not variable then return nil end
	local declaration = variable.declaration
	return json.array({ {
			name = variable.name,
			kind = declaration:isFunction() and 12 or 13,
			uri = uri,
			range = positions.toRange(server, text, index, declaration:start(), declaration:stop()),
			selectionRange = positions.toRange(server, text, index, declaration:start(), declaration:stop()),
			data = { uri = uri, name = variable.name, offset = declaration:start() },
		} })
end

--- The function a position is inside, which is what a caller is: the innermost declaration whose
--- body holds the offset.
---@type fun(parsed: lye.Tree, offset: integer): lye.Declaration?
local enclosingFunction = function(parsed, offset)
	---@type lye.Declaration?
	local owner
	for at = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(at)
		local body = declaration:valueIndex()
		if body and parsed:kind(body) == AST_KIND["function"]
			and parsed:start(body) <= offset and offset <= parsed:stop(body) then
			local owned = owner and owner:valueIndex()
			if not owned or parsed:start(body) > parsed:start(owned) then owner = declaration end
		end
	end
	return owner
end

--- A hierarchy item for a declaration.
---@param server lye.Server
---@param uri string
---@param text string
---@param index lye.framework.LineIndex
---@param declaration lye.Declaration
---@return lye.lsp.HierarchyItem
local function hierarchyItem(server, uri, text, index, declaration)
	local range = positions.toRange(server, text, index, declaration:start(), declaration:stop())
	return {
		name = declaration:name(),
		kind = declaration:isFunction() and 12 or 13,
		uri = uri,
		range = range,
		selectionRange = range,
		data = { uri = uri, name = declaration:name(), offset = declaration:start() },
	}
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.CallHierarchyIncoming[]
function call_hierarchy.onCallHierarchyIncoming(server, params)
	local item = params.item or {}
	local data = item.data
	local uri = (data and data.uri) or item.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	local nameTable = server.names
	local names = nameTable and uri and nameTable[uri]
	local analyses = server.analysis
	local result = analyses and uri and analyses[uri]
	if not uri or not document or not names or not result then return json.array() end

	---@type lye.engine.Variable?
	local variable
	if data and data.name then variable = analyzer.lookupAt(names, data.name, data.offset or 1) end
	if not variable then return json.array() end

	local text, index = document.text, document.lineIndex
	---@type lye.lsp.CallHierarchyIncoming[]
	local calls = json.array()
	local byCaller = {}
	for _, at in ipairs(variable.references) do
		local caller = enclosingFunction(result, at)
		if caller then
			local key = caller:start()
			local entry = byCaller[key]
			if not entry then
				entry = {
					from = hierarchyItem(server, uri, text, index, caller),
					fromRanges = json.array(),
				}
				byCaller[key] = entry
				calls[#calls + 1] = entry
			end
			entry.fromRanges[#entry.fromRanges + 1] = positions.toRange(server, text, index, at, at + #variable.name - 1)
		end
	end
	return calls
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.CallHierarchyOutgoing[]
function call_hierarchy.onCallHierarchyOutgoing(server, params)
	local item = params.item or {}
	local data = item.data
	local uri = (data and data.uri) or item.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	local nameTable = server.names
	local names = nameTable and uri and nameTable[uri]
	local analyses = server.analysis
	local result = analyses and uri and analyses[uri]
	if not uri or not document or not names or not result then return json.array() end

	local owner
	for at = 1, result:declarationCount() do
		local declaration = result:declarationAt(at)
		if declaration:start() == item.data?.offset or declaration:name() == item.name then
			owner = declaration
		end
	end
	if not owner or not owner:valueIndex() then return json.array() end

	local text, index = document.text, document.lineIndex
	local body = assert(owner:valueIndex())
	local bodyStart, bodyStop = result:start(body), result:stop(body)
	---@type lye.lsp.CallHierarchyOutgoing[]
	local out = json.array()
	local byCallee = {}
	for node = 1, result:nodeCount() do
		local inside = result:kind(node) == AST_KIND.call
			and result:start(node) >= bodyStart and result:stop(node) <= bodyStop + 1
		local name = inside and (result:field(node) or result:callee(node)) or nil
		if name then
			local callee = analyzer.lookupAt(names, name, result:start(node))
			if callee then
				local key = callee.declaration:start()
				local entry = byCallee[key]
				if not entry then
					entry = {
						to = hierarchyItem(server, uri, text, index, callee.declaration),
						fromRanges = json.array(),
					}
					byCallee[key] = entry
					out[#out + 1] = entry
				end
				entry.fromRanges[#entry.fromRanges + 1] =
					positions.toRange(server, text, index, result:start(node), result:stop(node))
			end
		end
	end
	return out
end

--- The edits a formatter would make to the lines in a range: the indentation a line is written at
--- and the spaces the engine's own style puts between tokens. A line inside a long string is left
--- alone, and so is anything after a `--` comment.
---@param server lye.Server
---@param uri string
---@param firstLine integer 0-based
---@param lastLine integer 0-based
---@param whole boolean? apply the document-level rules as well
---@return lye.lsp.TextEdit[]

--- The call-hierarchy edges of a file, read from an analysis: for every call whose callee the
--- analysis resolves, the function it is inside and the place the callee is declared. This is
--- what the record writer runs; the live handler answers from its own analysis.
---@param env lye.ExtractEnv
---@return { from: { start: integer, stop: integer }, to: { uri: string, range: lye.lsp.Range }, ranges: lye.lsp.Range[] }[]
function call_hierarchy.compute(env)
	local names, text, uri = env.names, env.text, env.uri
	if not names or not text or not uri then return {} end
	local tree = names.parser
	---@param start integer
	---@param stop integer
	---@return lye.lsp.Range
	local function rangeOf(start, stop)
		if env.toRange then return env.toRange(start, stop) end
		local index = env.index or require("lye-framework.position").buildLineIndex(text)
		return require("lye-lsp.language.positions").plainRange(
			text, index, start, stop, env.encoding)
	end
	---@param offset integer
	---@return lye.Declaration?
	local function enclosingIn(offset)
		---@type lye.Declaration?
		local owner
		for at = 1, tree:declarationCount() do
			local declaration = tree:declarationAt(at)
			local body = declaration:valueIndex()
			if body and tree:kind(body) == AST_KIND["function"]
				and tree:start(body) <= offset and offset <= tree:stop(body) then
				local owned = owner and owner:valueIndex()
				if not owned or tree:start(body) > tree:start(owned) then owner = declaration end
			end
		end
		return owner
	end

	local out, byKey = {}, {}
	for node = 1, tree:nodeCount() do
		if tree:kind(node) == AST_KIND.call then
			local name = tree:field(node) or tree:callee(node)
			local callee = name and analyzer.lookupAt(names, name, tree:start(node)) or nil
			local caller = callee and enclosingIn(tree:start(node)) or nil
			if callee and caller then
				local target = callee.declaration
				local key = caller:start() .. "\0" .. target:start()
				local entry = byKey[key]
				if not entry then
					entry = {
						from = { start = caller:start(), stop = caller:stop() },
						to = {
							uri = uri,
							range = rangeOf(target:start(), target:stop()),
						},
						ranges = {},
					}
					byKey[key] = entry
					out[#out + 1] = entry
				end
				local held = entry
				---@cast held { ranges: lye.lsp.Range[] }
				held.ranges[#held.ranges + 1] = rangeOf(tree:start(node), tree:stop(node))
			end
		end
	end
	return out
end

return call_hierarchy
