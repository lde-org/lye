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
local timing = require("lye-lsp.trace")
local stdio = require("lye-rpc.stdio")
local cache = require("lye-lsp.cache")
local json = require("lye-json")
local Uri = require("lye-resolve.uri")

local engine = {}

--- How long a thread with no dirty document and no request is kept. An editor that saves and
--- moves on closes it quickly; one that is typing keeps the analyses that make a keystroke cheap.
engine.IDLE_CLOSE_MS = 10000

--- How long the latest change must be quiet before the idle tick asks the engine to finish the
--- bodies the deferred passes left and publish. A read batch already coalesces a burst; the
--- idle tick starts as soon as the batch is drained.
engine.IDLE_PUBLISH_MS = 0

--- How long one wait for a reply sleeps before the thread is looked at again. A reply already
--- queued is popped without sleeping.
local POLL_MS = 20

--- How often the read loop looks at a thread that is checking the workspace in the background.
local SWEEP_POLL_MS = 250
--- How often the read loop drains the engine's outbox while a thread is alive. Notifications
--- (diagnostics, a completed check) arrive asynchronously; waiting only for client input or the
--- 10 s close deadline left them parked in the outbox until the next message.
local IDLE_POLL_MS = 10
--- Wait briefly for the diagnostics an idle message asked the engine to publish, without polling
--- at this rate for a session with nothing pending.
local PUBLISH_POLL_MS = 1
local awaitingPublishUntil = 0

--- Notifications the engine sends the client: diagnostics, log messages, a capability request.
---@type table<string, unknown>[]
local pending_ = {}

---@class lye.engine.State
---@field inbox threading.Channel
---@field outbox threading.Channel
---@field handle threading.Handle
---@field startedAt number
---@field closed boolean
---@field justStarted boolean? the worker was just handed the main thread's open documents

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
--- The last idle tick that sent a warm message, so warming is at most once every 50 ms.
local lastWarm = 0
local lastHostSampleAt = 0
---@type table<string, boolean>
local dirty = {}
---@type table<string, number>
local dirtyAt = {}
--- Documents whose didChange has been received but whose queued apply has not been awaited.
--- A request about one must be answered after that apply, not against the text it replaced.
---@type table<string, boolean>
local unsettled = {}
---@type table<string, integer?>
local versions = {}
--- Notifications the router answered itself, held until something actually needs the engine. The
--- engine's session needs the open that came before a change or a request, and replaying it then
--- costs the same start it would have cost then; a document answered from its record never pays.
---@type lye.engine.Message[]
local deferred = {}
--- A client pulled workspace diagnostics: the thread holds them and keeps checking.
local keepsResults = false

---@param host lye.engine.Host
---@return nil
function engine.configure(host)
	serverState = host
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
	if not uri:match("^[Ff][Ii][Ll][Ee]:") then return nil end
	return Uri.toPath(uri)
end

---@return lye.lsp.EngineConfig
local function currentConfig()
	local frameworkServer = serverState and serverState.server
	---@type string[]
	local roots = frameworkServer and frameworkServer.rootPaths or {}
	if #roots == 0 and frameworkServer and frameworkServer.rootPath then roots = { frameworkServer.rootPath } end
	local rootPath = frameworkServer and frameworkServer.rootPath or nil
	-- A run that named its cache (`--cache`, `LYE_CACHE_DIR`) keeps it; otherwise everything goes
	-- beside the workspace, which is where the indexer writes the records the router reads.
	local cacheRoot = cache.named() and cache.root() or nil
	if not cacheRoot and rootPath then cacheRoot = rootPath:gsub("[/\\]+$", "") .. "/.lye" end
	-- Whether the client asked for semantic-token refreshes. The engine answers colour from the
	-- syntax pass only then: a client that did not declare the refresh would never ask again, so
	-- it is answered the full set as it always was.
	local capabilities = frameworkServer and frameworkServer.clientCapabilities
	local supplied = capabilities
	local workspace = type(supplied) == "table" and supplied.workspace or nil
	local semanticTokens = type(workspace) == "table" and workspace.semanticTokens or nil
	local tokenRefresh = type(semanticTokens) == "table" and semanticTokens.refreshSupport == true
	return {
		rootPath = rootPath,
		rootPaths = roots,
		encoding = frameworkServer and frameworkServer.encoding or "utf-16",
		cacheRoot = cacheRoot,
		cacheEnabled = cache.enabled(),
		tokenRefresh = tokenRefresh,
		capabilities = capabilities,
	}
end

--- Deliver a notification the engine pushed. Diagnostics and log messages are the client's; the
--- engine's state is the only thing that produced them.
---@param message table<string, unknown>
local function deliver(message)
	if message.kind == "notification" and message.method == "textDocument/publishDiagnostics" then
		awaitingPublishUntil = 0
	end
	local target = serverState
	if not target then
		pending_[#pending_ + 1] = message
		return
	end
	local method = message.method
	if type(method) ~= "string" then return end
	if message.kind == "clientRequest" then
		-- The engine asks for a refresh only where the protocol names one: the diagnostics it
		-- sweeps, and the colour a document answered before its bodies were checked. The client
		-- approves each kind in its own capability, and one that did not stays unasked.
		local capabilities = target.server.clientCapabilities
		local supplied = capabilities
		local workspace = type(supplied) == "table" and supplied.workspace or nil
		local kind = method == "workspace/semanticTokens/refresh" and "semanticTokens" or "diagnostics"
		local wanted = type(workspace) == "table" and (kind == "semanticTokens" and workspace.semanticTokens or workspace.diagnostics) or nil
		if type(wanted) == "table" and wanted.refreshSupport == true then
			target.server:request(method, nil)
		end
		return
	end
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
		if message.kind == "notification" or message.kind == "clientRequest" then deliver(message) end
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
	-- The main thread owns the open buffers. A fresh worker has never seen them: after an idle
	-- close, a failed start or a worker that ended on its own, the next request must find the
	-- documents where the editor left them. Replay each as an open, after any queued notices so
	-- this snapshot is the latest word on a document's text.
	local documents = serverState and serverState.server and serverState.server.documents
	local byUri = documents and documents.byUri
	if byUri ~= nil then
		local uris = {}
		for uri in pairs(byUri) do uris[#uris + 1] = uri end
		table.sort(uris)
		for _, uri in ipairs(uris) do
			local document = byUri[uri]
			if document ~= nil then
				state.inbox:push({
					kind = "notify", method = "textDocument/didOpen",
					params = {
						textDocument = {
							uri = uri, languageId = "lua", version = document.version,
							text = document.text,
						},
					},
				})
			end
		end
	end
	state.justStarted = true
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
	current.justStarted = false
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
				if reply.ok == false then
					errorMessage = tostring(reply.error or "engine failed")
					-- An engine-side exception must not answer `null` silently: a client would see
					-- a missing diagnostic report and no reason for it.
					if serverState ~= nil and serverState.server ~= nil then
						serverState.server:log("lye engine: " .. errorMessage)
					end
				end
				return reply
			elseif reply.kind == "notification" or reply.kind == "clientRequest" then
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
	-- The workspace's findings live in the thread and are checked in its idle steps: a client that
	-- pulls them keeps the thread, or every pull would start the sweep again.
	if method == "workspace/diagnostic" then keepsResults = true end
	local reply = roundTrip({ kind = "request", method = method, params = params }, true)
	if not reply then return nil end
	-- The engine encoded its answer where its `json.array` tags still were; the copy that crossed
	-- the channel would write an empty list as `{}`.
	local text = reply.resultJson
	if type(text) == "string" then return json.raw(text) end
	return reply.result
end

--- Make sure the notifications already received for one document have been applied before a
--- request about it is forwarded. The engine inbox is ordered, so a barrier queued after the
--- change's apply waits only for work already ahead of it; an unchanged document pays nothing.
---@param uri string
---@return nil
function engine.settle(uri)
	if unsettled[uri] ~= true then return end
	if not state then
		unsettled[uri] = nil
		return
	end
	-- The change's own apply notification may still be queued behind earlier work. Send the
	-- layout for this URI explicitly and wait for it, then let the request run against the text
	-- the editor holds. A barrier alone can pass the apply if the worker has not reached it.
	roundTrip({ kind = "apply", uri = uri }, false)
	roundTrip({ kind = "barrier", uri = uri }, false)
	unsettled[uri] = nil
	drain()
end

--- Wait until every notification already forwarded has been handled and its answers delivered.
--- The idle tick uses it, so the diagnostics of a change reach the editor before a shutdown the
--- session is not waiting for, and a query that follows a change sees the analysed text.
---@return nil
function engine.flush()
	if not state then return end
	roundTrip({ kind = "barrier" }, false)
	unsettled = {}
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
---@return nil
function engine.observe(method, params)
	local textDocument = params.textDocument
	if not textDocument then return end
	local uri = textDocument.uri
	if method == "textDocument/didChange" then
		dirty[uri] = true
		dirtyAt[uri] = timing.now()
		unsettled[uri] = true
	elseif method == "textDocument/didOpen" then
		versions[uri] = textDocument.version
		-- An editor may have restored an unsaved buffer; one whose text differs from the file
		-- is dirty from its first message.
		local path = pathOf(uri)
		local onDisk = path and fs.read(path)
		if onDisk ~= nil and textDocument.text ~= nil and onDisk ~= textDocument.text then
			dirty[uri] = true
			dirtyAt[uri] = timing.now()
		end
	elseif method == "textDocument/didSave" or method == "textDocument/didClose" then
		dirty[uri] = nil
		dirtyAt[uri] = nil
		versions[uri] = nil
	end
end

--- Forward a notification to the engine without waiting for anything. The engine answers the
--- notifications it makes on its own — diagnostics, a log line — through the same channel.
---@param method string
---@param params lye.lsp.Params
---@return nil
function engine.notify(method, params)
	engine.observe(method, params)
	lastActivity = timing.now()
	if method == "textDocument/didClose" and state == nil then
		-- A document answered from its record was never opened in a session. Closing it needs no
		-- session either: the open waiting to be replayed would only be analysed to be closed.
		local uri = params.textDocument?.uri
		for index = #deferred, 1, -1 do
			local held = deferred[index]
			if held.params.textDocument?.uri == uri
				and (held.method == "textDocument/didOpen" or held.method == "textDocument/didChange") then
				table.remove(deferred, index)
			end
		end
		return
	end
	local message = { kind = "notify", method = method, params = params }
	local current = usable(true)
	if not current then
		-- Keep it until a worker does start; a start that failed must not lose the editor's open
		-- or change when the next request brings the thread back.
		deferred[#deferred + 1] = message
		return
	end
	local fresh = current.justStarted == true
	current.justStarted = false
	if fresh then
		-- The snapshot the fresh worker was just handed already carries what this notification
		-- wrote to the main thread's document store.
		local uri = params.textDocument?.uri
		if method == "textDocument/didOpen" or method == "textDocument/didChange" then
			local documents = serverState and serverState.server and serverState.server.documents
			if uri ~= nil and documents ~= nil and documents:get(uri) ~= nil then return end
		elseif method == "textDocument/didClose" then
			return
		end
	end
	if not current.inbox:push(message) then
		usable(false)
		deferred[#deferred + 1] = message
		return
	end
	-- The change is analysed once: a request about the changed text sends its own `apply`
	-- through `engine.settle`, and the idle tick lays the text out with the full check pass in
	-- one engine call. Pushing an eager layout here made every edit pay the layout twice.
end

--- Hold a notification the router has already answered, until the engine is needed. The caller
--- has observed it: `isDirty` and `version` must answer as they would had the engine received it.
---@param method string
---@param params lye.lsp.Params
---@return nil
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
---@return nil
function engine.close()
	local current = state
	if not current then return end
	-- Deliver what the last answers published before the thread is gone.
	drain()
	state = nil
	-- The findings the thread held go with it; a later pull starts a new sweep.
	keepsResults = false
	unsettled = {}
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
	local now = timing.now()
	if serverState ~= nil and now - lastHostSampleAt >= 1000 and timing.sampleEnabled() then
		lastHostSampleAt = now
		timing.sample("host", { serverState }, "dirty=" .. tostring(engine.dirtyCount()))
	end
	drain()
	current = state
	if not current then
		awaitingPublishUntil = 0
		usable(false)
		return nil
	end
	if current.handle:done() then
		awaitingPublishUntil = 0
		usable(false)
		return nil
	end
	if awaitingPublishUntil > 0 then
		if timing.now() < awaitingPublishUntil then return PUBLISH_POLL_MS end
		awaitingPublishUntil = 0
	end
	-- A thread kept past its close age is closed even with dirty documents: the pending work is
	-- drained first, so the diagnostics a change was owed are delivered before the thread (and
	-- its heap) goes away.
	local age = timing.now() - lastActivity
	if not keepsResults and age >= engine.IDLE_CLOSE_MS then
		if next(dirty) ~= nil then engine.flush() end
		engine.close()
		return nil
	end
	if next(dirty) ~= nil then
		-- The changes are quiet: ask the engine for the full pass that completes the checks a
		-- deferred query left and publishes the diagnostics. Sending it as a message keeps the
		-- work on the engine's normal handler path rather than inside this read loop.
		local latest = 0
		for _, at in pairs(dirtyAt) do
			if at > latest then latest = at end
		end
		local quiet = timing.now() - latest
		if quiet >= engine.IDLE_PUBLISH_MS then
			for uri in pairs(dirty) do
				dirty[uri] = nil
				dirtyAt[uri] = nil
			end
			if not current.inbox:push({ kind = "idle" }) then usable(false) end
			-- The worker publishes diagnostics as its own steps finish; keep the host loop
			-- waking to drain them instead of blocking on the next editor message.
			awaitingPublishUntil = timing.now() + 500
			return PUBLISH_POLL_MS
		end
		return engine.IDLE_PUBLISH_MS - quiet
	end
	-- While the thread is open and nothing is dirty, spend a slice of the quiet time building the
	-- hover columns a keystroke would otherwise wait for. At most every 50 ms, so an idle session
	-- is not a message per loop. A request already on the wire, or work still queued to the
	-- thread, is answered first: a pre-warm ahead of it would only add its slice to that answer.
	local now = timing.now()
	if now - lastWarm >= 50 and current.inbox:count() == 0 and not stdio.readable() then
		lastWarm = now
		current.inbox:push({ kind = "warm", budgetUs = 1000 })
	end
	-- A thread holding the workspace's findings is kept, and the read loop comes back soon enough
	-- to deliver the refresh its sweep asks for.
	if keepsResults then return SWEEP_POLL_MS end
	-- An open or a request can leave work in the engine that publishes notifications after its
	-- reply is already delivered. Wake often enough to drain the outbox while the thread lives;
	-- the age check above still closes it after IDLE_CLOSE_MS of editor silence.
	local remaining = engine.IDLE_CLOSE_MS - age
	if remaining <= 0 then return nil end
	return math.min(remaining, IDLE_POLL_MS)
end

--- Deliver notifications without closing anything. A session whose main loop does not call
--- `idle` often can call this after a notification.
---@return nil
function engine.poll()
	drain()
end

---@return { running: boolean, dirty: integer, age: number?, deferred: integer, unsettled: integer, versions: integer }
function engine.stats()
	local current = state
	local unsettledCount, versionCount = 0, 0
	for _ in pairs(unsettled) do unsettledCount += 1 end
	for _ in pairs(versions) do versionCount += 1 end
	return {
		running = current ~= nil and not current.closed and not current.handle:done(),
		dirty = engine.dirtyCount(),
		age = current and (timing.now() - current.startedAt) or nil,
		deferred = #deferred,
		unsettled = unsettledCount,
		versions = versionCount,
	}
end

return engine
