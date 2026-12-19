--- workspace: m1
--- file: main.lua
-- The C type an `ffi.*` call is given is its argument's literal type: written in place or held by
-- a name whose type is still that literal. A name that may hold any string stays dynamic.
local ffi = require("ffi")
ffi.cdef [[ typedef struct Item { int n; } Item; ]]
const POINTER = "Item*"
local viaConst = ffi.cast(POINTER, nil) --? viaConst: ffi.ptr<Item>
local STRUCT = "Item"
local viaLocal = ffi.new(STRUCT) --? viaLocal: Item
local ctype = ffi.typeof(POINTER) --? ctype: ffi.ctype<ffi.ptr<Item>>
---@param name string
local function anyName(name)
	local dynamic = ffi.cast(name, nil) --? dynamic: ffi.dynamic*
	return dynamic
end
return { viaConst, viaLocal, ctype, anyName }
