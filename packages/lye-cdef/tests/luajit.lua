--[[
	What LuaJIT's own `ffi.cdef` says about a declaration, for the parity tests. Each text runs in
	a fresh process, since a declaration that succeeds stays declared for the rest of its state.
	The interpreter is lde's own LuaJIT (`lde --lua`), which every `lde test` run has on PATH;
	`LUAJIT` names another one. The command is built for `sh` on POSIX and `cmd.exe` on Windows,
	and the text travels as a file read in binary, so no byte is lost to a text-mode pipe.
]]

local isWindows = jit.os == "Windows"
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PROBE = TESTS_DIR .. "/cdef-probe.lua"
local INTERPRETER = os.getenv("LUAJIT") or "lde --lua"

---@param value string
---@return string
local function quote(value)
	if isWindows then return '"' .. value:gsub("/", "\\") .. '"' end
	return "'" .. value:gsub("'", "'\\''") .. "'"
end

---@return string
local function tempName()
	-- Windows' `tmpname` names a file in the drive root, which a user cannot write.
	local name = os.tmpname()
	if isWindows then name = assert(os.getenv("TEMP") or os.getenv("TMP")) .. "/" .. assert(name:match("[^\\/]+$")) end
	return name
end

--- LuaJIT's error for a declaration, without its line suffix and with lye's quoting; "" when
--- LuaJIT accepts it.
---@param text string
---@return string
return function(text)
	local input = tempName()
	local file = assert(io.open(input, "wb"))
	file:write(text)
	file:close()
	local handle = assert(io.popen(INTERPRETER .. " " .. quote(PROBE) .. " " .. quote(input) .. " 2>&1"))
	local output = handle:read("*a")
	handle:close()
	os.remove(input)
	return (output:gsub(" at line %d+$", ""):gsub(" near '([^']*)'", ", near `%1`"))
end
