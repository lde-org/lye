require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local columns = require("lye-skeleton.columns")
local soft = require("lye-signature.soft")
local sig = require("lye-signature")
local util = require("tests.util")
local SOURCE = [[
---@generic T
---@param list T[]
---@return T[]
local function found(list)
	---@type T[], T[]?
	local exact, near = {}, nil
	return exact, near
end
return found
]]
---@param record lye.skeleton.Function
---@param name string
---@return integer
local function refOf(record, name)
	for index = 1, columns.localCount(record) do
		if columns.localName(record, index) == name then return index end
	end
	return 0
end
---@param ws lye.sig.Workspace
---@param file integer
local function unknownTypes(ws, file)
	local found = {}
	for _, diagnostic in ipairs(ws.diagnostics[file] or {}) do
		if diagnostic.code == "unknown-type" then found[#found + 1] = diagnostic.message or "" end
	end
	return found
end
test.it("splits a multi-value local annotation and reads it with the function's generics", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-body-generics.lua", SOURCE)
	local fn = (file.fnByName.found --[[@as integer]])
	test.truthy(fn ~= nil and fn ~= 0, "the function is recorded")
	local record = file.skeleton.functions[fn] --[[@as lye.skeleton.Function]]
	local exact = soft.localSummaryType(ws,  (file.index) --[[@as integer]],  fn,  refOf(record, "exact") ) --[[@as integer]]
	local near = soft.localSummaryType(ws,  (file.index) --[[@as integer]],  fn,  refOf(record, "near") ) --[[@as integer]]
	test.equal(types.global:display(exact), "T[]")
	test.equal(types.global:display(near), "T[]?")
	test.equal(#unknownTypes(ws,  (file.index) --[[@as integer]] ), 0)
end)
test.it("resolves a body cast to the enclosing function's generic parameter", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-body-cast.lua", [=[
---@generic T
---@param x T
local function f(x)
	local y = x --[[@as T]]
	---@cast x T
	return y, x
end
return f
]=])
	local casts = sig.castsOf(ws,  (file.index) --[[@as integer]] )
	test.equal(#casts, 2)
	test.equal(types.global:display((casts[1]) --[[@as { type: integer }]] .type), "T")
	test.equal(types.global:display((casts[2]) --[[@as { type: integer }]] .type), "T")
	test.equal(#unknownTypes(ws,  (file.index) --[[@as integer]] ), 0)
end)
