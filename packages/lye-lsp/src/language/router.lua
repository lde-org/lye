--[[
	The main thread's router.

	Nothing here analyses anything. Documents and requests are forwarded to the engine thread,
	which holds the language state and answers with the same handlers it always did.
]]

local framework = require("lye-framework")
local state = require("lye-lsp.language.state")

local router = {}

--- The engine installed by the language entry point once both sides are loaded.
local function engine()
	local held = state.engine
	if held == nil then error("lye-lsp: engine is not installed") end
	return held
end

---@param host lye.Host
---@param uri string
---@return boolean
function router.dirty(host, uri)
	return engine().isDirty(uri) == true
end

--- Forward a request to the engine thread and return its result.
---@param host lye.Host
---@param method string
---@param params lye.lsp.Params
---@return unknown
function router.forward(host, method, params)
	return engine().request(method, params)
end

--- Forward a notification to the engine.
---@param host lye.Host
---@param method string
---@param params lye.lsp.Params
---@return nil
function router.notify(host, method, params)
	local current = engine()
	if method == framework.METHOD.didOpen then current.observe(method, params) end
	current.notify(method, params)
end

--- Settle pending notifications for a document, then forward one request.
---@param host lye.Host
---@param method lye.lsp.Methods
---@param name string
---@param params lye.lsp.Params
---@return unknown
function router.request(host, method, name, params)
	local uri = params.textDocument?.uri
	if type(uri) == "string" then engine().settle(uri) end
	return router.forward(host, name, params)
end

--- Make sure the engine has finished the work the messages before this one described.
---@param host lye.Host
---@return nil
function router.flush(host)
	engine().flush()
end

--- The idle tick: the engine may close its thread, and the answer says when to ask again.
---@param host lye.Host
---@return number? milliseconds until this should run again
function router.idle(host)
	local delay = engine().idle()
	host:checkpoint()
	return delay
end

return router
