require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local document = require("lye-lsp.language.document")
local harness = require("tests.harness")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/workspace-memory"
require("lye-rpc.stdio").readable = || -> false
local FILES = 8
---@param index integer
local function source(index)
	local parts = {}
	local previous = index > 1 and ("Work" .. (index - 1) .. "Class20") or nil
	for class = 1, 20 do
		parts[#parts + 1] = string.format([[
---@class Work%dClass%d
---@field value number
---@field label string
---@field previous %s
local Work%dClass%d = {}
]], index, class, previous or "unknown", index, class)
		for field = 1, 4 do
			parts[#parts + 1] = string.format([[
---@return number
function Work%dClass%d:field%d()
	return self.value + %d
end
]], index, class, field, field)
		end
		parts[#parts + 1] = string.format([[
---@param value number
---@return Work%dClass%d
function Work%dClass%d.new(value)
	local self = setmetatable({}, { __index = Work%dClass%d })
	self.value = value
	self.label = "work%d"
	return self
end
---@return number
function Work%dClass%d:get()
	local total = 0
	for index_ = 1, 4 do
		local next = self.value + index_
		total = total + next
	end
	return total
end
]], index, class, index, class, index, class, index, index, class)
	end
	if previous then
		parts[#parts + 1] = string.format([[
local Previous = require("mod%d")
---@return %s
function Work%dClass1:before()
	return Previous.new(self.value)
end
]], index - 1, previous, index)
	end
	parts[#parts + 1] = string.format("return Work%dClass1\n", index)
	return table.concat(parts, "\n")
end
---@return string[]
local function writeFixture()
	fs.mkdirAll(ROOT)
	local paths = {}
	for index = 1, FILES do
		local path = ROOT .. "/mod" .. index .. ".lua"
		assert(fs.write(path, source(index)), "the fixture file is written: " .. path)
		paths[#paths + 1] = path
	end
	return paths
end
---@param text string
local function positionOf(text)
	local lineNumber = 0
	for line in text:gmatch("[^\n]*") do
		lineNumber += 1
		local column = line:find("[A-Za-z_][A-Za-z0-9_]*")
		if column and line:find("function", 1, true) then
			return { line = lineNumber - 1, character = column - 1 }
		end
	end
	return { line = 0, character = 0 }
end
---@class lye.test.WorkspaceSession
---@field lye lye.Server
---@field server lye.framework.Server
---@field send fun(method: string, params: table<string, unknown>): nil
---@return lye.test.WorkspaceSession
local function session()
	local held = harness.session(ROOT)
	local requestId = 0
	---@param method string
	---@param params table<string, unknown>
	local function send(method, params)
		requestId += 1
		local message = { jsonrpc = "2.0", method = method, params = params, id = requestId }
		if held.connection.onBefore then held.connection.onBefore(message) end
		held.server:handle(message)
		document.onIdle(held.lye, true, false)
	end
	return { lye = held.lye, server = held.server, send = send }
end
---@class lye.test.WorkspaceMeasure
---@field heap number
---@field entries integer
---@field modules integer
---@field analyses integer
---@field bytes number
---@field maxBytes number
---@param lye lye.Server
---@return lye.test.WorkspaceMeasure
local function measure(lye)
	lye.lastMessageAt = 0
	lye:checkpoint(true)
	collectgarbage("collect")
	jit.flush()
	collectgarbage("collect")
	local cacheStats = lye.cache:stats()
	local legacyModules = lye --[[@as { modules: { stats: fun(): { entries: integer } }? } ]] .modules
	local moduleStats = legacyModules ~= nil and legacyModules:stats() or { entries = 0 }
	local entries = cacheStats.entries + moduleStats.entries
	return {
		heap = collectgarbage("count"),
		entries = entries,
		modules = moduleStats.entries,
		analyses = cacheStats.analyses,
		bytes = cacheStats.bytes,
		maxBytes = cacheStats.maxBytes
	}
end
---@param session lye.test.WorkspaceSession
---@param paths string[]
local function openAll(session, paths)
	for index, path in ipairs(paths) do
		if os.getenv("LYE_DEBUG_SESSION_MEMORY") then
			io.stderr:write("open " .. index .. "\n")
			io.stderr:flush()
		end
		local uri = "file://" .. path
		local text = assert(fs.read(path), "the fixture file is read")
		session.send("textDocument/didOpen", { textDocument = { uri = uri, languageId = "lua", version = 1, text = text } })
		local position = positionOf(text)
		session.send("textDocument/hover", { textDocument = { uri = uri }, position = position })
		session.send("textDocument/completion", {
			textDocument = { uri = uri },
			position = position,
			context = { triggerKind = 1 }
		})
		session.send("textDocument/diagnostic", { textDocument = { uri = uri } })
		if index % 4 == 0 then session.lye:checkpoint() end
	end
end
---@param session lye.test.WorkspaceSession
---@param paths string[]
local function editTwo(session, paths)
	for edited = 1, 2 do
		local path = assert(paths[edited])
		local uri = "file://" .. path
		local version = 1
		local inserted = false
		local appendLine = 0
		for edit = 1, 12 do
			version += 1
			local held = assert(session.server.documents:get(uri), "the edited file is open")
			if not inserted then
				appendLine = select(2, held.text:gsub("\n", "\n"))
				session.send("textDocument/didChange", {
					textDocument = { uri = uri, version = version },
					contentChanges = {
						{
							range = { start = { line = appendLine, character = 0 }, ["end"] = { line = appendLine, character = 0 } },
							text = string.format("local extra%d = %d\n", edit, edit)
						}
					}
				})
				inserted = true
			else
				session.send("textDocument/didChange", {
					textDocument = { uri = uri, version = version },
					contentChanges = {
						{
							range = { start = { line = appendLine, character = 0 }, ["end"] = { line = appendLine + 1, character = 0 } },
							text = ""
						}
					}
				})
				inserted = false
			end
			if edit % 3 == 0 then
				session.send("textDocument/hover", { textDocument = { uri = uri }, position = { line = 1, character = 4 } })
			end
		end
	end
end
---@param session lye.test.WorkspaceSession
---@param paths string[]
---@return lye.test.WorkspaceMeasure
---@return lye.test.WorkspaceMeasure
local function runCycle(session, paths)
	openAll(session, paths)
	if os.getenv("LYE_DEBUG_SESSION_MEMORY") then
		io.stderr:write("checkpoint\n")
		io.stderr:flush()
	end
	session.lye:checkpoint(true)
	if os.getenv("LYE_DEBUG_SESSION_MEMORY") then
		io.stderr:write("measure\n")
		io.stderr:flush()
	end
	local opened = measure(session.lye)
	if os.getenv("LYE_DEBUG_SESSION_MEMORY") then
		io.stderr:write("edit\n")
		io.stderr:flush()
	end
	editTwo(session, paths)
	if os.getenv("LYE_DEBUG_SESSION_MEMORY") then
		io.stderr:write("close\n")
		io.stderr:flush()
	end
	for _, path in ipairs(paths) do
		session.send("textDocument/didClose", { textDocument = { uri = "file://" .. path } })
	end
	if os.getenv("LYE_DEBUG_SESSION_MEMORY") then
		io.stderr:write("final measure\n")
		io.stderr:flush()
	end
	return measure(session.lye), opened
end
test.it("holds a workspace session flat across the second cycle", function()
	local paths = writeFixture()
	local current = session()
	current.send("initialize", { capabilities = {}, rootUri = "file://" .. ROOT })
	current.send("initialized", {})
	local first, opened = runCycle(current, paths)
	local second = runCycle(current, paths)
	if os.getenv("LYE_DEBUG_SESSION_MEMORY") then
		print(string.format("cycle 1: heap=%dKiB entries=%d modules=%d", first.heap, first.entries, first.modules))
		print(string.format("cycle 2: heap=%dKiB entries=%d modules=%d", second.heap, second.entries, second.modules))
	end
	---@param what string
	---@param before number
	---@param after number
	---@return string
	local function reason(what, before, after)
		return string.format("%s: cycle 1 %d, cycle 2 %d", what, before, after)
	end
	test.truthy(opened.analyses <= 2, "the analysis cache holds at most two analyses of the open documents: " .. opened.analyses)
	test.truthy(opened.bytes <= opened.maxBytes, string.format("the held analyses fit the budget: %d > %d", opened.bytes, opened.maxBytes))
	test.truthy(second.heap <= first.heap * 1.10 + 512, "the heap does not grow with a second cycle: " .. reason("heap KiB", math.floor(first.heap), math.floor(second.heap)))
	test.truthy(second.entries <= math.ceil(first.entries * 1.10) + 4, "the caches keyed by a closed document are not kept: " .. reason("entries", first.entries, second.entries))
	test.truthy(second.modules <= math.ceil(first.modules * 1.10) + 4, "the module answers do not grow with the session: " .. reason("modules", first.modules, second.modules))
end)
return true
