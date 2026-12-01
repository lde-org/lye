--[[
	A session that keeps editing one document must hold a bounded amount of memory.

	The server re-analyses the text after every burst of changes, and each analysis builds a parse
	tree, scopes, variables and types in the process-wide arena. Everything the previous analysis
	held is supposed to be unreachable once its result is replaced, and the arena's collection at
	the checkpoint is what gives its rows back. This test drives the real server in-process, edits
	one document sixty times, lets the idle checkpoint run, and proves the numbers stop moving.

	It drives the server the way an editor does, through the same handlers and the same idle
	checkpoint, with a connection of its own instead of a pipe: a regression in the lifetime of a
	parse tree or a type reaches this test as a heap or a live-row count that grows with the edits.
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
local ROOT = SCRATCH .. "/session-memory"
local URI = "file://" .. ROOT .. "/main.lua"

-- The server's checkpoint keeps a collection for later when a read on stdin would make progress:
-- an editor is quiet when its pipe is empty. This process's stdin may be a terminal or at end of
-- file, neither of which means "the editor has stopped typing", so the test says the pipe is quiet
-- and the checkpoint runs. The state is fresh for this file, as `lde test` gives every file its
-- own guest runtime.
require("lye-rpc.stdio").readable = function() return false end

--- A document with the shapes an edit keeps rebuilding: classes with fields and methods, a
--- constructor that writes them, and literals the analysis interns. Twenty classes keep one
--- analysis in the low milliseconds, so sixty of them are a session rather than a benchmark.
local function source()
	local parts = {}
	for index = 1, 20 do
		parts[#parts + 1] = string.format([[
---@class SessionClass%d
---@field value number
---@field label string
local SessionClass%d = {}

---@return SessionClass%d
function SessionClass%d.new()
	local self = setmetatable({}, SessionClass%d)
	self.value = %d
	self.label = "label%d"
	return self
end

---@return number
function SessionClass%d:get()
	return self.value
end
]], index, index, index, index, index, index, index, index)
	end
	return table.concat(parts, "\n")
end

local SOURCE = source()

---@class lye.test.Session
---@field lye lye.Server
---@field server lye.framework.Server
---@field send fun(method: string, params: table<string, unknown>, id: integer?): nil
---@field edit fun(version: integer, text: string, insert: boolean): nil

---@return lye.test.Session
local function session()
	-- One connection, no pipe: the transport itself, with the four methods that would touch the
	-- stream answered nowhere, so a request is answered in-process and the idle and before hooks
	-- the server installs still coalesce and checkpoint exactly like stdio.
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	connection.notify = function() end
	---@param self lye.rpc.Connection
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
	---@param id integer?
	local function send(method, params, id)
		requestId += 1
		local message = { jsonrpc = "2.0", method = method, params = params, id = id or requestId }
		-- A request must find the analysis of the text it is about; the framework does this for
		-- every message that is not a change, and hover's handler reads the cached result.
		if connection.onBefore then connection.onBefore(message) end
		server:handle(message)
		-- The debounce is a wait for the editor to stop typing. The test has no editor clock, so it
		-- runs the pass the deadline would have run.
		document.onIdle(lye, true, false)
	end

	return { lye = lye, server = server, send = send }
end

--- The heap after a full collection, in KiB: what the session still holds rather than what it has
--- allocated so far. The traces are flushed first: compiled traces keep the tables they were built
--- from alive until the collector throws them away, which the server does itself at the checkpoint
--- once the heap passes its threshold. Flushing here measures the state, not the warm code, and a
--- trace that outlives a document is a bounded cost the server already pays for.
---@return number
local function heap()
	collectgarbage("collect")
	jit.flush()
	collectgarbage("collect")
	return collectgarbage("count")
end

---@param text string
local function newlineCount(text)
	local count = 0
	for _ in text:gmatch("\n") do count += 1 end
	return count
end

test.it("holds memory and the arena flat across a long editing session", function()
	fs.mkdirAll(ROOT)
	assert(fs.write(ROOT .. "/main.lua", SOURCE), "the workspace file is written")

	local current = session()
	current.send("initialize", { capabilities = {}, rootUri = "file://" .. ROOT })
	current.send("initialized", {})
	current.send("textDocument/didOpen", {
		textDocument = { uri = URI, languageId = "lua", version = 1, text = SOURCE },
	})

	local lye = current.lye
	local A = arena.global()
	local version = 1
	local inserted = false
	local appendLine = 0

	--- One keystroke pair: type a line in at the end of the document, then take it out. The text
	--- is new every other edit, which is what an editor sends while somebody types.
	---@param edit integer
	local function apply(edit)
		version += 1
		if not inserted then
			local held = current.server.documents:get(URI)
			appendLine = newlineCount(assert(held, "the document is open").text)
			current.send("textDocument/didChange", {
				textDocument = { uri = URI, version = version },
				contentChanges = { {
					range = {
						start = { line = appendLine, character = 0 },
						["end"] = { line = appendLine, character = 0 },
					},
					text = string.format("local extra%d = \"text%d\"\n", edit, edit),
				} },
			})
			inserted = true
		else
			current.send("textDocument/didChange", {
				textDocument = { uri = URI, version = version },
				contentChanges = { {
					range = {
						start = { line = appendLine, character = 0 },
						["end"] = { line = appendLine + 1, character = 0 },
					},
					text = "",
				} },
			})
			inserted = false
		end
	end

	--- The quiet checkpoint: no editor message for longer than the debounce, so the idle handler
	--- collects. The server does this between bursts of typing.
	local function checkpoint()
		lye.lastMessageAt = 0
		lye:checkpoint()
	end

	-- Warm up: the first analysis of a document is a cold parse and the workspace scan fills its
	-- caches, neither of which is the session's steady state. The arena's row high-water also
	-- settles here: between two checkpoints several analyses are alive at once, so the first
	-- batches allocate beyond what the final live set needs and a later collection takes the
	-- high-water back. Twenty edits cross that point; the measured session starts after it.
	for edit = 1, 20 do
		apply(edit)
		if edit % 5 == 0 then checkpoint() end
	end
	checkpoint()
	local warmStats = A:stats()
	local warmHeap = heap()

	-- The session: every keystroke is followed by a hover, which is the request an editor sends
	-- while the cursor sits in the text. The checkpoint runs every ten edits, as it does between
	-- typing bursts.
	for edit = 21, 60 do
		apply(edit)
		current.send("textDocument/hover", {
			textDocument = { uri = URI },
			position = { line = 3, character = 8 },
		})
		if edit % 10 == 0 then checkpoint() end
	end
	checkpoint()

	local settledStats = A:stats()
	local settledHeap = heap()
	local weakAnalyses = 0
	for _ in pairs(lye.analysisDiagnostics) do weakAnalyses += 1 end

	-- A replaced analysis is unreachable; its rows are reclaimed by the checkpoint and its tree is
	-- the weak key of its diagnostics. One current analysis may be held, and the predecessor that
	-- the next analysis reads from is the same result while it stands.
	test.truthy(weakAnalyses <= 3,
		"a checkpoint leaves at most the current analysis reachable: " .. weakAnalyses)
	test.truthy(settledStats.live <= warmStats.live + 2000,
		"the live row count plateaus: " .. warmStats.live .. " -> " .. settledStats.live)
	test.truthy(settledStats.rows <= settledStats.live * 8 + 1024,
		"the row high-water stays a multiple of the live set: live " .. settledStats.live
			.. ", rows " .. settledStats.rows)
	test.truthy(settledStats.names <= warmStats.names + 64,
		"the interned names plateau: " .. warmStats.names .. " -> " .. settledStats.names)
	-- Four MiB of slack: the analysis cache's predecessor and the workspace index may move by a
	-- document's worth, but an analysis retained per edit costs far more than this after fifty of
	-- them.
	test.truthy(settledHeap <= warmHeap + 4096,
		"the heap plateaus: " .. math.floor(warmHeap) .. " KiB -> " .. math.floor(settledHeap) .. " KiB")
end)

return true
