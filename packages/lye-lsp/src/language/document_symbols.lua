--[[
	The document outline: declarations in source order.
]]

local json = require("lye-json")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")

local SYMBOL_KIND = { ["function"] = 12, variable = 13 }

local document_symbols = {}

--- The outline of an analysis, with ranges in the analysis text. `compute` is what the record
--- writer runs; the handler answers from a live analysis.
---@param env lye.ExtractEnv
---@return lye.lsp.DocumentSymbol[]?
function document_symbols.compute(env)
	local names = env.names
	local text = env.text
	if not names or not text then return nil end
	local result = names.parser
	---@param declaration lye.Declaration
	---@return lye.lsp.DocumentSymbol
	local function symbolOf(declaration)
		local range
		if env.toRange then
			range = env.toRange(declaration:start(), declaration:stop())
		else
			local index = env.index or require("lye-framework.position").buildLineIndex(text)
			range = positions.plainRange(text, index, declaration:start(),
				declaration:stop(), env.encoding)
		end
		return {
			name = declaration:name(),
			kind = declaration:isFunction() and SYMBOL_KIND["function"] or SYMBOL_KIND.variable,
			range = range,
			selectionRange = range,
		}
	end

	-- Declarations arrive in source order with their scope depth. `enclosing[depth]` holds
	-- the last symbol seen at that depth, so a declaration one level deeper becomes its
	-- child and one at the same level becomes its sibling.
	---@type lye.lsp.DocumentSymbol[]
	local roots = {}
	---@type table<integer, lye.lsp.DocumentSymbol>
	local enclosing = {}
	for index = 1, result:declarationCount() do
		local declaration = result:declarationAt(index)
		if declaration:qualifier() ~= "label" then
			local depth = declaration:depth()
			local symbol = symbolOf(declaration)
			local parent = enclosing[depth]

			if parent then
				local children = parent.children
				if children then
					children[#children + 1] = symbol
				else
					parent.children = { symbol }
				end
			else
				roots[#roots + 1] = symbol
			end

			enclosing[depth + 1] = symbol
			for deeper = depth + 2, #enclosing do enclosing[deeper] = nil end
		end
	end
	return json.array(roots)
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.DocumentSymbol[]?
function document_symbols.onDocumentSymbol(server, params)
	local uri = params.textDocument?.uri
	if not uri then return nil end

	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document then return nil end
	---@type table<string, lye.Tree>?
	local analyses = server.analysis
	---@type lye.Tree?
	local result = (analyses and analyses[uri]) or views.ensureForFeature(server, uri)
	if not result then return nil end

	local view = packages.view(server, uri)
	local text, index = views.textOf(server, uri)
	local nameTable = server.names
	local names = nameTable and nameTable[uri]
	if not view or not text or not index or not names then return nil end
	return document_symbols.compute({
		names = names, text = view.text, index = view.index, uri = uri,
		encoding = server.server.encoding,
		toRange = function(start, stop) return positions.toRange(server, view.text, view.index, start, stop) end,
	})
end

return document_symbols
