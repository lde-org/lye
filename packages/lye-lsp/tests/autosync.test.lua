require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local autosync = require("lye-lsp.autosync")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local SCRATCH = require("tests.scratch")(assert(TESTS_DIR:match("^(.*)/tests$")))
local ROOT = SCRATCH .. "/autosync-deps"
---@param path string
---@param text string
local function write(path, text)
	fs.mkdirAll(assert(path:match("^(.*)/[^/]+$")))
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
-- `fs` has no modification-time setter, so the C runtime's is called: `utime` on POSIX, its
-- 64-bit-time spelling `_utime64` on Windows, where `touch` does not exist.
local ffi = require("ffi")
ffi.cdef([[
	struct lye_test_utimbuf { int64_t actime; int64_t modtime; };
	int lye_test_utime(const char *path, const struct lye_test_utimbuf *times) __asm__("utime");
	int lye_test_utime64(const char *path, const struct lye_test_utimbuf *times) __asm__("_utime64");
]])
---@param path string
---@param stamp string `YYYYMMDDhhmm`, local time, as `touch -t` takes it
local function touch(path, stamp)
	local time = os.time({
		year = stamp:sub(1, 4), month = stamp:sub(5, 6), day = stamp:sub(7, 8), hour = stamp:sub(9, 10), min = stamp:sub(11, 12)
	})
	local times = ffi.new("struct lye_test_utimbuf", time, time)
	local result = jit.os == "Windows" and ffi.C.lye_test_utime64(path, times) or ffi.C.lye_test_utime(path, times)
	assert(result == 0, "could not set the modification time of " .. path)
end
test.afterAll(function()
	fs.rmdir(ROOT)
	fs.rmdir(SCRATCH .. "/autosync-failing")
end)
test.it("checks declared dependencies against the installed receipt", function()
	fs.rmdir(ROOT)
	fs.mkdirAll(ROOT .. "/target")
	write(ROOT .. "/lde.json", [[{ "dependencies": { "dep": "1" }, "devDependencies": { "dev": "1", "": "1" } }]])
	write(ROOT .. "/lde.lock", "{}\n")
	write(ROOT .. "/target/.installed", "")
	touch(ROOT .. "/lde.json", "202001010000")
	touch(ROOT .. "/lde.lock", "202001010000")
	touch(ROOT .. "/target/.installed", "202001020000")
	test.equal(autosync.needsSync(ROOT), true, "a missing dependency needs a sync")
	write(ROOT .. "/target/dep", "")
	write(ROOT .. "/target/dev", "")
	test.equal(autosync.needsSync(ROOT), false, "every dependency present is current")
	os.remove(ROOT .. "/target/dev")
	test.equal(autosync.needsSync(ROOT), true, "a removed dependency needs a sync")
	write(ROOT .. "/target/dev", "")
	touch(ROOT .. "/lde.json", "202001030000")
	test.equal(autosync.needsSync(ROOT), true, "a newer manifest needs a sync")
	touch(ROOT .. "/lde.json", "202001010000")
	touch(ROOT .. "/lde.lock", "202001030000")
	test.equal(autosync.needsSync(ROOT), true, "a newer lockfile needs a sync")
	touch(ROOT .. "/lde.lock", "202001010000")
	write(ROOT .. "/lde.json", "{")
	test.equal(autosync.needsSync(ROOT), false, "an unreadable manifest declares no dependencies")
	os.remove(ROOT .. "/lde.json")
	test.equal(autosync.needsSync(ROOT), false, "a missing manifest declares no dependencies")
end)

ffi.cdef([[
	int lye_test_setenv(const char *name, const char *value, int overwrite) __asm__("setenv");
	int lye_test_putenv_s(const char *name, const char *value) __asm__("_putenv_s");
]])

--- Set a variable this process reads with `os.getenv`: POSIX `setenv`, the CRT's `_putenv_s` on
--- Windows, where the empty value removes it.
---@param name string
---@param value string
local function setEnv(name, value)
	if jit.os == "Windows" then
		ffi.C.lye_test_putenv_s(name, value)
	else
		ffi.C.lye_test_setenv(name, value, 1)
	end
end

test.it("does not run a failed sync again when the lockfile is only rewritten", function()
	-- `lde sync` rewrites the lockfile on every run. A failed sync that counted that rewrite as a
	-- changed manifest started itself again, and its progress flickered without end.
	local root = SCRATCH .. "/autosync-failing"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/target")
	write(root .. "/lde.json", [[{ "dependencies": { "dep": "1" } }]])
	write(root .. "/lde.lock", "{}\n")
	-- The fake rewrites the lockfile byte for byte from a copy, as lde leaves it when nothing
	-- changed; a shell's own `echo` would add `\r` on Windows and make it different content.
	write(root .. "/lock-template", "{}\n")
	local runs = root .. "/runs"
	local fake
	if jit.os == "Windows" then
		fake = root .. "/fake-lde.cmd"
		local native = (root:gsub("/", "\\"))
		write(fake, "@echo off\r\necho run>>\"" .. native .. "\\runs\"\r\n"
			.. "copy /y \"" .. native .. "\\lock-template\" lde.lock >nul\r\necho sync failed\r\nexit /b 1\r\n")
	else
		fake = root .. "/fake-lde"
		write(fake, "#!/bin/sh\necho run >> '" .. runs .. "'\ncp '" .. root .. "/lock-template' lde.lock\n"
			.. "echo 'sync failed'\nexit 1\n")
		os.execute("chmod +x '" .. fake .. "'")
	end
	setEnv("LYE_LDE", fake)
	autosync.force(true)
	---@return integer
	local function runCount()
		local text = fs.read(runs) or ""
		local _, count = text:gsub("run", "")
		return count
	end
	---@return boolean ok
	local function finish()
		local ok
		for _ = 1, 400 do
			autosync.poll(function(_, success) ok = success end)
			if ok ~= nil then return ok end
			require("threading").sleep(10)
		end
		error("the sync never finished")
	end
	test.truthy(autosync.background(root), "the first observation starts a sync")
	test.equal(finish(), false)
	test.equal(runCount(), 1)
	-- The same content written again, at a different time, as lde's next run would leave it.
	write(root .. "/lde.lock", "{}\n")
	touch(root .. "/lde.lock", "202001010000")
	test.falsy(autosync.background(root), "the rewritten lockfile is the same question")
	write(root .. "/lde.json", [[{ "dependencies": { "dep": "2" } }]])
	test.truthy(autosync.background(root), "an edited manifest is a new question")
	test.equal(finish(), false)
	test.equal(runCount(), 2)
	autosync.force(false)
	setEnv("LYE_LDE", "")
end)
