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

local framework = require("lye-framework")
local rpc = require("lye-rpc")
local cache = require("lye-lsp.cache")
local language = require("lye-lsp.language")
local document = require("lye-lsp.language.document")
local json = require("lye-json")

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
	held.request = function() return nil end
	held.setIdleHandler = function() end
	held.setBeforeHandler = function() end
	return held
end

--- The session the engine holds. The configuration comes from the main thread's handshake; every
--- other decision — config files, declarations, modules, plugins — is read from the workspace the
--- same way the in-process server reads it.
---@param config { rootPath: string?, rootPaths: string[], encoding: string, cacheRoot: string?, cacheEnabled: boolean }
---@param outbox threading.Channel
local function session(config, outbox)
	if config.cacheRoot and config.cacheRoot ~= "" then cache.setRoot(config.cacheRoot) end
	cache.setEnabled(config.cacheEnabled ~= false)
	local server = framework.Server.new(connection(outbox), { name = "lye", version = "0.1.0" })
	server.rootPath = config.rootPath
	server.rootPaths = config.rootPaths
	server.encoding = config.encoding or "utf-16"
	server.clientCapabilities = {}
	server:installDefaults()
	return language.attachServer(server)
end

--- One message from the main thread. A notification runs the handler the server would run and
--- then the idle pass that analyses what it made dirty; a request runs its handler and answers
--- with what the handler answered, or an error the main thread logs.
---@param lye lye.Server
---@param message table<string, unknown>
---@return table<string, unknown>
local function handle(lye, message)
	local server = lye.server
	local method = message.method
	---@cast method string
	if message.kind == "notify" then
		local handler = server.handlers[method]
		if handler then
			local ok, err = pcall(handler, server, message.params, nil)
			if not ok then server:log(string.format("%s: %s", method, tostring(err))) end
		end
		-- A change marks the document dirty and stops there. The pass that analyses it is the one
		-- the session's read loop runs after a burst, which is also what makes two changes in one
		-- burst one pass in the order they arrived, not one pass per notification.
		return { ok = true }
	end
	-- A question, or the flush that ends a burst: every document the changes left dirty is
	-- analysed now, newest first, and its diagnostics go out through the connection like any
	-- other before the answer to this message.
	document.onIdle(lye, true, false)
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
	if not ok then
		return { ok = false, error = string.format("%s: %s", method, tostring(result)) }
	end
	return { ok = true, result = result }
end

--- Run the thread until `quit`.
---@param config { rootPath: string?, rootPaths: string[], encoding: string, cacheRoot: string?, cacheEnabled: boolean }
---@param inboxAddress string
---@param outboxAddress string
function worker.run(config, inboxAddress, outboxAddress)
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
	local timing = require("lye-lsp.timing")
	-- What an answered request left behind is collected once the inbox has stayed empty for a whole
	-- wait, so a burst of keystrokes is not slowed and an editor that pauses gives the garbage back:
	-- at the collector's own pace, twenty edits of one file left the process at 98 MiB, and a
	-- collection when quiet held it at 77-81 MiB.
	local owesCollection, isQuiet = false, false
	-- Compiled traces keep alive what they were compiled against, so every keystroke's tree and
	-- types stay reachable from a trace that read them until the traces are flushed: after a
	-- hundred edits of one file that was half the engine's heap (41 MiB live, 19 MiB once flushed;
	-- the process at 72 MiB against 53). A flush costs the next analysis its warm traces, so it
	-- waits for a pause in the typing rather than the gap between two keystrokes.
	local FLUSH_QUIET_MS = 2000
	local owesFlush, lastMessageAt = false, 0
	while true do
		local message = inbox:pop()
		if message == nil then
			if owesFlush and timing.now() - lastMessageAt >= FLUSH_QUIET_MS then
				owesFlush, owesCollection = false, false
				jit.flush()
				collectgarbage("collect")
			elseif owesCollection and isQuiet then
				owesCollection = false
				collectgarbage("collect")
			end
			isQuiet = true
			inbox:wait(50)
		elseif type(message) == "table" and message.kind == "quit" then
			break
		elseif type(message) == "table" then
			isQuiet = false
			lastMessageAt = timing.now()
			if message.kind ~= "notify" then owesCollection, owesFlush = true, true end
			local answered, answer = pcall(handle, lye, message)
			-- The bound the session runs between messages: the arena reclaims what the analysis it
			-- just finished left unreachable, and a heap that is not growing pays one comparison.
			if answered and message.kind ~= "notify" then pcall(lye.boundMemory, lye) end
			-- A notification is not waited on, so it is not answered: its handler may still push a
			-- notification of its own (diagnostics), and that one is the client's.
			if message.kind ~= "notify" then
				local reply
				if answered then
					reply = answer
					reply.id = message.id
					-- The answer crosses as JSON text, encoded here where its `json.array` tags
					-- still are: a copied empty list is an object to the client, and Zed refuses
					-- `{}` for highlights, inlay hints and code actions.
					if reply.result ~= nil then
						local encoded, text = pcall(json.encode, reply.result)
						if encoded then
							reply.resultJson, reply.result = text, nil
						else
							reply = { id = message.id, ok = false, error = tostring(text) }
						end
					end
				else
					reply = { id = message.id, ok = false, error = tostring(answer) }
				end
				if not pcall(outbox.push, outbox, reply) then break end
			end
		end
	end
	pcall(inbox.close, inbox)
	pcall(outbox.close, outbox)
end

return worker
