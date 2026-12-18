--[[
	Copies a file to stdout, `chunk` bytes per write (the whole file at once when absent), so a
	child that reads a pipe can be fed a prepared input on any host, in pieces when the test asks.
	Run by `testing/process.lua`, never required.
]]

local ffi = require("ffi")
local path, chunk = assert(arg[1], "feed.lua <file> [chunk]"), tonumber(arg[2])
local handle = assert(io.open(path, "rb"))
local data = handle:read("*a")
handle:close()
if ffi.os == "Windows" then
	ffi.cdef("int _setmode(int fd, int mode);")
	ffi.C._setmode(1, 0x8000) -- O_BINARY: the C runtime would write each `\n` as `\r\n`
end
io.stdout:setvbuf("no")
local size = chunk or math.max(#data, 1)
for at = 1, #data, size do
	io.stdout:write(data:sub(at, at + size - 1))
end
