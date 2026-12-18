require("lye-lexer.testing.setup")
local test = require("lde-test")
local harness = require("tests.harness")
local document = require("lye-lsp.language.document")
local expressions = require("lye-lsp.language.semantic_map")
local engine = require("lye-engine")
local cache = require("lye-lsp.cache")
local TESTS_DIR = assert(debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$"))
local SCRATCH = require("tests.scratch")(assert(TESTS_DIR:match("^(.*)/tests$")))
cache.setEnabled(false)
local SOURCE = table.concat({
	"local function dump(node)\n",
	"\t---@param key string\n",
	"\tlocal function add(key, value)\n",
	"\t\treturn key .. tostring(value)\n",
	"\tend\n",
	"\tadd(1, node)\n",
	"\treturn add\n",
	"end\n",
	"return dump\n"
}, "")
local annotationAt = assert(SOURCE:find("%-%-%-@param key string", 1))
local EDITED = SOURCE:sub(1, annotationAt + 1) .. SOURCE:sub(annotationAt + 3)
---@param text string
---@param offset integer
---@return { line: integer, character: integer }
local function positionOf(text, offset)
	local before = text:sub(1, offset - 1)
	local line = 0
	for _ in before:gmatch("\n") do line += 1 end
	local lastNewline = before:match(".*()\n") or 0
	return { line = line, character = offset - lastNewline - 1 }
end
local refOffset = assert(EDITED:find("add(", 1, true)) + 1
local position = positionOf(EDITED, refOffset)
local RUN = 0
---@return string root, string uri
local function rootAndUri()
	RUN += 1
	local root = "file://" .. SCRATCH .. "/annotation-hover-" .. RUN
	return root, root .. ".lua"
end
---@param root string
---@return lye.test.Harness
local function openSession(root)
	local session = harness.session(root:gsub("^file://", ""))
	session.initialize({ capabilities = {}, rootUri = root })
	return session
end
---@param session lye.test.Harness
---@param uri string
---@param text string
---@param isDeferred boolean
local function openRaw(session, uri, text, isDeferred)
	local handler = assert(session.server.handlers["textDocument/didOpen"])
	session.lye.deferOpenLayout = isDeferred
	local ok, err = pcall(handler, session.server, {
		textDocument = { uri = uri, languageId = "lua", version = 1, text = text }
	}, nil)
	session.lye.deferOpenLayout = false
	assert(ok, err)
end
---@param session lye.test.Harness
---@param uri string
---@param text string
---@param version integer
local function changeRaw(session, uri, text, version)
	local handler = assert(session.server.handlers["textDocument/didChange"])
	local ok, err = pcall(handler, session.server, {
		textDocument = { uri = uri, version = version },
		contentChanges = { { text = text } }
	}, nil)
	assert(ok, err)
end
---@param state lye.Server
---@param uri string
---@param isDeferred boolean
local function layout(state, uri, isDeferred)
	local opens = state.deferredOpens
	if opens then
		for index = 1, #opens do
			if opens[index] == uri then
				table.remove(opens, index)
				if state.dirty[uri] then document.onIdle(state, true, false, isDeferred, isDeferred, uri) end
				return
			end
		end
	end
	document.onIdle(state, true, false, isDeferred, isDeferred, uri)
end
---@param session lye.test.Harness
---@param uri string
---@return string
local function hover(session, uri)
	local state = session.lye
	layout(state, uri, true)
	local handler = assert(session.server.handlers["textDocument/hover"])
	local answer = handler(session.server, { textDocument = { uri = uri }, position = position }, 2)
	return answer and answer.contents and answer.contents.value or "no answer"
end
---@param root string
---@param uri string
---@return string
local function engineAnswer(root, uri)
	local result = engine.analyzeDocument(EDITED, {
		uri = uri,
		root = root:gsub("^file://", ""),
		incremental = true,
		deferChecks = true
	})
	local variable = engine.lookupAt(result, "add", refOffset)
	test.truthy(variable, "the engine knows the reference")
	local held = variable and engine.typeAt(result, variable, refOffset)
	return engine.display(held)
end
test.it("gives the same hover after an annotation is deleted as a cold open", function()
	local root, uri = rootAndUri()
	local cold = openSession(root)
	openRaw(cold, uri, EDITED, true)
	local coldAnswer = hover(cold, uri)
	local expected = engineAnswer(root, uri)
	local originalRoot, originalUri = rootAndUri()
	local original = openSession(originalRoot)
	openRaw(original, originalUri, SOURCE, true)
	local originalHandler = assert(original.server.handlers["textDocument/hover"])
	local annotated = originalHandler(original.server, { textDocument = { uri = originalUri }, position = position }, 2)
	local annotatedValue = annotated and annotated.contents and annotated.contents.value or ""
	test.truthy(annotatedValue:find("string", 1, true), "the annotation types the parameter: " .. annotatedValue)
	test.truthy(coldAnswer:find(expected, 1, true), "the cold answer is the engine's: " .. coldAnswer .. " vs " .. expected)
	test.equal(coldAnswer:find("fn(string", 1, true), nil, "the deleted annotation no longer types the parameter: " .. coldAnswer)
	document.onIdle(cold.lye, true, false, false, false, uri)
	local coldHandler = assert(cold.server.handlers["textDocument/hover"])
	local drained = coldHandler(cold.server, { textDocument = { uri = uri }, position = position }, 3)
	local drainedValue = drained and drained.contents and drained.contents.value or ""
	test.equal(drainedValue, coldAnswer, "the drained answer is the cold one")
	local warmRoot, warmUri = rootAndUri()
	local warm = openSession(warmRoot)
	openRaw(warm, warmUri, SOURCE, true)
	layout(warm.lye, warmUri, true)
	changeRaw(warm, warmUri, EDITED, 2)
	local warmValue = hover(warm, warmUri)
	test.equal(warmValue, coldAnswer, "the incremental answer is the cold one")
end)
test.it("does not narrow a union by a `type` field the table never wrote", function()
	local root = SCRATCH .. "/hover-union"
	os.execute("rm -rf " .. string.format("%q", root) .. " && mkdir -p " .. string.format("%q", root))
	local path = root .. "/a.lua"
	local source = table.concat({
		"---@param event ({ name: string } | { other: number })\n",
		"local function send(event) end\n",
		'send({ name = "a" })\n'
	}, "")
	local ws = engine.workspace({ root = root })
	local result = ws:open("file://" .. path, source)
	while ws:checkStep() do end
	local offset = assert(source:find('name = "a"', 1, true)) + 1
	local tableIdx, fieldName = expressions.tableKeyAt(result, offset)
	test.equal(fieldName, "name", "the hover is on the table key")
	local expected = expressions.expectedTypeOf(result, assert(tableIdx), offset)
	local body = expected
	while body and engine.aliasBody(body) do
		body = engine.aliasBody(body)
	end
	local types = require("lye-types")
	test.equal(assert(result.file).store:kindOf(assert(body)), types.KIND.union, "the parameter is a union")
	local narrowed = expressions.narrowByDiscriminant(expected, result, assert(tableIdx), offset)
	test.equal(narrowed, body, "a table with no `type` key does not pick one member")
	local held = engine.fieldTypeAt(result, narrowed, nil, fieldName, offset)
	test.equal(engine.display(held), "string", "the key is the field the declaring member writes")
	ws:drop()
end)
return true
