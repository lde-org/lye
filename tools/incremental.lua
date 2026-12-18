--[[
	The differential oracle for the incremental paths: a warm parse is the cold parse.

	Every corpus file is edited a fixed, seeded number of times — inside a string, a comment, an
	annotation, a function body, a top-level statement, and at each end of the file — and after each
	step the answer a resumed path gives is compared with the answer a fresh one gives:

	  parser     tokens, nodes, declarations, scopes, the table maps and the parse diagnostics
	  lsp        semantic tokens, hover and definition, sampled through the real server

	The parser comparison drives `Parser.resumeAt` directly. The LSP comparison starts one cold
	session per sampled step, and one warm session per sampled step that replays the edits through
	`didChange` up to it, then asks both the same questions; the server derives the resumed span
	from the text itself, so a whole-text change exercises it as well as a ranged one. Set `LSP=0`
	to skip it.

		lde run -C packages/lye-lsp ../../tools/incremental.lua
		STEPS=8 SEED=7 lde run -C packages/lye-lsp ../../tools/incremental.lua
		LSP=0 lde run -C packages/lye-lsp ../../tools/incremental.lua

	A mismatch is written under `/tmp/lye-incremental-failures/` (or the directory named by
	`LYE_INCREMENTAL_FAILURES`) as the source after the edit, the edit that produced it, both
	answers and the first lines they differ on. It is never written inside the repository: a
	checked-out copy of a source there would be scanned by a later `lye check`. Any mismatch exits 1.

	The corpus is the sources of every package, the tools, the assembled definitions, the 2331-line
	benchmark fixture and a set of malformed snippets, so a clean run says the same thing about a
	syntax error as about `language.lua`.
]]
-- Rule 11: raise the trace and mcode limits before loading anything that compiles Lua.
require("lye-lexer.jit")


--- One edit the oracle applies, and what the comparison keeps about it.
---@class lye.IncrementalEdit
---@field category string
---@field start integer
---@field delete integer
---@field text string
---@field from integer? the byte a parser would resume at
---@field source string? the text after the edit
---@field resume string? what `resumeAt` answered, rendered
---@field history lye.IncrementalEdit[]?

---@class lye.IncrementalEntry
---@field name string
---@field text string
---@field uri string

--- One answer a session wrote back, as the protocol sent it.
---@class lye.IncrementalAnswer
---@field id integer|string?
---@field result unknown?
---@field error unknown?

--- One request the oracle asks both sessions, so their ids line up.
---@class lye.IncrementalRequest
---@field jsonrpc string
---@field id integer
---@field method string
---@field params unknown?

---@class lye.IncrementalStep
---@field text string
---@field edit lye.IncrementalEdit
---@field cold table<string, lye.IncrementalAnswer>?
---@field ids lye.IncrementalRequest[]?

local bit = require("bit")
local fs = require("fs")
local json = require("lye-json")
local lexer = require("lye-lexer")
local parser = require("lye-parser")
local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG

local SCRIPT = assert(debug.getinfo(1, "S").source:sub(2))
local TOOLS = assert(SCRIPT:match("^(.*)/[^/]+$"))
local ROOT = os.getenv("LYE_ROOT") or assert(TOOLS:match("^(.*)/tools$"))
-- `lde run` is given the script relative to the package, so the root starts relative too. A
-- `file://` URI and a saved failure both want the same absolute path a second run can read.
if ROOT:sub(1, 1) ~= "/" then
	local pipe = io.popen("cd " .. string.format("%q", ROOT) .. " && pwd -P")
	if pipe then
		local output = pipe:read("*a")
		if type(output) ~= "string" then output = ROOT end
		ROOT = output:gsub("%s+$", "")
		pipe:close()
	end
end
local FAILURES = os.getenv("LYE_INCREMENTAL_FAILURES") or "/tmp/lye-incremental-failures"
local LSP_PACKAGE = ROOT .. "/packages/lye-lsp"
local LSP_FIXTURE = LSP_PACKAGE .. "/tests/fixtures/server.lua"
-- Paths the LSP sessions write while the run is in flight. A pid segment keeps two runs on the
-- same machine from writing each other's frames and cache: a shared file makes one session read
-- half a frame written by the other, which looks like a crash in the server, not a harness bug.
local ffi = require("ffi")
pcall(ffi.cdef, "int getpid(void);")
local PID = tostring(os.time())
do
	local ok, value = pcall(function() return ffi.C.getpid() end)
	if ok and value then PID = tostring(tonumber(value)) end
end
local INPUT = "/tmp/lye-incremental-session-" .. PID .. ".bin"

local SEED = tonumber(os.getenv("SEED")) or 20261024
local STEPS = tonumber(os.getenv("STEPS")) or 6
local FILE_LIMIT = tonumber(os.getenv("FILES")) or 0
local LSP = os.getenv("LSP") ~= "0"
local LSP_FILES = tonumber(os.getenv("LSP_FILES")) or 2
local LSP_STEPS = tonumber(os.getenv("LSP_STEPS")) or 2
local VERBOSE = os.getenv("VERBOSE") == "1"

--- xorshift32, so a run of this file with the same seed edits the same bytes in the same order.
local state = SEED % 0xffffffff
if state == 0 then state = 1 end
local function next()
	state = bit.bxor(state, bit.lshift(state, 13))
	state = bit.bxor(state, bit.rshift(state, 17))
	state = bit.bxor(state, bit.lshift(state, 5))
	return state
end
---@param count integer
local function pick(count)
	if count <= 1 then return 1 end
	local drawn = next()
	return drawn % count + 1
end

---@param path string
---@return string?
local function read(path)
	local handle = io.open(path, "rb")
	if not handle then return nil end
	local text = handle:read("*a")
	handle:close()
	return text
end

---@param path string
local function exists(path)
	local handle = io.open(path, "rb")
	if handle then handle:close() end
	return handle ~= nil
end

--- Every `.lua` under `dir`, sorted, with build output and version control left out.
---@param dir string
---@param pattern string?
---@return string[]
local function sources(dir, pattern)
	local found = {}
	for path in fs.scan(dir, pattern or "**/*.lua", {
		absolute = true,
		followSymlinks = false,
		ignore = function(name) return name == "target" or name == ".git" or name == ".lye" end,
	}) do
		found[#found + 1] = path
	end
	table.sort(found)
	return found
end

---@type { name: string, text: string }[]
local MALFORMED = {
	{ name = "empty", text = "" },
	{ name = "unterminated-string", text = "local s = \"abc\nreturn s\n" },
	{ name = "unterminated-comment", text = "--[[ still open\nlocal x = 1\nreturn x\n" },
	{ name = "unfinished-function", text = "local function f(\n\tlocal x = 1\n" },
	{ name = "stray-end", text = "end\nlocal x = 1\nreturn x\n" },
	{ name = "bad-annotation", text = "---@param\n---@return ???\nlocal function f(x) return x end\nreturn f\n" },
	{ name = "deep-nesting", text = ("local x = " .. ("("):rep(40) .. "1" .. (")"):rep(40) .. "\n") },
	{ name = "long-string-edit", text = "local s = [[\nline\n]]\nreturn s\n" },
}

--- The corpus, each entry carrying its text so an edit can be replayed without the disk.
---@return lye.IncrementalEntry[]
local function corpus()
	---@type lye.IncrementalEntry[]
	local entries = {}
	---@param name string
	---@param text string
	---@param uri string
	local function appendEntry(name, text, uri)
		entries[#entries + 1] = { name = name, text = text, uri = uri }
	end

	for _, path in ipairs(sources(ROOT .. "/packages")) do
		if path:find("/src/", 1, true) and not path:find("/tests/", 1, true) then
			local text = read(path)
			if text then appendEntry(path:sub(#ROOT + 2), text, "file://" .. path) end
		end
	end
	for _, path in ipairs(sources(ROOT .. "/tools")) do
		local text = read(path)
		if text then appendEntry(path:sub(#ROOT + 2), text, "file://" .. path) end
	end

	local fixture = ROOT .. "/editors/vscode/tests/fixtures/benchmark-lde.lua.txt"
	local fixtureText = read(fixture)
	if fixtureText then appendEntry("editors/vscode/tests/fixtures/benchmark-lde.lua.txt", fixtureText, "file://" .. fixture) end

	-- The definitions the analyzer is handed: the built file when the package has one, otherwise
	-- the meta sources the build would have combined (they are already in the packages walk).
	local defs = ROOT .. "/packages/lye-defs/target/lye-defs/defs.lua"
	local defsText = read(defs)
	if defsText then appendEntry("lye-defs (assembled)", defsText, "file://" .. defs) end

	for _, snippet in ipairs(MALFORMED) do
		appendEntry("malformed/" .. snippet.name, snippet.text, "file:///tmp/lye-incremental/" .. snippet.name .. ".lua")
	end

	if FILE_LIMIT > 0 and #entries > FILE_LIMIT then
		---@type lye.IncrementalEntry[]
		local held = {}
		for index = 1, FILE_LIMIT do held[index] = assert(entries[index]) end
		return held
	end
	return entries
end

--- The parse as text, with every field a later pass reads. Node and token indices are part of it:
--- a resumed parse that renumbers what it kept would make every cached node index wrong.
---@param parsed lye.Tree
local function dumpParse(parsed)
	local out = {}
	out[#out + 1] = "root=" .. tostring(parsed:root())
	for index = 1, parsed.tokens.count do
		local token = parsed.tokens.arena[index]
		out[#out + 1] = string.format("T%d|%d|%d|%d|%s", index, token.kind, token.start, token.stop,
			parsed.tokens.texts[token.index] or "")
	end
	--- A list of node ids, written the way the dump always wrote one.
	---@param values integer[]
	local function listOf(values)
		return "{" .. table.concat(values, ",") .. "}"
	end
	--- Every node, by the explicit fields the passes read. The old dump walked the node table; a
	--- node is a row now, so the fields are named here and the flags are asked for.
	for index = 1, parsed:nodeCount() do
		local scalars = {}
		---@param key string
		---@param value unknown
		local function add(key, value)
			if value ~= nil then scalars[#scalars + 1] = key .. "=" .. tostring(value) end
		end
		---@param key string
		---@param flag integer
		local function addFlag(key, flag)
			if parsed:is(index, flag) then scalars[#scalars + 1] = key .. "=true" end
		end
		---@param key string
		---@param count integer
		---@param at fun(at: integer): integer
		local function addList(key, count, at)
			if count < 0 then return end
			local values = {}
			for position = 1, count do values[position] = at(position) end
			scalars[#scalars + 1] = key .. "=" .. listOf(values)
		end

		addFlag("isStatement", AST_FLAG.STATEMENT)
		addFlag("isGrouped", AST_FLAG.GROUPED)
		addFlag("isSafe", AST_FLAG.SAFE)
		addFlag("isMethod", AST_FLAG.METHOD)
		addFlag("isCall", AST_FLAG.CALL)
		addFlag("isDynamic", AST_FLAG.DYNAMIC)
		addFlag("isFunction", AST_FLAG.FUNCTION)
		addFlag("isVariadic", AST_FLAG.VARIADIC)
		addFlag("isArrow", AST_FLAG.ARROW)
		addFlag("isBareArrow", AST_FLAG.BARE_ARROW)
		addFlag("isLocal", AST_FLAG.LOCAL)
		if parsed:is(index, AST_FLAG.PARENS_KNOWN) then
			add("hasParens", parsed:is(index, AST_FLAG.HAS_PARENS))
		end
		addFlag("isNumeric", AST_FLAG.NUMERIC)
		addFlag("isField", AST_FLAG.FIELD)
		add("op", parsed:op(index))
		add("text", parsed:text(index))
		add("callee", parsed:callee(index))
		add("field", parsed:field(index))
		add("name", parsed:nameId(index) ~= 0 and parsed:name(index) or nil)
		add("keyword", parsed:keyword(index))
		add("value", parsed:value(index))
		add("group", parsed:group(index))
		add("left", parsed:left(index))
		add("right", parsed:right(index))
		add("alternative", parsed:alternative(index))
		add("operand", parsed:operand(index))
		add("target", parsed:target(index))
		add("key", parsed:key(index))
		add("body", parsed:body(index))
		add("condition", parsed:condition(index))
		add("fromValue", parsed:fromValue(index))
		add("toValue", parsed:toValue(index))
		add("stepValue", parsed:stepValue(index))
		add("valueIdx", parsed:valueIndex(index))
		add("anchorIdx", parsed:anchorIndex(index))
		add("bodyStart", parsed:bodyStart(index))
		add("bodyStop", parsed:bodyStop(index))
		add("thenStart", parsed:thenStart(index))
		add("thenStop", parsed:thenStop(index))
		add("elseStart", parsed:elseStart(index))
		add("elseStop", parsed:elseStop(index))
		add("inlineReturns", parsed:inlineReturns(index))
		add("inlineReturnsStart", parsed:inlineReturnsStart(index))
		add("inlineReturnsStop", parsed:inlineReturnsStop(index))
		add("inlineVariadic", parsed:inlineVariadic(index))
		add("inlineVariadicStart", parsed:inlineVariadicStart(index))
		add("inlineVariadicStop", parsed:inlineVariadicStop(index))
		add("inlineGenerics", parsed:inlineGenerics(index))
		addList("args", parsed:argCount(index), function(at) return parsed:argAt(index, at) end)
		addList("bodyStatements", parsed:bodyCount(index), function(at) return parsed:bodyAt(index, at) end)
		addList("declarations", parsed:declarationCountAt(index),
			function(at) return parsed:declarationIdAt(index, at) end)
		addList("controlDeclarations", parsed:controlDeclarationCount(index),
			function(at) return parsed:controlDeclarationIdAt(index, at) end)
		addList("targets", parsed:targetCount(index), function(at) return parsed:targetAt(index, at) end)
		addList("assignedValues", parsed:assignedValueCount(index),
			function(at) return parsed:assignedValueAt(index, at) end)
		addList("targetValues", parsed:targetValueCount(index),
			function(at) return parsed:targetValueAt(index, at) end)
		addList("iterators", parsed:iteratorCount(index), function(at) return parsed:iteratorAt(index, at) end)
		addList("thenBody", parsed:thenBodyCount(index), function(at) return parsed:thenBodyAt(index, at) end)
		addList("elseBody", parsed:elseBodyCount(index), function(at) return parsed:elseBodyAt(index, at) end)
		local elseIfs = parsed:elseIfCount(index)
		if elseIfs >= 0 then
			local clauses = {}
			for clause = 1, elseIfs do
				local bodyCount = parsed:elseIfBodyCount(index, clause)
				local bodies = {}
				for at = 1, bodyCount do bodies[at] = parsed:elseIfBodyAt(index, clause, at) end
				clauses[clause] = string.format("%d:%s-%s:%s", parsed:elseIfCondition(index, clause),
					tostring(parsed:elseIfBodyStart(index, clause)),
					tostring(parsed:elseIfBodyStop(index, clause)), listOf(bodies))
			end
			scalars[#scalars + 1] = "elseIfs={" .. table.concat(clauses, ",") .. "}"
		end
		local fields = parsed:fieldCount(index)
		if fields >= 0 then
			local entries = {}
			for position = 1, fields do
				entries[position] = string.format("%s:%s:%s:%s", parsed:fieldKind(index, position),
					tostring(parsed:fieldName(index, position)), tostring(parsed:fieldKey(index, position)),
					tostring(parsed:fieldValue(index, position)))
			end
			scalars[#scalars + 1] = "fields={" .. table.concat(entries, ",") .. "}"
		end
		local children = parsed:childCount(index)
		local childList = ""
		if children >= 0 then
			local values = {}
			for at = 1, children do values[at] = parsed:childAt(index, at) end
			childList = listOf(values)
		end
		local params = {}
		local parameterCount = parsed:parameterCount(index)
		for at = 1, parameterCount do
			local parameter = parsed:declaration(parsed:parameterIdAt(index, at))
			params[#params + 1] = string.format("%s@%d-%d/%s", tostring(parameter:name()),
				parameter:start(), parameter:stop(), tostring(parameter:qualifier()))
		end
		table.sort(scalars)
		out[#out + 1] = string.format("N%d|%s|%d|%d|d%s|p%s|c%s|s%s|a%s", index,
			parsed:kindName(parsed:kind(index)), parsed:start(index), parsed:stop(index),
			tostring(parsed:depth(index)), tostring(parsed:parent(index)),
			childList, table.concat(scalars, ";"), table.concat(params, ","))
	end
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		out[#out + 1] = string.format("D%d|%s|%s|%d|%d|d%s|f%s|i%s|v%s|a%s|n%s|vp%s", index,
			tostring(declaration:name()), tostring(declaration:qualifier()),
			declaration:start(), declaration:stop(), tostring(declaration:depth()),
			tostring(declaration:isFunction()), tostring(declaration:initializer()),
			tostring(declaration:valueIndex()), tostring(declaration:anchorIndex()),
			tostring(declaration:position()), tostring(declaration:valuePosition()))
	end
	for index = 1, parsed:scopeCount() do
		local scope = parsed:scopeAt(index)
		out[#out + 1] = string.format("S%d|%d|%d|d%s|b%s|c%s", index, scope:start(), scope:stop(),
			tostring(scope:depth()), tostring(scope:branch()), tostring(scope:conditionIndex()))
	end
	-- The table literals, by node id, with the maps the old tree kept keyed by table node.
	local tables = {}
	for at = 1, parsed:kindCount(AST_KIND.table) do
		tables[#tables + 1] = parsed:kindAt(AST_KIND.table, at)
	end
	table.sort(tables)
	---@param entries fun(tableId: integer): string[]
	local function keyed(entries)
		local held = {}
		for _, tableId in ipairs(tables) do held[#held + 1] = tostring(tableId) .. ":" .. table.concat(entries(tableId), ",") end
		return table.concat(held, " ")
	end
	---@param count integer
	---@param nameAt fun(at: integer): string
	---@return string[]
	local function sortedEntries(count, nameAt)
		local values = {}
		for at = 1, count do values[#values + 1] = nameAt(at) end
		table.sort(values)
		return values
	end
	out[#out + 1] = "fields=" .. keyed(function(tableId)
		local count = parsed:mapCount(tableId)
		if count < 0 then return {} end
		---@param at integer
		---@return string
		local function fieldAt(at)
			return assert(parsed:mapName(tableId, at)) .. "=" .. tostring(parsed:mapKind(tableId, at))
		end
		return sortedEntries(count, fieldAt)
	end)
	out[#out + 1] = "fieldValues=" .. keyed(function(tableId)
		local count = parsed:mapCount(tableId)
		if count < 0 then return {} end
		---@param at integer
		---@return string
		local function valueAt(at)
			return assert(parsed:mapName(tableId, at)) .. "=" .. tostring(parsed:mapValue(tableId, at))
		end
		return sortedEntries(count, valueAt)
	end)
	out[#out + 1] = "indexes=" .. keyed(function(tableId)
		local count = parsed:elementCount(tableId)
		if count < 0 then return {} end
		local values = {}
		for at = 1, count do values[at] = tostring(parsed:elementAt(tableId, at)) end
		return values
	end)
	local top = {}
	for at = 1, parsed:topLevelCount() do top[at] = parsed:topLevelAt(at) end
	out[#out + 1] = "top=" .. table.concat(top, ",")
	local diagnostics = {}
	for _, entry in ipairs(parsed.diagnostics or {}) do
		diagnostics[#diagnostics + 1] = string.format("%d|%d|%d|%s", entry.start or -1,
			entry.stop or -1, entry.severity or 1, entry.message or "")
	end
	table.sort(diagnostics)
	out[#out + 1] = "diagnostics=" .. table.concat(diagnostics, "\n")
	return table.concat(out, "\n")
end

--- The first lines two dumps differ on, which is what a failure file is for.
---@param expected string
---@param actual string
local function difference(expected, actual)
	local left, right = {}, {}
	for line in (expected .. "\n"):gmatch("([^\n]*)\n") do left[#left + 1] = line end
	for line in (actual .. "\n"):gmatch("([^\n]*)\n") do right[#right + 1] = line end
	local out = {}
	for index = 1, math.max(#left, #right) do
		if left[index] ~= right[index] then
			out[#out + 1] = string.format("%d\n  expected: %s\n  actual:   %s", index,
				left[index] or "<missing>", right[index] or "<missing>")
			if #out >= 8 then break end
		end
	end
	return table.concat(out, "\n")
end

local failures = 0
local failureIndex = 0

---@param kind string
---@param entry lye.IncrementalEntry
---@param step integer
---@param edit lye.IncrementalEdit
---@param expected string
---@param actual string
local function fail(kind, entry, step, edit, expected, actual)
	failures += 1
	failureIndex += 1
	local slug = entry.name:gsub("[^%w]+", "-"):sub(1, 48)
	local dir = string.format("%s/%03d-%s-%s", FAILURES, failureIndex, kind, slug)
	os.execute("mkdir -p " .. string.format("%q", dir))
	---@param name string
	---@param text string
	local function write(name, text)
		local handle = assert(io.open(dir .. "/" .. name, "wb"))
		handle:write(text)
		handle:close()
	end
	write("source.lua", edit.source or entry.text)
	local history = { "history:" }
	for index, held in ipairs(edit.history or {}) do
		history[#history + 1] = string.format("  %d %s from=%d delete=%d insert=%q", index,
			held.category, held.from or 0, held.delete or 0, held.text or "")
	end
	write("case.txt", table.concat({
		"kind: " .. kind,
		"file: " .. entry.name,
		"step: " .. step,
		"category: " .. edit.category,
		"from: " .. (edit.from or 0),
		"delete: " .. edit.delete,
		"insert: " .. string.format("%q", edit.text),
		"resume: " .. tostring(edit.resume),
		table.concat(history, "\n"),
		"",
	}, "\n"))
	write("expected.txt", expected)
	write("actual.txt", actual)
	write("diff.txt", difference(expected, actual))
	print(string.format("MISMATCH %s %s step %d (%s) -> %s", kind, entry.name, step, edit.category, dir))
end

local categories = { "string", "comment", "annotation", "body", "top", "start", "end" }
local used = {}
for _, name in ipairs(categories) do used[name] = 0 end

--- Tokens of one lexical kind, by arena index.
---@param parsed lye.Tree
---@param kind integer
---@return integer[]
local function tokensOf(parsed, kind)
	local found = {}
	for index = 1, parsed.tokens.count do
		if parsed.tokens.arena[index].kind == kind then found[#found + 1] = index end
	end
	return found
end

--- Insert, delete or replace inside the region of one category. `from` is the byte a parser would
--- resume at: the start of the text the edit changed.
---@param category string
---@param parsed lye.Tree
---@param text string
---@param action integer 1 insert, 2 delete, 3 replace
---@param category string
---@param parsed lye.Tree
---@param text string
---@param action integer
---@return lye.IncrementalEdit?
local function choose(category, parsed, text, action)
	---@param start integer
	---@param delete integer
	---@param inserted string
	---@return lye.IncrementalEdit
	local function edit(start, delete, inserted)
		return { category = category, start = start, delete = delete, text = inserted }
	end

	if category == "string" or category == "comment" then
		local kind = category == "string" and lexer.KIND.string or lexer.KIND.comment
		local found = tokensOf(parsed, kind)
		if #found == 0 then return nil end
		local token = parsed.tokens.arena[found[pick(#found)]]
		if token.stop - token.start < 2 then return nil end
		local start = token.start + 2
		if start > token.stop then return nil end
		if action == 1 then return edit(start, 0, category == "string" and "x" or " note") end
		if action == 2 then return edit(start, 1, "") end
		return edit(start, 1, category == "string" and "y" or "!")
	end

	if category == "annotation" then
		local found = tokensOf(parsed, lexer.KIND.comment)
		local candidates = {}
		for _, index in ipairs(found) do
			local token = parsed.tokens.arena[index]
			local body = text:sub(token.start, token.stop)
			local tag = body:match("^%-%-%-@([%a_]+)")
			if tag then candidates[#candidates + 1] = { token = token, tag = tag } end
		end
		if #candidates == 0 then return nil end
		local held = assert(candidates[pick(#candidates)])
		-- `---@tag`: four bytes of `---@`, then the tag itself.
		local at = held.token.start + 4
		if action == 1 then return edit(at + #held.tag, 0, " ") end
		if action == 2 then return edit(at, 1, "") end
		return edit(at, #held.tag, "type")
	end

	if category == "body" then
		-- Statements of a function body are emitted as depth-1 nodes, not under the function node:
		-- the kind is what says a statement, the depth what says it is inside a block.
		local statements = {
			[AST_KIND.localName] = true, [AST_KIND.assignment] = true,
			[AST_KIND.returnStmt] = true, [AST_KIND.call] = true, [AST_KIND["if"]] = true,
			[AST_KIND["while"]] = true, [AST_KIND.forLoop] = true,
			[AST_KIND["repeat"]] = true, [AST_KIND.doBlock] = true,
		}
		local functions = {}
		for at = 1, parsed:kindCount(AST_KIND["function"]) do
			local id = parsed:kindAt(AST_KIND["function"], at)
			functions[#functions + 1] = { start = parsed:start(id), stop = parsed:stop(id) }
		end
		---@type integer[]
		local candidates = {}
		for id = 1, parsed:nodeCount() do
			local kind = parsed:kind(id)
			if parsed:depth(id) > 0 and statements[kind] then
				local start, stop = parsed:start(id), parsed:stop(id)
				for _, fn in ipairs(functions) do
					if start > fn.start and stop <= fn.stop then
						candidates[#candidates + 1] = start
						break
					end
				end
			end
		end
		if #candidates == 0 then return nil end
		local start = assert(candidates[pick(#candidates)])
		if action == 1 then return edit(start, 0, "-- probe\n\t") end
		if action == 2 then return edit(start, math.min(2, #text - start + 1), "") end
		return edit(start, math.min(4, #text - start + 1), "-- r")
	end

	if category == "top" then
		local count = parsed:topLevelCount()
		if count == 0 then return nil end
		local node = parsed:topLevelAt(pick(count))
		if not node then return nil end
		local start, stop = parsed:start(node), parsed:stop(node)
		if action == 1 then return edit(start, 0, "-- top\n") end
		if action == 2 then return edit(start, math.min(2, stop - start + 1), "") end
		return edit(start, math.min(3, stop - start + 1), "-- t")
	end

	if category == "start" then
		if #text == 0 and action == 2 then return nil end
		if action == 1 then return edit(1, 0, "-- head\n") end
		if action == 2 then return edit(1, 1, "") end
		return edit(1, math.min(2, #text), "-- h")
	end

	-- The end of the file: a position after the last byte, or the last byte itself for a delete.
	if action == 1 then return edit(#text + 1, 0, "\n-- tail\n") end
	if #text == 0 then return nil end
	if action == 2 then return edit(#text, 1, "") end
	return edit(#text - 1, math.min(2, #text), "\n-- e\n")
end

--- Apply an edit at a byte span, 1-based and inclusive.
---@param text string
---@param edit lye.IncrementalEdit
local function apply(text, edit)
	return text:sub(1, edit.start - 1) .. edit.text .. text:sub(edit.start + edit.delete)
end

--- A position an editor would send for a byte offset, for ASCII lines only — the encoding of a
--- non-ASCII line is a client detail this oracle does not need to reproduce.
---@param text string
---@param offset integer
local function positionOf(text, offset)
	local before = text:sub(1, offset - 1)
	local _, newlines = before:gsub("\n", "\n")
	local lineStart = tonumber(before:match(".*()\n")) or 0
	local lineText = text:sub(lineStart + 1, (text:find("\n", lineStart + 1, true) or #text + 1) - 1)
	if lineText:find("[\128-\255]") then return nil end
	return { line = newlines, character = offset - 1 - lineStart }
end

--- Sampled identifier positions, spread over the file, for hover and definition.
---@param text string
---@param limit integer
local function probePositions(text, limit)
	local tokens = lexer.tokenize(text)
	local found = {}
	for index = 1, tokens.count do
		local token = tokens.arena[index]
		if token.kind == lexer.KIND.name and token.stop > token.start then
			local position = positionOf(text, token.start)
			if position then found[#found + 1] = position end
		end
	end
	local held = {}
	if #found == 0 then return held end
	for index = 1, math.min(limit, #found) do
		held[#held + 1] = found[math.floor((index - 1) * #found / math.min(limit, #found)) + 1]
	end
	return held
end

---@param value unknown
local function frame(value)
	local body = json.encode(value)
	return "Content-Length: " .. #body .. "\r\n\r\n" .. body
end

--- Play one server session: the framed requests written, the server run over them, the results
--- back by id. A server that crashes yields whatever it wrote, and the comparison reports it.
---@param frames string[]
---@param cache string
---@return table<string, lye.IncrementalAnswer>
---@return string
local function session(frames, cache)
	local handle = assert(io.open(INPUT, "wb"))
	for _, bytes in ipairs(frames) do handle:write(bytes) end
	handle:close()
	local command = string.format(
		"cd %q && LYE_CACHE_DIR=%q lde run -C %q tests/fixtures/server.lua < %q 2>/dev/null",
		ROOT, cache, LSP_PACKAGE, INPUT)
	local pipe = assert(io.popen(command))
	local output = pipe:read("*a")
	pipe:close()

	local byId, at = {}, 1
	while true do
		local _, stop = output:find("\r\n\r\n", at, true)
		if not stop then break end
		local length = tonumber(output:sub(at, stop - 4):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
		if not length then break end
		local ok, message = pcall(json.decode, output:sub(stop + 1, stop + length))
		-- Only answers are keyed by id: the server asks its own requests too (a token refresh), and
		-- its id space is independent of the client's, so one must not shadow the other.
		if ok and type(message) == "table" and message.id ~= nil and message.method == nil then
			byId[tostring(message.id)] = message
		end
		at = stop + 1 + length
	end
	return byId, output
end

--- A deterministic rendering of a response, so two sessions that said the same thing compare equal.
local canonical

---@param value table<unknown, unknown>
local function canonicalTable(value)
	local keys = {}
	for key in pairs(value) do keys[#keys + 1] = key end
	---@param left unknown
	---@param right unknown
	table.sort(keys, function(left, right) return tostring(left) < tostring(right) end)
	local out = { "{" }
	for _, key in ipairs(keys) do
		out[#out + 1] = tostring(key) .. "=" .. canonical(value[key])
		out[#out + 1] = ","
	end
	out[#out + 1] = "}"
	return table.concat(out)
end

---@param value unknown
function canonical(value)
	local kind = type(value)
	if kind ~= "table" then return kind .. ":" .. tostring(value) end
	return canonicalTable(value)
end

--- What the editor asks for at one point in a text. The ids come from the step, so the cold and
--- the warm session ask the same questions with the same numbers and the answers line up.
---
--- The colour is asked twice: immediately, which the server may answer from the syntax pass, and
--- again after a diagnostic pull, which is not a passive request, so the second token answer is the
--- refined one. Both are compared, so the syntax pass and the refinement it is patched into are
--- held to the cold answer alike.
---@param uri string
---@param text string
---@param step integer
---@return table<string, unknown>[] messages
---@return lye.IncrementalRequest[] compared
local function asks(uri, text, step)
	local base = step * 100
	---@param id integer
	---@param method string
	---@param extra table<string, unknown>?
	---@return lye.IncrementalRequest
	local function ask(id, method, extra)
		local params = { textDocument = { uri = uri } }
		if extra ~= nil then
			for key, value in pairs(extra) do params[key] = value end
		end
		return { jsonrpc = "2.0", id = id, method = method, params = params }
	end
	---@type table<string, unknown>[]
	local messages = { ask(base + 1, "textDocument/semanticTokens/full") }
	local value = 1
	-- The first hover/definition answers are compared as they come: they are the answers a reader
	-- gets before the body pass has run, and they must agree with the cold session's.
	for _, position in ipairs(probePositions(text, 5)) do
		value += 1
		messages[#messages + 1] = ask(base + value, "textDocument/hover", { position = position })
		value += 1
		messages[#messages + 1] = ask(base + value, "textDocument/definition", { position = position })
	end
	-- A diagnostic pull is not passive: the engine checks the document before it answers, so the
	-- second token answer is the refined one. Its findings are compared; its report identity is
	-- not, because it carries the document version, which differs between a cold open and a
	-- session that replayed the edits. A mismatch is a real difference: the two cases a change
	-- used to keep (a class field the new text no longer declares, and an `unused-local` finding
	-- the new text no longer earns) are compared like every other answer, and the steps that used
	-- to hit them are the ones this check samples.
	messages[#messages + 1] = ask(base + 90, "textDocument/diagnostic")
	messages[#messages + 1] = ask(base + 91, "textDocument/semanticTokens/full")
	---@type lye.IncrementalRequest[]
	local compared = {}
	for _, message in ipairs(messages) do
		---@cast message lye.IncrementalRequest
		if message.id ~= nil then compared[#compared + 1] = message end
	end
	return messages, compared
end

--- What an answer is compared by. A diagnostic report's resultId and kind carry the document
--- version, which differs between a cold open and a session that replayed the edits; the findings
--- themselves are what the two sessions must agree on. A diagnostic list is a set: the order two
--- sessions append the same findings in is not part of the answer, so it is sorted away.
---@param answer lye.IncrementalAnswer?
---@param method string
---@return unknown
local function comparedValue(answer, method)
	local result = answer ~= nil and answer.result or nil
	if method == "textDocument/diagnostic" and type(result) == "table" then
		local items = result.items
		if type(items) ~= "table" then return nil end
		local sorted = {}
		for index, item in ipairs(items) do sorted[index] = canonical(item) end
		table.sort(sorted)
		return table.concat(sorted, "\n")
	end
	return result
end

local lspChecks, lspMismatches, lspSkipped = 0, 0, nil
local sourcesMoved = false

--- The sources an LSP session executes: each package's `target/` links name its `src/`, and the
--- definitions and the tool are read from the same tree. A file that moved between the cold and
--- warm session is a different server, and a difference between their answers is not an answer.
---@return string
local function serverSources()
	local parts = {}
	-- Only the files a session executes: a package's `src/` and the fixture server. Scanned
	-- through their sources rather than `target/`, whose links a build may replace without
	-- changing a line the server runs.
	for _, dir in ipairs({ ROOT .. "/packages" }) do
		for path in fs.scan(dir, "**/*.lua", { absolute = true }) do
			if path:find("/src/", 1, true) ~= nil or path:find("/tests/fixtures/server.lua", 1, true) ~= nil then
				local stat = fs.stat(path)
				if stat ~= nil then
					parts[#parts + 1] = path .. ":" .. tostring(stat.size) .. ":" .. tostring(stat.modifyTime)
				end
			end
		end
	end
	table.sort(parts)
	table.sort(parts)
	return table.concat(parts, "\n")
end

--- One cold session per sampled step and one warm session per sampled step that replays the edits
--- leading to it; the answers have to agree. A mismatch is reported through the same failure
--- directory as the other paths.
---
--- The warm session stops at the sampled step instead of applying every edit first: a request is
--- answered for the version its editor held when it wrote the request, and a token request written
--- before later edits is correctly answered `ContentModified` rather than with tokens. A single
--- session that had already received the rest of the sequence would have no comparable answer for
--- the steps it passed, so the replay session is the one that keeps the comparison.
---@param entry lye.IncrementalEntry
---@param steps lye.IncrementalStep[]
---@param sampled integer[]
---@param cache string
---@param sourcesAtStart string
local function lspCase(entry, steps, sampled, cache, sourcesAtStart)
	local base = { jsonrpc = "2.0", id = 1, method = "initialize", params = { capabilities = {
		workspace = { semanticTokens = { refreshSupport = true } },
	} } }
	local exit = { jsonrpc = "2.0", method = "exit" }

	---@param uri string
	---@param text string
	---@param version integer
	---@return string
	local function didOpen(uri, text, version)
		return frame({
			jsonrpc = "2.0", method = "textDocument/didOpen",
			params = { textDocument = { uri = uri, languageId = "lua", version = version, text = text } },
		})
	end

	---@param step lye.IncrementalStep
	---@param index integer
	---@return string
	local function didChange(step, index)
		return frame({
			jsonrpc = "2.0", method = "textDocument/didChange",
			params = {
				textDocument = { uri = entry.uri, version = index + 1 },
				contentChanges = { { text = step.text } },
			},
		})
	end

	for _, step in ipairs(sampled) do
		local current = assert(steps[step])
		local messages, compared = asks(entry.uri, current.text, step)
		local frames = { frame(base), didOpen(entry.uri, current.text, 1) }
		for _, message in ipairs(messages) do frames[#frames + 1] = frame(message) end
		frames[#frames + 1] = frame(exit)
		current.cold = session(frames, cache)
		current.ids = compared
	end

	for _, step in ipairs(sampled) do
		local current = assert(steps[step])
		---@type string[]
		local frames = { frame(base), didOpen(entry.uri, entry.text, 1) }
		for index = 1, step do frames[#frames + 1] = didChange(assert(steps[index]), index) end
		local messages = asks(entry.uri, current.text, step)
		for _, message in ipairs(messages) do frames[#frames + 1] = frame(message) end
		---@type lye.IncrementalRequest[]
		local ids = current.ids or {}
		frames[#frames + 1] = frame(exit)
		local warm = session(frames, cache)

		local cold = current.cold or {}
		for _, request in ipairs(ids) do
			local key = tostring(request.id)
			local expected = canonical(comparedValue(cold[key], request.method))
			local actual = canonical(comparedValue(warm[key], request.method))
			lspChecks += 1
			if expected ~= actual then
				if serverSources() ~= sourcesAtStart then
					print(string.format(
						"incremental: the server sources changed during the run; %s step %d compared two different builds, not two timings",
						entry.name, step))
					sourcesMoved = true
				else
				lspMismatches += 1
				local history = {}
				for index = 1, step do history[#history + 1] = assert(steps[index]).edit end
				fail("lsp", entry, step, {
					category = "lsp", start = 0, from = 0, delete = 0, text = "", resume = nil,
					source = current.text, history = history,
				}, expected, actual)
				end
			end
		end
	end
end

--- Run the LSP sample: the benchmark fixture and one tool, touched at a couple of steps.
---@param entries lye.IncrementalEntry[]
---@param sequences table<string, lye.IncrementalStep[]>
local function lsp(entries, sequences)
	if not LSP then
		lspSkipped = "LSP=0"
		return
	end
	if not exists(LSP_FIXTURE) then
		lspSkipped = "tests/fixtures/server.lua is absent"
		return
	end
	local chosen = {}
	for _, entry in ipairs(entries) do
		if #chosen >= LSP_FILES then break end
		if entry.name:find("benchmark%-lde%.lua$") or entry.name == "tools/incremental.lua" then
			chosen[#chosen + 1] = entry
		end
	end
	if #chosen == 0 then
		lspSkipped = "no sampled corpus file"
		return
	end

	local cache = "/tmp/lye-V-incremental-lsp-" .. PID
	os.execute("rm -rf " .. string.format("%q", cache))
	local sourcesAtStart = serverSources()
	for _, entry in ipairs(chosen) do
		local steps = sequences[entry.name]
		if steps then
			local sampled = {}
			local stride = math.max(1, math.floor(#steps / LSP_STEPS))
			for index = stride, #steps, stride do
				if #sampled < LSP_STEPS then sampled[#sampled + 1] = index end
			end
			if #sampled == 0 then sampled[1] = 1 end
			if VERBOSE then print("lsp sampled: " .. entry.name .. " steps " .. table.concat(sampled, ",")) end
			lspCase(entry, steps, sampled, cache, sourcesAtStart)
		end
	end
end

local entries = corpus()
---@type table<string, lye.IncrementalStep[]>
local sequences = {}
local checks, resumedParser = 0, 0

os.execute("rm -rf " .. string.format("%q", FAILURES))
os.execute("mkdir -p " .. string.format("%q", FAILURES))

local startedAt = os.clock()
for fileIndex, rawEntry in ipairs(entries) do
	local entry = assert(rawEntry) --[[@as lye.IncrementalEntry ]]
	local text = entry.text
	---@type lye.IncrementalStep[]
	local steps = {}
	---@type lye.IncrementalEdit[]
	local history = {}

	for step = 1, STEPS do
		local action = (step - 1) % 3 + 1
		-- The tree of the text as it stands, which is where an edit inside a string, a function or
		-- a statement is found.
		local before = parser.new(text):parse()
		---@type lye.IncrementalEdit?
		local edit
		for offset = 0, #categories - 1 do
			local category = categories[(fileIndex + step + offset - 1) % #categories + 1]
			edit = choose(category, before, text, action)
			if edit and edit.start >= 1 and edit.start <= #text + 1
				and edit.delete <= #text - edit.start + 1 then
				break
			end
			edit = nil
		end
		if not edit then break end

		local edited = apply(text, edit)
		edit.from = edit.start
		edit.source = edited
		history[#history + 1] = edit
		edit.history = history
		used[edit.category] = (used[edit.category] or 0) + 1
		checks += 1

		-- A resume is single-use: `Parser.new` writes the kept nodes and the new ones into the
		-- tables it was handed, so the analyzer's warm run and the parser's get one each.
		local resume = parser.resumeAt and parser.resumeAt(before, edit.from) or nil
		edit.resume = resume and ("from=" .. resume.from) or "nil"
		local cold = parser.new(edited):parse()

		-- The parser: keep what is before the edit and compare with a fresh parse of the result.
		if resume then
			local pristine = parser.new(text):parse()
			local held = parser.resumeAt(pristine, edit.from)
			if held then
				resumedParser += 1
				local warm = parser.new(edited, held):parse()
				local left, right = dumpParse(cold), dumpParse(warm)
				if left ~= right then fail("parser", entry, step, edit, left, right) end
			end
		end

		steps[#steps + 1] = { text = edited, edit = edit }
		text = edited
		if VERBOSE then
			print(string.format("%-56s step %d %-10s %s", entry.name, step, edit.category, edit.resume))
		end
	end
	sequences[entry.name] = steps
end

lsp(entries, sequences)

local elapsed = os.clock() - startedAt
print(string.format(
	"incremental: %d files, %d steps, %d parser resumes, %d LSP checks, %.2fs",
	#entries, checks, resumedParser, lspChecks, elapsed))
print("categories: " .. table.concat((function()
	local held = {}
	for _, name in ipairs(categories) do held[#held + 1] = name .. "=" .. tostring(used[name] or 0) end
	return held
end)(), " "))
if lspSkipped then print("lsp warm: skipped (" .. lspSkipped .. ")") end
print(string.format("mismatches: %d", failures))
if sourcesMoved then
	print("incremental: the server sources changed during the LSP sample; run it on a quiet tree")
	os.exit(1)
end
if failures > 0 then
	print("failures saved under " .. FAILURES)
	os.exit(1)
end
os.exit(0)
