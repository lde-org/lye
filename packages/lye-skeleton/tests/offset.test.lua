require("lye-lexer.testing.setup")
local test = require("lde-test")
local parser = require("lye-parser")
local skeleton = require("lye-skeleton")
local offset = require("lye-skeleton.offset")
---@return lye.skeleton.Skeleton
local function emptySkeleton()
	local value = skeleton.build("")
	value.functions = {}
	value.tables = {}
	value.requires = {}
	value.globals = {}
	value.cdefs = {}
	value.aliases = {}
	value.captures = {}
	value.offsetLog = {}
	value.offsetCount = 0
	return value
end
local SOURCE = table.concat({
	"f(function()\n",
	"\tlocal s = g(function()\n",
	"\tend)\n",
	"\ts.w.c = function(_, h)\n",
	"\tend\n",
	"\tsend(s, 1)\n",
	"\tlocal s = g(function()\n",
	"\t\treturn h(function(a)\n",
	"\t\tend)\n",
	"\tend)\n",
	"end)\n"
}, "")
test.it("maps a position inside inserted text to the insertion point", function()
	local log = { offsetLog = {}, offsetCount = 0 } --[[@as lye.skeleton.Skeleton]]
	offset.add(log, 10, 5)
	test.equal(offset.toBase(log, 9), 9)
	test.equal(offset.toBase(log, 10), 10)
	test.equal(offset.toBase(log, 14), 10)
	test.equal(offset.toBase(log, 15), 10)
	test.equal(offset.toBase(log, 16), 11)
end)
---@param record table<string, integer?>
---@param key string
---@return integer?
local function recordValue(record, key)
	return record[key]
end
---@param value lye.skeleton.Skeleton
---@return string
local function positions(value)
	local parts = {}
	for index, record in ipairs(value.functions) do
		parts[#parts + 1] = string.format(
			"f%d:%d,%d,%d,%d",
			index,
			record.start,
			record.stop,
			record.bodyStart,
			record.bodyStop
		)
	end
	for index, record in ipairs(value.tables or {}) do
		parts[#parts + 1] = string.format("t%d:%d", index, recordValue(record, "start"))
	end
	for index, record in ipairs(value.requires or {}) do
		parts[#parts + 1] = string.format("r%d:%d", index, recordValue(record, "start"))
	end
	for index, record in ipairs(value.globals or {}) do
		parts[#parts + 1] = string.format("g%d:%d", index, recordValue(record, "start"))
	end
	for index, record in ipairs(value.cdefs or {}) do
		parts[#parts + 1] = string.format("c%d:%d,%d", index, recordValue(record, "start"), recordValue(record, "stop"))
	end
	for index, record in ipairs(value.aliases or {}) do
		parts[#parts + 1] = string.format("a%d:%d,%d", index, recordValue(record, "start"), recordValue(record, "stop"))
	end
	for index, record in ipairs(value.captures or {}) do
		parts[#parts + 1] = string.format("k%d:%d", index, recordValue(record, "declStart"))
	end
	return table.concat(parts, " ")
end
