--- file: lacer/ctype.lua
local ctype = {
	bytes = ffi.typeof("uint8_t[?]"),
	uints = ffi.typeof("uint32_t[?]"),
	bytePointer = ffi.typeof("uint8_t*"),
}
return ctype --? ctype: { bytePointer: ffi.ctype<ffi.ptr<ffi.uint8_t>>, bytes: ffi.ctype<ffi.array<ffi.uint8_t>>, uints: ffi.ctype<ffi.array<ffi.uint32_t>> } --? field ctype.bytes@8: ffi.ctype<ffi.array<ffi.uint8_t>>
--- file: main.lua
local ctype = require("lacer.ctype") --? ctype: { bytePointer: ffi.ctype<ffi.ptr<ffi.uint8_t>>, bytes: ffi.ctype<ffi.array<ffi.uint8_t>>, uints: ffi.ctype<ffi.array<ffi.uint32_t>> }
local function make()
	local b = ctype.bytes(10) --? b: ffi.array<ffi.uint8_t> --? field ctype.bytes@12: ffi.ctype<ffi.array<ffi.uint8_t>>
	local p = ctype.bytePointer() --? p: ffi.ptr<ffi.uint8_t>
	return b, p
end
