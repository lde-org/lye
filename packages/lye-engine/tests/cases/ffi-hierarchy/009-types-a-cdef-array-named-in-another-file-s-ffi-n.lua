--- workspace: m1
--- file: token.lua
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; } lye_token; ]]
return ffi
--- file: use.lua
local ffi = require("ffi")
local arena = ffi.new("lye_token[?]", 2)
return arena
--?    ^ ffi.array<lye_token>
