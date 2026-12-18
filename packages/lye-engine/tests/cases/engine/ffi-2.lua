--# defer
local ffi = require("ffi")
ffi.cdef("struct a { int ok; };\nstruct b { missing_t x; };") --! error[cdef]@45: declaration specifier expected, near `missing_t`
ffi.cdef([==[
	struct a { int ok; };
	struct b { missing_t x; }; --! error[cdef]@13: declaration specifier expected, near `missing_t`
]==])
return {}
