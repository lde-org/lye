--[[
	A session over a workspace, not one document: open eight files, ask about each, edit two,
	close all of them, and do it twice.

	The first cycle is the session's warm-up against a cold workspace index; what this test says
	is that the second cycle does not cost more than the first. A cache keyed by a document that
	was never evicted, an interface for every module ever required, or an arena whose arrays keep
	the peak of the first cycle would make the second cycle's heap or row count larger, which is
	what the numbers here catch. The full session driver (twenty files, three cycles) is the
	measurement; this is its shortened form, sized to run with the suite.
]]

local test = require("lde-test")
local fs = require("fs")
local framework = require("lye-framework")
local rpc = require("lye-rpc")
local language = require("lye-lsp.language")
local document = require("lye-lsp.language.document")
local arena = require("lye-doc.arena")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/workspace-memory"

-- The server's checkpoint keeps a collection for later when a read on stdin would make progress:
-- an editor is quiet when its pipe is empty. This process's stdin is not that pipe, so the test
-- says so and the checkpoint runs when asked.
require("lye-rpc.stdio").readable = function() return false end

local FILES = 8

--- One file of the fixture: twenty classes, each with fields and methods and a constructor that
--- writes them, and a require of the file before it so the module interface a document leaves is
--- read back. The shapes are what the analysis keeps rebuilding and the arena keeps allocating,
--- which is what makes a second cycle cost something if it does not reuse the first's rows.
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

---@class lye.test.Session
---@field lye lye.Server
---@field server lye.framework.Server
---@field send fun(method: string, params: table<string, unknown>): nil

---@return lye.test.Session
local function session()
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	connection.notify = function() end
	---@param self { nextId: integer }
	connection.request = function(self)
		self.nextId += 1
		return self.nextId
	end
	local server = framework.Server.new(connection, { name = "lye", version = "test" })
	server:installDefaults()
	local lye = language.attachServer(server)
	local requestId = 0

	---@param method string
	---@param params table<string, unknown>
	local function send(method, params)
		requestId += 1
		local message = { jsonrpc = "2.0", method = method, params = params, id = requestId }
		if connection.onBefore then connection.onBefore(message) end
		server:handle(message)
		document.onIdle(lye, true, false)
	end
	return { lye = lye, server = server, send = send }
end

--- What the session holds after a checkpoint: the heap once nothing unreachable is paid for, and
--- what the arena and its caches still keep.
---@param lye lye.Server
local function measure(lye)
	lye.lastMessageAt = 0
	lye:checkpoint(true)
	collectgarbage("collect")
	jit.flush()
	collectgarbage("collect")
	local stats = arena.global():stats()
	local cacheStats = lye.cache:stats()
	local moduleStats = lye.modules:stats()
	local entries = cacheStats.entries + moduleStats.entries
	for uri in pairs(lye.declaredBy) do entries += 1 end
	for uri in pairs(lye.declarations.open) do entries += 1 end
	return {
		heap = collectgarbage("count"), live = stats.live, rows = stats.rows,
		capacity = stats.capacity, entries = entries, modules = moduleStats.entries,
		analyses = cacheStats.analyses, bytes = cacheStats.bytes, maxBytes = cacheStats.maxBytes,
	}
end

---@param session lye.test.Session
---@param paths string[]
local function openAll(session, paths)
	for index, path in ipairs(paths) do
		local uri = "file://" .. path
		local text = assert(fs.read(path), "the fixture file is read")
		session.send("textDocument/didOpen", {
			textDocument = { uri = uri, languageId = "lua", version = 1, text = text },
		})
		local position = positionOf(text)
		session.send("textDocument/hover", { textDocument = { uri = uri }, position = position })
		session.send("textDocument/completion", {
			textDocument = { uri = uri }, position = position, context = { triggerKind = 1 },
		})
		session.send("textDocument/diagnostic", { textDocument = { uri = uri } })
		if index % 4 == 0 then session.lye:checkpoint() end
	end
end

---@param session lye.test.Session
---@param paths string[]
local function editTwo(session, paths)
	for edited = 1, 2 do
		local uri = "file://" .. paths[edited]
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
					contentChanges = { {
						range = { start = { line = appendLine, character = 0 },
							["end"] = { line = appendLine, character = 0 } },
						text = string.format("local extra%d = %d\n", edit, edit),
					} },
				})
				inserted = true
			else
				session.send("textDocument/didChange", {
					textDocument = { uri = uri, version = version },
					contentChanges = { {
						range = { start = { line = appendLine, character = 0 },
							["end"] = { line = appendLine + 1, character = 0 } },
						text = "",
					} },
				})
				inserted = false
			end
			if edit % 3 == 0 then
				session.send("textDocument/hover", {
					textDocument = { uri = uri }, position = { line = 1, character = 4 },
				})
			end
		end
	end
end

---@param session lye.test.Session
---@param paths string[]
local function runCycle(session, paths)
	openAll(session, paths)
	session.lye:checkpoint(true)
	local opened = measure(session.lye)
	editTwo(session, paths)
	for _, path in ipairs(paths) do
		session.send("textDocument/didClose", { textDocument = { uri = "file://" .. path } })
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
		print(string.format("cycle 1: heap=%dKiB live=%d rows=%d capacity=%d entries=%d modules=%d",
			first.heap, first.live, first.rows, first.capacity, first.entries, first.modules))
		print(string.format("cycle 2: heap=%dKiB live=%d rows=%d capacity=%d entries=%d modules=%d",
			second.heap, second.live, second.rows, second.capacity, second.entries, second.modules))
	end

	local function reason(what, before, after)
		return string.format("%s: cycle 1 %d, cycle 2 %d", what, before, after)
	end

	-- Eight documents open is four analyses' worth of types under the old count, and the arena
	-- charged by source bytes believed that fit the budget. Holding two is what keeps four large
	-- documents from costing three times what they should.
	test.truthy(opened.analyses <= 2,
		"the analysis cache holds at most two analyses of the open documents: " .. opened.analyses)
	test.truthy(opened.bytes <= opened.maxBytes,
		string.format("the held analyses fit the budget: %d > %d", opened.bytes, opened.maxBytes))

	-- Ten percent, with a small absolute floor: a session that re-reads an index it already has
	-- moves by kilobytes, and the point is to catch a document's worth or an arena's worth.
	test.truthy(second.heap <= first.heap * 1.10 + 512,
		"the heap does not grow with a second cycle: " .. reason("heap KiB", math.floor(first.heap), math.floor(second.heap)))
	test.truthy(second.rows <= math.floor(first.rows * 1.10) + 64,
		"the arena's rows do not keep the first cycle's peak: " .. reason("rows", first.rows, second.rows))
	test.truthy(second.live <= math.floor(first.live * 1.10) + 64,
		"the live types do not accumulate: " .. reason("live", first.live, second.live))
	test.truthy(second.capacity <= math.floor(first.capacity * 1.10) + 256,
		"the arena's arrays do not keep the first cycle's capacity: " .. reason("capacity", first.capacity, second.capacity))
	test.truthy(second.entries <= math.ceil(first.entries * 1.10) + 4,
		"the caches keyed by a closed document are not kept: " .. reason("entries", first.entries, second.entries))
	test.truthy(second.modules <= math.ceil(first.modules * 1.10) + 4,
		"the module answers do not grow with the session: " .. reason("modules", first.modules, second.modules))
end)

return true
