require("lye-lexer.testing.setup")
local test = require("lde-test")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local resolve = require("lye-resolve")
local fs = require("fs")
local util = require("tests.util")
test.it("validates entries whose definition dependency has no entry", function()
	local root = util.SCRATCH .. "/cache-deps"
	os.execute("rm -rf " .. root)
	fs.mkdirAll(root .. "/cache/signatures")
	fs.mkdirAll(root .. "/cache/defs")
	util.write(root .. "/cache/defs/ffi.lua", table.concat({
		"---@meta ffi\n",
		"ffi = {}\n",
		"---@param t any\n",
		"---@param v any\n",
		"---@return any\n",
		"function ffi.cast(t, v) return v end\n"
	}, ""))
	util.write(root .. "/lye.json", string.format('{ "requirePaths": [%q] }', root .. "/cache/defs/?.lua"))
	util.write(root .. "/dep.lua", table.concat({
		'local ffi = require("ffi")\n',
		"local M = {}\n",
		'function M.make() return ffi.cast("x", 1) end\n',
		"return M\n"
	}, ""))
	util.write(root .. "/main.lua", table.concat({ 'local dep = require("dep")\n', "return dep.make()\n" }, ""))
	local config = resolve.config(root)
	local cacheDir = root .. "/cache/signatures"
	local ws = sigWorkspace.new(config, util.preludeBytes(), cacheDir)
	local main = assert(sigPersist.ensureFile(ws, root .. "/main.lua"))
	local dep = assert(sigPersist.ensureFile(ws, root .. "/dep.lua"))
	local defs = assert(sigPersist.ensureFile(ws, root .. "/cache/defs/ffi.lua"))
	sig.exportOf(ws,  (main.index) --[[@as integer]] )
	sig.exportOf(ws,  (dep.index) --[[@as integer]] )
	sig.exportOf(ws,  (defs.index) --[[@as integer]] )
	sigPersist.persist(ws,  (dep.index) --[[@as integer]] )
	sigPersist.persist(ws,  (main.index) --[[@as integer]] )
	assert(sigPersist.packCache(ws))
	local second = sigWorkspace.new(config, util.preludeBytes(), cacheDir)
	assert(sigPersist.loadPacked(second))
	local main2 = assert(sigPersist.ensureFile(second, root .. "/main.lua"))
	sigPersist.materialize(second,  (main2.index) --[[@as integer]] )
	sig.exportOf(second,  (main2.index) --[[@as integer]] )
	local dep2 = assert(sigPersist.ensureFile(second, root .. "/dep.lua"))
	sigPersist.materialize(second,  (dep2.index) --[[@as integer]] )
	sig.exportOf(second,  (dep2.index) --[[@as integer]] )
	test.equal((main2) --[[@as { cacheValidated: boolean? }]] .cacheValidated, true, "the entry survives an entryless definition dependency")
	test.equal((dep2) --[[@as { cacheValidated: boolean? }]] .cacheValidated, true)
end)
