require("lye-lexer.testing.setup")
local framework = require("lye-framework")
local rpc = require("lye-rpc")
local language = require("lye-lsp.language")
local cache = require("lye-lsp.cache")
local fs = require("fs")

---@class lye.test.HarnessPosition
---@field line integer
---@field character integer
---@class lye.test.HarnessRange
---@field start lye.test.HarnessPosition
---@field ["end"] lye.test.HarnessPosition
---@class lye.test.HarnessLocation
---@field uri string
---@field range lye.test.HarnessRange
---@class lye.test.HarnessItem
---@field label string
---@field code string?
---@field message string?
---@field range lye.test.HarnessRange? where a diagnostic sits
---@class lye.test.HarnessCompletionItem
---@field label string
---@class lye.test.HarnessSignature
---@field label string
---@class lye.test.HarnessDiagnostic
---@field code string?
---@field message string?
---@class lye.test.HarnessParams
---@field uri string?
---@field diagnostics lye.test.HarnessDiagnostic[]?
---@class lye.test.HarnessNote
---@field method string
---@field params lye.test.HarnessParams
---@class lye.test.HarnessResponse
---@field contents string|{ value?: string, [integer]: string }?
---@field uri string?
---@field range lye.test.HarnessRange?
---@field items lye.test.HarnessItem[]?
---@field signatures lye.test.HarnessSignature[]?
---@field activeSignature integer?
---@field data integer[]?
---@field capabilities table<string, unknown>?
---@field newText string?
---@field [integer] lye.test.HarnessResponse?

---@class lye.test.Harness
---@field root string
---@field server lye.framework.Server
---@field lye lye.Server
---@field connection lye.rpc.Connection
---@field replies table<integer, unknown>
---@field errors table<integer, { code: integer, message: string }>
---@field notes lye.test.HarnessNote[]
---@field nextId integer
---@field request fun(method: string, params: unknown?): lye.test.HarnessResponse?, unknown?
---@field notify fun(method: string, params: unknown?): nil
---@field initialize fun(params: unknown?): lye.test.HarnessResponse?
---@field open fun(uri: string, text: string, version: integer?): nil
---@field change fun(uri: string, version: integer, changes: unknown): nil
---@field uri fun(path: string): string
---@field idle fun(): nil

local M = {}
cache.setEnabled(false)

---@param root string
---@return lye.test.Harness
function M.session(root)
	fs.mkdirAll(root)
	local connection = rpc.Connection.new()
	---@type table<integer, unknown>
	local replies = {}
	---@type table<integer, { code: integer, message: string }>
	local errors = {}
	---@type lye.test.HarnessNote[]
	local notes = {}
	---@param _ unknown
	---@param id integer
	---@param result unknown
	local function respond(_, id, result) replies[id] = result end
	---@param _ unknown
	---@param id integer
	---@param code integer
	---@param message string
	local function respondError(_, id, code, message) errors[id] = { code = code, message = message } end
	---@param _ unknown
	---@param method string
	---@param params lye.test.HarnessParams
	local function notify(_, method, params)
		notes[#notes + 1] = { method = method, params = params }
	end
	---@type (fun()|nil)
	local idleHandler
	---@param _ unknown
	---@param fn fun()
	local function setIdleHandler(_, fn) idleHandler = fn end
	connection.respond = respond
	connection.respondError = respondError
	connection.notify = notify
	connection.request = || -> nil
	connection.setIdleHandler = setIdleHandler
	connection.setBeforeHandler = function() end
	local server = framework.Server.new(connection, { name = "lye", version = "test" })
	server:installDefaults()
	local lye = language.attachServer(server)
	local self = {
		root = root,
		server = server,
		lye = lye,
		connection = connection,
		replies = replies,
		errors = errors,
		notes = notes,
		nextId = 1
	}
	---@param method string
	---@param params unknown?
	---@return lye.test.HarnessResponse?, unknown?
	function self.request(method, params)
		local id = self.nextId
		self.nextId = id + 1
		self.server:handle({ jsonrpc = "2.0", id = id, method = method, params = params })
		if errors[id] then return nil, errors[id] end
		return replies[id]
	end
	---@param method string
	---@param params unknown?
	function self.notify(method, params)
		self.server:handle({ jsonrpc = "2.0", method = method, params = params })
	end
	---@param params unknown?
	---@return lye.test.HarnessResponse?
	function self.initialize(params)
		local result = self.request("initialize", params or { rootUri = "file://" .. root, capabilities = {} })
		self.server.isInitialized = true
		self.notify("initialized", {})
		return result
	end
	---@param uri string
	---@param text string
	---@param version integer?
	function self.open(uri, text, version)
		self.notify("textDocument/didOpen", {
			textDocument = { uri = uri, languageId = "lua", version = version or 1, text = text }
		})
	end
	---@param uri string
	---@param version integer
	---@param changes unknown
	function self.change(uri, version, changes)
		self.notify("textDocument/didChange", { textDocument = { uri = uri, version = version }, contentChanges = changes })
	end
	---@param path string
	---@return string
	function self.uri(path) return "file://" .. root .. "/" .. path end
	function self.idle() if idleHandler then idleHandler() end end
	return self
end

---@param path string
---@param text string
function M.write(path, text)
	local dir = assert(path:match("^(.*)/[^/]+$"))
	fs.mkdirAll(dir)
	local h = assert(io.open(path, "wb"))
	h:write(text)
	h:close()
end

---@param path string
---@return string
function M.read(path)
	local h = assert(io.open(path, "rb"), path)
	local text = assert(h:read("*a"))
	h:close()
	return text
end

return M
