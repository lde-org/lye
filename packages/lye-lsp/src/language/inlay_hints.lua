--[[
	Inlay hints, inline values and their resolves.
]]

local json = require("lye-json")
local position = require("lye-framework.position")
local AST_KIND = require("lye-parser.ast").KIND
local analyzer = require("lye-engine")
local types = require("lye-types")
local TYPE_KIND = types.KIND
local sourceMap = require("lye-lsp.language.source_map")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")

local HINT_LIMIT = 32

local inlay_hints = {}

---@param type integer
---@return string?
local function hintText(type)
	local shown = analyzer.display(type)
	if #shown <= HINT_LIMIT then return shown end
	if shown:sub(1, 1) == "{" then return nil end
	local cut = shown:sub(1, HINT_LIMIT)
	-- A string value keeps its shape: `"a very long messa…"` still reads as a string.
	if shown:sub(1, 1) == '"' then return cut .. '…"' end
	local edge = cut:match("^.*[,;{}]")
	if edge and #edge >= HINT_LIMIT / 2 then return edge .. " …" end
	local word = cut:match("^.*%s")
	return (word or cut) .. "…"
end

--- Whether a declaration's value is written out as a literal a reader can see. A number, a
--- string, a boolean or nil says its own type; a table shape, a call or an expression does not.
---@param tree lye.Tree
---@param node integer?
---@param initializer integer?
local function literalInitializer(tree, node, initializer)
	if node then
		local kind = tree:kind(node)
		if kind == AST_KIND.number or kind == AST_KIND.string or kind == AST_KIND.literal
			or kind == AST_KIND.table then
			-- A table constructor is a shape whose type is the fields written in it. A hint that
			-- clips the shape into a smaller table is worse than none, and one that says `table`
			-- says nothing the initializer did not.
			return true
		end
	end
	if initializer and type(initializer) ~= "number" then
		local kind = initializer:kind()
		if kind == TYPE_KIND.number and initializer:value() ~= nil then return true end
		if kind == TYPE_KIND.boolean and initializer:value() ~= nil then return true end
		if kind == TYPE_KIND["nil"] then return true end
		if kind == TYPE_KIND.extern then
			local name = initializer:name()
			if type(name) == "string" then
				local first, last = name:sub(1, 1), name:sub(-1)
				return (first == '"' or first == "'") and last == first
			end
		end
	end
	return false
end

--- The type a hint shows for a declaration that evolves. The name is written again below, so what
--- it holds then is the type a reader wants; a literal that was one value widens to its base, and
--- `0 | 1` becomes `number` rather than two literals nobody wants to read.
---@param variable lye.engine.Variable
---@param names lye.engine.Result
---@return integer?
local function evolvedHintType(variable, names)
	local offset = variable.declaration:stop()
	if #variable.assignments > 0 then
		local last = variable.assignments[#variable.assignments]
		offset = last.at or offset
	end
	local held = analyzer.typeAt(names, variable, offset)
	return held ~= nil and analyzer.widenLiterals(held) or nil
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.InlayHint[]
function inlay_hints.onInlayHint(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	if not uri or not document then return json.array() end
	-- A document that has only been parsed has no variables yet; analyse it now, the way hover
	-- does, rather than answering no hints for a file nobody has typed in.
	local names = views.featureNames(server, uri, true)
	if not names then return json.array() end

	local view = packages.view(server, uri)
	local text = views.textOf(server, uri)
	if not view or not text then return json.array() end
	local encoding = server.server.encoding
	---@type integer
	local from = 1
	---@type integer
	local to = #text
	local asked = params.range
	if asked then
		from = positions.offsetAt(server, uri, asked.start.line, asked.start.character) or 1
		to = positions.offsetAt(server, uri, asked["end"].line, asked["end"].character) or #text
	end

	local out = json.array()
	local tree = names.parser
	for _, variable in ipairs(analyzer.variables(names)) do
		local declaration = variable.declaration
		local value = declaration:valueIndex()
		-- A function's own declaration is not a name whose type a reader has to guess, and the
		-- hint would land on the `(` of its parameter list.
		local isFunction = value ~= nil and tree:kind(value) == AST_KIND["function"]
		local start, stop = declaration:start(), declaration:stop()
		if not variable.declared and not isFunction and start >= from and stop <= to then
			-- `local x = 0` says its type already; a hint repeating the literal is noise. A name
			-- written again below is not a constant, and its settled type is the useful one.
			local literal = literalInitializer(tree, value, variable.initializer)
			local evolves = #variable.assignments > 0
			local held
			if not (literal and not evolves) then held = evolvedHintType(variable, names) end
			local shown = held and hintText(held) or nil
			-- `local ffi = require("ffi")` with a type that reads `ffi` says nothing: the hint
			-- would be the name written twice.
			if shown == variable.name then shown = nil end
			if shown and shown ~= "unknown" and shown ~= "any" then
				local at = stop + 1
				if view and not view.map:isEmpty() then at = sourceMap.originalAt(view.map, at) end
				local line, character = position.toPosition(view.source, view.sourceIndex, at, encoding)
				out[#out + 1] = {
					position = { line = line, character = character },
					label = ": " .. shown,
					kind = 1,
					paddingLeft = false,
				}
			end
		end
	end
	return out
end

--- Inline values are a debugger's view of a paused program; lye is not a debugger, and an empty
--- answer is the honest one.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function inlay_hints.onInlineValue(server, params)
	return json.array()
end

---@param server lye.Server
---@param params unknown
---@return unknown
function inlay_hints.onCompletionResolve(server, params) return params end

---@param server lye.Server
---@param params unknown
---@return unknown
function inlay_hints.onCodeActionResolve(server, params) return params end

---@param server lye.Server
---@param params unknown
---@return unknown
function inlay_hints.onInlayHintResolve(server, params) return params end

--- Every hint a document's analysis offers, in the analysis text's offsets. This is what the
--- record writer runs; the handler answers from its live analysis.
---@param env lye.ExtractEnv
---@return lye.lsp.InlayHint[]
function inlay_hints.compute(env)
	local names, text = env.names, env.text
	if not names or not text then return {} end
	---@param at integer
	---@return integer line
	---@return integer character
	local function toPosition(at)
		if env.toPosition then
			local line, character = env.toPosition(at)
			if line then return line, character end
		end
		local index = env.index or position.buildLineIndex(text)
		return position.toPosition(text, index, at, env.encoding or position.UTF16)
	end

	local out = {}
	local tree = names.parser
	for _, variable in ipairs(analyzer.variables(names)) do
		local declaration = variable.declaration
		local value = declaration:valueIndex()
		local isFunction = value ~= nil and tree:kind(value) == AST_KIND["function"]
		local stop = declaration:stop()
		if not variable.declared and not isFunction then
			local literal = literalInitializer(tree, value, variable.initializer)
			local evolves = #variable.assignments > 0
			local held
			if not (literal and not evolves) then held = evolvedHintType(variable, names) end
			local shown = held and hintText(held) or nil
			if shown == variable.name then shown = nil end
			if shown and shown ~= "unknown" and shown ~= "any" then
				local line, character = toPosition(stop + 1)
				out[#out + 1] = {
					position = { line = line, character = character },
					label = ": " .. shown,
					kind = 1,
					paddingLeft = false,
				}
			end
		end
	end
	return out
end

return inlay_hints
