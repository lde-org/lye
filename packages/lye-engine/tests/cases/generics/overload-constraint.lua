--- workspace: m1
--- file: main.lua
-- A generic overload whose constraint the argument does not meet is not the call's reading: a
-- name from the lookup table picks the `keyof` overload, a ctype picks the ctype one, and no
-- argument falls back to the unknown form.
local ffi = require("ffi")
ffi.cdef [[ typedef struct item { int id; } item; ]]
---@class Chan<T>
---@field private ptr unknown
local Chan = {}
---@return T?
function Chan:pop() return nil end

---@class ChanTypes
---@field int64_t ffi.int64_t
---@field uint64_t ffi.uint64_t
---@field string string

---@overload fun(): Chan<unknown>
---@overload fun<K: keyof ChanTypes>(options: { type: K, capacity: integer? }): Chan<ChanTypes[K]>
---@overload fun<T>(options: { type: ffi.ctype<T>, capacity: integer? }): Chan<T>
---@param options { type: (keyof ChanTypes)|ffi.ctype<unknown>, capacity: integer? }?
---@return Chan<unknown>
local function channel(options) return setmetatable({}, Chan) end

local ints = channel({ type = "uint64_t", capacity = 8 }) --? ints: Chan<ffi.uint64_t>
local value = ints:pop() --? value: ffi.uint64_t?
local texts = channel({ type = "string" }) --? texts: Chan<string>
local untyped = channel() --? untyped: Chan<unknown>
local items = channel({ type = ffi.typeof("item") }) --? items: Chan<item>
return { ints, value, texts, untyped, items }
