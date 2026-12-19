--- workspace: m1
--- file: main.lua
-- C declarations come from the string literal handed to `ffi.cdef` or `pcall(ffi.cdef, ...)`,
-- written in place or through a name whose type is still that literal. A name written again, or
-- a table of blocks, declares nothing.
local ffi = require("ffi")
const HELD = "int cdef_held(void);"
ffi.cdef(HELD)
local KEPT = [[ int cdef_kept(void); ]]
pcall(ffi.cdef, KEPT)
local CHANGED = "int cdef_changed(void);"
CHANGED = "int cdef_changed_again(void);"
ffi.cdef(CHANGED)
local BLOCKS = { "int cdef_table(void);" }
for _, block in ipairs(BLOCKS) do pcall(ffi.cdef, block) end
do
	local KEPT = "int cdef_shadow(void);"
	KEPT = KEPT .. ""
	ffi.cdef(KEPT)
end
ffi.cdef [[ int cdef_direct(void); ]]
local held = ffi.C.cdef_held --? held: fn() -> number
local kept = ffi.C.cdef_kept --? kept: fn() -> number
local changed = ffi.C.cdef_changed --? changed: function
local changedAgain = ffi.C.cdef_changed_again --? changedAgain: function
local fromTable = ffi.C.cdef_table --? fromTable: function
local shadowed = ffi.C.cdef_shadow --? shadowed: function
local direct = ffi.C.cdef_direct --? direct: fn() -> number
return { held, kept, changed, changedAgain, fromTable, shadowed, direct }
