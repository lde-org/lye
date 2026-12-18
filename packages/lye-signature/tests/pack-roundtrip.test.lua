require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local util = require("tests.util")
---@param path string
---@param source string
local function write(path, source)
	local handle = assert(io.open(path, "wb"))
	handle:write(source)
	handle:close()
end
test.it("loads a pack from a shared block without copying it", function()
	local ffi = require("ffi")
	local persist = require("lye-signature.persist")
	local root = util.SCRATCH .. "/pack-shared"
	os.execute("rm -rf " .. root .. " && mkdir -p " .. root .. "/cache")
	---@param path string
	---@param source string
	---@return nil
	local function put(path, source)
		local handle = assert(io.open(path, "wb"))
		handle:write(source)
		handle:close()
	end
	put(root .. "/dep.lua", "return { answer = 42 }\n")
	put(root .. "/main.lua", "local dep = require('dep')\n---@type number\nlocal value = dep.answer\nreturn value\n")
	local config = require("lye-resolve").config(root)
	local cacheDir = root .. "/cache"
	local cold = sigWorkspace.new(config, util.preludeBytes(), cacheDir)
	for _, name in ipairs({ "dep.lua", "main.lua" }) do
		local file = assert(sigPersist.ensureFile(cold, root .. "/" .. name))
		sig.exportOf(cold,  (file.index) --[[@as integer]] )
		sigPersist.persist(cold,  (file.index) --[[@as integer]] )
	end
	assert(sigPersist.packCache(cold))
	local handle = assert(io.open(cacheDir .. "/workspace.pack", "rb"))
	local bytes = handle:read("*a")
	handle:close()
	local buffer = ffi.new("uint8_t[?]", #bytes)
	ffi.copy(buffer, bytes, #bytes)
	local fresh = sigWorkspace.new(config, util.preludeBytes(), nil)
	assert(persist.loadPacked(fresh, nil, buffer, #bytes, buffer))
	local loaded = assert(sigPersist.ensureFile(fresh, root .. "/main.lua"))
	sigPersist.materialize(fresh,  (loaded.index) --[[@as integer]] )
	test.equal(types.global:display(sig.exportOf(fresh,  (loaded.index) --[[@as integer]] )), "number")
end)
test.it("round-trips an alias body through a packed cache", function()
	local root = util.SCRATCH .. "/pack-alias-body"
	os.execute("rm -rf " .. root .. " && mkdir -p " .. root .. "/cache")
	write(root .. "/main.lua", "---@alias Id integer\nlocal M = {}\nreturn M\n")
	local config = require("lye-resolve").config(root)
	local cacheDir = root .. "/cache"
	local cold = sigWorkspace.new(config, util.preludeBytes(), cacheDir)
	local main = assert(sigPersist.ensureFile(cold, root .. "/main.lua"))
	sig.exportOf(cold,  (main.index) --[[@as integer]] )
	sigPersist.persist(cold,  (main.index) --[[@as integer]] )
	assert(sigPersist.packCache(cold))
	local fresh = sigWorkspace.new(config, util.preludeBytes(), cacheDir)
	assert(sigPersist.loadPacked(fresh))
	local loaded = assert(sigPersist.ensureFile(fresh, root .. "/main.lua"))
	sigPersist.materialize(fresh,  (loaded.index) --[[@as integer]] )
	local fields = require("lye-signature.fields")
	local id = fields.classOf(fresh,  (loaded.index) --[[@as integer]],  "Id" )
	test.truthy(id ~= 0, "the alias is declared")
	test.equal(types.global:display(fresh.store:aliasBody(id) --[[@as integer]] ), "integer", "the packed alias body matches the source")
end)
