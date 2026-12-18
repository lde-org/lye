require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local sig = require("lye-signature")
local sigQuery = require("lye-signature.query")
local util = require("tests.util")
local fields = require("lye-signature.fields")
---@param ws lye.sig.Workspace
---@return table<integer, integer[]>
local function classSources(ws)
	return (ws) --[[@as { classSources: table<integer, integer[]> }]] .classSources
end
test.it("counts one declaration when a seeded symlink alias names the same file", function()
	local root = util.SCRATCH .. "/duplicate-symlink"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/src")
	local real = root .. "/src/shared.lua"
	local alias = root .. "/src/alias.lua"
	local text = "---@class Shared\nlocal Shared = {}\nreturn Shared\n"
	util.write(real, text)
	assert(fs.mklink(real, alias))
	local ws = util.workspace(nil, root)
	local file = util.add(ws, real, text)
	require("lye-signature.workspace").seedTypeNames(ws, { Shared = { alias } })
	local duplicates = 0
	for _, diagnostic in ipairs(sigQuery.diagnosticsOf(ws,  (file.index) --[[@as integer]] )) do
		if diagnostic.code == "duplicate-type" then duplicates = duplicates + 1 end
	end
	test.equal(duplicates, 0, "one real file is one declaration")
end)
test.it("keeps every declaring file when a source is re-added after a reset", function()
	local ws = util.workspace()
	local b = util.add(ws, "/tmp/sig-reset-b.lua", "---@class Reset\nlocal Reset = {}\nreturn Reset\n")
	local a = util.add(ws, "/tmp/sig-reset-a.lua", "---@class Reset\nlocal Reset = {}\nreturn Reset\n")
	local id = fields.classOf(ws,  (b.index) --[[@as integer]],  "Reset" )
	test.equal(id, fields.classOf(ws,  (a.index) --[[@as integer]],  "Reset" ))
	local sources = classSources(ws)[id --[[@as integer]]] --[[@as integer[] ]]
	test.truthy(sources ~= nil and #sources == 2, "both declaring files are registered")
	local packedA, packedB = sources[1] --[[@as integer]], sources[2] --[[@as integer]]
	;(ws --[[@as { classSources: table<integer, integer[]> }]]).classSources = {}
	fields.addClassSource(ws, id, packedA)
	local rebuilt = classSources(ws)[id --[[@as integer]]] --[[@as integer[] ]]
	test.truthy(rebuilt ~= nil and #rebuilt == 2, "re-adding one source does not hide the other")
	test.equal(rebuilt[1], packedA)
	test.equal(rebuilt[2], packedB)
end)
