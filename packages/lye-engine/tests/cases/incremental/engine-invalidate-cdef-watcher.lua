--# requirePaths ?.lua
--- file: a.lua
ffi.cdef("foo y;") --! error[cdef]: declaration specifier expected, near `foo`
--- write: 1 b.lua
ffi.cdef("typedef int foo;")
--- invalidate: 2 b.lua
--- edit: 3 a.lua
