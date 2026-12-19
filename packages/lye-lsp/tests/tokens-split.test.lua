require("lye-lexer.testing.setup")
local test = require("lde-test")
local position = require("lye-framework.position")
local fs = require("fs")
local document = require("lye-lsp.language.document")
local harness = require("tests.harness")
local tokens = require("lye-lsp.language.tokens")
local cache = require("lye-lsp.cache")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local REFRESH = "workspace/semanticTokens/refresh"
local RUN = 0
---@return string
local function nextUri()
	RUN += 1
	return "file://" .. SCRATCH .. "/tokens-split-" .. RUN .. ".lua"
end
cache.setEnabled(false)
local SOURCE = table.concat({
	"---@class Point\n",
	"---@field x number\n",
	"local Point = {}\n",
	"\n",
	"---@param x number\n",
	"---@return Point\n",
	"function Point.new(x)\n",
	"\tlocal self = setmetatable({}, { __index = Point })\n",
	"\tself.x = x\n",
	"\treturn self\n",
	"end\n",
	"\n",
	"local p = Point.new(1)\n",
	"local name = (\"x\"):upper()\n",
	"return p.x + #name\n"
}, "")
---@class lye.test.SplitSession
---@field session lye.test.Harness
---@field state lye.Server
---@field requests string[]
---@param isRefresh boolean? whether the client declared the token refresh
---@return lye.test.SplitSession
local function session(isRefresh)
	local session = harness.session(SCRATCH)
	session.initialize({ capabilities = {}, rootUri = "file://" .. SCRATCH })
	local requests = {}
	---@param self { nextId: integer }
	---@param method string
	session.connection.request = function(self, method)
		self.nextId += 1
		requests[#requests + 1] = method
		return self.nextId
	end
	session.lye.tokenRefresh = isRefresh == true
	return { session = session, state = session.lye, requests = requests }
end
---@param session lye.test.SplitSession
---@param uri string
---@param isDeferred boolean
---@param source string?
local function open(session, uri, isDeferred, source)
	local state = session.state
	local handler = assert(state.server.handlers["textDocument/didOpen"])
	state.deferOpenLayout = isDeferred
	local ok, err = pcall(handler, state.server, {
		textDocument = { uri = uri, languageId = "lua", version = 1, text = source or SOURCE }
	}, nil)
	state.deferOpenLayout = false
	assert(ok, err)
end
---@param session lye.test.SplitSession
---@param uri string
---@param method string
---@param isDeferred boolean
---@return { data: integer[], resultId: string? }
local function request(session, uri, method, isDeferred)
	local state = session.state
	local handler = assert(state.server.handlers[method])
	local opens = state.deferredOpens
	if opens then
		for index = 1, #opens do
			if opens[index] == uri then
				table.remove(opens, index)
				if state.dirty[uri] then document.onIdle(state, true, false, true, true, uri) end
				break
			end
		end
	end
	document.onIdle(state, true, false, isDeferred, isDeferred, uri)
	return handler(state.server, { textDocument = { uri = uri } }, 1)
end
---@param session lye.test.SplitSession
---@param uri string
---@param version integer
---@param from integer 1-based byte offset in the current text
---@param to integer exclusive
---@param replacement string
local function change(session, uri, version, from, to, replacement)
	local state = session.state
	local document = state.server.documents:get(uri)
	local index = position.buildLineIndex(assert(document).text)
	local fromLine, fromCharacter = position.toPosition(document.text, index, from, "utf-16")
	local toLine, toCharacter = position.toPosition(document.text, index, to, "utf-16")
	local handler = assert(state.server.handlers["textDocument/didChange"])
	local ok, err = pcall(handler, state.server, {
		textDocument = { uri = uri, version = version },
		contentChanges = {
			{
				range = {
					start = { line = fromLine, character = fromCharacter },
					["end"] = { line = toLine, character = toCharacter }
				},
				text = replacement
			}
		}
	}, nil)
	assert(ok, err)
end
---@param source string
---@return integer[]
local function freshTokens(source)
	local held = session(false)
	local uri = nextUri()
	open(held, uri, false, source)
	local answer = request(held, uri, "textDocument/semanticTokens/full", false)
	---@type integer[]
	local out = {}
	for index = 1, #answer.data do out[index] = assert(answer.data[index]) end
	return out
end
---@param state lye.Server
---@param uri string
---@return integer
local function bodyChecks(state, uri)
	local names = state.names[uri]
	if names == nil then return 0 end
	local file = rawget(names, "file")
	local count = 0
	if file ~= nil then
		for _ in pairs(file.checks or {}) do count += 1 end
	end
	return count
end
test.it("asks for the refined answer once the bodies are checked", function()
	local uri = nextUri()
	local held = session(true)
	open(held, uri, true)
	request(held, uri, "textDocument/semanticTokens/full", true)
	tokens.refresh(held.state)
	test.equal(#held.requests, 0, "nothing is asked while the bodies are owed")
	document.onIdle(held.state, true, false, false, false, uri)
	tokens.refresh(held.state)
	test.equal(#held.requests, 1, "one refresh is asked for")
	test.equal(held.requests[1], REFRESH, "and it is the protocol's token refresh")
	tokens.refresh(held.state)
	test.equal(#held.requests, 1, "a second pass does not ask again")
end)
---@param data integer[]
---@return { line: integer, start: integer, length: integer, kind: integer }[]
local function decodeTokens(data)
	local tokens_ = {}
	local line, start = 0, 0
	for at = 1, #data, 5 do
		local deltaLine, deltaStart = assert(data[at]), assert(data[at + 1])
		line += deltaLine
		start = deltaLine == 0 and (start + deltaStart) or deltaStart
		tokens_[#tokens_ + 1] = { line = line, start = start, length = assert(data[at + 2]), kind = assert(data[at + 3]) }
	end
	return tokens_
end
local WIRE_SOURCE
do
	local lines = {}
	for index = 1, 40 do
		lines[#lines + 1] = "local v" .. index .. " = " .. index
		lines[#lines + 1] = "local function f" .. index .. "(a) return a + v" .. index .. " end"
	end
	lines[#lines + 1] = "local formatted = string.format(\"%d\", f1(1))"
	lines[#lines + 1] = "local m = string"
	lines[#lines + 1] = "local n = m.format"
	lines[#lines + 1] = "return formatted and n"
	WIRE_SOURCE = table.concat(lines, "\n") .. "\n"
end
test.it("answers the same refined tokens as a fresh session after body edits", function()
	math.randomseed(20261212)
	local uri = nextUri()
	local held = session(false)
	open(held, uri, false, SOURCE)
	request(held, uri, "textDocument/diagnostic", false)
	local baseline = {}
	local first = request(held, uri, "textDocument/semanticTokens/full", false)
	for index = 1, #(first.data or {}) do baseline[index] = first.data[index] end
	local version = 1
	local current = SOURCE
	for step = 1, 8 do
		local bodyStart = assert(current:find("local self", 1, true))
		local at = bodyStart + math.random(0, math.min(40, #current - bodyStart))
		local insert = step % 2 == 0 and "~" or "x"
		version = version + 1
		change(held, uri, version, at, at, insert)
		current = current:sub(1, at - 1) .. insert .. current:sub(at)
		local incremental = request(held, uri, "textDocument/semanticTokens/full", false)
		local fresh = freshTokens(current)
		local got = incremental.data or {}
		test.equal(#got, #fresh, "token count at step " .. step)
		for index = 1, #fresh do
			if got[index] ~= fresh[index] then
				test.equal(got[index], fresh[index], "token word " .. index .. " at step " .. step)
			end
		end
		version = version + 1
		change(held, uri, version, at, at + #insert, "")
		current = current:sub(1, at - 1) .. current:sub(at + #insert)
		local undone = request(held, uri, "textDocument/semanticTokens/full", false)
		test.equal(#undone.data, #baseline, "undo restores the token count at step " .. step)
		for index = 1, #baseline do
			if undone.data[index] ~= baseline[index] then
				test.equal(undone.data[index], baseline[index], "undo token " .. index .. " at step " .. step)
			end
		end
	end
end)
test.it("keeps token kinds through an invalid intermediate edit and undo", function()
	local source = assert(fs.read(TESTS_DIR .. "/fixtures/render-token.lua"))
	local uri = nextUri()
	local held = session(false)
	open(held, uri, false, source)
	request(held, uri, "textDocument/diagnostic", false)
	local baseline = request(held, uri, "textDocument/semanticTokens/full", false).data
	local assignment = assert(source:find("self.targets[#self.targets", 1, true))
	local lineStart = assert(source:sub(1, assignment):match(".*()\n")) + 1
	local indent = source:sub(lineStart, assignment - 1)
	local at = lineStart + #indent
	local inserted = "local x = "
	change(held, uri, 2, at, at, inserted)
	request(held, uri, "textDocument/semanticTokens/full", false)
	change(held, uri, 3, at, at + #inserted, "")
	local after = request(held, uri, "textDocument/semanticTokens/full", false).data
	test.equal(#after, #baseline, "undo restores the token count")
	for word = 1, #baseline do
		if after[word] ~= baseline[word] then
			test.equal(after[word], baseline[word], "undo token word " .. word)
		end
	end
end)
test.it("recolors a read when another method changes a self field to a function", function()
	local source = table.concat({
		"local make = function() return 1 end\n",
		"local C = {}\n",
		"\n",
		"function C:set()\n",
		"\tlocal unused = 1\n",
		"end\n",
		"\n",
		"function C:get()\n",
		"\treturn self.x\n",
		"end\n",
		"\n",
		"return C\n"
	}, "")
	local inserted = "\tself.x = make\n"
	local body = assert(source:find("\tlocal unused = 1\n", 1, true))
	local edited = source:sub(1, body - 1) .. inserted .. source:sub(body)
	local uri = nextUri()
	local held = session(false)
	open(held, uri, false, source)
	request(held, uri, "textDocument/diagnostic", false)
	request(held, uri, "textDocument/semanticTokens/full", false)
	change(held, uri, 2, body, body, inserted)
	local after = request(held, uri, "textDocument/semanticTokens/full", false).data
	test.equal(held.state.tokenIncremental_, false, "a changed signature takes the full walk")
	local fresh = freshTokens(edited)
	test.equal(#after, #fresh, "the edited answer has the cold token count")
	for word = 1, #fresh do
		if after[word] ~= fresh[word] then
			test.equal(after[word], fresh[word], "edited token word " .. word)
		end
	end
	local readAt = assert(edited:find("return self.x", 1, true)) + #"return self."
	local index = position.buildLineIndex(edited)
	local readLine, readStart = position.toPosition(edited, index, readAt, "utf-16")
	local kind
	for _, token in ipairs(decodeTokens(after)) do
		if token.line == readLine and token.start == readStart then kind = token.kind end
	end
	test.equal(kind, 6, "the cross-method read is colored as a function")
end)
test.it("colours the functions and libraries the definitions declare", function()
	local source = "local t = {}\nprint(t)\nlocal mt = getmetatable(t)\nlocal n = math.floor(1.5)\nreturn mt, n\n"
	local uri = nextUri()
	local held = session(false)
	open(held, uri, false, source)
	request(held, uri, "textDocument/diagnostic", false)
	local data = request(held, uri, "textDocument/semanticTokens/full", false).data
	local index = position.buildLineIndex(source)
	---@param word string
	---@return integer?
	local function kindOf(word)
		local at = assert(source:find(word, 1, true))
		local line, start = position.toPosition(source, index, at, "utf-16")
		for _, token in ipairs(decodeTokens(data)) do
			if token.line == line and token.start == start then return token.kind end
		end
		return nil
	end
	test.equal(kindOf("print"), 6, "print is a function")
	test.equal(kindOf("getmetatable"), 6, "getmetatable is a function")
	test.equal(kindOf("math"), 9, "math is a namespace")
end)
