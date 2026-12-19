--- workspace: m1
--- file: main.lua
-- A callback literal's parameters are the header's types, and so are the locals copied from them.
local ffi = require("ffi")
ffi.cdef[[
	typedef size_t (*write_cb)(char *ptr, size_t size, void *userdata);
]]
local write = ffi.cast("write_cb", function(ptr, size, _)
	local p = ptr --? p: ffi.ptr<ffi.char>
	local s = size --? s: ffi.size_t
	return s
end)
-- A function pointer written in place types its literal the same way.
local inline = ffi.cast("int (*)(char *)", function(text)
	local t = text --? t: ffi.ptr<ffi.char>
	return 1
end)
---@param fn fun(n: ffi.ptr<ffi.char>): integer
local function take(fn) return fn end
local kept = take(function(n)
	local m = n --? m: ffi.ptr<ffi.char>
	return 1
end)
return write, inline, kept
