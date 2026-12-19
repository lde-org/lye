-- Run by `tests/luajit.lua` in its own process: declare the file named by the first argument and
-- write LuaJIT's error, or nothing when the declaration is accepted.
local file = assert(io.open(assert(arg[1]), "rb"))
local text = file:read("*a")
file:close()
local ok, err = pcall(require("ffi").cdef, text)
io.write(ok and "" or tostring(err))
