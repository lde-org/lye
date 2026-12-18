--[[
	The engine thread's state: the language server's own session, with a connection that is a
	channel instead of a pipe.

	There is no second implementation of anything here. `language.attach` registers the same
	handlers, `document` applies the same changes and decides the same dirty documents, and a
	request is dispatched to the handler the server would have dispatched it to. Only the transport
	changed: what the session would have written to stdout becomes a channel message, and what the
	main thread forwards becomes the message the handler reads.

	Nothing is written to disk from here except the module interfaces the analysis already keeps:
	the engine is an analysis holder, not an indexer.
]]

require("lye-lexer.jit")

local timing = require("lye-lsp.trace")
local framework = require("lye-framework")
local select = require("lye-engine")
local rpc = require("lye-rpc")
local cache = require("lye-lsp.cache")
local languageSession = require("lye-lsp.language.session")
local document = require("lye-lsp.language.document")
local tokens = require("lye-lsp.language.tokens")
local json = require("lye-json")
local checkBody = require("lye-check.body")
local workspaceDiagnostics = require("lye-lsp.language.workspace_diagnostics")

local worker = {}

--- The connection `language.attach` expects, with every outbound message going to the server's
--- outbox. A request the session makes of its client — a capability registration — is answered
--- with nothing: the main thread is the one that talks to the client, and it does not ask the
--- engine to negotiate. A notification crosses as JSON text: the channel copies values without
--- their metatables, and an empty `json.array` would reach the client as `{}`.
---@param outbox threading.Channel
local function connection(outbox)
	local held = rpc.Connection.new()
	held.respond = function() end
	held.respondError = function() end
	---@param method string
	---@param params unknown
	held.notify = function(_, method, params)
		outbox:push({ kind = "notification", method = method, paramsJson = json.encode(params) })
	end
	-- The one question the engine asks the client itself: pull the workspace diagnostics again.
	-- Capability registration is the main thread's, which negotiated with the client.
	---@param method string
	held.request = function(_, method)
		if method == framework.METHOD.workspaceDiagnosticRefresh
			or method == framework.METHOD.semanticTokensRefresh then
			outbox:push({ kind = "clientRequest", method = method })
		end
		return nil
	end
	held.setIdleHandler = function() end
	held.setBeforeHandler = function() end
	return held
end

--- The session the engine holds. The configuration comes from the main thread's handshake; every
--- other decision — config files, declarations, modules, plugins — is read from the workspace the
--- same way the in-process server reads it.
---@param config lye.lsp.EngineConfig
---@param outbox threading.Channel
local function session(config, outbox)
	if config.cacheRoot and config.cacheRoot ~= "" then cache.setRoot(config.cacheRoot) end
	cache.setEnabled(config.cacheEnabled ~= false)
	local server = framework.Server.new(connection(outbox), { name = "lye", version = "0.1.0" })
	if config.rootPath ~= nil then server.rootPath = config.rootPath end
	server.rootPaths = config.rootPaths
	server.encoding = config.encoding or "utf-16"
	server.clientCapabilities = config.capabilities or {}
	server:installDefaults()
	local lye = languageSession.attachServer(server)
	-- The syntax answer is only useful for a client the engine can ask to request the refined one.
	lye.tokenRefresh = config.tokenRefresh == true
	return lye
end

--- The diagnostic set of one document, encoded, so a completion that found nothing new does not
--- publish the same set a second time (an opening publish and its checked publication are one
--- answer when no body added anything).
---@param lye lye.Server
---@param uri string
---@param result lye.Tree
---@return string?
local function diagnosticsKey(lye, uri, result)
	local diagnostics = require("lye-lsp.language.diagnostics")
	local items = diagnostics.diagnosticItems(lye, uri, result)
	if items == nil then return nil end
	return json.encode(items)
end

--- Finish a file the background step just checked. The full analysis refreshes the combined
--- diagnostic list and the declarations; the publication is skipped when it is byte-for-byte the
--- set the layout already published for this version.
---@param lye lye.Server
---@param uri string
---@return nil
local function publishCompleted(lye, uri)
	local views = require("lye-lsp.language.views")
	-- Diagnostics only: declarations are a full doc parse and are not needed to publish the set.
	local result = views.refreshDiagnostics(lye, uri)
	if result == nil then return end
	local key = diagnosticsKey(lye, uri, result)
	if key == nil then return end
	local document_ = lye.server.documents:get(uri)
	lye.checkedPublished = lye.checkedPublished or {}
	local held = lye.checkedPublished[uri]
	local version = document_ and document_.version
	if held ~= nil and held.version == version and held.key == key then
		lye.checkedPublished[uri] = { version = version, key = key }
		return
	end
	lye.checkedPublished[uri] = { version = version, key = key }
	require("lye-lsp.language.diagnostics").publishDiagnostics(lye, uri, result)
end

--- The slice an open spends on its check set once it is laid out: a small document's diagnostics
--- are published on open as the protocol expects, while a large one stays deferred and requests
--- preempt its bodies.
---@param lye lye.Server
---@return nil
local function openSlice(lye)
	local deadline = timing.now() + 20
	while timing.now() < deadline do
		local uri, worked = select.stepCheck()
		if not worked then break end
		if uri ~= nil and not workspaceDiagnostics.completed(lye, uri) then
			publishCompleted(lye, uri)
			-- The check set is published; the pass that would publish it again is done.
			lye.dirty[uri] = nil
			if lye.dirtyAt then lye.dirtyAt[uri] = nil end
			if lye.dirtyEpoch then lye.dirtyEpoch[uri] = nil end
		end
	end
end

--- Lay out an open that waited behind a request, and spend the slice its open did not. A request
--- that triggered the layout passes `slice = false`: its own answer is what is waiting.
--- `publish` asks for the open's own diagnostics: a change that supersedes the text still owes
--- the editor the set the document had when it was opened.
---@param lye lye.Server
---@param uri string
---@param slice boolean?
---@param publish boolean?
---@return nil
local function layDeferredOpen(lye, uri, slice, publish)
	local opens = lye.deferredOpens
	if opens == nil then return end
	for index = 1, #opens do
		if opens[index] == uri then
			table.remove(opens, index)
			-- A document closed since is no longer dirty, and has nothing to lay out.
			if lye.dirty[uri] then
				if publish then
					document.onIdle(lye, true, false, false, nil, uri)
				else
					document.onIdle(lye, true, false, true, true, uri)
				end
				if slice then openSlice(lye) end
			end
			return
		end
	end
end

--- A test can make the worker slower between a change and its layout, so a request that arrives
--- immediately is forced to wait for the change instead of winning a scheduling race.
local DELAY_MS = tonumber(os.getenv("LYE_WORKER_DELAY_MS") or "") or 0
---@param kind unknown
---@param method unknown
local function delayForTest(kind, method)
	if DELAY_MS <= 0 then return end
	if kind == "apply" or (kind == "notify" and method == "textDocument/didChange") then
		local stop = os.clock() + DELAY_MS / 1000
		while os.clock() < stop do end
	end
end

--- One message from the main thread. A notification runs the handler the server would run and
--- then the idle pass that analyses what it made dirty; a request runs its handler and answers
--- with what the handler answered, or an error the main thread logs.
---@param lye lye.Server
---@param message table<string, unknown>
---@return table<string, unknown>
local function handle(lye, message)
	delayForTest(message.kind, message.method)
	local server = lye.server
	local method = message.method
	---@cast method string
	if message.kind == "notify" then
		-- An open only queues its text: the idle step lays one queued document out per turn, so a
		-- request that arrives behind a burst of opens is answered before the rest are laid out.
		local deferredOpen = method == "textDocument/didOpen"
		if deferredOpen then lye.deferOpenLayout = true end
		-- An edit (or a save) that arrives before its open was laid out still owes the open's
		-- diagnostics for the text being replaced. Laying it out first keeps the open's answer
		-- and lets the edit resume from it, instead of the edit replacing a document no pass
		-- ever published.
		if method == "textDocument/didChange" or method == "textDocument/didSave" then
			local target = message.params and message.params.textDocument
				and message.params.textDocument.uri or nil
			if target ~= nil then layDeferredOpen(lye, target, false, true) end
		end
			local handler = server.handlers[method]
			if handler then
				local ok, err = pcall(handler, server, message.params, nil)
				if not ok then server:log(string.format("%s: %s", method, tostring(err))) end
			end
			if deferredOpen then
				lye.deferOpenLayout = nil
				local opened = message.params and message.params.textDocument
					and message.params.textDocument.uri or nil
				if opened ~= nil then
					lye.openChecks = lye.openChecks or {}
					lye.openChecks[opened] = true
				end
			end
		-- An open laid out by its own notification spends its check slice now.
		if method == "textDocument/didOpen" and not deferredOpen then openSlice(lye) end
		-- A change marks the document dirty and stops there. The pass that analyses it is the one
		-- the session's read loop runs after a burst, which is also what makes two changes in one
		-- burst one pass in the order they arrived, not one pass per notification.
		return { ok = true }
	end
	-- A question, or the flush that ends a burst: every document the changes left dirty is
	-- analysed now, newest first, and its diagnostics go out through the connection like any
	-- other before the answer to this message.
	local requestStarted = timing.now()
	-- A hover/completion/definition needs the body at the cursor, not every body of the file.
	-- Diagnostics and everything else need the whole pass before they answer. Colour needs
	-- neither, but only for a client that can be asked to request the refined set: one that cannot
	-- gets the full answer, whose walk checks the bodies it reads, as it always did.
	local isColour = method == "textDocument/semanticTokens/full"
		or method == "textDocument/semanticTokens/full/delta"
		or method == "textDocument/semanticTokens/range"
	local passive = method == "textDocument/hover" or method == "textDocument/completion"
		or method == "textDocument/definition"
		or (isColour and lye.tokenRefresh == true)
	-- The edit's layout is applied in its own message ahead of the queries that read it. A
	-- deferred pass reads only the document the message is about; the idle tick takes the rest.
	local idleNudge = message.kind == "idle" or message.kind == "warm"
	local preDefer = passive or message.kind == "apply" or idleNudge
	-- A request about one document runs that document's pass, not every dirty document's: an
	-- editor asking for diagnostics of the file it just edited is not waiting for the rest.
	local target = message.params and message.params.textDocument
		and message.params.textDocument.uri or nil
	if message.kind == "idle" then
		-- The drain is the thread's own steps: one document per turn, so a request that arrives
		-- meanwhile is answered before the rest. This message only wakes the loop.
		return { ok = true }
	end
	local only = message.kind == "apply" and message.uri
		or (message.kind == "request" and target) or nil
	if only ~= nil then
		-- A request is waiting: lay out its document, but do not spend the open's check slice on
		-- the rest of the workspace. That slice is what a cold burst of opens queues behind.
		layDeferredOpen(lye, only, message.kind ~= "request")
	end
	document.onIdle(lye, true, false, preDefer, preDefer, only)
	local idleDone = timing.now()
	if message.kind == "apply" then return { ok = true } end
	if message.kind == "idle" then
		-- The pass above completed the bodies the deferred queries left and published them.
		return { ok = true }
	end
	if message.kind == "warm" then
		-- An idle tick warms the hover columns of the open documents; the budget bounds this tick.
		require("lye-engine").warm(message.budgetUs)
		return { ok = true }
	end
	if message.kind == "barrier" then
		return { ok = true }
	end
	if message.kind ~= "request" then
		return { ok = false, error = "engine: unknown message " .. tostring(message.kind) }
	end
	local handler = server.handlers[method]
	if not handler then
		return { ok = false, error = "engine: no handler for " .. tostring(method) }
	end
	local ok, result = pcall(handler, server, message.params, message.id)
	timing.detail("request", requestStarted, "method=%s idle=%.1fms handler=%.1fms",
		method, idleDone - requestStarted, timing.now() - idleDone)
	if not ok then
		-- Name the document the answer was about: a failed hover on one file is otherwise
		-- indistinguishable from the same fault on any of the open documents.
		local params = message.params
		local uri = type(params) == "table" and type(params.textDocument) == "table"
			and params.textDocument.uri or nil
		return { ok = false, error = string.format("%s%s: %s", method,
			type(uri) == "string" and (" " .. uri) or "", tostring(result)) }
	end
	return { ok = true, result = result }
end

--- What the sample line should say about this state's live documents and workspace.
---@param lye lye.Server
---@return string
local function sampleNote(lye)
	local names = lye.names or {}
	local docs = 0
	for _ in pairs(names) do docs += 1 end
	local files, sigFiles = 0, 0
	local first = next(names)
	if first ~= nil then
		local held = names[first]
		local ws = held and held.file and held.file.ws
		if ws ~= nil then
			files = ws.fileOrder ~= nil and #ws.fileOrder or 0
			sigFiles = ws.sig ~= nil and ws.sig.fileCount or 0
		end
	end
	return string.format("docs=%d files=%d sigFiles=%d", docs, files, sigFiles)
end

--- Check one pending body in the engine thread, or publish the file whose last body was just
--- checked. One body per call is what lets the loop pop a request between two of them.
---@param lye lye.Server
---@return boolean didWork
local function stepPending(lye)
	local opens = lye.deferredOpens
	if opens ~= nil and #opens > 0 then
		layDeferredOpen(lye, opens[1])
		-- The open is laid out and its first check slice spent. Trim the live set now, so the
		-- next open adds its document to the budget the previous one already left, instead of a
		-- burst of opens keeping every document of the burst live until the next idle pass.
		require("lye-lsp.language.views").evictCache(lye)
		return true
	end
	-- One dirty document per turn, newest first: a request that arrives meanwhile is answered
	-- before the next document, and the publications keep the order the changes arrived.
	if next(lye.dirty) ~= nil then
		local newest, newestAt, newestSeq = nil, -1, -1
		for candidate in pairs(lye.dirty) do
			local at = lye.dirtyAt and lye.dirtyAt[candidate] or 0
			local seq = lye.dirtyEpoch and lye.dirtyEpoch[candidate] or 0
			if at > newestAt or (at == newestAt and seq > newestSeq) then
				newest, newestAt, newestSeq = candidate, at, seq
			end
		end
		if newest ~= nil then
			local openChecks = lye.openChecks
			if openChecks ~= nil and openChecks[newest] then
				openChecks[newest] = nil
				local file = select.fileOf(newest)
				if file ~= nil and file.checkPending then
					lye.dirty[newest] = nil
					if lye.dirtyAt then lye.dirtyAt[newest] = nil end
					if lye.dirtyEpoch then lye.dirtyEpoch[newest] = nil end
					local uri, worked, phase = select.stepCheck()
					if worked then
						if uri ~= nil then
							if lye.deferredChecks ~= nil then lye.deferredChecks[uri] = nil end
							publishCompleted(lye, uri)
						elseif phase == "chunk" then
							-- The opened file's chunk findings are ready now. Publish them before its
							-- bodies finish, then finish the remaining bodies before the next request
							-- so later hovers do not queue behind one body per request.
							publishCompleted(lye, newest)
							while true do
								local doneUri, more = select.stepCheck()
								if not more then break end
								if doneUri ~= nil then
									if lye.deferredChecks ~= nil then lye.deferredChecks[doneUri] = nil end
									publishCompleted(lye, doneUri)
									break
								end
							end
						end
						return true
					end
					lye.dirty[newest] = true
					if lye.dirtyAt then lye.dirtyAt[newest] = timing.now() end
					if lye.dirtyEpoch then lye.dirtyEpoch[newest] = lye.epoch end
				end
			end
			document.onIdle(lye, true, false, false, nil, newest)
			return true
		end
	end
	local uri, worked = select.stepCheck()
	-- With no body left to check, the workspace sweep lays out its next file or validates one.
	if not worked then return workspaceDiagnostics.step(lye) end
	if uri ~= nil then
		if lye.deferredChecks ~= nil then lye.deferredChecks[uri] = nil end
		if not workspaceDiagnostics.completed(lye, uri) then publishCompleted(lye, uri) end
	end
	-- The last body of a deferred open finished, so that open is complete: the document leaves
	-- the live set the way a budget eviction takes it.
	require("lye-lsp.language.views").evictCache(lye)
	return true
end

--- How long the session must receive no message before the cache may write. A change burst
--- arrives well inside this window, so a cache step never runs between two edits.
local PERSIST_QUIET_MS = 200

--- Whether the session has nothing left to lay out or check. A dirty document is an edit not yet
--- analysed; a deferred open is a file this thread still owes a pass. The cache writes after both.
---@param lye lye.Server
---@return boolean idle
local function idleForPersist(lye)
	if next(lye.dirty) ~= nil then return false end
	local opens = lye.deferredOpens
	if opens ~= nil and #opens > 0 then return false end
	return true
end

--- Drop the checker's module scratch at the point the pass that filled it ended. Its contexts and
--- saved environments are sized by the largest body the session has seen and are pure high-water
--- once the pass is done; regrowing them costs less than the columns they held between requests.
--- The position indexes of documents nobody asked about go with it. Lowering's scratch stays: its
--- columns are regrown per body anyway, and dropping them here measurably slowed every hover.
---@return nil
local function releaseScratch()
	checkBody.resetAll()
	require("lye-lsp.language.semantic_map").release()
end

--- Run the thread until `quit`.
---@param config lye.lsp.EngineConfig
---@param inboxAddress string
---@param outboxAddress string
---@return nil
function worker.run(config, inboxAddress, outboxAddress)
	collectgarbage("setpause", 100)
	local threading = require("threading")
	local inbox = threading.channelFromAddress(inboxAddress)
	local outbox = threading.channelFromAddress(outboxAddress)
	local ok, built = pcall(session, config, outbox)
	if not ok then
		pcall(outbox.push, outbox, { kind = "fatal", ok = false, error = tostring(built) })
		pcall(inbox.close, inbox)
		pcall(outbox.close, outbox)
		return
	end
	local lye = built
	local timing = require("lye-lsp.trace")
	local lastSampleAt = 0
	local lastActivity = timing.now()
	-- Whether an analysis has run since the scratch was last released: the idle branch then
	-- releases it once, and a thread with nothing to do pays no allocation per wake.
	local scratchLive = true
	-- Whether a message or a check step has run since the last park pass. Parking waits for the
	-- quiet window (the same one the cache write waits for) and runs once per burst, so a request
	-- inside a burst never pays the reopen of a document its own burst is using.
	local parkArmed = true
	-- The documents that stay live across a quiet window: the analyses the cache holds and the
	-- document it last analysed. Reused, so a pass that parks nothing allocates nothing.
	-- The tabs a switch is likely to come back to. Editors keep several documents open and move
	-- between them without any protocol message, so the tab-open history is the best focus signal
	-- there is. Four holds the common case and leaves the analysis budget bounded; the oldest tab
	-- leaves this set when the fifth opens.
	local HOT_TABS = 4
	local hotSet = {}
	local recent = {}
	-- Only the two documents being read most recently keep their checked body columns. A large
	-- checked file holds hundreds of megabytes of columns and stores; releasing those columns
	-- keeps its parse, skeleton, annotations and signature record so the next request reopens
	-- only the one body it reads instead of reparsing the whole file.
	local BODY_TABS = 2
	local bodySet = {}
	local bodyRecent = {}
	local traceFlushArmed = false
	lye.cache.hot = hotSet
	---@param uri string?
	local function forget(uri)
		if uri == nil then return end
		hotSet[uri] = nil
		for index = #recent, 1, -1 do
			if recent[index] == uri then table.remove(recent, index) end
		end
	end
	---@param uri string?
	local function forgetBody(uri)
		if uri == nil then return end
		bodySet[uri] = nil
		for index = #bodyRecent, 1, -1 do
			if bodyRecent[index] == uri then table.remove(bodyRecent, index) end
		end
	end
	---@param uri string?
	local function touch(uri)
		if uri == nil then return end
		if hotSet[uri] then
			for index = #recent, 1, -1 do
				if recent[index] == uri then table.remove(recent, index) end
			end
		end
		hotSet[uri] = true
		recent[#recent + 1] = uri
		while #recent > HOT_TABS do forget(table.remove(recent, 1)) end
		if bodySet[uri] then
			for index = #bodyRecent, 1, -1 do
				if bodyRecent[index] == uri then table.remove(bodyRecent, index) end
			end
		end
		bodySet[uri] = true
		bodyRecent[#bodyRecent + 1] = uri
		while #bodyRecent > BODY_TABS do forgetBody(table.remove(bodyRecent, 1)) end
	end
	-- Recorded traces keep the trees, types and IR of the edit they recorded. They are not
	-- flushed by the JIT at `maxtrace` because the lexer raises that limit for parse throughput;
	-- after a long edit burst they are the memory that grows. Flush only once the trace count or
	-- IR size has grown by a real amount since the last flush, and only at a quiet point, so the
	-- hot editing loop is not constantly re-recording its warm paths.
	local TRACE_GROWTH = 4000
	local IR_GROWTH = 500000
	-- A full scan is over maxtrace entries (65535), measured at about 1 ms with this LuaJIT.
	-- Probing every reply would add that to the quiet path; four probes a second still catches
	-- 4,000 new traces long before the next budget sample.
	local TRACE_CHECK_MS = 1000
	local lastTraceCheckAt = 0
	local lastTraceCount, lastIrCount = 0, 0
	---@return integer? traces
	---@return integer? ir
	local function traceLoad()
		local ok, rawUtil = pcall(require, "jit.util")
		if not ok or rawUtil == nil or type(rawUtil) ~= "table" then return nil end
		local util = rawUtil --[[@as { traceinfo: fun(trace: integer): { nins: integer? }? }]]
		if util.traceinfo == nil then return nil end
		-- Trace numbers are sparse: a freed or aborted trace leaves a nil in the middle, so a
		-- scan cannot stop at the first one. The lexer raises maxtrace to 65535, the fixed bound
		-- here; counting the live entries is cheaper than carrying a second trace registry.
		local traces, ir = 0, 0
		for trace = 1, 65535 do
			local info = util.traceinfo(trace)
			if info ~= nil then
				traces = traces + 1
				ir = ir + (info.nins or 0)
			end
		end
		return traces, ir
	end
	---@param force boolean?
	---@return boolean
	local function flushTracesIfGrown(force)
		local now = timing.now()
		if force then
			lastTraceCheckAt = now
		elseif now - lastTraceCheckAt < TRACE_CHECK_MS then
			return false
		else
			lastTraceCheckAt = now
		end
		local traces, ir = traceLoad()
		if traces == nil or ir == nil then return false end
		-- A natural flush (or the JIT dropping traces) lowers the count without our mark moving.
		if traces < lastTraceCount or ir < lastIrCount then
			lastTraceCount, lastIrCount = traces, ir
		end
		if traces - lastTraceCount < TRACE_GROWTH and ir - lastIrCount < IR_GROWTH then
			return false
		end
		lastTraceCheckAt = timing.now()
		traceFlushArmed = false
		local jitlib = package.loaded["jit"] --[[@as { flush: (fun())? }?]]
		if jitlib ~= nil and jitlib.flush ~= nil then jitlib.flush() end
		collectgarbage("collect")
		-- Flushing can leave traces compiled during the flush itself; measure the post-flush
		-- load so those do not count against the next growth window.
		local afterTraces, afterIr = traceLoad()
		if afterTraces ~= nil and afterIr ~= nil then
			lastTraceCount, lastIrCount = afterTraces, afterIr
		else
			lastTraceCount, lastIrCount = 0, 0
		end
		return true
	end
	-- A document switch is a quiet point for the documents that are no longer being edited:
	-- parking them drops their scratch and trees. It does not flush traces: an open followed by
	-- hovers is still a warm path, and a flush there would make the first hover pay the compiler.
	---@param lye lye.Server
	local function parkOnly(lye)
		local parkOk, parkErr = pcall(select.parkOutside, hotSet)
		if not parkOk then lye.server:log("park: " .. tostring(parkErr)) end
	end
	--- Release checked body columns outside the recent body window. Files in the middle of a
	--- pending check keep their state; a fully checked document outside the window keeps its
	--- parse, skeleton, annotations and signature record and rebuilds only bodies on demand.
	---@param lye lye.Server
	local function releaseBodiesOutside(lye)
		for _, workspace in ipairs(select.workspaceList()) do
			for uri, file in pairs(workspace.files) do
				if not bodySet[uri] and not file.checkPending then
					select.releaseBodies(uri)
				end
			end
		end
	end

	---@param lye lye.Server
	local function parkAndFlush(lye)
		parkOnly(lye)
		flushTracesIfGrown()
	end
	while true do
		local message = inbox:pop()
		if message ~= nil then lastActivity = timing.now() end
		if message == nil then
			-- A message waiting in the mailbox (a request, an edit) is answered before another
			-- document is taken from the drain.
			local stepOk, stepErr = true, false
			if inbox:count() == 0 then stepOk, stepErr = pcall(stepPending, lye) end
			if not stepOk then lye.server:log("check step: " .. tostring(stepErr)) end
			if stepOk then pcall(releaseBodiesOutside, lye) end
			-- The colour a client holds for a document whose bodies were still owed is the syntax
			-- one. A pass just now may have checked them, which is the moment to ask for the
			-- refined answer once; a client that declares no refresh support is never asked here.
			if stepOk and inbox:count() == 0 then pcall(tokens.refresh, lye) end
			if stepOk and stepErr then
				-- One body was checked; go back to the mailbox before the next one so a request
				-- that arrived meanwhile is answered without waiting for the rest of the file.
				scratchLive = true
				parkArmed = true
			else
				if timing.now() - lastSampleAt >= 1000 then
					lastSampleAt = timing.now()
					timing.sample("engine", { lye }, sampleNote(lye) .. " idle")
				end
				if inbox:count() == 0 and idleForPersist(lye) then
					-- The pass just ended and the mailbox is empty: nothing is reading the scratch.
					if scratchLive then
						scratchLive = false
						releaseScratch()
					end
					-- The cache is the idle chain's last link: it waits for the session to be quiet
					-- so a write never lands between two edits of the same burst.
					if timing.now() - lastActivity >= PERSIST_QUIET_MS then
						local persistOk, persistErr = pcall(select.persistStep)
						if not persistOk then lye.server:log("cache write: " .. tostring(persistErr)) end
						-- The quiet window is also where documents are parked: pending work has
						-- drained, the mailbox is empty, and the hot set is what the session keeps.
						if parkArmed and inbox:count() == 0 then
							parkArmed = false
							parkAndFlush(lye)
						elseif inbox:count() == 0 then
							flushTracesIfGrown()
						end
					end
				end
				if inbox:count() == 0 then pcall(lye.checkpoint, lye, nil, true) end
				inbox:wait(50)
			end
		elseif type(message) == "table" and message.kind == "quit" then
			if timing.sampleEnabled() then timing.sample("engine", { lye }, sampleNote(lye) .. " before-quit") end
			break
		elseif type(message) == "table" then
			local msg = message --[[@as { kind: string?, method: string?, id: unknown?, params: { textDocument: { uri: string? }? }? }]]
			scratchLive = true
			parkArmed = true
			if msg.method == "textDocument/didChange" or msg.method == "textDocument/didSave" then
				traceFlushArmed = true
			end
			local document = msg.params and msg.params.textDocument
			local uri = document and document.uri or nil
			if msg.method == "textDocument/didClose" then
				forget(uri)
				forgetBody(uri)
			else
				touch(uri)
			end
			local answered, answer = pcall(handle, lye, message)
			lye.deferOpenLayout = false
			if answered then pcall(releaseBodiesOutside, lye) end
			-- The bound the session runs between messages: the arena reclaims what the analysis it
			-- just finished left unreachable, and a heap that is not growing pays one comparison.
			if answered and msg.kind ~= "notify" then pcall(lye.boundMemory, lye) end
			if answered and msg.kind == "notify" and msg.method == "textDocument/didOpen" then
				local switched, switchErr = pcall(parkOnly, lye)
				if not switched then lye.server:log("park on open: " .. tostring(switchErr)) end
				-- The parked documents are gone from the hot set, but their arrays are only given
				-- back when the collector runs. A tab switch is the one safe place to pay for it.
				collectgarbage("collect")
			end
			-- A notification is not waited on, so it is not answered: its handler may still push a
			-- notification of its own (diagnostics), and that one is the client's.
			if msg.kind ~= "notify" then
				local reply
				if answered then
					reply = answer --[[@as { id: unknown?, result: unknown?, resultJson: string?, ok: boolean?, error: string? }]]
					reply.id = msg.id
					-- The answer crosses as JSON text, encoded here where its `json.array` tags
					-- still are: a copied empty list is an object to the client, and Zed refuses
					-- `{}` for highlights, inlay hints and code actions.
					if reply.result ~= nil then
						local encoded, text = pcall(json.encode, reply.result)
						if encoded then
							reply.resultJson, reply.result = text, nil
						else
							reply = { id = msg.id, ok = false, error = tostring(text) }
						end
					end
				else
					reply = { id = msg.id, ok = false, error = tostring(answer) }
				end
				if not pcall(outbox.push, outbox, reply) then break end
			end
			-- A request answered with nothing else waiting is also a quiet point. The trace growth
			-- gate keeps this off the hot path: a flush happens only once thousands of traces or
			-- half a million IR instructions have accumulated since the last one.
			if inbox:count() == 0 then
				if traceFlushArmed then flushTracesIfGrown() end
				-- The main thread owns stdin, so the check for an editor about to type cannot
				-- answer here; an empty inbox is the engine's quiet point instead.
				pcall(lye.checkpoint, lye, nil, true)
			end
		end
	end
	pcall(inbox.close, inbox)
	pcall(outbox.close, outbox)
end

return worker
