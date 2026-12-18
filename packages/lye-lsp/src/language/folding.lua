--[[
	Folding and selection ranges.
]]

local ffi = require("ffi")
local position = require("lye-framework.position")
local json = require("lye-json")
local KIND = require("lye-lexer").KIND
local sourceMap = require("lye-lsp.language.source_map")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local folding = {}

---@param env lye.ExtractEnv
---@param from integer
---@param to integer
---@return integer startLine
---@return integer endLine
local function linesOf(env, from, to)
	if env.toPosition then
		local startLine = select(1, env.toPosition(from))
		local endLine = select(1, env.toPosition(to))
		if startLine and endLine then return startLine, endLine end
	end
	local text = assert(env.text)
	local index = env.index or position.buildLineIndex(text)
	local encoding = env.encoding or position.UTF16
	local startLine = select(1, position.toPosition(text, index, from, encoding))
	local endLine = select(1, position.toPosition(text, index, to, encoding))
	return startLine, endLine
end

--- Every folding range of a file, in the reader's line numbers.
---@param env lye.ExtractEnv
---@return lye.lsp.FoldingRange[]
function folding.compute(env)
	local names = env.names
	if not names or not env.text then return {} end
	local result = names.parser
	local out, seen = {}, {}
	---@param from integer
	---@param to integer
	---@param kind string
	local function addFoldRange(from, to, kind)
		local startLine, endLine = linesOf(env, from, to)
		if endLine and startLine and endLine > startLine then
			local key = startLine .. ":" .. endLine
			if not seen[key] then
				seen[key] = true
				out[#out + 1] = { startLine = startLine, endLine = endLine, kind = kind }
			end
		end
	end

	for at = 1, result:scopeCount() do
		local scope = result:scopeAt(at)
		addFoldRange(scope:start(), scope:stop(), "region")
	end

	-- A run of comment lines is one folding range, which is what a doc block is.
	local runStart
	for at = 1, result.tokens.count do
		local token = result.tokens.arena[at]
		if token.kind == KIND.comment then
			if not runStart then runStart = token.start end
			local next_ = result.tokens.arena[at + 1]
			if not next_ or next_.kind ~= KIND.comment then
				addFoldRange(runStart or token.start, token.stop, "comment")
				runStart = nil
			end
		else
			runStart = nil
		end
	end
	return out
end

--- Every syntax node's span, packed as uint32 start/stop pairs. The selection-range query reads
--- this to walk the chain of syntax around a position; it is written with the record so a clean
--- file needs no parse at query time.
---@param env lye.ExtractEnv
---@return string bytes
function folding.nodes(env)
	local names = env.names
	if not names then return "" end
	local result = names.parser
	local count = result:nodeCount()
	local buffer = ffi.new("uint32_t[?]", math.max(count * 2, 1))
	for id = 1, count do
		buffer[(id - 1) * 2] = result:start(id)
		buffer[(id - 1) * 2 + 1] = result:stop(id)
	end
	return ffi.string(buffer, count * 8)
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.FoldingRange[]
function folding.onFoldingRange(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	local analyses = server.analysis
	local result = analyses and uri and analyses[uri]
	if not uri or not document or not result then return json.array() end

	local view = packages.view(server, uri)
	local text, index = views.textOf(server, uri)
	if not view or not text or not index then return json.array() end
	local encoding = server.server.encoding
	local out, seen = json.array(), {}
	---@param from integer
	---@param to integer
	---@param kind string
	local function addFoldRange(from, to, kind)
		local source, sourceIndex = text, index
		if not view.map:isEmpty() then
			-- A folding range is a pair of lines in the editor's text, so the span an analysis
			-- reports travels back before it is read as lines.
			from, to = sourceMap.originalRange(view.map, from, to)
			source, sourceIndex = view.source, view.sourceIndex
		end
		local startLine = select(1, position.toPosition(source, sourceIndex, from, encoding))
		local endLine = select(1, position.toPosition(source, sourceIndex, to, encoding))
		if endLine > startLine then
			local key = startLine .. ":" .. endLine
			if not seen[key] then
				seen[key] = true
				out[#out + 1] = { startLine = startLine, endLine = endLine, kind = kind }
			end
		end
	end

	for at = 1, result:scopeCount() do
		local scope = result:scopeAt(at)
		addFoldRange(scope:start(), scope:stop(), "region")
	end

	-- A run of comment lines is one folding range, which is what a doc block is.
	local runStart
	for at = 1, result.tokens.count do
		local token = result.tokens.arena[at]
		if token.kind == KIND.comment then
			if not runStart then runStart = token.start end
			local next_ = result.tokens.arena[at + 1]
			if not next_ or next_.kind ~= KIND.comment then
				-- The guard above is what makes this the run's start, or this token when the run
				-- begins here; the read stays optional only because the name is cleared below.
				addFoldRange(runStart or token.start, token.stop, "comment")
				runStart = nil
			end
		else
			runStart = nil
		end
	end
	return out
end

--- Selection ranges: the chain of expressions and blocks containing a position, innermost first.
---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.SelectionRange[]
function folding.onSelectionRange(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	local analyses = server.analysis
	local result = analyses and uri and analyses[uri]
	if not uri or not document or not result then return json.array() end

	local text, index = views.textOf(server, uri)
	local out = json.array()
	for _, where in ipairs(params.positions or {}) do
		local offset = positions.offsetAt(server, uri, where.line, where.character)
		if not offset or not text or not index then return out end
		local held = {} ---@type integer[]
		for id = 1, result:nodeCount() do
			if result:start(id) <= offset and offset <= result:stop(id) then held[#held + 1] = id end
		end
		-- Outermost first, so each range can be written as the parent of the one inside it.
		table.sort(held, function(left, right)
			if result:start(left) ~= result:start(right) then
				return result:start(left) < result:start(right)
			end
			return result:stop(left) > result:stop(right)
		end)

		local range
		for _, node in ipairs(held) do
			local mine = positions.toRange(server, text, index, result:start(node), result:stop(node))
			range = { range = mine, parent = range }
		end
		out[#out + 1] = range or { range = positions.toRange(server, text, index, offset, offset) }
	end
	return out
end

return folding
