--[[
	Hooks the language server's modules share without requiring each other.

	The host router and the context state call the engine, and the engine loads the worker,
	which builds a full language server. Requiring the engine from the context or router, or
	requiring the language entry point from the worker, closes a load cycle across the main
	thread, the engine module and the worker. The language entry point installs the engine hooks
	here once and the other modules read them.
]]

--- The part of the engine the host router and context state call.
---@class lye.lsp.Engine
---@field configure fun(host: lye.Host): nil
---@field isDirty fun(uri: string): boolean
---@field request fun(method: string, params: lye.lsp.Params): unknown
---@field observe fun(method: string, params: lye.lsp.Params): nil
---@field notify fun(method: string, params: lye.lsp.Params): nil
---@field settle fun(uri: string): nil
---@field flush fun(): nil
---@field idle fun(): number?

---@class lye.lsp.SharedState
---@field engine lye.lsp.Engine?

---@type lye.lsp.SharedState
local state = {}

--- Install the engine the host router and the context state call.
---@param engine lye.lsp.Engine
---@return nil
function state.setEngine(engine)
	state.engine = engine
end

--- Point the engine at the main thread's state.
---@param host lye.Host
---@return nil
function state.configure(host)
	local held = state.engine
	if held == nil then error("lye-lsp: engine is not installed") end
	held.configure(host)
end

return state
