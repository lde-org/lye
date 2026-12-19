--[[
	Where a test writes what it makes: a directory under the system temp dir, unique to the test
	process and package checkout. Never under `target/`: lde links and compiles that directory, and
	a fixture there is compiled as part of the package.

	Two suites may run at once (two workspaces, a fuzzer, an agent), so the directory carries a
	per-process token instead of a fixed name: one run must never read the files another wrote.
	It is removed after the file's tests finish.

	This is the one implementation every package's tests use; a package's `tests/scratch.lua`
	delegates here so a fixture path cannot drift between suites.
]]

local fs = require("fs")
local test = require("lde-test")
local ffi = require("ffi")

ffi.cdef([[
	char *lye_scratch_realpath(const char *path, char *resolved) __asm__("realpath");
	unsigned long lye_scratch_GetLongPathNameA(const char *path, char *buffer, unsigned long size) __asm__("GetLongPathNameA");
]])

local PATH_SIZE = 4096

--- The temp dir as lye names files: symlinks resolved (macOS's `TMPDIR` is under `/var`, a link
--- to `/private/var`) and Windows short names expanded (CI's `TEMP` is `C:\Users\RUNNER~1\...`).
--- lye answers every path canonically, so a fixture spelled otherwise never equals an answer.
---@param path string
---@return string
local function canonicalBase(path)
	local buffer = ffi.new("char[?]", PATH_SIZE)
	if jit.os == "Windows" then
		local length = ffi.C.lye_scratch_GetLongPathNameA(path, buffer, PATH_SIZE)
		if length > 0 and length < PATH_SIZE then path = ffi.string(buffer, length) end
		-- lye spells a Windows path with `/` and a lowercase drive.
		return (path:gsub("\\", "/"):gsub("^%a:", string.lower))
	end
	if ffi.C.lye_scratch_realpath(path, buffer) ~= nil then return ffi.string(buffer) end
	return path
end

---@param packageDir string the package whose tests write here, so two checkouts never share files
---@return string
return function(packageDir)
	-- Windows names its temp dir in `TEMP`/`TMP`.
	local base = jit.os == "Windows" and assert(os.getenv("TEMP") or os.getenv("TMP"))
		or os.getenv("TMPDIR")
		or "/tmp"
	base = canonicalBase(base):gsub("/+$", "")
	local temporary = os.tmpname()
	os.remove(temporary)
	local token = temporary:gsub("\\", "/"):match("([^/]+)$") or tostring(os.time())
	local dir = base .. "/lye-tests/" .. (packageDir:gsub("[^%w]+", "-"):gsub("^%-", "")) .. "-" .. token
	fs.mkdirAll(dir)
	test.afterAll(function() fs.rmdir(dir) end)
	return dir
end
