-- ffi.cast("T*", raw) is a C pointer value that fits an unbounded ffi.array<T>, and a
-- computed ctype string yields an unknown C pointer rather than ffi.dynamic*.
local ffi = require("ffi")
---@param pointer ffi.ptr<ffi.uint32_t>
---@return ffi.array<ffi.uint32_t>
local function asArray(pointer)
	return ffi.cast("uint32_t*", pointer)
end
---@param ctype string
---@param raw ffi.ptr<ffi.uint8_t>
---@return ffi.array<unknown>
local function dynamic(ctype, raw)
	return ffi.cast(ctype, raw)
end
return asArray, dynamic
