require("lye-lexer.testing.setup")
local test = require("lde-test")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local sigFields = require("lye-signature.fields")
local util = require("tests.util")
local query = require("lye-signature.query")
local root = util.SCRATCH .. "/query-protect"
os.execute("rm -rf '" .. root .. "'")
os.execute("mkdir -p '" .. root .. "/fixture'")
util.write(root .. "/lde.json", "{}\n")
util.write(root .. "/fixture/base.lua", [[
---@class Fixture.Store
---@field name string
local Methods = {}
local STORE_META = { __index = Methods }
local function create()
	---@type Fixture.Store
	local st = {}
	---@cast st Fixture.Store
	return setmetatable(st, STORE_META)
end
local M = { Methods = Methods, create = create }
return M
]])
util.write(root .. "/fixture/provider.lua", [[
local base = require("fixture.base")
local Methods = base.Methods
---@param st Fixture.Store
---@param source integer
---@param target integer
---@return boolean
local function isAssignable(st, source, target) return true end
Methods.isAssignable = isAssignable
]])
---@param name string
---@return lye.sig.Workspace
local function workspace(name)
	local path = root .. "/" .. name .. ".lua"
	local source = 'local base = require("fixture.base")\nreturn base.Methods\n'
	util.write(path, source)
	local ws = util.workspace(nil, root)
	local file = sigWorkspace.setFile(ws, path, source, require("lye-skeleton").build(source), "owned")
	return ws, file
end
test.it("restores the frame stack when a provider load fails inside a field compute", function()
	local ws, reader = workspace("reader-stack")
	local baseFile = assert(sigPersist.ensureFile(ws, root .. "/fixture/base.lua"))
	local class = sigFields.classOf(ws,  (baseFile.index) --[[@as integer]],  "Fixture.Store" )
	test.truthy(class ~= 0)
	local original = sigPersist.ensureFile
	sigPersist.ensureFile = function() error("injected ensureFile failure") end
	local ok = pcall(sigFields.fieldOf,  ws,  (baseFile.index) --[[@as integer]],  class,  "isAssignable" )
	sigPersist.ensureFile = original
	test.truthy(ok, "the failure is a miss, not a crash")
	test.equal(query.frameDepth(), 0, "the aborted computation left no frames")
	local second = util.workspace(nil, root)
	local base2 = assert(original(second, root .. "/fixture/base.lua"))
	local class2 = sigFields.classOf(second,  (base2.index) --[[@as integer]],  "Fixture.Store" )
	test.truthy(sigFields.fieldOf(second,  (base2.index) --[[@as integer]],  class2,  "isAssignable" ) ~= 0)
	test.equal(query.frameDepth(), 0)
end)
