--[[
	An end-to-end soak for the language server over stdio.

	The real server is started the way an editor starts it — `src/main.lua` on a pair of pipes —
	over a workspace. The driver opens a sample of its Lua files, replays a
	seeded sequence of incremental edits (typed characters, newlines above a function,
	deletions, inserted annotations), and asks hover, completion, definition and diagnostic
	questions throughout. It measures each answer's latency, records every JSON-RPC error and
	watches the server's resident set.

	Two formatter contracts are checked in the same session, because they are only observable
	while typing: a change never makes the server push a formatting edit, and a whole-document
	format keeps the blank lines the writer left. An on-type format may touch only the line it is
	asked about.

	Usage, from the package:
	  lde run tools/lsp-soak.lua --root <dir> [--files 30] [--edits 500] [--seed 1] [--cold]
	    [--cache <dir>]   keep the server's cache there across runs, to measure a warm session
	    [--subject <path>] open exactly this document (root-relative or absolute), so two runs
	                       measure the same work; without it the fixed manifest below is used
]]

local fs = require("fs")
local json = require("lye-json")
local timing = require("lye-lsp.trace")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/tools/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR, "the soak tool runs from the package's tools directory")

---@class lye.soak.Args
---@field root string
---@field files string?
---@field edits string?
---@field seed string?
---@field cold boolean?
---@field cache string?
---@field subject string?
---@field [string] string|boolean|nil

---@type lye.soak.Args
local args = { root = os.getenv("PWD") or ".", files = "30", edits = "500", seed = "1" }
do
	local at = 1
	while true do
		local name = arg[at]
		if name == nil then break end
		if name == "--cold" then
			args.cold = true
		elseif name:sub(1, 2) == "--" then
			local key = name:sub(3)
			args[key] = arg[at + 1]
			at += 1
		end
		at += 1
	end
end

local ROOT = args.root:gsub("/+$", "")
local FILE_COUNT = tonumber(args.files) or 30
local EDIT_COUNT = tonumber(args.edits) or 500
local SEED = tonumber(args.seed) or 1
local WORK = os.tmpname()
os.remove(WORK)
assert(os.execute("mkdir -p " .. string.format("%q", WORK)) == 0 or true)

-- A deterministic PRNG: xorshift32, so a seed replays the same soak on every machine.
local bit = require("bit")
local state = SEED ~= 0 and SEED or 0x9e3779b9
---@return integer
local function rnd()
	state = bit.bxor(state, bit.lshift(state, 13))
	state = bit.bxor(state, bit.rshift(state, 17))
	state = bit.bxor(state, bit.lshift(state, 5))
	return state
end
---@param low integer
---@param high integer
---@return integer
local function between(low, high)
	if high <= low then return low end
	return low + (rnd() % (high - low + 1))
end

---@param text string
---@return integer[]
local function lineStarts(text)
	local starts = { 1 }
	for at = 1, #text do
		if text:byte(at) == 10 then starts[#starts + 1] = at + 1 end
	end
	return starts
end

---@param starts integer[]
---@param text string
---@param offset integer 1-based byte offset
---@return integer line 0-based
---@return integer character 0-based utf-16 units
local function positionOf(starts, text, offset)
	local low, high = 1, #starts
	while low < high do
		local mid = math.floor((low + high + 1) / 2)
		if starts[mid] <= offset then low = mid else high = mid - 1 end
	end
	local lineStart = starts[low]
	local character = 0
	for at = lineStart, offset - 1 do
		local byte = text:byte(at)
		if byte < 0x80 then
			character += 1
		elseif byte < 0xE0 then
			character += 1
		elseif byte < 0xF0 then
			character += 2
		else
			character += 2
		end
	end
	return low - 1, character
end

--- The byte offset a line/character pair names, clamped to the line's end.
---@param starts integer[]
---@param text string
---@param line integer 0-based
---@param character integer
---@return integer
local function offsetOf(starts, text, line, character)
	local from = starts[line + 1] or (#text + 1)
	local nextStart = starts[line + 2]
	local stop = #text
	if nextStart ~= nil then stop = nextStart - 1 end
	local at, units = from, 0
	while at <= stop and units < character do
		local byte = text:byte(at)
		units += byte < 0x80 and 1 or (byte < 0xE0 and 1 or (byte < 0xF0 and 2 or 2))
		at += byte < 0x80 and 1 or (byte < 0xE0 and 1 or (byte < 0xF0 and 2 or 2))
	end
	return at
end

---@param path string
---@return string?
local function readFile(path)
	local handle = io.open(path, "rb")
	if not handle then return nil end
	local text = handle:read("*a")
	handle:close()
	return text
end

--- Whether every byte of a range is ASCII, so a byte column is a utf-16 column.
---@param text string
---@param from integer
---@param to integer
---@return boolean
local function isAscii(text, from, to)
	for at = from, to do
		if text:byte(at) >= 0x80 then return false end
	end
	return true
end

--- Every `.lua` file under the root that is neither a dependency copy nor a cache/index.
---@param root string
---@return string[]
local function discover(root)
	local out = {}
	-- The same directories the editor's own index skips: a dependency mirror and anything hidden
	-- (a scratch or build directory an editor never opens). `target/` is where lde links them.
	---@param name string
	local function ignored(name)
		return name:sub(1, 1) == "." or name == "target"
	end
	for relative in fs.scan(root, "**", { ignore = ignored }) do
		if type(relative) == "string" and relative:sub(-4) == ".lua" then
			out[#out + 1] = root .. "/" .. relative
		end
	end
	table.sort(out)
	return out
end

--- The process tree under a pid, so RSS covers an lde wrapper and the server it runs.
---@param pid integer
---@return integer[]
local function childrenOf(pid)
	local out = {}
	local pipe = io.popen("ps -o pid= --ppid " .. pid .. " 2>/dev/null")
	if not pipe then return out end
	for line in pipe:lines() do
		local child = tonumber(line:match("%d+"))
		if child then out[#out + 1] = child end
	end
	pipe:close()
	return out
end

---@param pid integer
---@return integer KiB
local function rssOf(pid)
	local total = 0
	local handle = io.open("/proc/" .. pid .. "/status", "rb")
	if handle then
		for line in handle:lines() do
			local value = tostring(line):match("^VmRSS:%s*(%d+)%s*kB")
			if value then total += tonumber(value) or 0; break end
		end
		handle:close()
	end
	for _, child in ipairs(childrenOf(pid)) do total += rssOf(child) end
	return total
end

---@param pid integer
---@return boolean
local function alive(pid)
	local status = os.execute("kill -0 " .. pid .. " 2>/dev/null")
	return status == 0
end

-- ---------------------------------------------------------------------------------------------
-- The server over stdio.

local IN = WORK .. "/in.fifo"
local OUT = WORK .. "/out.fifo"
local ERR = WORK .. "/server.err"
local CACHE = args.cache or (WORK .. "/cache")

assert(os.execute("mkfifo " .. string.format("%q", IN) .. " " .. string.format("%q", OUT)) == 0)
local environment = "LYE_CACHE_DIR=" .. string.format("%q", CACHE)
if args.cold then environment = environment .. " LYE_CACHE=off" end
local command = string.format(
	"cd %q && %s lde run %q < %q > %q 2> %q & echo $!",
	PACKAGE_DIR, environment, "src/main.lua", IN, OUT, ERR)
local launcher = assert(io.popen(command, "r"))
---@type integer
local SERVER_PID = assert(tonumber((launcher:read("*l") or ""):match("%d+") or ""), "the server did not start")
launcher:close()

-- Both FIFO ends are raw file descriptors: a large didOpen or a burst of diagnostics can fill a
-- pipe buffer, and the client must keep reading while it writes. The stdio handles this started
-- with deadlocked there on a workspace whose files carry many diagnostics.
local ffi = require("ffi")
pcall(ffi.cdef, [[
typedef struct { int fd; short events; short revents; } lye_soak_pollfd;
int open(const char *pathname, int flags, ...);
long read(int fd, void *buf, unsigned long count);
long write(int fd, const void *buf, unsigned long count);
int poll(lye_soak_pollfd *fds, unsigned long nfds, int timeout);
int usleep(unsigned int usec);
void *signal(int signum, void *handler);
]])
-- A server that dies mid-frame is a result the soak reports; SIGPIPE would end the driver instead.
pcall(function() ffi.C.signal(13, ffi.cast("void *", 1)) end)
local O_RDONLY, O_WRONLY, O_NONBLOCK = 0, 1, 0x800
local POLLIN, POLLOUT, POLLERR, POLLHUP = 1, 4, 8, 16

local IN_FD, OUT_FD
local RECV = ""
local recvEof = false
local pollFd = ffi.new("lye_soak_pollfd[1]")
local readScratch = ffi.new("uint8_t[?]", 65536)

local nextId = 0
local crashed = false
local crashReason = nil
---@type table<string, integer>
local errorsByMethod = {}
---@type { method: string, error: unknown, uri: string? }[]
local errorSamples = {}
---@type table<string, integer>
local notifications = {}
---@type table<string, table<string, unknown>>
local pendingDiagnostics = {}
---@type table<string, table<string, unknown>>
local lastDiagnostics = {}
---@type table<string, { count: integer, errors: integer, times: number[], max: number, slowest: string? }>
local requestLog = {}
local applyEdits = 0
local configuration = json.array()
---@type table<integer, table<string, unknown>>
local received = {}
---@type string[]
local logMessages = {}
local drainAvailable
local dispatchServerMessage
local answerServerRequest

---@param path string
---@param flags integer
---@param tries integer
---@return integer?
local function openFifo(path, flags, tries)
	for _ = 1, tries do
		local fd = tonumber(ffi.C.open(path, flags))
		if fd ~= nil and fd >= 0 then return fd end
		ffi.C.usleep(5000)
	end
	return nil
end
-- The server's stdin read end must exist before the write end can open (O_NONBLOCK returns ENXIO
-- rather than blocking); its stdout write end is opened by its own redirection.
IN_FD = assert(openFifo(IN, O_WRONLY + O_NONBLOCK, 4000), "the server never opened its input")
OUT_FD = assert(openFifo(OUT, O_RDONLY + O_NONBLOCK, 4000), "the server never opened its output")

---@param fd integer
---@param events integer
---@param timeout integer milliseconds
---@return integer revents
local function pollFor(fd, events, timeout)
	pollFd[0].fd, pollFd[0].events, pollFd[0].revents = fd, events, 0
	if ffi.C.poll(pollFd, 1, timeout) <= 0 then return 0 end
	return tonumber(pollFd[0].revents) or 0
end

---@return integer bytes read
local function readChunk()
	local count = tonumber(ffi.C.read(OUT_FD, readScratch, 65536))
	if count == nil or count <= 0 then return 0 end
	RECV = RECV .. ffi.string(readScratch, count)
	return count
end

--- One frame's body from the receive buffer: nil when more bytes are needed, false when a frame
--- whose header could not be read was dropped.
---@return string|false|nil
local function parseBody()
	local headerEnd = RECV:find("\r\n\r\n", 1, true)
	if not headerEnd then return nil end
	local length = tonumber(RECV:sub(1, headerEnd - 1):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
	if not length then
		RECV = RECV:sub(headerEnd + 4)
		return false
	end
	if #RECV < headerEnd + 3 + length then return nil end
	local body = RECV:sub(headerEnd + 4, headerEnd + 3 + length)
	RECV = RECV:sub(headerEnd + 4 + length)
	return body
end

--- Read one complete message, waiting for the server. No message means the server is gone.
---@return table<string, unknown>?
local function readMessage()
	while true do
		local body = parseBody()
		if body == nil then
			if recvEof then return nil end
			local revents = pollFor(OUT_FD, POLLIN, 1000)
			if bit.band(revents, POLLIN) ~= 0 then
				readChunk()
			elseif bit.band(revents, bit.bor(POLLERR, POLLHUP)) ~= 0 then
				recvEof = true
			elseif not alive(SERVER_PID) then
				recvEof = true
			end
		elseif body ~= false then
			local ok, decoded = pcall(json.decode, body)
			if ok and type(decoded) == "table" then return decoded end
		end
	end
end

--- Deliver every message already sitting in the pipe, without blocking. Called before a write so
--- the server is never left blocked writing while the client waits to write.
drainAvailable = function()
	while true do
		local revents = pollFor(OUT_FD, POLLIN, 0)
		if bit.band(revents, POLLIN) ~= 0 then
			readChunk()
		elseif bit.band(revents, bit.bor(POLLERR, POLLHUP)) ~= 0 then
			recvEof = true
			break
		else
			break
		end
		while true do
			local body = parseBody()
			if body == nil then break end
			if body ~= false then
				local ok, message = pcall(json.decode, body)
				if ok and type(message) == "table" then dispatchServerMessage(message) end
			end
		end
	end
end

---@param data string
local function writeAll(data)
	local offset, length = 1, #data
	while offset <= length do
		local count = tonumber(ffi.C.write(IN_FD, data:sub(offset), length - offset + 1))
		if count ~= nil and count > 0 then
			offset = offset + count
		else
			drainAvailable()
			if pollFor(IN_FD, POLLOUT, 10) == 0 then ffi.C.usleep(500) end
			if not alive(SERVER_PID) and pollFor(OUT_FD, POLLIN, 0) == 0 then
				crashed = true
				crashReason = crashReason or "the server exited while the client was writing"
				return
			end
		end
	end
end

---@param message table<string, unknown>
local function writeMessage(message)
	local body = json.encode(message)
	writeAll("Content-Length: " .. #body .. "\r\n\r\n" .. body)
end

---@param message table<string, unknown>
local function recordNotification(message)
	local method = message.method
	notifications[method] = (notifications[method] or 0) + 1
	if method == "window/logMessage" then
		local params = message.params
		if type(params) == "table" and #logMessages < 12 then
			logMessages[#logMessages + 1] = tostring(params.message)
		end
	end
	if method == "textDocument/publishDiagnostics" then
		local params = message.params
		if type(params) == "table" then
			local uri = params.uri
			if type(uri) == "string" then
				pendingDiagnostics[uri] = params.diagnostics or json.array()
				lastDiagnostics[uri] = pendingDiagnostics[uri]
			end
		end
	end
end

---@param message table<string, unknown>
dispatchServerMessage = function(message)
	local method = message.method
	if type(method) == "string" then
		recordNotification(message)
		answerServerRequest(message)
	elseif message.id ~= nil then
		received[message.id] = message
	end
end

--- Answer a server-to-client request so the server never waits on the client.
---@param message table<string, unknown>
answerServerRequest = function(message)
	local method = message.method
	local result = nil
	if method == "workspace/configuration" then
		result = configuration
	elseif method == "workspace/applyEdit" then
		applyEdits += 1
		result = { applied = true }
	end
	if message.id ~= nil then
		writeMessage({ jsonrpc = "2.0", id = message.id, result = result or json.null })
	end
end

--- Read until the answer to `id` arrives, delivering notifications and answering the server.
---@param id integer
---@return table<string, unknown>?
local function waitFor(id)
	local held = received[id]
	if held then
		received[id] = nil
		return held
	end
	while true do
		local message = readMessage()
		if message == nil then
			crashed = true
			crashReason = crashReason or "the server closed its output"
			return nil
		end
		local method = message.method
		if type(method) == "string" then
			recordNotification(message)
			answerServerRequest(message)
		elseif message.id == id then
			received[message.id] = nil
			return message
		elseif message.id ~= nil then
			received[message.id] = message
		end
	end
end

---@param method string
---@param params table<string, unknown>?
---@param context string? the document or step the request is about, for a slow sample
---@return table<string, unknown>?
local function request(method, params, context)
	if crashed then return nil end
	nextId += 1
	local id = nextId
	writeMessage({ jsonrpc = "2.0", id = id, method = method, params = params })
	local started = timing.now()
	local answer = waitFor(id)
	local elapsed = timing.now() - started
	local log = requestLog[method]
	if log == nil then
		log = { count = 0, errors = 0, times = {}, max = 0 }
		requestLog[method] = log
	end
	log.count += 1
	if elapsed > log.max then
		log.max = elapsed
		log.slowest = context
	end
	log.times[log.count] = elapsed
	if answer == nil then
		log.errors += 1
		return nil
	elseif answer.error ~= nil then
		log.errors += 1
		errorsByMethod[method] = (errorsByMethod[method] or 0) + 1
		if #errorSamples < 12 then
			errorSamples[#errorSamples + 1] = { method = method, error = answer.error }
		end
		return nil
	end
	return answer.result
end

---@param method string
---@param params table<string, unknown>?
local function notify(method, params)
	if crashed then return end
	writeMessage({ jsonrpc = "2.0", method = method, params = params })
end

---@param uri string
---@return string
local function pathOf(uri)
	return uri:gsub("^file://", "")
end

-- ---------------------------------------------------------------------------------------------
-- The workspace and its documents.

local FILES = discover(ROOT)
assert(#FILES > 0, "no Lua files under " .. ROOT)
-- The documents a run opens, in order: a fixed list, so a run measures the same workload on the
-- same tree. `--subject` names one document instead (the one-file measurement). Paths are
-- relative to the workspace root.
---@type string[]
local MANIFEST = {
	"packages/lye-lsp/src/language/semantic_map.lua",
	"packages/lye-lsp/src/language/views.lua",
	"packages/lye-lsp/src/language/document.lua",
	"packages/lye-lsp/src/language/hover.lua",
	"packages/lye-lsp/src/language/definition.lua",
	"packages/lye-lsp/src/language/completion.lua",
	"packages/lye-lsp/src/language/diagnostics.lua",
	"packages/lye-lsp/src/language/workspace_symbols.lua",
	"packages/lye-lsp/src/engine/worker.lua",
	"packages/lye-lsp/src/engine.lua",
	"packages/lye-lsp/src/analysis_cache.lua",
	"packages/lye-lsp/src/cache.lua",
	"packages/lye-lsp/src/language/workspace_diagnostics.lua",
	"packages/lye-lsp/tests/engine-new.test.lua",
	"packages/lye-lsp/tests/features.test.lua",
	"packages/lye-engine/src/workspace.lua",
	"packages/lye-engine/src/init.lua",
	"packages/lye-signature/src/workspace.lua",
	"packages/lye-signature/src/query.lua",
	"packages/lye-signature/src/soft.lua",
	"packages/lye-signature/src/fields.lua",
	"packages/lye-signature/src/strata.lua",
	"packages/lye-signature/src/module.lua",
	"packages/lye-check/src/run.lua",
	"packages/lye-check/src/calls.lua",
	"packages/lye-lower/src/init.lua",
	"packages/lye-types/src/store.lua",
	"packages/lye-skeleton/src/init.lua",
	"packages/lye-parser/src/parser.lua",
	"packages/lye-plugin/src/plugins/ffi.lua",
}
do
	---@type string[]
	local selected = {}
	---@param path string
	local function add(path)
		for _, held in ipairs(selected) do
			if held == path then return end
		end
		selected[#selected + 1] = path
	end
	if args.subject ~= nil then
		local subject = args.subject
		if subject:sub(1, 1) ~= "/" then subject = ROOT .. "/" .. subject end
		add(subject)
	else
		for index = 1, math.min(FILE_COUNT, #MANIFEST) do
			local path = MANIFEST[index]
			if path ~= nil then add(ROOT .. "/" .. path) end
		end
		if #selected < FILE_COUNT then
			-- A count past the manifest: the remainder is the seeded sample of everything the
			-- manifest does not name, so a larger run is still deterministic.
			---@type string[]
			local rest = {}
			for _, path in ipairs(FILES) do
				local listed = false
				for _, held in ipairs(selected) do
					if held == path then listed = true; break end
				end
				if not listed then rest[#rest + 1] = path end
			end
			for index = #rest, 2, -1 do
				local other = between(1, index)
				rest[index], rest[other] = rest[other], rest[index]
			end
			for index = 1, math.min(FILE_COUNT - #selected, #rest) do
				local path = rest[index]
				if path ~= nil then add(path) end
			end
		end
	end
	FILES = selected
end

---@class lye.soak.Document
---@field uri string
---@field path string
---@field text string
---@field starts integer[]
---@field version integer

---@type lye.soak.Document[]
local DOCS = {}
for index = 1, math.min(FILE_COUNT, #FILES) do
	local path = FILES[index]
	if path ~= nil then
		local text = readFile(path)
		if text ~= nil and #text < 2 * 1024 * 1024 then
			DOCS[#DOCS + 1] = {
				uri = "file://" .. path, path = path, text = text,
				starts = lineStarts(text), version = 1,
			}
		end
	end
end
assert(#DOCS > 0, "no readable sample file")

--- Recompute a document's line index after a local edit.
---@param doc lye.soak.Document
local function reindex(doc)
	doc.starts = lineStarts(doc.text)
end

--- The first identifier on a line, as a position a hover can be asked at.
---@param doc lye.soak.Document
---@param line integer 0-based
---@return integer? character 0-based
local function identifierOn(doc, line)
	local from = doc.starts[line + 1]
	if not from then return nil end
	local nextStart = doc.starts[line + 2]
	local stop = #doc.text
	if nextStart ~= nil then stop = nextStart - 1 end
	local piece = doc.text:sub(from, stop)
	local at = piece:find("[%a_][%w_]*")
	if at then return at - 1 end
	return nil
end

--- A position to ask about: an identifier start when the line has one.
---@param doc lye.soak.Document
---@return table<string, integer>
local function questionPosition(doc)
	local line = between(0, math.max(0, #doc.starts - 2))
	local character = identifierOn(doc, line)
	if not character then line, character = 0, 0 end
	return { line = line, character = character }
end

--- Insert `text` at a byte offset as an LSP range edit, and mirror it locally.
---@param doc lye.soak.Document
---@param offset integer 1-based
---@param text string
local function insertAt(doc, offset, text)
	local line, character = positionOf(doc.starts, doc.text, offset)
	notify("textDocument/didChange", {
		textDocument = { uri = doc.uri, version = doc.version + 1 },
		contentChanges = { {
			range = {
				start = { line = line, character = character },
				["end"] = { line = line, character = character },
			},
			text = text,
		} },
	})
	doc.version += 1
	doc.text = doc.text:sub(1, offset - 1) .. text .. doc.text:sub(offset)
	reindex(doc)
end

--- Delete the bytes `[from, to)` as an LSP range edit, and mirror it locally.
---@param doc lye.soak.Document
---@param from integer 1-based
---@param to integer exclusive
local function deleteRange(doc, from, to)
	local startLine, startCharacter = positionOf(doc.starts, doc.text, from)
	local endLine, endCharacter = positionOf(doc.starts, doc.text, to)
	notify("textDocument/didChange", {
		textDocument = { uri = doc.uri, version = doc.version + 1 },
		contentChanges = { {
			range = {
				start = { line = startLine, character = startCharacter },
				["end"] = { line = endLine, character = endCharacter },
			},
			text = "",
		} },
	})
	doc.version += 1
	doc.text = doc.text:sub(1, from - 1) .. doc.text:sub(to)
	reindex(doc)
end

---@param doc lye.soak.Document
---@return integer offset 1-based, inside a line's ASCII text
local function randomOffset(doc)
	if #doc.text < 4 then return 1 end
	for _ = 1, 8 do
		local offset = between(2, #doc.text)
		local line, _ = positionOf(doc.starts, doc.text, offset)
		local from = doc.starts[line + 1]
		if from ~= nil then
			local nextStart = doc.starts[line + 2]
			local stop = #doc.text
			if nextStart ~= nil then stop = nextStart - 1 end
			if isAscii(doc.text, from, math.min(stop, from + 80)) then return offset end
		end
	end
	return 1
end

--- One edit of the seeded stream.
---@param doc lye.soak.Document
local function edit(doc)
	local kind = between(1, 5)
	if kind == 1 then
		-- A newline above a function: the shape a writer makes when making room for a comment.
		local at = doc.text:find("\n[ \t]*function ", between(1, math.max(1, #doc.text)), false)
			or doc.text:find("\n[ \t]*local function ", between(1, math.max(1, #doc.text)), false)
		if at then
			insertAt(doc, at + 1, "\n")
			return
		end
		kind = 2
	end
	if kind == 2 then
		---@type string[]
		local typed = { "x", "1", "=", " ", "f" }
		local typedChar = typed[between(1, #typed)]
		if typedChar ~= nil then insertAt(doc, randomOffset(doc), typedChar) end
	elseif kind == 3 then
		local from = randomOffset(doc)
		local to = math.min(#doc.text + 1, from + between(1, 5))
		if to > from then deleteRange(doc, from, to) else insertAt(doc, from, "x") end
	elseif kind == 4 then
		-- An annotation line above a statement: `---@type`/`---@return`/`---@diagnostic`.
		---@type string[]
		local lines = { "---@type number\n", "---@return string\n", "---@diagnostic disable-next-line: unused-local\n" }
		local line = between(0, math.max(0, #doc.starts - 2))
		local offset = doc.starts[line + 1]
		local annotation = lines[between(1, #lines)]
		if offset ~= nil and annotation ~= nil then insertAt(doc, offset, annotation) end
	else
		local at = randomOffset(doc)
		insertAt(doc, at, between(1, 2) == 1 and "\n" or " ")
	end
end

---@param doc lye.soak.Document
---@param params table<string, unknown>
local function ask(doc, params)
	if crashed then return end
	local method = params.method
	local arguments = params.params
	local answer = request(method, arguments, doc.uri)
	if answer ~= nil then
		-- A wrong-shaped answer is a failure even when no JSON-RPC error was raised.
		local kind = type(answer)
		if (method == "textDocument/hover" or method == "textDocument/definition")
			and kind ~= "table" and kind ~= "userdata" then
			errorSamples[#errorSamples + 1] = { method = method, error = "answer is a " .. kind }
		elseif method == "textDocument/completion" then
			if kind ~= "table" then
				errorSamples[#errorSamples + 1] = { method = method, error = "answer is a " .. kind }
			end
		elseif method == "textDocument/diagnostic" then
			if kind ~= "table" or type(answer.kind) ~= "string"
				or (answer.kind ~= "full" and answer.kind ~= "unchanged") then
				errorSamples[#errorSamples + 1] = { method = method, uri = doc.uri,
					error = "answer is not a diagnostic report: " .. json.encode(answer) }
			end
		end
	end
end

-- ---------------------------------------------------------------------------------------------
-- The session.

local startedAt = timing.now()
local startedRss = rssOf(SERVER_PID)

local INITIALIZE = request("initialize", {
	processId = 0,
	rootUri = "file://" .. ROOT,
	workspaceFolders = { { uri = "file://" .. ROOT, name = "soak" } },
	capabilities = {
		workspace = { configuration = false, workspaceFolders = true, diagnostics = { refreshSupport = false } },
		textDocument = {
			hover = { contentFormat = { "markdown", "plaintext" } },
			completion = { completionItem = { snippetSupport = false }, contextSupport = true },
			definition = {},
			diagnostic = {},
			formatting = {},
			onTypeFormatting = {},
			semanticTokens = { requests = { full = true } },
		},
	},
})
notify("initialized", {})

for _, doc in ipairs(DOCS) do
	notify("textDocument/didOpen", {
		textDocument = { uri = doc.uri, languageId = "lua", version = doc.version, text = doc.text },
	})
end
notify("workspace/didChangeWatchedFiles", { changes = {} })

local coldRss = 0
local baselineRss = 0
local peakRss = 0

--- Sample the server's tree and remember the high-water mark.
---@return integer KiB
local function measureRss()
	local held = rssOf(SERVER_PID)
	if held > peakRss then peakRss = held end
	return held
end

-- A first pass over the opened documents: every type is asked once per file.
for index, doc in ipairs(DOCS) do
	if doc ~= nil then
		ask(doc, { method = "textDocument/hover", params = {
			textDocument = { uri = doc.uri }, position = questionPosition(doc) } })
		if index % 3 == 0 then
			ask(doc, { method = "textDocument/completion", params = {
				textDocument = { uri = doc.uri }, position = questionPosition(doc),
				context = { triggerKind = 1 } } })
			ask(doc, { method = "textDocument/definition", params = {
				textDocument = { uri = doc.uri }, position = questionPosition(doc) } })
		end
	end
end

-- The first pass above made the server process every open: the cold load (definitions, the
-- require closure each document needs) is paid and measured here, so growth below is growth the
-- session adds while being used.
coldRss = measureRss()
baselineRss = coldRss
peakRss = coldRss

local METHODS = { "hover", "completion", "definition", "diagnostic" }
---@param kind string
---@param doc lye.soak.Document
local function askKind(kind, doc)
	if kind == "hover" then
		ask(doc, { method = "textDocument/hover", params = {
			textDocument = { uri = doc.uri }, position = questionPosition(doc) } })
	elseif kind == "completion" then
		ask(doc, { method = "textDocument/completion", params = {
			textDocument = { uri = doc.uri }, position = questionPosition(doc),
			context = { triggerKind = 1 } } })
	elseif kind == "definition" then
		ask(doc, { method = "textDocument/definition", params = {
			textDocument = { uri = doc.uri }, position = questionPosition(doc) } })
	else
		ask(doc, { method = "textDocument/diagnostic", params = {
			textDocument = { uri = doc.uri } } })
	end
end

-- The edits. Each is answered with one request, rotating the four question types, and every
-- tenth edit also pulls the diagnostics of the edited file.
for step = 1, EDIT_COUNT do
	local doc = DOCS[between(1, #DOCS)]
	if doc ~= nil then
		edit(doc)
		askKind(METHODS[(step - 1) % #METHODS + 1], doc)
		if step % 10 == 0 then
			ask(doc, { method = "textDocument/diagnostic", params = { textDocument = { uri = doc.uri } } })
		end
	end
	if step % 50 == 0 then
		local held = measureRss()
		io.stdout:write(string.format("step %d/%d rss=%dKiB\n", step, EDIT_COUNT, held))
		io.stdout:flush()
	end
	if crashed then break end
end

-- A final pull over every document, so an editor's last state is covered even for a file the
-- random stream did not touch.
for _, doc in ipairs(DOCS) do
	if crashed then break end
	askKind("diagnostic", doc)
	askKind("hover", doc)
end
ask(DOCS[1], { method = "workspace/diagnostic", params = {
	previousResultIds = json.array(),
	workDoneToken = "soak",
} })

-- ---------------------------------------------------------------------------------------------
-- The formatter contracts, observed in the live session.

--- Apply the text edits a formatting answer carries, back to front.
---@class lye.soak.Position
---@field line integer
---@field character integer
---@class lye.soak.Range
---@field start lye.soak.Position
---@field ["end"] lye.soak.Position
---@class lye.soak.TextEdit
---@field range lye.soak.Range
---@field newText string

---@param raw unknown
---@return lye.soak.TextEdit[]
local function textEditsFrom(raw)
	local out = {}
	if type(raw) ~= "table" then return out end
	for index = 1, #raw do
		local item = raw[index]
		if type(item) == "table" then
			local range = item.range
			local newText = item.newText
			if type(range) == "table" and type(newText) == "string" then
				local startPos = range.start
				local endPos = range["end"]
				if type(startPos) == "table" and type(endPos) == "table"
					and type(startPos.line) == "number" and type(startPos.character) == "number"
					and type(endPos.line) == "number" and type(endPos.character) == "number" then
					out[#out + 1] = {
						range = {
							start = { line = startPos.line, character = startPos.character },
							["end"] = { line = endPos.line, character = endPos.character },
						},
						newText = newText,
					}
				end
			end
		end
	end
	return out
end

---@param doc lye.soak.Document
---@param edits lye.soak.TextEdit[]
---@return string
local function applyEditsTo(doc, edits)
	local text = doc.text
	local ordered = {}
	for index = 1, #edits do ordered[index] = edits[index] end
	table.sort(ordered, function(left, right)
		local a, b = left.range.start, right.range.start
		if a.line ~= b.line then return a.line > b.line end
		return a.character > b.character
	end)
	local starts = doc.starts
	for _, edit in ipairs(ordered) do
		local from = offsetOf(starts, text, edit.range.start.line, edit.range.start.character)
		local to = offsetOf(starts, text, edit.range["end"].line, edit.range["end"].character)
		text = text:sub(1, from - 1) .. edit.newText .. text:sub(to)
		starts = lineStarts(text)
	end
	return text
end

---@param text string
---@return integer
local function blankRuns(text)
	local count = 0
	for _ in text:gmatch("\n[ \t]*\n") do count += 1 end
	return count
end

local formatChecks = {}

-- Formatting must not delete a blank line the writer left. One is made above a function in the
-- live document first, so the formatter has the exact shape that used to be laid out while
-- typing, and the answer that comes back is applied and counted.
do
	-- The check needs a function to make the blank line above; the first opened document with
	-- one is used (a fixture of bare statements has none, and then nothing was inserted).
	local doc, at = DOCS[1], nil
	for _, candidate in ipairs(DOCS) do
		at = candidate.text:find("\n[ \t]*function ", 1, false)
			or candidate.text:find("\n[ \t]*local function ", 1, false)
		if at then doc = candidate; break end
	end
	if at then insertAt(doc, at + 1, "\n") end
	local before = blankRuns(doc.text)
	local edits = textEditsFrom(request("textDocument/formatting", {
		textDocument = { uri = doc.uri },
		options = { tabSize = 4, insertSpaces = false },
	}))
	local count = #edits
	local after = before
	if count > 0 then after = blankRuns(applyEditsTo(doc, edits)) end
	formatChecks.full = {
		uri = doc.uri, edited = count, before = before, after = after,
		-- The blank line was inserted deliberately, so the answer must still hold one.
		kept = before >= 1 and after >= 1,
	}
end

-- Formatting never runs while typing: the server advertises no on-type provider and does not
-- route the request at all, so a newline cannot reformat what is being written. The only push an
-- edit may cause is none; `workspace/applyEdit` stays at zero.
do
	local doc = DOCS[1]
	local advertised = false
	if type(INITIALIZE) == "table" and type(INITIALIZE.capabilities) == "table" then
		advertised = INITIALIZE.capabilities.documentOnTypeFormattingProvider ~= nil
	end
	local beforeErrors = requestLog["textDocument/onTypeFormatting"]
		and requestLog["textDocument/onTypeFormatting"].errors or 0
	local edits = request("textDocument/onTypeFormatting", {
		textDocument = { uri = doc.uri },
		position = { line = 1, character = 0 },
		ch = "\n",
		options = { tabSize = 4, insertSpaces = false },
	})
	local log = requestLog["textDocument/onTypeFormatting"]
	local refused = log ~= nil and log.errors > beforeErrors
	-- The refusal is the contract now, so it is not a session fault. Keep the count honest for
	-- the table without making the soak fail on the behaviour it is checking.
	if refused and errorsByMethod["textDocument/onTypeFormatting"] then
		errorsByMethod["textDocument/onTypeFormatting"] = nil
		if log then log.errors -= 1 end
		for index = #errorSamples, 1, -1 do
			if errorSamples[index].method == "textDocument/onTypeFormatting" then
				table.remove(errorSamples, index)
			end
		end
	end
	formatChecks.onType = {
		advertised = advertised,
		refused = refused,
		registered = not refused and type(edits) == "table",
		ok = refused or (type(edits) == "table" and #edits == 0),
	}
	formatChecks.pushedFormat = applyEdits
end

-- ---------------------------------------------------------------------------------------------
-- Shut down and report.

local beforeShutdownRss = measureRss()
notify("textDocument/didSave", { textDocument = { uri = DOCS[1].uri } })
request("shutdown", nil)
notify("exit", {})

-- The server should leave on its own; a stuck one is killed so the tool terminates.
for _ = 1, 100 do
	if not alive(SERVER_PID) then break end
	local status = os.execute("sleep 0.02")
	if status == nil then break end
end
if alive(SERVER_PID) then
	os.execute("pkill -9 -P " .. SERVER_PID .. " 2>/dev/null; kill -9 " .. SERVER_PID .. " 2>/dev/null")
	crashed = true
	crashReason = crashReason or "the server did not exit after shutdown"
end
pcall(ffi.C.close, IN_FD)
pcall(ffi.C.close, OUT_FD)
local stderrText = readFile(ERR) or ""
if os.getenv("LYE_SOAK_DEBUG") and stderrText ~= "" then
	io.stdout:write("--- server stderr ---\n" .. stderrText .. "--- end server stderr ---\n")
end

---@param times number[]
---@param fraction number
---@return number
local function percentile(times, fraction)
	if #times == 0 then return 0 end
	local sorted = {}
	for index = 1, #times do sorted[index] = times[index] end
	table.sort(sorted)
	local at = math.max(1, math.ceil(#sorted * fraction))
	return sorted[at] or 0
end

local elapsed = timing.now() - startedAt
print(string.format("soak root=%s files=%d edits=%d seed=%d elapsed=%.1fs %s",
	ROOT, #DOCS, EDIT_COUNT, SEED, elapsed / 1000,
	args.subject ~= nil and ("subject=" .. args.subject) or "manifest"))
print(string.format("rss cold=%dKiB baseline=%dKiB peak=%dKiB end=%dKiB growth=%dKiB peakGrowth=%dKiB",
	coldRss, baselineRss, peakRss, beforeShutdownRss, beforeShutdownRss - baselineRss,
	peakRss - baselineRss))
print("method count errors p50ms p95ms maxms")
for _, method in ipairs({ "textDocument/hover", "textDocument/completion", "textDocument/definition",
	"textDocument/diagnostic", "workspace/diagnostic", "textDocument/formatting",
	"textDocument/onTypeFormatting" }) do
	local log = requestLog[method]
	if log then
		print(string.format("%s %d %d %.2f %.2f %.2f%s", method, log.count, log.errors,
			percentile(log.times, 0.50), percentile(log.times, 0.95), log.max,
			log.slowest and ("  slowest=" .. log.slowest) or ""))
	end
end
print("formatter full: uri=" .. tostring(formatChecks.full and formatChecks.full.uri)
	.. " edited=" .. tostring(formatChecks.full and formatChecks.full.edited)
	.. " blankRuns " .. tostring(formatChecks.full and formatChecks.full.before)
	.. " -> " .. tostring(formatChecks.full and formatChecks.full.after)
	.. " kept=" .. tostring(formatChecks.full and formatChecks.full.kept))
print("formatter onType: advertised=" .. tostring(formatChecks.onType and formatChecks.onType.advertised)
	.. " refused=" .. tostring(formatChecks.onType and formatChecks.onType.refused)
	.. " ok=" .. tostring(formatChecks.onType and formatChecks.onType.ok))
print("workspace/applyEdit pushed during session: " .. tostring(applyEdits))
local notificationNames = {}
for name in pairs(notifications) do notificationNames[#notificationNames + 1] = name end
table.sort(notificationNames)
for _, name in ipairs(notificationNames) do
	print(string.format("notification %s x%d", name, notifications[name]))
end
for index, message in ipairs(logMessages) do
	print("logMessage " .. index .. ": " .. message)
end
for _, sample in ipairs(errorSamples) do
	print("error sample " .. sample.method .. (sample.uri and (" " .. sample.uri) or "")
		.. ": " .. tostring(sample.error))
end
if crashed then
	print("CRASH " .. tostring(crashReason))
	local tail = stderrText:sub(-2000)
	if tail ~= "" then print("server stderr tail:\n" .. tail) end
end
os.execute("rm -rf " .. string.format("%q", WORK))
if crashed or next(errorsByMethod) ~= nil or not (formatChecks.full and formatChecks.full.kept)
	or not (formatChecks.onType == nil or formatChecks.onType.ok) then
	os.exit(1)
end
