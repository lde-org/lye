--[[
	`any` and a bare `table` written in a type are what `no-any` and `plain-table` report, under
	`strict`. The tests pin which written types count, where the report lands, the exemption a
	definition file has, and what a bare `table` holds when a project writes one.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local URI = "file:///tmp/loose.lua"

---@param source string
---@param isDefinition boolean?
---@return { code: string, line: integer }[]
local function loose(source, isDefinition)
	local result = lye.analyze(source, nil, nil, nil, nil, nil, nil, isDefinition, nil, nil, { uri = URI })
	local found = {}
	for _, entry in ipairs(result.diagnostics) do
		local code = entry.code
		if code == "no-any" or code == "plain-table" then
			assert(code, "a loose-type diagnostic names its code")
			local _, newlines = source:sub(1, entry.start):gsub("\n", "")
			found[#found + 1] = { code = code, line = newlines + 1 }
		end
	end
	table.sort(found, function(a, b) return a.line < b.line end)
	return found
end

---@param found { code: string, line: integer }[]
local function describe(found)
	local parts = {}
	for _, entry in ipairs(found) do parts[#parts + 1] = entry.line .. ":" .. entry.code end
	return table.concat(parts, " ")
end

test.it("reports `any` and a bare `table` wherever a type is written", function()
	local found = loose(table.concat({
		"---@param a any\n",
		"---@param b table\n",
		"---@param c { [string]: any }\n",
		"---@param d table|nil\n",
		"---@return any[]\n",
		"local function f(a, b, c, d) return { a, b, c, d } end\n",
		"local x = f --[[@as any]]\n",
		"return x\n",
	}, ""))
	test.equal(describe(found), "1:no-any 2:plain-table 3:no-any 4:plain-table 5:no-any 7:no-any")
end)

test.it("accepts a table that says what it holds, and names that only spell the words", function()
	local found = loose(table.concat({
		"---@param a table<string, number>\n",
		"---@param b { any: number, table: string }\n",
		"---@param c fun(table: string): number\n",
		"---@param d unknown\n",
		"---@param e number[]\n",
		"local function f(a, b, c, d, e) return a, b, c, d, e end\n",
		"return f\n",
	}, ""))
	test.equal(describe(found), "")
end)

test.it("reports an alias where it is written, not at each use of its name", function()
	local found = loose(table.concat({
		"---@alias Loose any\n",
		"---@param a Loose\n",
		"local function f(a) return a end\n",
		"return f\n",
	}, ""))
	test.equal(describe(found), "1:no-any")
end)

test.it("accepts `table` and `any` as the constraint of a generic", function()
	-- A constraint bounds what a type variable may be bound to; the variable itself carries the
	-- precise type at each use, so a wide bound loses nothing.
	local found = loose(table.concat({
		"---@generic T: table\n",
		"---@param t T\n",
		"---@return T\n",
		"local function a(t) return t end\n",
		"---@generic K: any\n",
		"---@param k K\n",
		"local function b(k) return k end\n",
		"---@type fun<T: table>(t: T): T\n",
		"local c = function(t) return t end\n",
		"return a, b, c\n",
	}, ""))
	test.equal(describe(found), "")
end)

test.it("leaves a definition file alone", function()
	local found = loose(table.concat({
		"---@meta\n",
		"---@param f function\n",
		"---@param ... any\n",
		"---@return boolean, any\n",
		"function protect(f, ...) end\n",
	}, ""), true)
	test.equal(describe(found), "")
end)

test.it("reads a bare `table` as holding anything, and passes it wherever a table goes", function()
	-- A bare `table` is `table<any, any>`: reading it needs no guard, and it fits a class, a shape
	-- or a list a parameter names. It is still a table, so a number parameter refuses it.
	local source = table.concat({
		"---@class Cfg\n",
		"---@field name string\n",
		"---@param c Cfg\n",
		"local function use(c) return c.name end\n",
		"---@param n number\n",
		"local function num(n) return n end\n",
		"---@param data table\n",
		"local function render(data)\n",
		"\tlocal late = data.units[1].duration > 1\n",
		"\tuse(data)\n",
		"\t---@type string[]\n",
		"\tlocal names = data\n",
		"\tnum(data)\n",
		"\treturn names, late\n",
		"end\n",
		"return render\n",
	}, "")
	local result = lye.analyze(source, nil, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local codes = {}
	for _, entry in ipairs(result.diagnostics) do
		if entry.code ~= "plain-table" and entry.code ~= "unsafe-any" then
			local _, newlines = source:sub(1, entry.start):gsub("\n", "")
			codes[#codes + 1] = (newlines + 1) .. ":" .. tostring(entry.code)
		end
	end
	test.equal(table.concat(codes, " "), "13:type")
end)
