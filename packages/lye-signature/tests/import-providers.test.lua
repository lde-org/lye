require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local sigFields = require("lye-signature.fields")
local util = require("tests.util")
---@param name string
---@return string
local function fixtureRoot(name)
	local root = util.SCRATCH .. "/" .. name
	os.execute("rm -rf '" .. root .. "'")
	os.execute("mkdir -p '" .. root .. "/fixture'")
	util.write(root .. "/lde.json", "{}\n")
	return root
end
---@param ws lye.sig.Workspace
---@param path string
---@param source string
---@return lye.sig.File
local function load(ws, path, source)
	util.write(path, source)
	return sigWorkspace.setFile(ws, path, source, require("lye-skeleton").build(source), "owned")
end
test.it("does not take another class's provider by its short name", function()
	local root = fixtureRoot("providers-short-name")
	util.write(root .. "/fixture/mod.lua", [[
---@class Mod.C
local C = {}
return C
]])
	util.write(root .. "/fixture/provider.lua", [[
---@class Other.C
local Other = {}
function Other.C:go() return 1 end
function Mod.C:go() return "ok" end
return Other
]])
	local ws = util.workspace(nil, root)
	local modFile = assert(sigPersist.ensureFile(ws, root .. "/fixture/mod.lua"))
	local class = sigFields.classOf(ws,  (modFile.index) --[[@as integer]],  "Mod.C" )
	local id = sigFields.fieldOf(ws,  (modFile.index) --[[@as integer]],  class,  "go" )
	test.truthy(id ~= 0, "the class has its provider method")
	test.equal(types.global:display(id), 'fn(Mod) -> "ok"', "the method comes from Mod.C, not the other class with the same short name")
end)
