require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local util = require("tests.util")
test.it("types the value pcall forwards to ffi.load", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-soft-pcall-ffi.lua", [=[
ffi.cdef[[ int abs(int); ]]
local function read() return pcall(ffi.load, "x") end
]=])
	local shown = types.global:display(sig.returnOf(ws,  (file.index) --[[@as integer]],  (file.fnByName.read) --[[@as integer]],  2 ))
	test.equal(shown:match("ffi%.namespace") ~= nil, true)
end)
test.it("types the second pcall local through a function return", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-soft-pcall-load.lua", [=[
local ffi = require("ffi")
ffi.cdef[[ int __android_log_write(int prio, const char *tag, const char *text); ]]
local M = {}
function M.loadAndroid()
	local loaded, library = pcall(ffi.load, "android")
	if loaded then
		return library
	end
end
return M
]=])
	local fn = (file.fnByName["M.loadAndroid"] --[[@as integer]])
	test.equal(types.global:display(sig.signatureOf(ws,  (file.index) --[[@as integer]],  fn )), "fn() -> ffi.namespace?")
	test.equal(types.global:display(sig.returnOf(ws,  (file.index) --[[@as integer]],  fn,  1 )), "ffi.namespace?")
end)
