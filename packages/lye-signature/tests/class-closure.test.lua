require("lye-lexer.testing.setup")
local test = require("lde-test")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local sigFields = require("lye-signature.fields")
local resolve = require("lye-resolve")
local util = require("tests.util")
local fs = require("fs")
local root = os.tmpname()
os.remove(root)
fs.mkdirAll(root .. "/vendor/a/winit")
fs.mkdirAll(root .. "/vendor/b/winit")
fs.mkdirAll(root .. "/vendor/c/winit")
test.afterAll(function() os.execute("rm -rf " .. root) end)
---@param path string
---@param text string
local function write(path, text)
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
write(root .. "/lye.json", [[{ "requirePaths": ["?.lua", "?/init.lua"] }]])
---@param field string
local function checkout(field)
	return string.format("---@alias winit.RenderWindow { %s: number }\nreturn {}\n", field)
end
write(root .. "/vendor/a/winit/init.lua", checkout("a"))
write(root .. "/vendor/b/winit/init.lua", checkout("b"))
write(root .. "/vendor/c/winit/init.lua", checkout("c"))
write(root .. "/util.lua", "return {}\n")
write(root .. "/main.lua", [[
local c = require("vendor.c.winit")
local b = require("vendor.b.winit")
local u = require("util")
return b
]])
write(root .. "/alias.lua", "---@alias RenderWindow { width: number }\nreturn {}\n")
write(root .. "/alias-user.lua", [[
local a = require("alias")
---@type RenderWindow
local r = nil
return r
]])
write(root .. "/outside.lua", "---@alias Outside { height: number }\nreturn {}\n")
write(root .. "/outside-user.lua", "---@type Outside\nlocal o = nil\nreturn o\n")
test.it("picks the required checkout, not the lowest path", function()
	local config = resolve.config(root)
	local ws = sigWorkspace.new(config, util.preludeBytes(), root .. "/cache")
	sigFields.discoverTypeNames(ws)
	local main = assert(sigPersist.ensureFile(ws, root .. "/main.lua"))
	local answer = sigFields.classOf(ws,  (main.index) --[[@as integer]],  "winit.RenderWindow" )
	test.truthy(answer ~= 0, "the required checkout declares the alias")
	local b = assert(sigPersist.ensureFile(ws, root .. "/vendor/b/winit/init.lua"))
	local cache = ws.classDeclCache --[[@as table<integer, table<string, integer>>]]
	local pickedByFile = cache[(main.index) --[[@as integer]]] --[[@as table<string, integer>]]
	local picked = pickedByFile and pickedByFile["winit.RenderWindow"]
	test.equal(picked,  (b.index) --[[@as integer]],  "the required checkout is the declaring file" )
	test.equal(answer, sigFields.classOf(ws,  (b.index) --[[@as integer]],  "winit.RenderWindow" ))
end)
write(root .. "/synth.lua", "local C = {}\nfunction C:go() end\nreturn C\n")
write(root .. "/synth-user.lua", "local s = require(\"synth\")\nreturn C\n")
