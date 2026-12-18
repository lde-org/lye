--# defer
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[
	typedef struct Vec { double x, y; } Vec;
	int vec_len(const Vec *v);
	struct Buf { char name[32]; int data[]; };
	enum Color { RED, GREEN = 4, BLUE };
	int sum(int a, ...);
]]
return {}
