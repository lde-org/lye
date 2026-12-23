--[[
	Injected module registry for the signature layer.

	Modules depend downward through ordinary requires at the top of their files (for example,
	fields requires query and context; query requires strata). Calls that reach back upward —
	fields consulting soft, soft consulting fields, every module consulting the public facade —
	would close a require cycle if they used a module require. Instead the top-level facade
	(`init.lua`) loads the modules and registers them here; an upward call asks this table for
	the module it needs. The load graph is then one-directional: every module requires only
	lower layers and this state module, and `init.lua` is the only module that requires all of
	them.

	The `get` overloads keep each module's API type visible to the checker while the runtime
	registry stays a single plain table.
]]

---@opaque lye.FileId integer

---@class lye.sig.State
---@field modules table<string, unknown>
local state = { modules = {} }

---@type table<string, string>
local moduleNames = {
	init = "init",
	annotate = "annotate",
	compact = "compact",
	context = "context",
	declare = "declare",
	ffi = "ffi",
	fields = "fields",
	lint = "lint",
	module = "module",
	operators = "operators",
	pattern = "pattern",
	persist = "persist",
	prelude = "prelude",
	query = "query",
	self_type = "self_type",
	soft = "soft",
	strata = "strata",
	workspace = "workspace",
	written = "written",
}

--- Register one loaded module under its short name (`"fields"`, `"query"`, ...).
---@param name string
---@param module unknown
---@return nil
function state.register(name, module)
	state.modules[name] = module
end

--- Resolve a lazy upward dependency to the module registered by the facade.
---@overload fun(name: "init"): lye.sig.InitApi
---@overload fun(name: "annotate"): lye.sig.AnnotateApi
---@overload fun(name: "compact"): lye.sig.CompactApi
---@overload fun(name: "context"): lye.sig.ContextApi
---@overload fun(name: "declare"): lye.sig.DeclareApi
---@overload fun(name: "ffi"): lye.sig.FfiApi
---@overload fun(name: "fields"): lye.sig.FieldsApi
---@overload fun(name: "lint"): lye.sig.LintApi
---@overload fun(name: "module"): lye.sig.ModuleApi
---@overload fun(name: "operators"): lye.sig.OperatorsApi
---@overload fun(name: "pattern"): lye.sig.PatternApi
---@overload fun(name: "persist"): lye.sig.PersistApi
---@overload fun(name: "prelude"): lye.sig.PreludeApi
---@overload fun(name: "query"): lye.sig.QueryApi
---@overload fun(name: "self_type"): lye.sig.SelfTypeApi
---@overload fun(name: "soft"): lye.sig.SoftApi
---@overload fun(name: "strata"): lye.sig.StrataApi
---@overload fun(name: "workspace"): lye.sig.WorkspaceApi
---@overload fun(name: "written"): lye.sig.WrittenApi
---@param name string
---@return unknown
function state.get(name)
	local key = moduleNames[name]
	if key == nil then error("lye-signature: unknown module '" .. name .. "'", 2) end
	local module = state.modules[key]
	if module == nil then
		error("lye-signature: module '" .. key .. "' is not loaded yet; require lye-signature first", 2)
	end
	return module
end

return state
