require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local sigFields = require("lye-signature.fields")
local sigQuery = require("lye-signature.query")
local util = require("tests.util")
local PARENT = [[
---@class Shared: MissingParent
local Shared = {}
function Shared:get() return self.value end
return Shared
]]
local READER = [[
local Shared = require("Shared")
local reader = setmetatable({}, { __index = Shared })
function reader:run() return Shared.get(self) end
return reader
]]
---@param ws lye.sig.Workspace
---@param list lye.sig.Diagnostic[]
---@return string
local function names(ws, list)
	local out = {}
	for index = 1, #list do
		local diagnostic = list[index]
		out[index] = string.format(
			"%d:%d:%d:%s:%s",
			diagnostic.file or 0,
			diagnostic.start or 0,
			diagnostic.stop or 0,
			diagnostic.code,
			diagnostic.message
		)
	end
	return table.concat(out, "\n")
end
test.it("reports a class parent's unknown type once, cold and warm", function()
	local root = util.SCRATCH .. "/written-findings"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/cache")
	local aPath, bPath, cPath = root .. "/Shared.lua", root .. "/B.lua", root .. "/C.lua"
	util.write(aPath, PARENT)
	util.write(bPath, READER)
	util.write(cPath, READER)
	local config = require("lye-resolve").config(root)
	local cacheDir = root .. "/cache"
	local ws = sigWorkspace.new(config, util.preludeBytes(), cacheDir)
	local a = util.add(ws, aPath, PARENT)
	local b = util.add(ws, bPath, READER)
	local c = util.add(ws, cPath, READER)
	test.truthy(sigFields.classOf(ws,  (b.index) --[[@as integer]],  "Shared" ) ~= 0, "the reader resolves the class")
	test.truthy(sigFields.classOf(ws,  (c.index) --[[@as integer]],  "Shared" ) ~= 0, "the second reader resolves it too")
	local cold = sigQuery.diagnosticsOf(ws,  (a.index) --[[@as integer]] )
	local found, count = nil, 0
	for index = 1, #cold do
		if cold[index].code == "unknown-type" then
			count = count + 1
			found = cold[index]
		end
	end
	test.equal(count, 1, "one finding, not one per reader")
	test.equal((found) --[[@as lye.sig.Diagnostic]] .message, "cannot find type `MissingParent`")
	local coldText = names(ws, cold)
	for index = 1, ws.fileCount do
		local held = ws.files[index]
		if held and not held.removed then sigPersist.persist(ws, index) end
	end
	assert(sigPersist.packCache(ws))
	local warm = sigWorkspace.new(config, util.preludeBytes(), cacheDir)
	assert(sigPersist.loadPacked(warm))
	local warmA = assert(sigPersist.ensureFile(warm, aPath))
	local warmB = assert(sigPersist.ensureFile(warm, bPath))
	sigPersist.materialize(warm,  (warmA.index) --[[@as integer]] )
	test.truthy(sigFields.classOf(warm,  (warmB.index) --[[@as integer]],  "Shared" ) ~= 0, "the warm reader resolves the class")
	local warmList = sigQuery.diagnosticsOf(warm,  (warmA.index) --[[@as integer]] )
	local warmText = names(warm, warmList)
	---@param wsText lye.sig.Workspace
	---@param list lye.sig.Diagnostic[]
	---@return string
	local function byPath(wsText, list)
		local lines = {}
		for index = 1, #list do
			local diagnostic = list[index]
			lines[index] = string.format("%s:%d:%d:%s:%s", wsText.files[diagnostic.file].path, diagnostic.start or 0, diagnostic.stop or 0, diagnostic.code, diagnostic.message)
		end
		return table.concat(lines, "\n")
	end
	test.equal(byPath(warm, warmList), byPath(ws, cold), "the warm finding set equals the cold one")
end)
