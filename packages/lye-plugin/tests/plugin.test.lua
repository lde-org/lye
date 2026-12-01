--[[
	Tests for the plugin system: the edits a plugin answers with, the map that carries an answer
	back to the text an editor holds, and what a plugin that misbehaves costs.
]]

local test = require("lde-test")
local fs = require("fs")
local source = require("lye-plugin.source")
local plugin = require("lye-plugin")
local doc = require("lye-doc")
local types = require("lye-doc.type")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local WORK = SCRATCH .. "/plugin-fixture"

---@param path string
---@param content string
local function write(path, content)
	local dir = path:match("^(.*)/[^/]+$")
	fs.mkdirAll(dir)
	local handle = assert(io.open(path, "wb"))
	handle:write(content)
	handle:close()
end

---@return string[]
---@return fun(message: string)
local function collecting()
	local said = {}
	return said, function(message) said[#said + 1] = message end
end

--- Where a plugin named rather than pathed comes from, as a package's own resolution answers: a
--- file laid out the way lde links a dependency into `target/`.
---@param name string
local function resolve(name)
	local path = WORK .. "/" .. name .. ".lua"
	local handle = io.open(path, "rb")
	if not handle then return nil end
	handle:close()
	return path
end

---@param specs lye.plugin.Spec[]
local function namesOf(specs)
	local out = {}
	for _, spec in ipairs(specs) do out[#out + 1] = spec.name end
	return table.concat(out, " ")
end

---@param said string[]
---@param piece string
local function about(said, piece)
	for _, message in ipairs(said) do
		if message:find(piece, 1, true) then return message end
	end
end

test.it("asks a plugin for navigation and code actions", function()
	local specs = { plugin.spec({
		hover = function(context)
			---@cast context lye.plugin.NavigationContext
			return "value at " .. context.offset
		end,
		definition = function() return { uri = "file:///decl.lua", from = 1, to = 4 } end,
		references = function() return { { from = 1, to = 4 }, { from = 9, to = 12 } } end,
		codeAction = function() return { { title = "Rewrite it", kind = "quickfix" } } end,
	}, "dialect", function() end) }
	local context = { uri = "file:///x.toy", offset = 7 } --[[@as lye.plugin.NavigationContext]]
	test.equal(plugin.hover(specs, context), "value at 7")
	local definition, name = plugin.definition(specs, context)
	test.equal(name, "dialect")
	test.equal(definition and definition.from, 1)
	test.equal(#plugin.references(specs, context), 2)
	local actions = plugin.codeActions(specs, context)
	---@cast actions { title: string }[]
	test.equal(#actions, 1)
	test.equal(actions[1].title, "Rewrite it")
end)

test.it("hands back the document itself when a plugin has nothing to say", function()
	local map = source.lower("local x = 1\n", {})
	test.equal(map.text, "local x = 1\n")
	test.equal(map:isEmpty(), true, "nothing moved")
	test.equal(map:toLowered(5), 5, "and a position is where it was")
	local from, to = map:toOriginal(5)
	test.equal(from, 5)
	test.equal(to, 5)
end)

test.it("reads the text a plugin lowered, and carries an answer back", function()
	-- A statement of another language, compiled: what lye reads is Lua, and what the editor holds
	-- is the line the reader wrote.
	local original = "x = 1\nprint(y)\n"
	local map = source.lower(original, {
		{ from = 1, to = 6, text = "local x = 1" },
	})
	test.equal(map.text, "local x = 1\nprint(y)\n", "the lowered text is what lye reads")
	test.equal(map:toLowered(1), 1, "the start of the statement is the start of it")
	test.equal(map:toLowered(15), 21, "text after it keeps its own place, moved by what was added")
	test.equal(map:toLowered(4), 1, "a position inside what was replaced is where the new text is")

	local from, to = map:toOriginal(13)
	test.equal(from, 7, "an offset in material no edit covers is itself, moved back")
	test.equal(to, 7)
	from, to = map:toOriginal(8)
	test.equal(from, 1, "and text the plugin wrote answers with the line it replaced")
	test.equal(to, 5)

	-- What the analysis reports inside the lowered text is pointed at the line the reader wrote.
	from, to = map:toOriginalRange(7, 9)
	test.equal(from, 1)
	test.equal(to, 5)
	from, to = map:toOriginalRange(13, 18)
	test.equal(from, 7, "text no replacement covers maps to itself")
	test.equal(to, 12)
end)

test.it("maps one to one through text a plugin says stands where the original stood", function()
	-- `same` is the promise a plugin makes when it re-emits a span unchanged: a move, or a
	-- statement it wrapped in something else.
	local original = "local a = 1\nlocal b = 2\n"
	local map = source.lower(original, {
		{ from = 1, to = 12, text = original:sub(1, 11), same = true },
	})
	test.equal(map.text, original)
	local from, to = map:toOriginal(7)
	test.equal(from, 7, "an offset inside it stays where it was")
	test.equal(to, 7)
	test.equal(map:toLowered(7), 7)
	from, to = map:toOriginalRange(1, 12)
	test.equal(from, 1)
	test.equal(to, 12)
end)

test.it("sorts the edits a plugin wrote in any order, and refuses ones that cannot be applied", function()
	local map = source.lower("abcdef", {
		{ from = 5, to = 6, text = "E" },
		{ from = 1, to = 2, text = "A" },
	})
	test.equal(map.text, "AbcdEf")

	map = source.lower("abcdef", { { from = 3, to = 3, text = "!" } })
	test.equal(map.text, "ab!cdef", "an edit that covers nothing is an insertion")

	---@param label string
	---@param edits lye.plugin.Edit[]
	local function refused(label, edits)
		local ok, err = pcall(source.lower, "abcdef", edits)
		test.falsy(ok, label .. " must be refused")
		test.includes(tostring(err), "edit", label .. ": " .. tostring(err))
	end
	refused("edits that overlap", {
		{ from = 1, to = 4, text = "x" },
		{ from = 3, to = 5, text = "y" },
	})
	refused("an edit past the text", { { from = 2, to = 99, text = "x" } })
	-- Deliberately malformed: an edit with no `text` is what the check has to refuse.
	local nameless = { { from = 3 } }
	---@cast nameless lye.plugin.Edit[]
	refused("an edit that names no text", nameless)
	refused("`same` over text of another length", { { from = 1, to = 3, text = "abcd", same = true } })
end)

test.it("keeps a position through two lowerings, and brings an answer back through both", function()
	-- A plugin for a second language sits on top of the first: its edits are written against the
	-- text the one before it produced, so a position travels down through them in order.
	local first = source.lower("x = 1\n", { { from = 1, to = 6, text = "local x = 1" } })
	local second = source.lower(first.text, { { from = 1, to = 12, text = "    local x = 1" } })
	local chain = source.chain({ first, second })
	test.equal(first.text, "local x = 1\n")
	test.equal(chain.text, "    local x = 1\n")
	test.equal(chain:toLowered(6), 16, "the statement's own line end is the last text's line end")
	test.equal(chain:toLowered(4), 1, "and a position inside the statement is where it starts")

	local from, to = chain:toOriginalRange(1, 5)
	test.equal(from, 1, "an answer covers what the first plugin replaced")
	test.equal(to, 5, "both replacements narrowing to the code the reader wrote")
end)

test.it("loads a plugin of the workspace's own, and turns a shipped one off by name", function()
	local said, report = collecting()
	write(WORK .. "/mine.lua", table.concat({
		"-- A plugin in the shape a workspace writes one.\n",
		"return {\n",
		"\tlower = function(context)\n",
		"\t\treturn { { from = 1, to = #context.source + 1, text = \"local lowered = 1\" } }\n",
		"\tend,\n",
		"}\n",
	}, ""))

	local specs = plugin.load({ "./mine.lua" }, WORK, resolve, report)
	test.equal(#specs, 4, "the plugin the workspace named, and the shipped ones it did not turn off")
	test.equal(namesOf(specs), "mine patterns formats ffi",
		"in the order the workspace listed it, then lye's own")
	test.equal(#said, 0, "and nothing was reported")

	local context = { uri = "file:///f.lua", source = "let x be 1", root = WORK }
	---@cast context lye.plugin.Context
	local map = plugin.lower(specs, context, report)
	test.equal(map.text, "local lowered = 1", "the document is lowered through the plugin")
	test.equal(context.text, "local lowered = 1", "and what the hooks were handed says so")

	local shipped = plugin.load({}, WORK, resolve, report)
	test.equal(namesOf(shipped), "patterns formats ffi",
		"the shipped plugins are on unless a workspace says otherwise")
	for _, spec in ipairs(shipped) do
		test.truthy(spec.tokens, "each colours tokens: " .. spec.name)
	end
	test.equal(#plugin.load({ "!patterns", "!formats", "!ffi" }, WORK, resolve, report), 0,
		"and a `!` leaves one out")
end)

test.it("reports a name lye does not ship, and a file that does not load", function()
	local said, report = collecting()
	local specs = plugin.load({ "nonsense", "./nowhere.lua", "!nonsense" }, WORK, resolve, report)
	test.equal(#specs, 3, "the shipped plugins, which were not turned off")
	test.equal(#said, 3, "every fault is reported")
	test.truthy(about(said, "installed in this package"), "a name that resolves to nothing")
	test.truthy(about(said, "nowhere.lua"), "a file that is not there")
	test.truthy(about(said, "turns off nothing"), "and a `!` naming something lye does not ship")
end)

test.it("reports a broken hook once, and asks it nothing after that", function()
	local said, report = collecting()
	write(WORK .. "/broken.lua", table.concat({
		"asked = 0\n",
		"return {\n",
		"\tlower = function()\n",
		"\t\tasked = asked + 1\n",
		"\t\terror(\"this plugin is no good\")\n",
		"\tend,\n",
		"}\n",
	}, ""))
	-- The plugin counts its own calls in a global, which is the only thing a loaded chunk and the
	-- test running it can share: declared here so that the count is a name the checker knows.
	asked = 0
	local specs = plugin.load({ "./broken.lua", "!patterns", "!formats", "!ffi" }, WORK, resolve, report)
	local context = { uri = "file:///f.lua", source = "x" }
	---@cast context lye.plugin.Context
	plugin.lower(specs, context, report)
	plugin.lower(specs, context, report)
	test.equal(asked, 1, "the hook was asked once")
	test.equal(#said, 1, "and the fault was reported once")
	test.truthy(about(said, "broken") and about(said, "this plugin is no good"),
		"with the plugin's name and its own words in it")
	test.equal(context.text, "x", "the document is left as it was")
end)

test.it("reports a lowering that cannot be applied, and keeps the document", function()
	local said, report = collecting()
	write(WORK .. "/greedy.lua", table.concat({
		"return {\n",
		"\tlower = function()\n",
		"\t\treturn { { from = 2, to = 99, text = \"x\" } }\n",
		"\tend,\n",
		"}\n",
	}, ""))
	local specs = plugin.load({ "./greedy.lua", "!patterns", "!formats", "!ffi" }, WORK, resolve, report)
	local context = { uri = "file:///f.lua", source = "short" }
	---@cast context lye.plugin.Context
	local map = plugin.lower(specs, context, report)
	test.equal(context.text, "short", "the document is left as it was")
	test.equal(map:isEmpty(), true, "and the map moves nothing")
	test.equal(#said, 1, "the fault is reported")
	test.truthy(about(said, "greedy"), "with the plugin's name in it")
end)

test.it("hands every plugin the text lye reads, and collects what they colour", function()
	local specs = plugin.load({ "./mine.lua", "!patterns", "!formats", "!ffi" }, WORK, resolve,
		function() end)
	local texts = {}
	---@cast specs lye.plugin.Spec[]
	specs[1].tokens = function(context)
		---@cast context lye.plugin.TokenContext
		texts[#texts + 1] = context.text
		return { { from = 1, to = 3, type = "property" } }
	end
	local context = { uri = "file:///f.lua", source = "abc", text = "abc" }
	---@cast context lye.plugin.TokenContext
	local spans = plugin.tokens(specs, context)
	test.equal(#spans, 1)
	test.equal(assert(spans[1]).type, "property")
	test.equal(texts[1], "abc", "the hook is handed the text lye reads")
end)

test.it("finds a plugin the package installed, and keeps what the workspace listed first", function()
	-- A plugin named rather than pathed is a module the package installed, which is what an lde
	-- dependency is: the resolver answers with the file a `require` would find, which is the whole
	-- reason a plugin needs no registry of its own.
	write(WORK .. "/moonscript.lua", "return { extensions = { \"moon\" } }\n")
	local said, report = collecting()
	local specs = plugin.load({ "moonscript", "./mine.lua" }, WORK, resolve, report)
	test.equal(namesOf(specs), "moonscript mine patterns formats ffi",
		"the two the workspace named, then lye's own")
	test.equal(assert(specs[1].extensions)[1], "moon", "and the extension it claims comes with it")
	test.equal(#said, 0, "nothing to report")
end)

test.it("asks a plugin for the modules it offers inside a require", function()
	local specs = {
		{ name = "one", complete = function() return { { name = "a.b", detail = "LuaJIT" }, { name = "c" } } end },
		{ name = "two", complete = function() return { { name = "d", path = "/tmp/d.lua" } } end },
	}
	local context = {}
	---@cast context lye.plugin.CompletionContext
	local got = plugin.complete(specs, context)
	test.equal(#got, 3)
	test.equal(got[1].name, "a.b")
	test.equal(got[3].path, "/tmp/d.lua")
end)

test.it("asks a plugin for the types it contributes, and calls its providers", function()
	write(WORK .. "/typed.lua", table.concat({
		"local typed = {}\n",
		"function typed.types(context)\n",
		"\treturn {\n",
		"\t\tannotations = { { annotations = {} } },\n",
		"\t\tattach = function(resolve)\n",
		"\t\t\treturn { call = function() return resolve(\"T\") end }\n",
		"\t\tend,\n",
		"\t}\n",
		"end\n",
		"return typed\n",
	}, ""))
	local specs = plugin.load({ "./typed.lua", "!patterns", "!formats", "!ffi" }, WORK, resolve,
		function() end)
	local contexts = {
		source = "", text = "", parsed = require("lye-parser").new(""):parse(),
		annotations = { annotations = {} },
		callName = function() return nil end,
	}
	---@cast contexts lye.plugin.TypeContext
	local got = plugin.types(specs, contexts, function() end)
	test.equal(#got, 1, "one contribution")
	test.equal(got[1].name, "typed", "named for the plugin that answered")
	---@cast got { name: string, types: lye.plugin.Types }[]
	local providers = assert(got[1].types.attach(function(name) return types.parse(name) end))
	local node = {}
	---@cast node lye.Node
	local provided = assert(providers.call(node))
	test.equal(types.display(provided), "T", "the provider is built with the document's resolver")
end)

test.it("colours a pattern's escapes and a format's conversion through the shipped plugins", function()
	-- What the server used to do itself, so it is the behaviour that must not move: an escape and a
	-- magic character in a pattern, and a conversion in a format string, are the parts that are
	-- read rather than spelled.
	local Parser = require("lye-parser")
	local patterns = require("lye-plugin.plugins.patterns")

	local written = table.concat({
		"local s = \"a b\"\n",
		"local a = s:gsub(\"%s+\", \"-\")\n",
		"local b = string.format(\"%d\", 1)\n",
		"local kept = s:sub(2)\n",
	}, "")
	local parsed = Parser.new(written):parse()
	-- The receiver of each call is a string, which is what makes the field the `string` library's.
	local context = {
		uri = "file:///f.lua", source = written, text = written, parsed = parsed,
		map = source.lower(written, {}),
		typeOf = function() return types.STRING end,
		ownerOf = types.ownerOf,
	}
	---@cast context lye.plugin.TokenContext
	local spans = patterns.tokens(context)
	for _, span in ipairs(require("lye-plugin.plugins.formats").tokens(context)) do
		spans[#spans + 1] = span
	end
	local marks = {}
	for _, span in ipairs(spans) do
		marks[#marks + 1] = written:sub(span.from, span.to)
		test.equal(span.type, "regexp", "each is a part read as a pattern")
	end
	test.equal(table.concat(marks, " "), "%s + %d",
		"the escape, the repetition, and the conversion — and not a call that interprets nothing")

	-- A replacement's escapes are read too.
	local escaped = "local s = \"a\"\nlocal r = s:gsub(\"%a\", \"%%\")\n"
	local escapedContext = {
		uri = "file:///f.lua", source = escaped, text = escaped, parsed = Parser.new(escaped):parse(),
		map = source.lower(escaped, {}),
		typeOf = function() return types.STRING end, ownerOf = types.ownerOf,
	}
	---@cast escapedContext lye.plugin.TokenContext
	local other = patterns.tokens(escapedContext)
	test.equal(#other, 2, "the pattern and the replacement")
	test.equal(escaped:sub(other[2].from, other[2].to), "%%", "the escape in the replacement")
end)

test.it("colours an ffi.cdef block from our own parse of it, through the shipped plugin", function()
	-- The text handed to `ffi.cdef` is C, and asking the editor to inject a C grammar needs that
	-- grammar installed and would not know LuaJIT's dialect: the parse lye already makes is what
	-- the colours come from. The brackets are lye's own string token, not the plugin's.
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")

	local written = table.concat({
		"local ffi = require(\"ffi\")\n",
		"ffi.cdef[[\n",
		"typedef struct { int x; } Vec;\n",
		"]]\n",
	}, "")
	local parsed = Parser.new(written):parse()
	local context = {
		uri = "file:///f.lua", source = written, text = written, parsed = parsed,
		map = source.lower(written, {}),
	}
	---@cast context lye.plugin.TokenContext
	local marks = {}
	for _, span in ipairs(cdefPlugin.tokens(context)) do
		marks[#marks + 1] = written:sub(span.from, span.to) .. ":" .. span.type
	end
	test.includes(table.concat(marks, " "), "typedef:keyword", "the keyword")
	test.includes(table.concat(marks, " "), "struct:keyword", "the struct keyword")
	test.includes(table.concat(marks, " "), "int:type", "a builtin type")
	test.includes(table.concat(marks, " "), "Vec:class", "and the name the block declared")
	for _, mark in ipairs(marks) do
		test.falsy(mark:find("^%[%[", 1), "the brackets are left to the string token: " .. mark)
	end
end)

test.it("reads a cdef passed to pcall as a value", function()
	-- `pcall(ffi.cdef, [[...]])` passes the cdef function rather than calling it directly. The
	-- call the tree records is the outer `pcall`, so the block is its second argument.
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")

	local written = table.concat({
		"local ffi = require(\"ffi\")\n",
		"pcall(ffi.cdef, [[\n",
		"typedef struct { int x; } Wrapped;\n",
		"]])\n",
	}, "")
	local parsed = Parser.new(written):parse()
	local context = {
		uri = "file:///f.lua", source = written, text = written, parsed = parsed,
		map = source.lower(written, {}),
	}
	---@cast context lye.plugin.TokenContext
	local marks = {}
	for _, span in ipairs(cdefPlugin.tokens(context)) do
		marks[#marks + 1] = written:sub(span.from, span.to) .. ":" .. span.type
	end
	test.includes(table.concat(marks, " "), "typedef:keyword", "the keyword")
	test.includes(table.concat(marks, " "), "Wrapped:class", "and the name it declared")
end)

test.it("types an ffi.typeof constructor and what calling it makes", function()
	-- The engine interns the ctype, so a cached constructor is the fast way to make a value:
	-- `local Vec = ffi.typeof("Vec")` then `Vec()`, rather than parsing "Vec" again in `ffi.new`.
	-- The constructor has to be callable on its own, without an annotation saying what it gives.
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")

	local written = table.concat({
		"local ffi = require(\"ffi\")\n",
		"ffi.cdef[[\n",
		"typedef struct { int x; } Vec;\n",
		"]]\n",
		"local Vec = ffi.typeof(\"Vec\")\n",
		"local v = Vec()\n",
		"local direct = ffi.typeof(\"Vec\")()\n",
	}, "")
	local parsed = Parser.new(written):parse()
	---@param node lye.Node
	local function callName(node)
		local id = node:index()
		local target = parsed:target(id)
		local field = parsed:field(id) or (target and parsed:field(target))
		if not field then return nil end
		local ownerNode = target and (parsed:target(target) or target)
		local owner = ownerNode and parsed:callee(ownerNode)
		return owner and (owner .. "." .. field) or field
	end
	local context = {
		uri = "file:///f.lua", source = written, text = written, parsed = parsed,
		annotations = { annotations = {} }, callName = callName,
	}
	---@cast context lye.plugin.TypeContext
	local result = assert(cdefPlugin.types(context))
	local Vec = types.classType("Vec", {}, { x = types.NUMBER }, {})
	local ctype = types.classType("ffi.ctype*", {}, {}, {})
	---@param name string
	local function resolve(name)
		if name == "Vec" then return Vec end
		if name == "ffi.ctype" or name == "ffi.ctype*" then return ctype end
	end
	local providers = assert(result.attach(resolve))
	local constructor, called
	local ast = require("lye-parser.ast")
	for at = 1, parsed:kindCount(ast.KIND.call) do
		local id = parsed:kindAt(ast.KIND.call, at)
		local text = written:sub(parsed:start(id), parsed:stop(id))
		local held = providers.call(parsed:node(id))
		if text == "ffi.typeof(\"Vec\")" then constructor = held
		elseif text == "Vec()" then called = held end
	end
	test.truthy(constructor, "the ctype itself is typed")
	local callable = types.metamethod(constructor, "__call")
	test.truthy(callable, "and it is callable")
	test.equal(callable and callable:returns(), Vec, "calling it makes a Vec")
	test.equal(called, Vec, "a constructor cached in a local keeps that call type")
end)

test.it("keeps a type an earlier pcall cdef declared", function()
	-- LuaJIT keeps one cdef namespace, so a later block may name a type an earlier call added.
	-- Parsed block by block the reference reads as unknown; that is not a problem for the file.
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")

	local written = table.concat({
		"local ffi = require(\"ffi\")\n",
		"pcall(ffi.cdef, \"typedef struct { long tv_sec; long tv_nsec; } timespec;\")\n",
		"pcall(ffi.cdef, \"int clock_gettime(int clk_id, timespec *tp);\")\n",
	}, "")
	local parsed = Parser.new(written):parse()
	local context = {
		uri = "file:///f.lua", source = written, parsed = parsed,
	}
	---@cast context lye.plugin.TypeContext
	local result = assert(cdefPlugin.types(context))
	test.equal(#(result.diagnostics or {}), 0, "the second block's type is known from the first")
end)

test.it("keeps only the last few cdef texts in its cache", function()
	-- An editor sends a new text on every keystroke and never asks about the old one again. A
	-- cache keyed by the whole text would hold one document per keystroke, so the plugin names a
	-- text by its digest and keeps only the few passes of one edit need.
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")

	---@param index integer
	local function document(index)
		local written = table.concat({
			"local ffi = require(\"ffi\")\n",
			"ffi.cdef[[\n",
			"typedef struct { int x; } Vec" .. index .. ";\n",
			"]]\n",
		}, "")
		---@type lye.plugin.TypeContext
		local context = {
			uri = "file:///f" .. index .. ".lua", source = written, text = written,
			parsed = Parser.new(written):parse(), annotations = { annotations = {} },
		}
		return context
	end

	---@type lye.doc.File[]
	local last
	for index = 1, 50 do
		local result = assert(cdefPlugin.types(document(index)), "the text writes a cdef")
		last = assert(result.annotations)
		local sizes = cdefPlugin.cacheSizes()
		test.truthy(sizes.collected <= 8, "the source cache stays capped: " .. sizes.collected)
		test.truthy(sizes.parsed <= 8, "the block cache stays capped: " .. sizes.parsed)
		test.truthy(sizes.builtins <= 64, "the builtin cache stays capped: " .. sizes.builtins)
	end
	local again = assert(cdefPlugin.types(document(50)), "the same text again")
	test.equal(again.annotations, last, "an entry the cache still has is reused")
	test.truthy(cdefPlugin.cacheSizes().collected <= 8, "fifty texts leave the cap in place")
end)

test.it("treats a digest collision as a miss", function()
	-- The digest names a text; the text itself is held beside the answer and compared, so two
	-- texts that hash the same are two entries, not one text answered with another's parse.
	local rapidhash = require("rapidhash")
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")

	---@param name string
	local function document(name)
		local written = table.concat({
			"local ffi = require(\"ffi\")\n",
			"ffi.cdef[[\n",
			"typedef struct { int x; } " .. name .. ";\n",
			"]]\n",
		}, "")
		---@type lye.plugin.TypeContext
		return {
			uri = "file:///collision.lua", source = written, text = written,
			parsed = Parser.new(written):parse(), annotations = { annotations = {} },
		}
	end

	local real = rapidhash.hex
	---@type lye.doc.File[]
	local first, second, firstAgain
	local ok, failure = pcall(function()
		rapidhash.hex = function() return "same digest" end
		first = assert(assert(cdefPlugin.types(document("Alpha"))).annotations)
		second = assert(assert(cdefPlugin.types(document("Beta"))).annotations)
		firstAgain = assert(assert(cdefPlugin.types(document("Alpha"))).annotations)
	end)
	rapidhash.hex = real
	if not ok then error(failure, 0) end
	test.falsy(rawequal(first, second), "the second text is parsed, not answered from the first")
	test.falsy(rawequal(first, firstAgain), "the first text's entry was replaced, not wrongly kept")
end)

test.it("leaves a cdef block a lowering plugin wrote out of it", function()
	-- The block is in text lye was handed by another plugin, so there is no place in the document
	-- for its colours: a plugin colours the language it reads, and this is not the reader's.
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")

	local written = "ffi.cdef[[int x;]]\n"
	local lowered = "local lowered = 1\n"
	local map = source.lower(written, { { from = 1, to = #written + 1, text = lowered } })
	local context = {
		uri = "file:///f.lua", source = written, text = map.text,
		parsed = Parser.new(map.text):parse(), map = map,
	}
	---@cast context lye.plugin.TokenContext
	test.equal(#cdefPlugin.tokens(context), 0, "nothing is coloured")
end)

--- The provider hooks a document's ffi calls answer with, and the tree they read.
---@param written string
---@param resolve fun(name: string): lye.Type?
---@return lye.plugin.TypeProviders
---@return lye.Tree
local function ffiProviders(written, resolve)
	local Parser = require("lye-parser")
	local cdefPlugin = require("lye-plugin.plugins.ffi")
	local parsed = Parser.new(written):parse()
	---@param node lye.Node
	local function callName(node)
		local id = node:index()
		local target = parsed:target(id)
		local field = parsed:field(id) or (target and parsed:field(target))
		if not field then return nil end
		local ownerNode = target and (parsed:target(target) or target)
		local owner = ownerNode and parsed:callee(ownerNode)
		return owner and (owner .. "." .. field) or field
	end
	local context = {
		uri = "file:///f.lua", source = written, text = written, parsed = parsed,
		annotations = doc.parse(written, parsed.tokens), callName = callName,
	}
	local result = assert(cdefPlugin.types(context))
	return assert(result.attach(resolve)), parsed
end

--- The type of the call written exactly as `text`.
---@param providers lye.plugin.TypeProviders
---@param parsed lye.Tree
---@param written string
---@param text string
local function callType(providers, parsed, written, text)
	local ast = require("lye-parser.ast")
	for at = 1, parsed:kindCount(ast.KIND.call) do
		local id = parsed:kindAt(ast.KIND.call, at)
		if written:sub(parsed:start(id), parsed:stop(id)) == text then
			return providers.call(parsed:node(id))
		end
	end
end

test.it("models an ffi.metatype instance as its class, with the C fields and operators", function()
	-- LuaJIT applies one metatype to every instance of a C type. `__index` is where the methods
	-- live, and a `---@class` on that table is the name the annotations beside the code spell: the
	-- instance is that class, the struct's own fields stay readable, and the metatable's operators
	-- answer the arithmetic and comparisons.
	local written = table.concat({
		"local ffi = require(\"ffi\")\n",
		"ffi.cdef[[\n",
		"\tstruct point { int x; int y; };\n",
		"]]\n",
		"---@class lye.Type\n",
		"---@field id integer\n",
		"local Methods = {}\n",
		"---@param self lye.Type\n",
		"---@param n integer\n",
		"---@return number\n",
		"function Methods:kind(n) return n end\n",
		"function Methods.raw() return 1 end\n",
		"local Ref = ffi.metatype(\"struct point\", {\n",
		"\t__index = Methods,\n",
		"\t---@return number\n",
		"\t__add = function(a, b) return 1 end,\n",
		"\t__eq = function(a, b) return true end,\n",
		"\t---@return number\n",
		"\t__len = function(self) return 1 end,\n",
		"\t---@return string\n",
		"\t__concat = function(a, b) return \"point\" end,\n",
		"\t__call = function(self, n) return self end,\n",
		"\t__newindex = function(self, key, value) end,\n",
		"\t__tostring = function(self) return \"point\" end,\n",
		"})\n",
		"local fromCall = Ref()\n",
		"local fromNew = ffi.new(\"struct point\")\n",
		"local fromConstructor = ffi.new(Ref)\n",
		"local fromCast = ffi.cast(\"struct point *\", nil)\n",
		"local ctype = ffi.typeof(\"struct point\")\n",
		"local Ref2 = ffi.metatype(ctype, { __index = Methods })\n",
		"local fromTypeof = Ref2()\n",
	}, "")

	local Point = types.classType("point", {}, { x = types.NUMBER, y = types.NUMBER }, {})
	local Type = types.classType("lye.Type", {}, { id = types.NUMBER }, {})
	local cdata = types.classType("ffi.cdata*", {}, {}, {})
	local ctype = types.classType("ffi.ctype", {}, {}, {})
	---@param name string
	local function resolve(name)
		if name == "lye.Type" then return Type end
		if name == "point" or name == "struct point" then return Point end
		if name == "ffi.cdata*" or name == "ffi.cdata" then return cdata end
		if name == "ffi.ctype" or name == "ffi.ctype*" then return ctype end
		if name == "integer" or name == "number" then return types.NUMBER end
	end
	local providers, parsed = ffiProviders(written, resolve)

	local instance = assert(callType(providers, parsed, written, "Ref()"))
	test.equal(types.display(instance), "lye.Type", "the class the __index table declares is the identity")
	test.truthy(types.satisfies(instance, Type), "so an annotated `lye.Type` parameter accepts it")
	test.equal(types.display(assert(types.fieldOf(instance, "kind"))), "fn(lye.Type, number) -> number",
		"a method is read from the class, with self typed")
	test.equal(types.display(assert(types.fieldOf(instance, "raw"))), "fn() -> any",
		"and a dotted function has no receiver to type")
	test.equal(types.display(assert(types.fieldOf(instance, "x"))), "number", "the C field is still readable")
	test.equal(types.display(assert(types.fieldOf(instance, "y"))), "number")
	test.falsy(types.fieldOf(instance, "nope"), "a method the class does not declare is not found, "
		.. "which is what the analyzer reports an unknown method from")

	local add = assert(types.metamethod(instance, "__add"), "the metatable's __add is kept")
	test.equal(types.display(add:returns()), "number")
	test.equal(types.display(types.binaryResult("+", instance, instance)), "number",
		"so an operator through it is typed")
	test.truthy(types.metamethod(instance, "__eq"), "and __eq is what a comparison asks")
	test.equal(types.display(types.binaryResult("==", instance, instance)), "boolean")
	test.equal(types.display(types.unaryResult("#", instance)), "number", "__len types the length")
	test.equal(types.display(types.binaryResult("..", instance, instance)), "string", "__concat types the join")
	test.truthy(types.metamethod(instance, "__call"), "__call is callable")
	test.truthy(types.metamethod(instance, "__newindex"), "__newindex redirects a write")
	test.truthy(types.metamethod(instance, "__tostring"), "__tostring is present")

	-- Every way an instance of the registered C type is made reads the same.
	for _, text in ipairs({
		"ffi.new(\"struct point\")", "ffi.new(Ref)", "ffi.cast(\"struct point *\", nil)", "Ref2()",
	}) do
		local held = assert(callType(providers, parsed, written, text), text)
		test.equal(types.display(held), "lye.Type", text .. " makes the registered instance")
		test.equal(types.display(assert(types.fieldOf(held, "x"))), "number", text .. " keeps the C field")
	end

	---@type lye.Type?
	local constructor
	local astKind = require("lye-parser.ast").KIND
	for at = 1, parsed:kindCount(astKind.call) do
		local id = parsed:kindAt(astKind.call, at)
		local text = written:sub(parsed:start(id), parsed:stop(id))
		if text:match("^ffi%.metatype%(") then
			constructor = providers.call(parsed:node(id))
			break
		end
	end
	test.truthy(constructor, "ffi.metatype itself answers a constructor")
	local callable = constructor and types.metamethod(constructor, "__call")
	test.truthy(callable, "which is callable")
	test.equal(callable and types.display(callable:returns()), "lye.Type", "and calling it makes the instance")

	local typeof = callType(providers, parsed, written, "ffi.typeof(\"struct point\")")
	test.truthy(typeof, "a ctype from ffi.typeof is typed")
	local typeofCall = typeof and types.metamethod(typeof, "__call")
	test.equal(typeofCall and types.display(typeofCall:returns()), "lye.Type",
		"and once the metatype is registered, the ctype it names makes the instance too")
end)

test.it("reads a metatype whose __index table is itself without recursing", function()
	-- `methods.__index = methods` is how a metatype table reaches its own methods, and real
	-- code writes it (`wonderland/element.lua`). Reading that write as the table again must be
	-- a `seen` hit rather than another read of the same table, or the attach pass overflows.
	local written = table.concat({
		"local ffi = require(\"ffi\")\n",
		"ffi.cdef[[\n",
		"\ttypedef struct { int x; } wl_element;\n",
		"]]\n",
		"local methods = {}\n",
		"methods.__index = methods\n",
		"---@return number\n",
		"function methods:size() return self.x end\n",
		"ffi.metatype(\"wl_element\", methods)\n",
		"local held = ffi.new(\"wl_element\")\n",
	}, "")

	local Element = types.classType("wl_element", {}, { x = types.NUMBER }, {})
	local cdata = types.classType("ffi.cdata*", {}, {}, {})
	---@param name string
	local function resolve(name)
		if name == "wl_element" or name == "struct wl_element" then return Element end
		if name == "ffi.cdata*" or name == "ffi.cdata" then return cdata end
		if name == "integer" or name == "number" then return types.NUMBER end
	end

	local ok, providers, parsed = pcall(ffiProviders, written, resolve)
	test.truthy(ok, "reading a self-referential __index table terminates: " .. tostring(providers))
	if not ok then return end
	local instance = assert(callType(providers, parsed, written, "ffi.new(\"wl_element\")"),
		"the metatype's instance is still typed")
	test.equal(types.display(assert(types.fieldOf(instance, "x"))), "number",
		"the C field is readable")
	test.equal(types.display(assert(types.fieldOf(instance, "size"))), "fn(any) -> number",
		"and so is the method the table carries")
end)

test.it("reads a metatype's __index function and unnamed table as fields", function()
	-- `__index` may be a function that computes every field, or a table literal with no class
	-- name; the C type has an identity but its fields are still what the metatable says.
	local written = table.concat({
		"local ffi = require(\"ffi\")\n",
		"ffi.cdef[[\n",
		"\tstruct point { int x; int y; };\n",
		"]]\n",
		"local Proxy = ffi.metatype(\"struct point\", {\n",
		"\t---@return number\n",
		"\t__index = function(self, key) return 1 end,\n",
		"})\n",
		"local anon = ffi.metatype(\"struct point\", {\n",
		"\t__index = {\n",
		"\t\t---@return string\n",
		"\t\tname = function(self) return \"point\" end,\n",
		"\t},\n",
		"})\n",
		"local computed = Proxy()\n",
		"local named = anon()\n",
	}, "")

	local Point = types.classType("point", {}, { x = types.NUMBER, y = types.NUMBER }, {})
	local cdata = types.classType("ffi.cdata*", {}, {}, {})
	local ctype = types.classType("ffi.ctype", {}, {}, {})
	---@param name string
	local function resolve(name)
		if name == "point" or name == "struct point" then return Point end
		if name == "ffi.cdata*" or name == "ffi.cdata" then return cdata end
		if name == "ffi.ctype" or name == "ffi.ctype*" then return ctype end
		if name == "integer" or name == "number" then return types.NUMBER end
	end
	local providers, parsed = ffiProviders(written, resolve)

	local computed = assert(callType(providers, parsed, written, "Proxy()"))
	test.equal(types.display(computed), "point", "with no class, the C type name is the identity")
	test.equal(types.display(assert(types.fieldOf(computed, "anything"))), "number",
		"a field read falls through the __index function's return")
	test.equal(types.display(assert(types.fieldOf(computed, "x"))), "number", "the C field is still its own")

	local named = assert(callType(providers, parsed, written, "anon()"))
	test.equal(types.display(named), "point", "an unnamed __index table does not rename the C type")
	test.equal(types.display(assert(types.fieldOf(named, "name"))), "fn(any) -> string",
		"and its methods are fields")
end)

return true
