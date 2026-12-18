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

---@param packageDir string the package whose tests write here, so two checkouts never share files
---@return string
return function(packageDir)
	-- Windows names its temp dir in `TEMP`/`TMP`; lye spells it with `/` and a lowercase drive.
	local base = jit.os == "Windows"
			and assert(os.getenv("TEMP") or os.getenv("TMP")):gsub("\\", "/"):gsub("^%a:", string.lower)
		or os.getenv("TMPDIR")
		or "/tmp"
	base = base:gsub("/+$", "")
	local temporary = os.tmpname()
	os.remove(temporary)
	local token = temporary:gsub("\\", "/"):match("([^/]+)$") or tostring(os.time())
	local dir = base .. "/lye-tests/" .. (packageDir:gsub("[^%w]+", "-"):gsub("^%-", "")) .. "-" .. token
	fs.mkdirAll(dir)
	test.afterAll(function() fs.rmdir(dir) end)
	return dir
end
