--[[
	What a literal Lua pattern says about a string-library call.

	The capture scan is `lye-doc.pattern.read`, so the fused checker and the earlier implementation
	answer the number and kind of captures identically. Only a pattern written at
	the call is read: a runtime pattern text is not static, and guessing from it is the heuristic
	the rewrite exists to remove. The analysis is cached per tree string id, so a loop that calls
	the same literal call site does not scan it again.
]]

local ast = require("lye-parser.ast")
local ops = require("lye-lower.ops")
local types = require("lye-types")
local sig = require("lye-signature")
local patternResults = require("lye-signature.pattern")
local docPattern = require("lye-doc.pattern")

local pattern = {}

local FIND, MATCH, GSUB, GMATCH, FORMAT = 1, 2, 3, 4, 5
local STRING_NAMES = { "find", "match", "gsub", "gmatch", "format" }
local STRING_COUNT = 5
--- The conversions that read their argument as a number; `string.format` raises on any other.
local NUMERIC_CONVERSIONS = {
	d = true, i = true, o = true, u = true, x = true, X = true, c = true,
	e = true, E = true, f = true, F = true, g = true, G = true, a = true, A = true
}

---@class lye.check.StringProbe
---@field ids integer[] kernel id of each string-library function, 0 when absent
---@field generation integer workspace revision the ids were resolved from
---@field holder lye.types.Holder the global-store rewrite holder

---@type table<lye.sig.Workspace, lye.check.StringProbe>
local probes = setmetatable({}, { __mode = "k" })

--- Release the probe holder this workspace registered.
---@param ws lye.sig.Workspace
---@return nil
function pattern.releaseWorkspace(ws)
	local probe = probes[ws]
	if probe ~= nil then
		if probe.holder ~= nil then types.unregisterHolder(probe.holder) end
		probes[ws] = nil
	end
end

--- The string library's functions, resolved by the type they are, exactly as `run.lua`'s
--- `stringLibraryField` resolves a method of a string. A local shadowing `string` gives a
--- different field type, so the ids do not match it.
---@param ctx lye.check.Context
---@return lye.check.StringProbe?
local function stringProbe(ctx)
	local ws = ctx.ws
	local probe = probes[ws]
	if probe ~= nil and probe.generation == ws.revision then return probe end
	local store = ctx.store
	local modules = ws.prelude.modules
	local module = modules and modules.string
	local global = 0
	local ids = {}
	for index = 1, STRING_COUNT do
		local found = module ~= nil and store:fieldOf(module, STRING_NAMES[index] --[[@as string]]) or 0
		if found == 0 then
			if global == 0 then global = sig.globalOf(ws, "string") end
			found = global ~= 0 and store:fieldOf(global, STRING_NAMES[index] --[[@as string]]) or 0
		end
		ids[index] = found
	end
	if probe ~= nil and probe.holder ~= nil then types.unregisterHolder(probe.holder) end
	probe = { ids = ids, generation = ws.revision }
	probe.holder = types.registerHolder(ids, STRING_COUNT)
	probes[ws] = probe
	return probe
end

---@class lye.check.PatternInfo
---@field captures integer
---@field positions boolean[]
---@field infallible boolean it matches for every subject, so it has no absent capture
---@field rows integer[][]? cached answer rows of a call that can fail

---@type table<lye.Tree, table<integer, lye.check.PatternInfo|false>>
local infos = setmetatable({}, { __mode = "k" })

--- The captures of one written pattern, cached by the tree's interned string id.
---@param ctx lye.check.Context
---@param node integer
---@return lye.check.PatternInfo?
local function infoOf(ctx, node)
	local tree = ctx.tree
	if tree == nil or node == 0 or tree:kind(node) ~= ast.KIND.string then return nil end
	local text = tree:value(node)
	if type(text) ~= "string" then return nil end
	local id = require("lye-lower.names").id(text)
	local byTree = infos[tree]
	if byTree == nil then byTree = {}; infos[tree] = byTree end
	local held = byTree[id]
	if held ~= nil then return held or nil end
	local captures, positions, infallible, malformed = docPattern.read(text)
	if malformed then
		byTree[id] = false
		return nil
	end
	held = { captures = captures, positions = positions, infallible = infallible }
	byTree[id] = held
	return held
end

--- The tree node written at argument `index` of a call.
---@param ctx lye.check.Context
---@param instruction integer
---@param index integer
---@return integer
local function argumentNode(ctx, instruction, index)
	local ir = ctx.ir
	local word = ir.argMap[instruction]
	if word == 0 then return 0 end
	local start, length
	if word & ops.LIST_OVERFLOW ~= 0 then
		local at = word & 0x7FFFFFFF
		start, length = ir.overflowStart[at], ir.overflowLen[at]
	else
		start, length = math.floor(word / 256), word % 256
	end
	if length < 2 then return 0 end
	local pairs = math.floor(length / 2)
	local found = 0
	for at = 0, pairs - 1 do
		local node = ir.operands[start + at * 2]
		local held = ir.operands[start + at * 2 + 1]
		if held > index then break end
		found = node
		if held == index then break end
	end
	return found
end

--- Whether this call is one of the string library's pattern calls with a literal pattern.
---@param ctx lye.check.Context
---@param instruction integer
---@param callee integer
---@param argc integer
---@param flags integer
---@return string? subject
---@return lye.check.PatternInfo? info
---@return integer argument the pattern's argument position
local function callPattern(ctx, instruction, callee, argc, flags)
	if callee == 0 then return nil end
	local probe = stringProbe(ctx)
	if probe == nil then return nil end
	local ids = probe.ids
	local subject
	if ids[FIND] ~= 0 and callee == ids[FIND] then subject = "find"
	elseif ids[MATCH] ~= 0 and callee == ids[MATCH] then subject = "match"
	elseif ids[GSUB] ~= 0 and callee == ids[GSUB] then subject = "gsub"
	elseif ids[GMATCH] ~= 0 and callee == ids[GMATCH] then subject = "gmatch"
	end
	if subject == nil then return nil end
	-- The receiver occupies argument 1 in both spellings (`s:match(p)` and `string.match(s, p)`),
	-- so the pattern is argument 2 and the replacement argument 3.
	local at = 2
	if at > argc then return nil end
	local node = argumentNode(ctx, instruction, at)
	local info = infoOf(ctx, node)
	-- `find(s, p, init, true)` is a plain search: it makes no captures, so the pattern text is
	-- not read as a Lua pattern at all.
	if info ~= nil and subject == "find" then
		local plain = at + 2
		if plain <= argc then
			local plainNode = argumentNode(ctx, instruction, plain)
			if plainNode ~= 0 and ctx.tree ~= nil and ctx.tree:kind(plainNode) == ast.KIND.literal
				and ctx.tree:text(plainNode) == "true" then
				info = { captures = 0, positions = {}, infallible = false }
			end
		end
	end
	return subject, info, at
end

pattern.call = callPattern

--- The arguments of a `string.format` call with a literal format that a numeric conversion
--- (`%d`, `%.2f`) cannot read: one that is neither a number nor a string Lua converts to one.
--- A string whose text is not known converts at run time or not, so only literals are judged.
---@param ctx lye.check.Context
---@param instruction integer
---@param callee integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@return integer[]? positions argument positions that cannot be converted
---@return integer[]? nodes the written argument of each position
function pattern.formatMismatches(ctx, instruction, callee, argc, argTypes)
	if callee == 0 or argc < 2 then return nil end
	local probe = stringProbe(ctx)
	if probe == nil or probe.ids[FORMAT] == 0 or callee ~= probe.ids[FORMAT] then return nil end
	local store = ctx.store
	local KIND = types.KIND
	-- The format's literal type is its text, in either spelling (`s:format(...)` too).
	if store:kindOf(argTypes[1]) ~= KIND.stringLiteral then return nil end
	local text = store:textOf(argTypes[1])
	if text == nil then return nil end
	local positions, nodes
	local at = 1
	local position = 1
	while true do
		local start = text:find("%", at, true)
		if start == nil then break end
		local whole, spec = text:match("^(%%[-+ #0]*%d*%.?%d*(.))", start)
		if whole == nil then break end
		local stop = start + #whole
		if spec ~= "%" then
			position = position + 1
			if position > argc then break end
			local held = argTypes[position]
			if NUMERIC_CONVERSIONS[spec] and held ~= 0 then
				local kind = store:kindOf(held)
				local bad
				if kind == KIND.stringLiteral then
					bad = tonumber(store:textOf(held) or "") == nil
				else
					bad = (kind == KIND.boolean or kind == KIND.booleanLiteral or kind == KIND["nil"]
						or kind == KIND.object or kind == KIND.array or kind == KIND.table or kind == KIND.fn)
				end
				if bad then
					positions = positions or {}
					nodes = nodes or {}
					positions[#positions + 1] = position
					nodes[#nodes + 1] = argumentNode(ctx, instruction, position)
				end
			end
		end
		at = stop
	end
	return positions, nodes
end

--- The values a pattern call gives. `find` reports its two positions before the captures,
--- `match` the captures (or the whole match), `gmatch` one iterator returning them, and `gsub`
--- a result and a count.
---@param ctx lye.check.Context
---@param subject string
---@param info lye.check.PatternInfo
---@return integer[] values
function pattern.values(ctx, subject, info)
	return patternResults.values(ctx.store, subject, info)
end

--- The answers a pattern call can give, position-wise: the successful capture types and the
--- failure row (every position nil). The rows are per pattern, so a call site allocates none.
--- `nil` when the call has no failure answer (an infallible pattern, `gsub`, `gmatch`).
---@param ctx lye.check.Context
---@param subject string
---@param info lye.check.PatternInfo
---@return integer[][]? rows
function pattern.rows(ctx, subject, info)
	return patternResults.rows(ctx.store, subject, info)
end

--- The types a `gsub` replacement function is handed: the captures, or the whole match when it
--- makes none. Nil when the call does not hand a function this pattern's captures.
---@param ctx lye.check.Context
---@param info lye.check.PatternInfo
---@return integer[] params
function pattern.params(ctx, info)
	return patternResults.params(ctx.store, info)
end

--- The key a `gsub` table replacement is indexed by: its first capture, or the whole match.
---@param ctx lye.check.Context
---@param info lye.check.PatternInfo
---@return integer
function pattern.tableKey(ctx, info)
	return patternResults.tableKey(ctx.store, info)
end

--- The iterator a `gmatch` call gives when its pattern is not written out: the definitions say
--- the iterator yields strings, and the number of them is the runtime pattern's. A spread string
--- result keeps every loop variable a string instead of `any` past the first two.
---@param ctx lye.check.Context
---@return integer
function pattern.gmatchFallback(ctx)
	return patternResults.gmatchFallback(ctx.store)
end

return pattern
