--[[
	JSON-RPC 2.0 over the LSP base protocol, framed by `Content-Length` in bytes.
]]

local stdio = require("lye-rpc.stdio")
local json = require("lye-json")

local find, lower = string.find, string.lower
local decode, encode = json.decode, json.encode

local rpc = {}

rpc.ERROR = {
	parseError = -32700,
	invalidRequest = -32600,
	methodNotFound = -32601,
	invalidParams = -32602,
	internalError = -32603,
	serverNotInitialized = -32002,
	requestFailed = -32803,
	serverCancelled = -32802,
	contentModified = -32801,
	requestCancelled = -32800,
}

---@class lye.rpc.Message
---@field jsonrpc string?
---@field id integer|string|lye.json.null?
---@field method string?
---@field params unknown?
---@field result unknown?
---@field error { code: integer, message: string, data: unknown }?

--- A request a scheduler answered without running it: the error reply the caller must write.
---@class lye.rpc.Dropped
---@field id integer|string|lye.json.null
---@field code integer
---@field text string

---@class lye.rpc.Connection
---@field chunk lye.rpc.Chunk
---@field handler fun(connection: lye.rpc.Connection, message: lye.rpc.Message)?
---@field onParseError fun(err: string)?
---@field onIdle fun()? work to run when the stream has nothing more waiting
---@field onBefore fun(message: lye.rpc.Message)? work a handler will read, finished first
---@field scheduler fun(messages: lye.rpc.Message[]): lye.rpc.Message[], lye.rpc.Dropped[]?
---@field isShutdown boolean
---@field isInitialized boolean
---@field nextId integer
local Connection = {}
Connection.__index = Connection

function Connection.new()
	return setmetatable({ chunk = stdio.Chunk.new(), nextId = 0, isShutdown = false, isInitialized = false }, Connection)
end

---@param self lye.rpc.Connection
---@param handler fun(connection: lye.rpc.Connection, message: lye.rpc.Message)
function Connection:setHandler(handler)
	self.handler = handler
end

---@param self lye.rpc.Connection
---@param handler fun(err: string)
function Connection:setParseErrorHandler(handler)
	self.onParseError = handler
end

--- Work that only has to happen once per burst of input, run when the stream has nothing more
--- waiting: the moment an editor has stopped sending is the moment its latest text is the one to
--- work on. Without this, every keystroke in a fast burst is analysed and all but the last are
--- thrown away.
---@param self lye.rpc.Connection
---@param handler fun()
function Connection:setIdleHandler(handler)
	self.onIdle = handler
end

--- Work that has to be finished before a message is handled, because the handler will read it.
--- Deferring is only safe while nothing is asking: a request that arrives mid-burst must find the
--- state the burst has already described.
---@param self lye.rpc.Connection
---@param handler fun(message: lye.rpc.Message)
function Connection:setBeforeHandler(handler)
	self.onBefore = handler
end

--- The order a burst of messages is handled in. The read loop reads every message the client has
--- already written before it handles the first, and the scheduler decides which one runs first:
--- without it, a request blocks the loop for as long as its answer takes, and the cancel or the
--- newer request written behind it stays unread until that answer is no longer wanted.
---@param self lye.rpc.Connection
---@param scheduler fun(messages: lye.rpc.Message[]): lye.rpc.Message[], lye.rpc.Dropped[]?
function Connection:setScheduler(scheduler)
	self.scheduler = scheduler
end

--- The largest header window that is copied at once. Headers are short; a frame's body is the
--- document, and is never copied to find where the header ends.
local HEADER_WINDOW = 1024

--- Where the header of the frame at the front of the buffer ends, or nil when the buffer does not
--- hold its terminator yet. Windows overlap by three bytes, so a terminator split between two
--- windows is still found, and only header-sized slices are made with a large body behind them.
---@param self lye.rpc.Connection
---@return integer? headerBytes
local function headerLength(self)
	local chunk = self.chunk
	local at = 1
	while at <= chunk.n do
		local to = math.min(chunk.n, at + HEADER_WINDOW - 1)
		local _, stop = find(stdio.slice(chunk, at, to), "\r\n\r\n", 1, true)
		if stop then return at + stop - 1 end
		if to == chunk.n then return nil end
		at = to - 3
	end
	return nil
end

--- The fields of the frame header at the front of the buffer, which `headerLength` located.
---@param self lye.rpc.Connection
---@param headerBytes integer
---@return table<string, string>
local function parseHeaders(self, headerBytes)
	local headers = {}
	for line in stdio.slice(self.chunk, 1, headerBytes - 4):gmatch("[^\r\n]+") do
		local name, value = line:match("^([^:]+):%s*(.*)$")
		if name then headers[lower(name)] = value end
	end
	return headers
end

---@param self lye.rpc.Connection
function Connection:readMessage()
	local headerBytes = headerLength(self)
	while not headerBytes do
		if stdio.read(self.chunk) == stdio.EOF then return nil end
		headerBytes = headerLength(self)
	end
	local headers = parseHeaders(self, headerBytes)

	-- Without a length the frame boundary is unknown, so nothing after this point can
	-- be trusted. This is the one unrecoverable framing failure.
	local length = tonumber(headers["content-length"])
	local bodyEnd
	if length then bodyEnd = headerBytes + length end
	assert(bodyEnd, "lye-rpc: message header has no Content-Length")
	---@cast headerBytes integer
	---@cast bodyEnd integer

	while self.chunk.n < bodyEnd do
		assert(stdio.read(self.chunk) ~= stdio.EOF, "lye-rpc: stream ended inside a message body")
	end

	local body = stdio.slice(self.chunk, headerBytes + 1, bodyEnd)
	stdio.consume(self.chunk, bodyEnd)

	local isOk, message = pcall(decode, body)
	if isOk then return message --[[@as lye.rpc.Message ]] end
	if self.onParseError then self.onParseError(tostring(message)) end
end

--- Whether a whole frame is already in the buffer, so reading it needs no input at all.
---@param self lye.rpc.Connection
local function hasFrame(self)
	local headerBytes = headerLength(self)
	if not headerBytes then return false end
	local length = tonumber(parseHeaders(self, headerBytes)["content-length"])
	return length ~= nil and self.chunk.n >= headerBytes + length
end

--- The most messages one burst holds. A client that writes faster than the loop handles them
--- must not grow one batch without bound; the rest stay in the stream and are read next turn.
local MAX_BATCH = 64

--- Read every message the client has already written after `first`. A request is answered before
--- the loop reads again, so a cancel or a newer request written behind it would otherwise wait
--- for the answer it was written to replace; reading the burst as one unit is what lets them be
--- scheduled together. Only frames that are already whole are read here: a frame the client has
--- not finished writing stays in the buffer for the next read, instead of blocking the message
--- that is complete and waiting.
---@param self lye.rpc.Connection
---@param first lye.rpc.Message
---@return lye.rpc.Message[] messages
function Connection:readBatch(first)
	local messages = { first }
	while #messages < MAX_BATCH do
		if not hasFrame(self) then
			if not stdio.readable() then break end
			if stdio.read(self.chunk) == stdio.EOF then break end
			if not hasFrame(self) then break end
		end
		local message = self:readMessage()
		if message == nil then break end
		messages[#messages + 1] = message
	end
	return messages
end

---@param message lye.rpc.Message
local function write(message)
	local body = encode(message)
	stdio.write("Content-Length: " .. #body .. "\r\n\r\n" .. body)
end

---@param self lye.rpc.Connection
---@param id integer|string|lye.json.null|nil
---@param result unknown
function Connection:respond(id, result)
	write({ jsonrpc = "2.0", id = id, result = result == nil ? json.null : result })
end

---@param id integer|string|lye.json.null|nil
---@param code integer
---@param message string
---@param data unknown
---@param self lye.rpc.Connection
function Connection:respondError(id, code, message, data)
	write({ jsonrpc = "2.0", id = id, error = { code = code, message = message, data = data } })
end

---@param self lye.rpc.Connection
---@param method string
---@param params unknown
function Connection:notify(method, params)
	write({ jsonrpc = "2.0", method = method, params = params })
end

---@param self lye.rpc.Connection
---@param method string
---@param params unknown
---@return integer
function Connection:request(method, params)
	self.nextId += 1
	write({ jsonrpc = "2.0", id = self.nextId, method = method, params = params })
	return self.nextId
end

---@param self lye.rpc.Connection
---@param message lye.rpc.Message
function Connection:dispatch(message)
	local handler = self.handler
	assert(handler, "lye-rpc: no message handler installed")
	handler(self, message)
end

---@param self lye.rpc.Connection
function Connection:listen()
	local didParseError = false
	self:setParseErrorHandler(function(err)
		didParseError = true
		self:respondError(json.null, rpc.ERROR.parseError, err)
	end)

	while true do
		didParseError = false
		local isOk, message = pcall(self.readMessage, self)
		---@cast message lye.rpc.Message?
		assert(isOk, message)
		if message == nil and not didParseError then return end

		if message ~= nil then
			local batch = self:readBatch(message)
			-- The order is decided before anything is answered. A scheduler that fails leaves the
			-- burst in arrival order, and no request in it has been answered yet, so every id is
			-- answered exactly once either way.
			local order = batch
			local dropped ---@type lye.rpc.Dropped[]?
			if self.scheduler then
				local isScheduled, scheduled, rejected = pcall(self.scheduler, batch)
				if isScheduled and scheduled ~= nil then
					order, dropped = scheduled, rejected
				else
					-- A scheduler failure is a server bug, not a client one: the burst still runs in
					-- arrival order, and the log line is the only trace of the reordering lost.
					io.stderr:write("lye-rpc: scheduler failed: "
						.. (isScheduled and "nothing in order" or tostring(scheduled)) .. "\n")
				end
			end
			if dropped ~= nil then
				for _, held in ipairs(dropped) do
					self:respondError(held.id, held.code, held.text)
				end
			end
			for _, held in ipairs(order) do
				if self.onBefore then self.onBefore(held) end
				local isHandled, err = pcall(self.dispatch, self, held)
				if not isHandled and held.id ~= nil then
					self:respondError(held.id, rpc.ERROR.internalError, tostring(err))
				end
			end
		end

		-- Bytes still in hand mean more is already on its way, so this is not the pause between
		-- bursts and the work can wait for the one that is. A handler may ask for a delay: the
		-- server then waits for the first of that deadline or more input, so a keystroke inside a
		-- burst cancels the work rather than being stuck behind it.
		if self.onIdle and self.chunk.n == 0 then
			while true do
				local isHandled, delay = pcall(self.onIdle)
				assert(isHandled, delay)
				if type(delay) ~= "number" or delay <= 0 then break end
				if stdio.wait(math.ceil(delay)) then break end
			end
		end
	end
end

---@param code integer
---@return nil
function rpc.exit(code)
	stdio.exit(code)
end

rpc.Connection = Connection

return rpc
