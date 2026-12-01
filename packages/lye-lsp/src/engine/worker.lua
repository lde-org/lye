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

local worker = {}

--- The connection `language.attach` expects, with every outbound message going to the server's
--- outbox. A request the session makes of its client — a capability registration — is answered
--- with nothing: the main thread is the one that talks to the client, and it does not ask the
--- engine to negotiate.
---@param outbox threading.Channel
local function connection(outbox)
	local held = rpc.Connection.new()
	held.respond = function() end
	held.respondError = function() end
	held.notify = function(_, method, params)
		outbox:push({ kind = "notification", method = method, params = params })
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
	while true do
		local message = inbox:pop()
		if message == nil then
			inbox:wait(50)
		elseif type(message) == "table" and message.kind == "quit" then
			break
		elseif type(message) == "table" then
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
