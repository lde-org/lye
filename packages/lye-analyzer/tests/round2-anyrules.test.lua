--[[
	`any` and `unknown` where a promise is written.

	TypeScript's rule: `any` is assignable to every type, and indexing, calling or operating on it
	is allowed with an `any` result. What is left to report is the use itself: `unsafe-any`, a
	code that is off unless a workspace names its severity in `lye.json`. `unknown` stays strict —
	nothing is known about it, so it cannot meet a promise or be used until a type test narrows it.

	The global `arg` is read from the definitions the checker really ships, so the last test is
	about the declaration in `lye-defs` rather than a copy of it.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local directives = require("lye-analyzer.directives")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local BASIC_DEFS = PACKAGE_DIR .. "/../lye-defs/src/meta/basic.d.lua"

---@param path string
local function readFile(path)
	local handle = assert(io.open(path, "rb"))
	local text = handle:read("*a")
	handle:close()
	return text
end

local PRELUDE = lye.prelude({
	basic = readFile(BASIC_DEFS),
	defs = table.concat({
		"---@param name string",
		"---@return any",
		"function require(name: string) end",
		"---@param path string",
		"---@return string",
		"function readFile(path: string) end",
	}, "\n"),
})

local URI = "file:///tmp/round2-anyrules.lua"

--- The policy a project writes to turn the rule on: `"diagnostics": { "severity": { … } }`.
local UNSAFE_ON = { ["unsafe-any"] = "error" }

--- Analyze a document under a workspace severity block, or under none. Findings the tests here
--- do not exercise are filtered out, the way every other analyzer test filters the hints it is
--- not asking about.
---@param source string
---@param severity table<string, string>? a `lye.json` `diagnostics.severity` block
local function analyzeUnder(source, severity)
	local result = lye.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local policy = severity and directives.policy({ severity = severity }) or nil
	local entries = directives.apply(result.diagnostics, source, result.doc, policy)
	local kept = {}
	for _, entry in ipairs(entries) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global")
			-- `any` and a bare `table` are written here to test how the solver treats them; the rule
			-- against writing them is tested in loose-types.test.lua.
			and entry.code ~= "no-any" and entry.code ~= "plain-table" then
			kept[#kept + 1] = entry
		end
	end
	result.diagnostics = kept
	return result
end

---@param source string
local function analyze(source)
	return analyzeUnder(source, nil)
end

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

test.it("lets an any into a parameter, a local, a field and a return, reporting each use when asked", function()
	local source = [[
---@param s string
local function takesString(s) end
---@return any
local function givesAny() return 1 end

local value = givesAny()
takesString(value)
---@type string
local stored = value
---@type string
local returned = givesAny()
---@type { name: string }
local shape
shape.name = value
]]
	-- The type rules allow every one of these: `any` is assignable everywhere.
	local off = analyze(source)
	test.equal(#off.diagnostics, 0, messages(off))

	-- The optional rule reports the uses. Each one is the same promise: the destination named a
	-- type and the value says nothing.
	local on = analyzeUnder(source, UNSAFE_ON)
	local text = messages(on)
	test.equal(#on.diagnostics, 4, text)
	for _, entry in ipairs(on.diagnostics) do
		test.equal(entry.code, "unsafe-any", text)
	end

	-- The `pcall(require, …)` shape: a module that cannot be found gives `unknown`, not `any`.
	-- The failure is caught, so the import is not a fault, but what it would have been is not
	-- known either, and an unchecked success value does not slip into a parameter that named a
	-- type. The unsafe-any rule says nothing about it: this is not an `any`.
	local recovered = analyze([[
---@param path string
local function readFile(path) end
local ok, value = pcall(require, "x")
if ok then readFile(value) end
]])
	test.equal(#recovered.diagnostics, 1, messages(recovered))
	test.equal(recovered.diagnostics[1] and recovered.diagnostics[1].code, "type")
	local recoveredOn = analyzeUnder([[
---@param path string
local function readFile(path) end
local ok, value = pcall(require, "x")
if ok then readFile(value) end
]], UNSAFE_ON)
	test.equal(#recoveredOn.diagnostics, 1, messages(recoveredOn))
	test.equal(recoveredOn.diagnostics[1] and recoveredOn.diagnostics[1].code, "type")
end)

test.it("keeps an unknown out of an annotated place until a type test narrows it", function()
	local result = analyze([[
---@param s string
local function takesString(s) end
---@return unknown
local function givesUnknown() return 1 end

local value = givesUnknown()
takesString(value)
---@type string
local stored = value
---@type string
local returned = givesUnknown()
if type(value) == "string" then
	takesString(value)
	---@type string
	local narrowed = value
end
]])
	local text = messages(result)
	test.truthy(text:match("takesString expects string, got unknown"), text)
	test.truthy(text:match("stored is declared as string but is assigned unknown"), text)
	test.truthy(text:match("returned is declared as string but is assigned unknown"), text)
	test.falsy(text:match("narrowed"), text)
	test.equal(#result.diagnostics, 3, text)
end)

test.it("reports each use of an any instead of an unknown error when the rule is on", function()
	local source = [[
---@return any
local function givesAny() return 1 end
local value = givesAny()
local field = value.name
local called = value()
local sum = value + 1
local joined = value .. "s"
]]
	-- Off by default: `any` names every operation, so the type rules allow all of these.
	local off = analyze(source)
	test.equal(#off.diagnostics, 0, messages(off))

	local on = analyzeUnder(source, UNSAFE_ON)
	local text = messages(on)
	for _, entry in ipairs(on.diagnostics) do
		test.equal(entry.code, "unsafe-any", text)
	end
	test.equal(#on.diagnostics, 4, text)
	test.falsy(text:match("cannot index a value of unknown type"), text)
	test.falsy(text:match("cannot call a value of unknown type"), text)
	test.falsy(text:match("cannot use an unknown value with"), text)
end)

test.it("stays quiet when a project names another code and not this one", function()
	local result = analyzeUnder([[
---@return any
local function givesAny() return 1 end
local value = givesAny()
local field = value.name
]], { ["unused-local"] = "warning" })
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads the global arg as a list of strings", function()
	local result = analyze([[
---@param s string
local function takesString(s) end
for _, argument in ipairs(arg) do takesString(argument) end

local files = {}
for _, argument in ipairs(arg) do files[#files + 1] = argument end
takesString(files[1])
]])
	test.equal(#result.diagnostics, 0, messages(result))

	-- The element is a string, not a value nothing is known about: a number local it is assigned
	-- to is a mismatch rather than silence.
	local wrong = analyze([[
---@type number
local direct = arg[1]
---@type number
local looped
for _, argument in ipairs(arg) do looped = argument end
]])
	local text = messages(wrong)
	test.truthy(text:match("direct is declared as number but is assigned string"), text)
	test.truthy(text:match("looped is declared as number but is assigned string"), text)
end)

--- The type the analysis settled for the first variable spelled `name`.
---@param result lye.analyzer.Result
---@param name string
local function declaredOf(result, name)
	for _, variable in ipairs(result.variables) do
		if variable.name == name then
			return variable.declared and require("lye-doc.type").display(variable.declared) or "nil"
		end
	end
	return "missing"
end

test.it("reads an unannotated parameter from the body when the function documents only its result", function()
	-- beat's `Queue:upcoming(limit)` writes `---@return` and no `---@param limit`; the comparison
	-- says what `limit` is exactly as it does for the same function written without the line.
	local plain = [[
local function upcoming(limit)
	if limit ~= nil and 1 >= limit then return 1 end
	return 0
end
print(upcoming)
]]
	local documented = "---@return number\n" .. plain
	local method = [[
local Queue = {}
---@return number
function Queue:upcoming(limit)
	if limit ~= nil and 1 >= limit then return 1 end
	return 0
end
return Queue
]]
	for _, source in ipairs({ plain, documented, method }) do
		local result = analyzeUnder(source, UNSAFE_ON)
		test.equal(#result.diagnostics, 0, messages(result))
		test.equal(declaredOf(result, "limit"), "number|string", source)
	end

	-- A type written over the function is a signature it is given: its `any` is the writer's word,
	-- not a placeholder, so the body does not replace it and the strict rule reports the use.
	local typed = analyzeUnder([[
---@type fun(limit: any): number
local upcoming = function(limit)
	if limit ~= nil and 1 >= limit then return 1 end
	return 0
end
print(upcoming)
]], UNSAFE_ON)
	test.equal(declaredOf(typed, "limit"), "any", messages(typed))
	test.truthy(messages(typed):match("uses a value of type `any`"), messages(typed))
end)
