--# strict
--# severity no-any=hint,unsafe-any=hint
--# hide plain-table,opaque-cdata,untyped-param
local ffi = require("ffi")
local defs = { f = "int(*)(int)" }
local cached
local function wrap(ptr)
	return function()
		if cached then return cached(1) end
		local fn = ffi.cast(defs.f, ptr)
		if fn == nil then
			error("missing function pointer")
		end
		cached = fn
		return fn(1)
	end
end
return wrap
