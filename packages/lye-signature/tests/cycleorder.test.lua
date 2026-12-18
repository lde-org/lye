require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local types = require("lye-types")
local sig = require("lye-signature")
local columns = require("lye-skeleton.columns")
local util = require("tests.util")
---@param ws lye.sig.Workspace
---@param files table<string, lye.sig.File>
---@return table<string, number>
local function answers(ws, files)
	local global = types.global
	local out = {}
	local filesA = files.a --[[@as lye.sig.File]]
	local filesB = files.b --[[@as lye.sig.File]]
	local filesConsumer = files.consumer --[[@as lye.sig.File]]
	out["a:export"] = global:structuralKey(sig.exportOf(ws,  (filesA.index) --[[@as integer]] ))
	out["b:export"] = global:structuralKey(sig.exportOf(ws,  (filesB.index) --[[@as integer]] ))
	out["b:f:returns"] = global:structuralKey(sig.returnOf(ws,  (filesB.index) --[[@as integer]],  1,  1 ))
	for index = 1, columns.fileLocalCount(filesConsumer.skeleton) do
		out["consumer:local:" .. index] = global:structuralKey(
			sig.localOf(ws,  (filesConsumer.index) --[[@as integer]],  index )
		)
	end
	return out
end
local MUTUAL_ROOT = util.SCRATCH .. "/cycle-entry-order"
local MUTUAL_SOURCE = [[
local M = {}
M.a = function(x) return x and M.b(x) or nil end
M.b = function(x) return M.c(x) end
M.c = function(x) if x then return M.a(x) end return 1 end
return M
]]
---@return lye.sig.Workspace
---@return lye.sig.File
---@return integer
local function buildMutual()
	fs.mkdirAll(MUTUAL_ROOT)
	local path = MUTUAL_ROOT .. "/m.lua"
	util.write(path, MUTUAL_SOURCE)
	local ws = util.workspace(nil, MUTUAL_ROOT)
	local file = util.add(ws, path, MUTUAL_SOURCE)
	local tableIndex
	for index = 1, #file.skeleton.tables do
		if file.skeleton.tables[index].name == "M" then
			tableIndex = index
			break
		end
	end
	assert(tableIndex ~= nil, "the module table is in the skeleton")
	return ws, file, tableIndex
end
---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@param tableIndex integer
---@param name string
---@return integer
local function mutualAnswer(ws, file, tableIndex, name)
	if name == "a" then
		return sig.signatureOf(ws,  (file.index) --[[@as integer]],  (file.fnByName["M.a"]) --[[@as integer]] )
	end
	if name == "b" then
		return sig.signatureOf(ws,  (file.index) --[[@as integer]],  (file.fnByName["M.b"]) --[[@as integer]] )
	end
	local query = require("lye-signature.query")
	return query.get(ws,  query.Q_TFIELD,  (file.index) --[[@as integer]],  tableIndex * 16777216 + ws.store:nameId("c") )
end
local ENTRY_ORDERS = {
	{ "a", "b", "c" },
	{ "a", "c", "b" },
	{ "b", "a", "c" },
	{ "b", "c", "a" },
	{ "c", "a", "b" },
	{ "c", "b", "a" }
}
test.it("commits a widened join, not a cut, when the round limit is forced", function()
	local query = require("lye-signature.query")
	local global = types.global
	query.setUnitRoundLimit(1)
	local ok, err = pcall(function()
		local answers
		for _, order in ipairs(ENTRY_ORDERS) do
			local ws, file, tableIndex = buildMutual()
			mutualAnswer(ws,  file,  tableIndex,  (order[1]) --[[@as string]] )
			local a = global:display(mutualAnswer(ws, file, tableIndex, "a"))
			local b = global:display(mutualAnswer(ws, file, tableIndex, "b"))
			local c = global:display(mutualAnswer(ws, file, tableIndex, "c"))
			test.truthy(a ~= "error" and b ~= "error" and c ~= "error", "no member commits a cut")
			if answers == nil then
				answers = { a = a, b = b, c = c }
			else
				test.equal(a, answers.a, (order[1]) --[[@as string]] .. "-first: a")
				test.equal(b, answers.b, (order[1]) --[[@as string]] .. "-first: b")
				test.equal(c, answers.c, (order[1]) --[[@as string]] .. "-first: c")
			end
		end
	end)
	query.setUnitRoundLimit(nil)
	assert(ok, err)
end)
