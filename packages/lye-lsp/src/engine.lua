--[[
	The disposable engine thread.

	The whole language state the server used to run in its own thread — `language.attach` on a
	server with a connection that goes nowhere — lives in one `threading` state instead. The main
	thread holds the protocol, the open texts and the manifest; an edited document's notifications
	and every request about one are forwarded to the engine and its answer is returned as it came.

	What crosses is the protocol's own shapes: a message in (method, params), an answer out. They
	are copied with `string.buffer`, so no Lua value is shared between the states, and the engine
	answers exactly what the in-process state answers because it *is* that state.

	The thread is disposable: after `IDLE_CLOSE_MS` with no dirty document and no request, `idle`
	closes it and joins it, and its heap goes back to the process (a joined state returns its
	pages). The next edit starts a new one.
]]

local fs = require("fs")
local timing = require("lye-lsp.timing")
local cache = require("lye-lsp.cache")
local json = require("lye-json")

local engine = {}

--- How long a thread with no dirty document and no request is kept. An editor that saves and
--- moves on closes it quickly; one that is typing keeps the analyses that make a keystroke cheap.
engine.IDLE_CLOSE_MS = 10000

--- How long one wait for a reply sleeps before the thread is looked at again. A reply already
--- queued is popped without sleeping.
local POLL_MS = 20

--- Notifications the engine sends the client: diagnostics, log messages, a capability request.
---@type table<string, unknown>[]
local pending_ = {}

---@class lye.engine.State
---@field inbox threading.Channel
---@field outbox threading.Channel
---@field handle threading.Handle
---@field startedAt number
---@field closed boolean

---@class lye.engine.Host
---@field server lye.framework.Server

---@type lye.engine.State?
local state = nil
---@type lye.engine.Host?
local serverState = nil
---@type string?
local errorMessage = nil
local nextId = 0
local lastActivity = 0
---@type table<string, boolean>
local dirty = {}
---@type table<string, integer?>
local versions = {}
--- Notifications the router answered itself, held until something actually needs the engine. The
--- engine's session needs the open that came before a change or a request, and replaying it then
--- costs the same start it would have cost then; a document answered from its record never pays.
---@type lye.engine.Message[]
local deferred = {}

---@param host lye.engine.Host
function engine.configure(host)
	serverState = host
end

---@return string?
function engine.lastError()
	return errorMessage
end

---@param uri string
---@return boolean
function engine.isDirty(uri)
	return dirty[uri] == true
end

---@return integer
function engine.dirtyCount()
	local count = 0
	for _ in pairs(dirty) do count += 1 end
	return count
end

---@param uri string
local function pathOf(uri)
	if uri:sub(1, 7) ~= "file://" then return nil end
	return uri:sub(8)
end

local function currentConfig()
	local frameworkServer = serverState and serverState.server
	local roots = frameworkServer and frameworkServer.rootPaths or {}
	if #roots == 0 and frameworkServer and frameworkServer.rootPath then roots = { frameworkServer.rootPath } end
	local rootPath = frameworkServer and frameworkServer.rootPath or nil
	-- A run that named its cache (`--cache`, `LYE_CACHE_DIR`) keeps it; otherwise everything goes
	-- beside the workspace, which is where the indexer writes the records the router reads.
	local cacheRoot = cache.named() and cache.root() or nil
	if not cacheRoot and rootPath then cacheRoot = rootPath:gsub("[/\\]+$", "") .. "/.lye" end
	return {
		rootPath = rootPath,
		rootPaths = roots,
		encoding = frameworkServer and frameworkServer.encoding or "utf-16",
		cacheRoot = cacheRoot,
		cacheEnabled = cache.enabled(),
	}
end

--- Deliver a notification the engine pushed. Diagnostics and log messages are the client's; the
--- engine's state is the only thing that produced them.
---@param message table<string, unknown>
local function deliver(message)
	local target = serverState
	if not target then
		pending_[#pending_ + 1] = message
		return
	end
	local method = message.method
	if type(method) ~= "string" then return end
	-- The engine encoded the parameters where their `json.array` tags still were.
	local text = message.paramsJson
	target.server:notify(method, type(text) == "string" and json.raw(text) or message.params)
end

--- Pop and deliver every notification already in the outbox, without waiting.
local function drain()
	-- A notification that arrived before the session named itself was queued rather than dropped;
	-- it belongs to the client just the same.
	if #pending_ > 0 then
		local held = pending_
		pending_ = {}
		for _, message in ipairs(held) do deliver(message) end
	end
	local current = state
	if not current then return end
	local message = current.outbox:pop()
	while message ~= nil do
		---@cast message table<string, unknown>
		if message.kind == "notification" then deliver(message) end
		message = current.outbox:pop()
	end
end

--- Start one worker. Nothing but its upvalues crosses: the configuration and the two channel
--- addresses, all `string.buffer` values.
local function start()
	local threading = require("threading")
	local inbox = threading.channel()
	local outbox = threading.channel()
	local inboxAddress, outboxAddress = inbox:address(), outbox:address()
	local config = currentConfig()
	local handle = threading.spawn(function()
		return require("lye-lsp.engine.worker").run(config, inboxAddress, outboxAddress)
	end)
	state = { inbox = inbox, outbox = outbox, handle = handle, startedAt = timing.now(), closed = false }
	errorMessage = nil
	lastActivity = timing.now()
	if #deferred > 0 then
		-- The notifications a record answered are the session's history: replay them before
		-- whatever asked for the thread, so its documents and versions are where the caller's are.
		local held = deferred
		deferred = {}
		for _, message in ipairs(held) do state.inbox:push(message) end
	end
	if #pending_ > 0 then
		local held = pending_
		pending_ = {}
		for _, message in ipairs(held) do deliver(message) end
	end
end

--- The thread, if it is still usable. A worker that finished — a setup error, a channel it could
--- not answer — is joined so its memory goes, and the next caller starts a fresh one.
---@param startIfNeeded boolean?
local function usable(startIfNeeded)
	local current = state
	if current then
		if current.handle:done() then
			local ok, err = pcall(current.handle.join, current.handle)
			if not ok then errorMessage = tostring(err) end
			pcall(current.outbox.close, current.outbox)
			pcall(current.inbox.close, current.inbox)
			state = nil
			current = nil
		end
	end
	if not current and startIfNeeded then
		local ok, err = pcall(start)
		if not ok then
			errorMessage = tostring(err)
			return nil
		end
		current = state
	end
	return current
end

--- Send one message and wait for the reply that carries its id, delivering the notifications the
--- engine makes on the way. This is the one wait; a request and a flush differ only in what the
--- worker does with it.
---@param message table<string, unknown>
---@param touch boolean? count this as activity, which keeps the thread open
local function roundTrip(message, touch)
	local current = usable(true)
	if not current then return nil end
	nextId += 1
	local id = nextId
	message.id = id
	if touch ~= false then lastActivity = timing.now() end
	if not current.inbox:push(message) then
		usable(false)
		return nil
	end
	while true do
		local reply = current.outbox:pop()
		while reply ~= nil do
			---@cast reply table<string, unknown>
			if reply.id == id then
				if reply.ok == false then errorMessage = tostring(reply.error or "engine failed") end
				return reply
			elseif reply.kind == "notification" then
				deliver(reply)
			end
			reply = current.outbox:pop()
		end
		if current.handle:done() then
			local ok, err = pcall(current.handle.join, current.handle)
			if not ok then errorMessage = tostring(err) end
			pcall(current.outbox.close, current.outbox)
			pcall(current.inbox.close, current.inbox)
			if state == current then state = nil end
			return nil
		end
		current.outbox:wait(POLL_MS)
	end
end

--- Forward one request and wait for the answer. Notifications pushed while it runs are delivered
--- in order, so a diagnostics publication that an analysis makes is not lost behind the reply.
---@param method string
---@param params unknown
---@return unknown
function engine.request(method, params)
	local reply = roundTrip({ kind = "request", method = method, params = params }, true)
	if not reply then return nil end
	-- The engine encoded its answer where its `json.array` tags still were; the copy that crossed
	-- the channel would write an empty list as `{}`.
	local text = reply.resultJson
	if type(text) == "string" then return json.raw(text) end
	return reply.result
end

--- Wait until every notification already forwarded has been handled and its answers delivered.
--- The idle tick uses it, so the diagnostics of a change reach the editor before a shutdown the
--- session is not waiting for, and a query that follows a change sees the analysed text.
function engine.flush()
	if not state then return end
	roundTrip({ kind = "barrier" }, false)
	drain()
end

---@class lye.engine.Message
---@field kind string
---@field method string
---@field params lye.lsp.Params

--- Note what a document notification says about the buffer, without sending it anywhere. A
--- notification the router answered from a record is held by `defer`; the notes keep `isDirty`
--- and `version` answering as they would after the engine had it.
---@param method string
---@param params lye.lsp.Params
function engine.observe(method, params)
	local textDocument = params.textDocument
	if not textDocument then return end
	local uri = textDocument.uri
	if method == "textDocument/didChange" then
		dirty[uri] = true
	elseif method == "textDocument/didOpen" then
		versions[uri] = textDocument.version
		-- An editor may have restored an unsaved buffer; one whose text differs from the file
		-- is dirty from its first message.
		local path = pathOf(uri)
		local onDisk = path and fs.read(path)
		if onDisk ~= nil and textDocument.text ~= nil and onDisk ~= textDocument.text then
			dirty[uri] = true
		end
	elseif method == "textDocument/didSave" or method == "textDocument/didClose" then
		dirty[uri] = nil
		versions[uri] = nil
	end
end

--- Forward a notification to the engine without waiting for anything. The engine answers the
--- notifications it makes on its own — diagnostics, a log line — through the same channel.
---@param method string
---@param params lye.lsp.Params
function engine.notify(method, params)
	engine.observe(method, params)
	lastActivity = timing.now()
	if method == "textDocument/didClose" and state == nil then
		-- A document answered from its record was never opened in a session. Closing it needs no
		-- session either: the open waiting to be replayed would only be analysed to be closed.
		local uri = params.textDocument?.uri
		for index = #deferred, 1, -1 do
			local held = deferred[index]
			if held.method == "textDocument/didOpen"
				and held.params.textDocument?.uri == uri then
				table.remove(deferred, index)
			end
		end
		return
	end
	local current = usable(true)
	if not current then return end
	if not current.inbox:push({ kind = "notify", method = method, params = params }) then
		usable(false)
	end
end

--- Hold a notification the router has already answered, until the engine is needed. The caller
--- has observed it: `isDirty` and `version` must answer as they would had the engine received it.
---@param method string
---@param params lye.lsp.Params
function engine.defer(method, params)
	lastActivity = timing.now()
	local message = { kind = "notify", method = method, params = params }
	local current = usable(false)
	if current then
		if current.inbox:push(message) then return end
		usable(false)
	end
	deferred[#deferred + 1] = message
end

--- The document names and versions the router routes by.
---@param uri string
---@return integer?
function engine.version(uri)
	return versions[uri]
end

--- Close the thread now: push `quit`, let it leave its loop, and join. Every value its heap held
--- becomes unreachable and the join returns the pages to the process.
function engine.close()
	local current = state
	if not current then return end
	-- Deliver what the last answers published before the thread is gone.
	drain()
	state = nil
	current.inbox:push({ kind = "quit" })
	local ok, err = pcall(function()
		current.handle:join()
		pcall(current.inbox.close, current.inbox)
		pcall(current.outbox.close, current.outbox)
	end)
	if not ok then errorMessage = tostring(err) end
end

--- Called from the editor's main loop between messages. Notifications already made are delivered,
--- and a thread with nothing to hold is closed; the answer is how long the read loop should wait
--- before asking again, so a quiet session wakes up in time to give the memory back.
---@return number? delay milliseconds until this should run again, when the thread is still open
function engine.idle()
	local current = state
	if current and not current.handle:done() then engine.flush() end
	drain()
	current = state
	if not current then
		usable(false)
		return nil
	end
	if current.handle:done() then
		usable(false)
		return nil
	end
	if next(dirty) ~= nil then return nil end
	local age = timing.now() - lastActivity
	if age >= engine.IDLE_CLOSE_MS then
		engine.close()
		return nil
	end
	return engine.IDLE_CLOSE_MS - age
end

--- Deliver notifications without closing anything. A session whose main loop does not call
--- `idle` often can call this after a notification.
function engine.poll()
	drain()
end

---@return { running: boolean, dirty: integer, age: number? }
function engine.stats()
	local current = state
	return {
		running = current ~= nil and not current.closed and not current.handle:done(),
		dirty = engine.dirtyCount(),
		age = current and (timing.now() - current.startedAt) or nil,
	}
end

return engine
