--[[
	Regressions for the false positives the sturdier checks found in the solver itself.

	Each test is a program that is correct where it runs: the assertion is that no error is
	reported, and, where the shape is about an inferred type, that the type is the one a reader
	would see.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/fpflow.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class stringlib\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
		"function tostring(v: any): string end\n",
	}, ""),
})

---@param source string
local function analyze(source)
	local result = lye.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global") then
			kept[#kept + 1] = entry
		end
	end
	result.diagnostics = kept
	return result
end

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

---@param result lye.analyzer.Result
---@param name string
---@param offset integer
---@return string? type
local function typeAt(result, name, offset)
	---@type lye.analyzer.Variable?
	local found
	for _, variable in ipairs(result.variables) do
		if variable.name == name then found = variable end
	end
	return found and types.display(lye.typeAt(result, found, offset))
end

test.it("types an element of a name whose own type settled after the read", function()
	-- `declared[index]` is inferred while `declared`'s first write is still a placeholder. The
	-- answer cached then was a string (the last member an unknown is asked about), and the
	-- refinement after the write settles never revisited it. The element is read again.
	local source = table.concat({
		"---@class V\n---@field start integer\n",
		"---@class S\n---@field parent S?\n---@field variables table<string, V[]>\n",
		"---@param scope S\n---@param name string\n",
		"local function lookup(scope, name)\n",
		"\t---@type V[]|false\n",
		"\tlocal declared\n",
		"\t---@type S?\n",
		"\tlocal owner\n",
		"\tdeclared = scope.variables[name]\n",
		"\twhile owner do\n",
		"\t\tif declared then\n",
		"\t\t\tfor index = #declared, 1, -1 do\n",
		"\t\t\t\tlocal candidate = declared[index]\n",
		"\t\t\t\tif candidate.start > 1 then return candidate end\n",
		"\t\t\tend\n",
		"\t\tend\n",
		"\t\towner = owner.parent\n",
		"\t\tdeclared = owner and owner.variables[name] or false\n",
		"\tend\n",
		"\treturn nil\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	local candidateAt = assert(source:find("candidate.start"))
	test.equal(typeAt(result, "candidate", candidateAt), "V")
end)

test.it("lets a terminating nil check end the flow", function()
	-- `if not write then ... os.exit(1) end` leaves `write` non-nil after the branch. `os.exit`
	-- cannot come back, which is what the definitions now say, so the guard is a promise.
	local source = table.concat({
		"local write = io.open(\"x\", \"wb\")\n",
		"if not write then\n",
		"\tio.stderr:write(\"no file\\n\")\n",
		"\tos.exit(1)\n",
		"end\n",
		"write:write(\"x\")\n",
		"write:close()\n",
	}, "")
	local result = analyze(source)
	for _, entry in ipairs(result.diagnostics) do
		test.truthy(not entry.message:match("may be nil"), entry.message)
	end
end)

test.it("does not report an optional class field read through self or a parameter", function()
	-- A class field's `?` describes what an instance holds at some time. An object handed to the
	-- function is the caller's, whose lifecycle is not in this document: the writer's invariant
	-- that the fields are written together is not a nil the read forgot.
	local source = table.concat({
		"---@class Cache\n",
		"---@field line integer?\n",
		"---@field startAt integer?\n",
		"---@field stopAt integer?\n",
		"local Cache = {}\n",
		"---@param offset integer\n",
		"---@return integer?\n",
		"function Cache:lineOf(offset)\n",
		"\tlocal cached = self.line\n",
		"\tif cached and self.startAt and self.stopAt\n",
		"\t\tand offset >= self.startAt and offset <= self.stopAt then\n",
		"\t\treturn cached\n",
		"\tend\n",
		"\treturn nil\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows through a name holding a condition", function()
	-- `local take = bestAt == nil or ...` makes `if not take` say `bestAt ~= nil`: the condition
	-- is read again with the branch's truth rather than flattened into a boolean.
	local source = table.concat({
		"---@param bestAt number?\n",
		"---@param at integer\n",
		"local function pick(bestAt, at)\n",
		"\tlocal take = bestAt == nil\n",
		"\tif not take then\n",
		"\t\tif at < bestAt then return bestAt end\n",
		"\tend\n",
		"\treturn nil\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not learn a nil key from an indexed write", function()
	-- `members[index]` with `index` still unsettled used to make the table a `table<nil, V>`,
	-- which no annotation can accept; the write says nothing until the key has a type.
	local source = table.concat({
		"---@param held integer[]\n",
		"---@return integer[]\n",
		"local function copy(held)\n",
		"\tlocal members = {}\n",
		"\tfor index = 1, #held do\n",
		"\t\tmembers[index] = held[index] + 1\n",
		"\tend\n",
		"\treturn members\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
end)
