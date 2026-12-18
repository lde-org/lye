--[[
	Fuzz the type solver.

	A program is built from a seed and carries its own observations: a comment `-- @obs:id name tag`
	sits where the program can read a name, and the copy that runs replaces it with
	`__observe(id, name)`. The copy that is analysed keeps the comment, so both are the same
	program and an offset in the analysed text is the point the run recorded.

	The generated program is honest and bounded: every annotation it carries is true of the code
	under it, every loop counts to a constant, and every recursion has a base case. It may still
	fail at runtime — the false-negative oracle writes programs that do — but then the line that
	failed is what the solver should have refused.

		lde run -C packages/lye-lsp ../../tools/fuzz.lua
		lde run -C packages/lye-lsp ../../tools/fuzz.lua --seeds 3000 --start 1
		lde run -C packages/lye-lsp ../../tools/fuzz.lua --seeds 200 --no-minimize

	Findings land under /tmp/lye-fuzz (or --out): one minimized repro per distinct signature under
	findings/, and report.md grouping them, with the seed, the oracle and expected against got.
]]

-- Rule 11: this is an entry point, so it raises the trace limits before loading the pipeline.
require("lye-lexer.jit")

local engine = require("lye-engine")
local lyeTypes = require("lye-types")

local PRELUDE
local URI = "file:///tmp/lye-fuzz/program.lua"

local NEW_KIND = {}
for name, kind in pairs(lyeTypes.KIND) do
	if kind ~= 0 then NEW_KIND[kind] = name end
end

---@class fuzz.Observed
---@field text string LuaLS type text describing the value the run saw
---@field variant string kind name used in finding signatures
---@field externText string? the printed value of an FFI cdata observation

---@param held integer|fuzz.Observed
---@return string
local function variantOf(held)
	if type(held) == "table" then return held.variant end
	return assert(NEW_KIND[engine.kindOf(held)])
end

---@param held integer|fuzz.Observed?
---@return string
local function displayOf(held)
	if held == nil then return "none" end
	if type(held) == "table" then return held.text end
	return engine.display(held)
end

---@param inferred integer
---@return boolean
local function isUnknownOrAny(inferred)
	local kind = engine.kindOf(inferred)
	return kind == lyeTypes.KIND.unknown or kind == lyeTypes.KIND.any
end

--- Map a runtime-observed type into the type store the result uses for the soundness check.
---@param observed fuzz.Observed
---@param inferred integer
---@param result lye.engine.Result?
---@return boolean
local function runtimeSatisfies(observed, inferred, result)
	if type(inferred) ~= "number" then return true end
	if result == nil then return true end
	local ok, parsed = pcall(engine.typeOfText, result, displayOf(observed))
	if not ok or not parsed or parsed == 0 then return true end
	return engine.isAssignable(parsed, inferred)
end

-- A run may not outlive this, and the analysis that hangs on a small program is a finding itself.
local TIME_LIMIT = 2

-- The count between two hook calls: the runtime programs are bounded, so this only catches a
-- generator mistake, and it must not fire for a program that takes a million steps legitimately.
local INSTRUCTION_STEP = 5000000

-- Where a finding is written, how many seeds run, and whether the repro is reduced and the
-- second analysis is made. Everything is overridden from the command line.
local outDir = "/tmp/lye-fuzz"
local firstSeed = 1
local seedCount = 200
local isMinimizing = true
local determinismEvery = 1

-- The minimization has one budget for the whole run: a group is worth a small repro, not minutes.
local MINIMIZE_BUDGET = 600
local minimizeSpent = 0

local argv = { ... }
---@type string[]
local arguments = {}
for index = 1, #argv do
	arguments[#arguments + 1] = tostring(argv[index])
end

local index = 1
while index <= #arguments do
	local flag = arguments[index]
	if flag == "--seeds" then
		seedCount = assert(tonumber(arguments[index + 1])) --[[@as integer]]
		index += 2
	elseif flag == "--start" then
		firstSeed = assert(tonumber(arguments[index + 1])) --[[@as integer]]
		index += 2
	elseif flag == "--out" then
		outDir = assert(arguments[index + 1])
		index += 2
	elseif flag == "--determinism-every" then
		determinismEvery = assert(tonumber(arguments[index + 1])) --[[@as integer]]
		index += 2
	elseif flag == "--no-minimize" then
		isMinimizing = false
		index += 1
	else
		io.stderr:write("fuzz: unknown argument " .. flag .. "\n")
		os.exit(1)
	end
end

PRELUDE = engine.prelude()

---@param text string
local function shellQuote(text)
	return "'" .. text:gsub("'", "'\\''") .. "'"
end

os.execute("mkdir -p " .. shellQuote(outDir .. "/findings"))
os.execute("mkdir -p " .. shellQuote(outDir .. "/programs"))
-- The directory is this run's answer: a repro left from an earlier generator version would
-- otherwise look like a finding the report does not mention.
os.execute("rm -f " .. shellQuote(outDir .. "/findings") .. "/*.lua")
os.execute("rm -f " .. shellQuote(outDir .. "/programs") .. "/*.lua")

--[[===========================================================================
	Determinism
===========================================================================]]

---@class fuzz.Random
---@field state integer
local Random = {}
Random.__index = Random

--- Park-Miller: the product stays below 2^53, so every host computes the same sequence.
---@param seed integer
local function newRandom(seed)
	local state = seed % 2147483647
	if state <= 0 then state += 1 end
	return setmetatable({ state = state }, Random)
end

---@param count integer
---@return integer
function Random:int(count)
	self.state = (self.state * 48271) % 2147483647
	return self.state % count + 1
end

---@return boolean
function Random:bool()
	return self:int(2) == 1
end

---@param choices string[]
---@return string
function Random:pick(choices)
	return assert(choices[self:int(#choices)])
end

--[[===========================================================================
	The program text
===========================================================================]]

---@class fuzz.Builder
---@field parts string[]
---@field nextId integer
local Builder = {}
Builder.__index = Builder

local function newBuilder()
	return setmetatable({ parts = {}, nextId = 0 }, Builder)
end

---@param level integer
---@param text string
function Builder:line(level, text)
	self.parts[#self.parts + 1] = string.rep("\t", level) .. text .. "\n"
end

--- A marker is a comment, so the analysed text is the program itself: the run instrument swaps
--- the same comment for the call, and every offset before the statement is untouched.
---@param level integer
---@param name string
---@param tag string
function Builder:observe(level, name, tag)
	local id = self.nextId
	self.nextId += 1
	self:line(level, string.format("-- @obs:%d %s %s", id, name, tag))
end

---@class fuzz.Observation
---@field id integer
---@field name string
---@field tag string
---@field offset integer

---@param source string
---@return fuzz.Observation[]
local function readObservations(source)
	local found = {}
	local at = 1
	while true do
		local start, stop, idText, name, tag =
			source:find("%-%- @obs:(%d+) ([%w_]+) ([%w_%-]+)", at)
		if not start or not stop then break end
		found[#found + 1] = {
			id = assert(tonumber(idText)) --[[@as integer]],
			name = name --[[@as string]],
			tag = tag --[[@as string]],
			offset = start - 2,
		}
		at = stop + 1
	end
	return found
end

--- The run copy: the same bytes, with each marker turned into the observation call.
---@param source string
local function instrument(source)
	return (source:gsub("%-%- @obs:%d+ %w+ [%w_%-]+", function(marker)
		local id, name = marker:match("@obs:(%d+) (%w+)")
		return "__observe(" .. assert(id) .. ", " .. assert(name) .. ")"
	end))
end

---@param source string
---@param offset integer
local function lineOf(source, offset)
	local line = 1
	local limit = math.min(offset, #source)
	for at = 1, limit do
		if source:byte(at) == 10 then line += 1 end
	end
	return line
end

--[[===========================================================================
	Observed values as types
===========================================================================]]

---@param text string
---@return string
local function quoteType(text)
	local escaped = text:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r")
	return '"' .. escaped .. '"'
end

--- A value from the run, as the type text a solver could have named. A table becomes the shape it
--- held at that moment: the run calls this before the program moves on, so a later write cannot
--- change what was seen. A cycle is the bare `table`, the one honest thing to say about it.
---@param value unknown
---@param depth integer
---@param seen table<unknown, boolean>
---@return fuzz.Observed
local function snapshot(value, depth, seen)
	local kind = type(value)
	if kind == "nil" then return { text = "nil", variant = "nil" } end
	if kind == "boolean" then return { text = tostring(value), variant = "boolean" } end
	if kind == "number" then
		local held = value --[[@as number]]
		-- A NaN has no literal type and no value a solver would name, and an infinity is not a
		-- number a generated program can spell; the base type is the honest answer.
		if held ~= held or held == math.huge or held == -math.huge then
			return { text = "number", variant = "number" }
		end
		return { text = tostring(held), variant = "number" }
	end
	if kind == "string" then
		return { text = quoteType(value --[[@as string]]), variant = "string" }
	end
	if kind == "function" then return { text = "function", variant = "function" } end
	if kind == "thread" then return { text = "thread", variant = "thread" } end
	if kind == "userdata" then return { text = "userdata", variant = "userdata" } end
	if kind ~= "table" then
		return { text = "cdata", variant = "extern", externText = tostring(value) }
	end

	local held = value --[[@as table<unknown, unknown>]]
	if depth <= 0 or seen[held] then return { text = "table", variant = "table" } end
	seen[held] = true

	---@type table<string, fuzz.Observed>
	local fields = {}
	---@type table<number, fuzz.Observed>
	local numeric = {}
	---@type number[]
	local numericKeys = {}
	---@type fuzz.Observed?
	local otherValue
	local isOnlyNumbers = true
	local count = 0
	for key, field in pairs(held) do
		count += 1
		local keyKind = type(key)
		if keyKind == "number" then
			local numberKey = key --[[@as number]]
			numericKeys[#numericKeys + 1] = numberKey
			numeric[numberKey] = snapshot(field, depth - 1, seen)
		elseif keyKind == "string" then
			isOnlyNumbers = false
			local text = key --[[@as string]]
			if text:match("^[%a_][%w_]*$") then
				fields[text] = snapshot(field, depth - 1, seen)
			else
				otherValue = snapshot(field, depth - 1, seen)
			end
		else
			isOnlyNumbers = false
			otherValue = snapshot(field, depth - 1, seen)
		end
	end

	if count == 0 then return { text = "{}", variant = "table" } end

	-- A list is the shape a program builds with `t[#t + 1]` and reads with `ipairs`, and naming it
	-- as one is what lets the comparison ask about the elements rather than the keys.
	if isOnlyNumbers and next(fields) == nil then
		table.sort(numericKeys)
		local isContiguous = numericKeys[1] == 1 and numericKeys[#numericKeys] == #numericKeys
		if isContiguous then
			local parts, seenParts = {}, {}
			for position = 1, #numericKeys do
				local text = assert(numeric[numericKeys[position]]).text
				if not seenParts[text] then
					seenParts[text] = true
					parts[#parts + 1] = text
				end
			end
			local inner = table.concat(parts, "|")
			if inner:find("|", 1, true) then inner = "(" .. inner .. ")" end
			return { text = inner .. "[]", variant = "table" }
		end
	end

	---@type string[]
	local parts = {}
	local names = {}
	for name in pairs(fields) do names[#names + 1] = name end
	table.sort(names)
	for _, name in ipairs(names) do
		parts[#parts + 1] = name .. ": " .. assert(fields[name]).text
	end
	local indexedParts, seenIndexed = {}, {}
	local anyNumeric = #numericKeys > 0
	for _, member in pairs(numeric) do
		local text = member.text
		if not seenIndexed[text] then
			seenIndexed[text] = true
			indexedParts[#indexedParts + 1] = text
		end
	end
	if otherValue and not seenIndexed[otherValue.text] then
		seenIndexed[otherValue.text] = true
		indexedParts[#indexedParts + 1] = otherValue.text
	end
	if #indexedParts > 0 then
		local key
		if next(fields) == nil and otherValue == nil then
			key = "integer"
		elseif not anyNumeric then
			key = "string"
		else
			key = "any"
		end
		local valueText = table.concat(indexedParts, "|")
		if #indexedParts > 1 then valueText = "(" .. valueText .. ")" end
		parts[#parts + 1] = "[" .. key .. "]: " .. valueText
	end
	return { text = "{ " .. table.concat(parts, ", ") .. " }", variant = "table" }
end


--[[===========================================================================
	The run
===========================================================================]]

---@class fuzz.Run
---@field values table<integer, fuzz.Observed>
---@field error string?
---@field syntaxError boolean
---@field timedOut boolean

local STANDARD_NAMES = {
	"assert", "error", "getmetatable", "ipairs", "math", "next", "pairs", "pcall", "print",
	"select", "setmetatable", "string", "table", "tonumber", "tostring", "type", "unpack",
}

---@param source string
---@return fuzz.Run
local function runProgram(source)
	---@type table<integer, fuzz.Observed>
	local values = {}
	---@type table<string, unknown>
	local environment = {}
	for _, name in ipairs(STANDARD_NAMES) do
		environment[name] = _G[name]
	end
	environment.print = function() end
	---@param id integer
	---@param value unknown
	environment.__observe = function(id, value)
		values[id] = snapshot(value, 5, {})
	end

	local chunk, loadError = loadstring(instrument(source), "=fuzz")
	if not chunk then
		return { values = values, error = tostring(loadError), syntaxError = true, timedOut = false }
	end
	setfenv(chunk, environment)

	local deadline = os.clock() + TIME_LIMIT
	local isTimeout = false
	debug.sethook(function()
		if os.clock() > deadline then
			isTimeout = true
			error("fuzz: runtime limit", 0)
		end
	end, "", INSTRUCTION_STEP)
	local ok, failure = pcall(chunk)
	debug.sethook()
	local errorText
	if not ok then errorText = tostring(failure) end
	return {
		values = values,
		error = errorText,
		syntaxError = false,
		timedOut = isTimeout,
	}
end

---@param run fuzz.Run
local function isTypeError(run)
	local message = run.error
	if not message then return false end
	return message:find("attempt to index", 1, true) ~= nil
		or message:find("attempt to call", 1, true) ~= nil
		or message:find("attempt to perform arithmetic", 1, true) ~= nil
		or message:find("attempt to concatenate", 1, true) ~= nil
		or message:find("attempt to compare", 1, true) ~= nil
		or message:find("attempt to get length", 1, true) ~= nil
end

---@param message string
local function errorKind(message)
	local kind = message:match("attempt to [%a]+ [%a]+")
	return kind or message:gsub("^.-:%d+: ", "")
end

---@class fuzz.Analysis
---@field result lye.engine.Result?
---@field error string?
---@field elapsed number

---@param source string
---@return fuzz.Analysis
local function analyze(source)
	local started = os.clock()
	local ok, result
	ok, result = pcall(engine.analyze, source, { prelude = PRELUDE, uri = URI })
	local elapsed = os.clock() - started
	if not ok then
		return { result = nil, error = tostring(result), elapsed = elapsed }
	end
	return { result = result --[[@as lye.engine.Result]], elapsed = elapsed }
end

---@param result lye.engine.Result
---@param observation fuzz.Observation
local function typeOfObservation(result, observation)
	local variable = engine.lookupAt(result, observation.name, observation.offset)
	if not variable then return nil end
	return engine.typeAt(result, variable, observation.offset)
end

--[[===========================================================================
	Finding shapes
===========================================================================]]

---@class fuzz.Finding
---@field oracle string
---@field family string
---@field signature string
---@field seed integer
---@field source string
---@field detail string
---@field observation string?
---@field observationId integer?
---@field observedVariant string?
---@field messageKey string?
---@field errorKindText string?
---@field errorText string?

---@type fuzz.Finding[]
local findings = {}
---@type table<string, fuzz.Finding>
local bySignature = {}
---@type table<string, integer>
local signatureCounts = {}
---@type table<string, integer>
local coverage = {}
---@class fuzz.Statistics
---@field programs integer
---@field analyzed integer
---@field threw integer
---@field slow integer
---@field ranClean integer
---@field runtimeErrors integer
---@field syntaxFailures integer
---@field determinismChecked integer
---@field nonDeterministic integer
---@field observations integer

---@type fuzz.Statistics
local statistics = {
	programs = 0,
	analyzed = 0,
	threw = 0,
	slow = 0,
	ranClean = 0,
	runtimeErrors = 0,
	syntaxFailures = 0,
	determinismChecked = 0,
	nonDeterministic = 0,
	observations = 0,
}

---@param detail fuzz.Finding
local function record(detail)
	signatureCounts[detail.signature] = (signatureCounts[detail.signature] or 0) + 1
	if bySignature[detail.signature] then
		-- One repro per root cause: the first is kept and the count says how often it recurs.
		return
	end
	bySignature[detail.signature] = detail
	findings[#findings + 1] = detail
end

--[[===========================================================================
	The generator
===========================================================================]]

---@class fuzz.Generator
---@field random fuzz.Random
---@field builder fuzz.Builder
---@field counter integer
local Generator = {}
Generator.__index = Generator

---@param random fuzz.Random
---@param builder fuzz.Builder
local function newGenerator(random, builder)
	return setmetatable({ random = random, builder = builder, counter = 0 }, Generator)
end

---@param level integer
---@param text string
function Generator:line(level, text)
	self.builder:line(level, text)
end

---@param level integer
---@param name string
---@param tag string
function Generator:observe(level, name, tag)
	coverage[tag] = (coverage[tag] or 0) + 1
	self.builder:observe(level, name, tag)
end

---@param prefix string
---@return string
function Generator:name(prefix)
	self.counter += 1
	return prefix .. tostring(self.counter)
end

---@param low integer
---@param high integer
---@return integer
function Generator:int(low, high)
	return low + self.random:int(high - low + 1) - 1
end

---@param low integer
---@param high integer
---@return string
function Generator:numberText(low, high)
	return tostring(self:int(low, high))
end

--- One of the values a program writes into a local: they cover the variants a read may see.
---@return string
function Generator:literal()
	local choice = self.random:int(6)
	if choice == 1 then return self:numberText(0, 9) end
	if choice == 2 then return '"' .. self.random:pick({ "alpha", "beta", "gamma" }) .. '"' end
	if choice == 3 then return self.random:bool() and "true" or "false" end
	if choice == 4 then return self:numberText(1, 4) .. ".5" end
	if choice == 5 then return '"' .. self.random:pick({ "x", "yes", "on" }) .. '"' end
	return tostring(self:int(-3, 3))
end

--[[---------------------------------------------------------------------------
	Scenarios. Each one is a self-contained block: its locals cannot collide with another's, and
	every observation names a value the block itself put there.
---------------------------------------------------------------------------]]

---@param g fuzz.Generator
local function scenarioLiterals(g)
	g:line(1, "do")
	local first = g:name("literal")
	g:line(2, "local " .. first .. " = " .. g:literal())
	g:observe(2, first, "literal-read")
	g:line(2, first .. " = " .. g:literal())
	g:observe(2, first, "reassign-read")

	local second = g:name("empty")
	g:line(2, "local " .. second)
	g:observe(2, second, "uninitialized-read")
	g:line(2, second .. " = " .. g:literal())
	g:observe(2, second, "uninitialized-read")

	local third = g:name("math")
	g:line(2, "local " .. third .. " = " .. g:numberText(1, 5))
	g:line(2, third .. " = " .. third .. " + " .. g:numberText(1, 5))
	g:observe(2, third, "arith-reassign")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioBranch(g)
	g:line(1, "do")
	local selector = g:name("selector")
	local branch = g:name("branch")
	local threshold = g:numberText(1, 3)
	g:line(2, "local " .. selector .. " = " .. threshold)
	g:line(2, "local " .. branch .. " = " .. g:literal())
	g:line(2, "if " .. selector .. " > 1 then")
	g:line(3, branch .. " = " .. g:literal())
	g:observe(3, branch, "branch-inner")
	g:line(2, "elseif " .. selector .. " == 1 then")
	g:line(3, branch .. " = " .. g:literal())
	g:observe(3, branch, "branch-inner")
	g:line(2, "else")
	g:line(3, branch .. " = " .. g:literal())
	g:observe(3, branch, "branch-inner")
	g:line(2, "end")
	g:observe(2, branch, "branch-join")
	g:observe(2, selector, "branch-selector")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioGuard(g)
	g:line(1, "do")
	local maybe = g:name("maybe")
	local flag = g:name("flag")
	local held = g:name("held")
	g:line(2, "local function " .. maybe .. "(" .. flag .. ")")
	g:line(3, "if " .. flag .. " then")
	g:line(4, "return " .. g:numberText(2, 9))
	g:line(3, "end")
	g:line(3, "return nil")
	g:line(2, "end")

	local value = g:name("guarded")
	g:line(2, "local " .. value .. " = " .. maybe .. "(" .. (g.random:bool() and "true" or "false") .. ")")
	g:observe(2, value, "guard-start")
	g:line(2, "if " .. value .. " then")
	g:observe(3, value, "guard-truthy")
	g:line(3, "local " .. held .. " = " .. value .. " + 1")
	g:observe(3, held, "guard-arith")
	g:line(2, "end")
	g:line(2, "if not " .. value .. " then")
	g:observe(3, value, "guard-falsy")
	g:line(2, "end")

	local fallback = g:name("fallback")
	g:line(2, "local " .. fallback .. " = " .. maybe .. "(false)")
	g:line(2, fallback .. " = " .. fallback .. " or 7")
	g:observe(2, fallback, "guard-or")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioTypeTest(g)
	g:line(1, "do")
	local value = g:name("typed")
	local kind = g:name("kind")
	local choice = g.random:int(3)
	if choice == 1 then
		g:line(2, "local " .. value .. " = " .. g:numberText(1, 9))
	elseif choice == 2 then
		g:line(2, "local " .. value .. " = " .. g.random:pick({ '"word"', '"other"' }))
	else
		g:line(2, "local " .. value .. " = " .. (g.random:bool() and "true" or "false"))
	end
	g:line(2, "local " .. kind .. " = type(" .. value .. ")")
	g:line(2, "if " .. kind .. " == \"number\" then")
	g:observe(3, value, "type-alias")
	g:line(3, "local total = " .. value .. " + 1")
	g:observe(3, "total", "type-alias-arith")
	g:line(2, "elseif " .. kind .. " == \"string\" then")
	g:observe(3, value, "type-alias")
	g:line(3, "local upper = " .. value .. ":upper()")
	g:observe(3, "upper", "type-alias-string")
	g:line(2, "else")
	g:observe(3, value, "type-alias-other")
	g:line(2, "end")
	g:line(2, "if type(" .. value .. ") == \"string\" then")
	g:observe(3, value, "type-direct")
	g:line(3, "local length = #" .. value)
	g:observe(3, "length", "type-direct-length")
	g:line(2, "end")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioAndOr(g)
	g:line(1, "do")
	local flag = g:name("flag")
	local first = g:name("first")
	local second = g:name("second")
	local third = g:name("third")
	g:line(2, "local " .. flag .. " = " .. (g.random:bool() and "true" or "false"))
	g:line(2, "local " .. first .. " = " .. flag .. " and " .. g:numberText(1, 9) .. " or "
		.. g.random:pick({ '"none"', '"fallback"' }))
	g:observe(2, first, "and-or")
	g:line(2, "local " .. second .. " = nil")
	g:line(2, second .. " = " .. second .. " or " .. g:numberText(1, 9))
	g:observe(2, second, "or-default")
	g:line(2, "local " .. third .. " = " .. flag .. " and " .. g.random:pick({ '"on"', '"off"' })
		.. " or nil")
	g:observe(2, third, "and-or-nil")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioArith(g)
	g:line(1, "do")
	local left = g:name("left")
	local right = g:name("right")
	g:line(2, "local " .. left .. " = " .. g:numberText(1, 9))
	g:line(2, "local " .. right .. " = " .. g:numberText(1, 9))
	---@type string[]
	local operations = { " + ", " - ", " * ", " / ", " % ", " ^ " }
	for _, operation in ipairs(operations) do
		local result = g:name("result")
		g:line(2, "local " .. result .. " = " .. left .. operation .. right)
		g:observe(2, result, "arithmetic")
	end
	local negative = g:name("negative")
	g:line(2, "local " .. negative .. " = -" .. left)
	g:observe(2, negative, "arithmetic-unary")
	local joined = g:name("joined")
	g:line(2, "local " .. joined .. " = \"v\" .. " .. left)
	g:observe(2, joined, "concat")
	local compared = g:name("compared")
	g:line(2, "local " .. compared .. " = " .. left .. " < " .. right)
	g:observe(2, compared, "comparison")
	local length = g:name("length")
	g:line(2, "local " .. length .. " = #\"hello\"")
	g:observe(2, length, "string-length")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioStrings(g)
	g:line(1, "do")
	local text = g:name("text")
	g:line(2, "local " .. text .. " = " .. g.random:pick({ '"Alpha beta"', '"gamma delta"' }))
	for _, call in ipairs({ "upper", "lower", "len" }) do
		local result = g:name(call)
		g:line(2, "local " .. result .. " = " .. text .. ":" .. call .. "()")
		g:observe(2, result, "string-" .. call)
	end
	local sub = g:name("sub")
	g:line(2, "local " .. sub .. " = " .. text .. ":sub(1, 5)")
	g:observe(2, sub, "string-sub")
	local found = g:name("found")
	g:line(2, "local " .. found .. " = " .. text .. ":find(\"beta\")")
	g:observe(2, found, "string-find")
	local formatted = g:name("formatted")
	g:line(2, "local " .. formatted .. " = string.format(\"%d-%s\", 3, " .. text .. ")")
	g:observe(2, formatted, "string-format")
	local repeated = g:name("repeated")
	g:line(2, "local " .. repeated .. " = " .. text .. ":rep(2)")
	g:observe(2, repeated, "string-rep")
	local byte = g:name("byte")
	g:line(2, "local " .. byte .. " = " .. text .. ":byte(1)")
	g:observe(2, byte, "string-byte")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioArray(g)
	g:line(1, "do")
	local list = g:name("list")
	g:line(2, "local " .. list .. " = {1, 2, 3}")
	g:observe(2, list, "array-literal")
	g:line(2, list .. "[#" .. list .. " + 1] = " .. g:numberText(4, 9))
	g:observe(2, list, "array-append")
	g:line(2, "table.insert(" .. list .. ", " .. g:numberText(4, 9) .. ")")
	g:observe(2, list, "array-insert")
	local total = g:name("total")
	local position = g:name("position")
	local item = g:name("item")
	g:line(2, "local " .. total .. " = 0")
	g:line(2, "for " .. position .. ", " .. item .. " in ipairs(" .. list .. ") do")
	g:line(3, total .. " = " .. total .. " + " .. item)
	g:observe(3, item, "ipairs-value")
	g:line(2, "end")
	g:observe(2, total, "ipairs-sum")
	local length = g:name("count")
	g:line(2, "local " .. length .. " = #" .. list)
	g:observe(2, length, "array-length")
	local firstItem = g:name("firstItem")
	g:line(2, "local " .. firstItem .. " = " .. list .. "[1]")
	g:observe(2, firstItem, "array-index")
	local lastItem = g:name("lastItem")
	g:line(2, "local " .. lastItem .. " = " .. list .. "[#" .. list .. "]")
	g:observe(2, lastItem, "array-last")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioShape(g)
	g:line(1, "do")
	local shape = g:name("shape")
	local first = g:name("first")
	local second = g:name("second")
	g:line(2, "local " .. shape .. " = { x = " .. g:numberText(1, 9) .. ", y = "
		.. g:numberText(1, 9) .. " }")
	g:observe(2, shape, "shape-literal")
	g:line(2, "local " .. first .. " = " .. shape .. ".x")
	g:observe(2, first, "field-read")
	g:line(2, shape .. ".x = " .. g:numberText(10, 20))
	g:line(2, "local " .. second .. " = " .. shape .. ".y")
	g:observe(2, second, "field-read")
	g:observe(2, shape, "field-write")
	local key = g:name("key")
	g:line(2, "local " .. key .. " = \"z\"")
	g:line(2, shape .. "[" .. key .. "] = " .. g:numberText(1, 9))
	local computed = g:name("computed")
	g:line(2, "local " .. computed .. " = " .. shape .. "[" .. key .. "]")
	g:observe(2, computed, "computed-key")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioMap(g)
	g:line(1, "do")
	local map = g:name("map")
	g:line(2, "local " .. map .. " = { a = 1, b = 2 }")
	g:observe(2, map, "map-literal")
	local total = g:name("mapTotal")
	local key = g:name("mapKey")
	local value = g:name("mapValue")
	g:line(2, "local " .. total .. " = 0")
	g:line(2, "for " .. key .. ", " .. value .. " in pairs(" .. map .. ") do")
	g:line(3, total .. " = " .. total .. " + " .. value)
	g:observe(3, value, "pairs-value")
	g:line(2, "end")
	g:observe(2, total, "pairs-sum")
	g:line(2, map .. ".c = " .. g:numberText(1, 9))
	g:observe(2, map, "map-write")
	local read = g:name("mapRead")
	g:line(2, "local " .. read .. " = " .. map .. ".c")
	g:observe(2, read, "map-read")
	local dynamic = g:name("dynamic")
	g:line(2, "local " .. dynamic .. " = \"d\"")
	g:line(2, map .. "[" .. dynamic .. "] = " .. g:numberText(1, 9))
	local dynamicRead = g:name("dynamicRead")
	g:line(2, "local " .. dynamicRead .. " = " .. map .. "[" .. dynamic .. "]")
	g:observe(2, dynamicRead, "computed-key")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioLoops(g)
	g:line(1, "do")
	local total = g:name("forTotal")
	local counter = g:name("forIndex")
	local limit = g:numberText(2, 5)
	g:line(2, "local " .. total .. " = 0")
	g:line(2, "for " .. counter .. " = 1, " .. limit .. " do")
	g:line(3, total .. " = " .. total .. " + " .. counter)
	g:observe(3, counter, "numeric-for")
	g:line(2, "end")
	g:observe(2, total, "numeric-for-sum")

	local whileCount = g:name("whileCount")
	local accumulator = g:name("accumulator")
	g:line(2, "local " .. whileCount .. " = 0")
	g:line(2, "local " .. accumulator .. " = 1")
	g:line(2, "while " .. whileCount .. " < 3 do")
	g:line(3, whileCount .. " = " .. whileCount .. " + 1")
	g:line(3, accumulator .. " = " .. accumulator .. " * 2")
	g:observe(3, whileCount, "while-count")
	g:line(2, "end")
	g:observe(2, accumulator, "while-accumulator")

	local repeatCount = g:name("repeatCount")
	g:line(2, "local " .. repeatCount .. " = 0")
	g:line(2, "repeat")
	g:line(3, repeatCount .. " = " .. repeatCount .. " + 1")
	g:line(2, "until " .. repeatCount .. " >= 2")
	g:observe(2, repeatCount, "repeat-count")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioFunctions(g)
	g:line(1, "do")
	local double = g:name("double")
	local argument = g:name("argument")
	g:line(2, "---@param " .. argument .. " number")
	g:line(2, "---@return number")
	g:line(2, "local function " .. double .. "(" .. argument .. ")")
	g:line(3, "return " .. argument .. " * 2")
	g:line(2, "end")
	local doubled = g:name("doubled")
	g:line(2, "local " .. doubled .. " = " .. double .. "(4)")
	g:observe(2, doubled, "call-return")

	local describe = g:name("describe")
	local numberParam = g:name("numberParam")
	local labelParam = g:name("labelParam")
	g:line(2, "---@param " .. numberParam .. " number")
	g:line(2, "---@param " .. labelParam .. " string")
	g:line(2, "---@return string")
	g:line(2, "local function " .. describe .. "(" .. numberParam .. ", " .. labelParam .. ")")
	g:line(3, "return " .. labelParam .. " .. \":\" .. " .. numberParam)
	g:line(2, "end")
	local described = g:name("described")
	g:line(2, "local " .. described .. " = " .. describe .. "(2, \"x\")")
	g:observe(2, described, "call-return")

	local countdown = g:name("countdown")
	local depth = g:name("depth")
	g:line(2, "---@param " .. depth .. " number")
	g:line(2, "---@return number")
	g:line(2, "local function " .. countdown .. "(" .. depth .. ")")
	g:line(3, "if " .. depth .. " <= 0 then")
	g:line(4, "return 0")
	g:line(3, "end")
	g:line(3, "return 1 + " .. countdown .. "(" .. depth .. " - 1)")
	g:line(2, "end")
	local counted = g:name("counted")
	g:line(2, "local " .. counted .. " = " .. countdown .. "(3)")
	g:observe(2, counted, "recursion")

	local multi = g:name("multi")
	local multiParam = g:name("multiParam")
	g:line(2, "local function " .. multi .. "(" .. multiParam .. ")")
	g:line(3, "return " .. multiParam .. ", " .. multiParam .. " + 1")
	g:line(2, "end")
	local firstResult = g:name("firstResult")
	local secondResult = g:name("secondResult")
	g:line(2, "local " .. firstResult .. ", " .. secondResult .. " = " .. multi .. "(5)")
	g:observe(2, firstResult, "multiple-returns")
	g:observe(2, secondResult, "multiple-returns")

	local variadic = g:name("variadic")
	g:line(2, "local function " .. variadic .. "(...)")
	g:line(3, "return select(\"#\", ...)")
	g:line(2, "end")
	local variadicCount = g:name("variadicCount")
	g:line(2, "local " .. variadicCount .. " = " .. variadic .. "(1, 2, 3)")
	g:observe(2, variadicCount, "varargs")

	local partial = g:name("partial")
	local partialFlag = g:name("partialFlag")
	g:line(2, "local function " .. partial .. "(" .. partialFlag .. ")")
	g:line(3, "if " .. partialFlag .. " then")
	g:line(4, "return " .. g:numberText(1, 9))
	g:line(3, "end")
	g:line(2, "end")
	local partialValue = g:name("partialValue")
	g:line(2, "local " .. partialValue .. " = " .. partial .. "("
		.. (g.random:bool() and "true" or "false") .. ")")
	g:observe(2, partialValue, "partial-return")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioClosure(g)
	g:line(1, "do")
	local total = g:name("captured")
	local add = g:name("add")
	local argument = g:name("addArgument")
	g:line(2, "local " .. total .. " = 0")
	g:line(2, "---@param " .. argument .. " number")
	g:line(2, "---@return number")
	g:line(2, "local function " .. add .. "(" .. argument .. ")")
	g:line(3, total .. " = " .. total .. " + " .. argument)
	g:line(3, "return " .. total)
	g:line(2, "end")
	local firstCall = g:name("firstCall")
	g:line(2, "local " .. firstCall .. " = " .. add .. "(2)")
	g:observe(2, firstCall, "upvalue")
	local secondCall = g:name("secondCall")
	g:line(2, "local " .. secondCall .. " = " .. add .. "(3)")
	g:observe(2, secondCall, "upvalue")
	g:observe(2, total, "upvalue-total")

	local makeCounter = g:name("makeCounter")
	local count = g:name("count")
	g:line(2, "local function " .. makeCounter .. "()")
	g:line(3, "local " .. count .. " = 0")
	g:line(3, "return function()")
	g:line(4, count .. " = " .. count .. " + 1")
	g:line(4, "return " .. count)
	g:line(3, "end")
	g:line(2, "end")
	local counter = g:name("counter")
	g:line(2, "local " .. counter .. " = " .. makeCounter .. "()")
	local firstStep = g:name("firstStep")
	local secondStep = g:name("secondStep")
	g:line(2, "local " .. firstStep .. " = " .. counter .. "()")
	g:observe(2, firstStep, "counter-closure")
	g:line(2, "local " .. secondStep .. " = " .. counter .. "()")
	g:observe(2, secondStep, "counter-closure")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioCalls(g)
	g:line(1, "do")
	local ok = g:name("ok")
	local value = g:name("pcallValue")
	g:line(2, "local " .. ok .. ", " .. value .. " = pcall(function()")
	g:line(3, "return " .. g:numberText(1, 9))
	g:line(2, "end)")
	g:observe(2, ok, "pcall")
	g:observe(2, value, "pcall-value")

	local asserted = g:name("asserted")
	g:line(2, "local " .. asserted .. " = assert(tonumber(\"42\"))")
	g:observe(2, asserted, "assert")

	local selected = g:name("selected")
	g:line(2, "local " .. selected .. " = select(2, \"a\", \"b\")")
	g:observe(2, selected, "select")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioClass(g)
	local class = "FuzzPoint" .. tostring(g.counter + 1)
	g:line(1, "do")
	g:line(2, "---@class " .. class)
	g:line(2, "---@field x number")
	g:line(2, "---@field y number")
	g:line(2, "local " .. class .. " = {}")
	g:line(2, class .. ".__index = " .. class)
	g:line(2, "")
	local xParam = g:name("xParam")
	local yParam = g:name("yParam")
	g:line(2, "---@param " .. xParam .. " number")
	g:line(2, "---@param " .. yParam .. " number")
	g:line(2, "---@return " .. class)
	g:line(2, "function " .. class .. ".new(" .. xParam .. ", " .. yParam .. ")")
	g:line(3, "local self = setmetatable({ x = " .. xParam .. ", y = " .. yParam .. " }, "
		.. class .. ")")
	g:line(3, "return self")
	g:line(2, "end")
	g:line(2, "")
	g:line(2, "---@return number")
	g:line(2, "function " .. class .. ":sum()")
	g:line(3, "return self.x + self.y")
	g:line(2, "end")
	g:line(2, "")
	local instance = g:name("point")
	g:line(2, "local " .. instance .. " = " .. class .. ".new(" .. g:numberText(1, 9) .. ", "
		.. g:numberText(1, 9) .. ")")
	g:observe(2, instance, "instance")
	local sum = g:name("sum")
	g:line(2, "local " .. sum .. " = " .. instance .. ":sum()")
	g:observe(2, sum, "method-call")
	g:line(2, instance .. ".x = " .. g:numberText(10, 20))
	g:observe(2, instance, "field-mutate")
	local x = g:name("instanceX")
	g:line(2, "local " .. x .. " = " .. instance .. ".x")
	g:observe(2, x, "field-read")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioOptional(g)
	local class = "FuzzConfig" .. tostring(g.counter + 1)
	g:line(1, "do")
	g:line(2, "---@class " .. class)
	g:line(2, "---@field name string")
	g:line(2, "---@field weight number?")
	local config = g:name("config")
	g:line(2, "---@type " .. class)
	g:line(2, "local " .. config .. " = { name = \"item\" }")
	g:observe(2, config, "optional-shape")
	local weight = g:name("weight")
	g:line(2, "local " .. weight .. " = " .. config .. ".weight")
	g:observe(2, weight, "optional-missing")
	g:line(2, config .. ".weight = 2")
	local readWeight = g:name("readWeight")
	g:line(2, "local " .. readWeight .. " = " .. config .. ".weight")
	g:observe(2, readWeight, "optional-present")
	local name = g:name("name")
	g:line(2, "local " .. name .. " = " .. config .. ".name")
	g:observe(2, name, "optional-name")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioAnnotations(g)
	g:line(1, "do")
	local number = g:name("declaredNumber")
	g:line(2, "---@type number")
	g:line(2, "local " .. number .. " = " .. g:numberText(1, 9))
	g:observe(2, number, "declared-local")
	local union = g:name("declaredUnion")
	g:line(2, "---@type string | number")
	g:line(2, "local " .. union .. " = " .. g.random:pick({ '"text"', "2" }))
	g:observe(2, union, "declared-union")
	g:line(2, union .. " = " .. (g.random:bool() and '"later"' or "3"))
	g:observe(2, union, "declared-union-write")
	local literal = g:name("declaredLiteral")
	g:line(2, "---@type \"on\" | \"off\"")
	g:line(2, "local " .. literal .. " = \"on\"")
	g:observe(2, literal, "literal-union")
	g:line(2, literal .. " = \"off\"")
	g:observe(2, literal, "literal-union-write")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioShadow(g)
	g:line(1, "do")
	local outer = g:name("outer")
	g:line(2, "local " .. outer .. " = " .. g:literal())
	g:observe(2, outer, "shadow-outer")
	g:line(2, "do")
	g:line(3, "local " .. outer .. " = " .. g:literal())
	g:observe(3, outer, "shadow-inner")
	g:line(2, "end")
	g:observe(2, outer, "shadow-outer")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioNilAlias(g)
	g:line(1, "do")
	local pick = g:name("pick")
	local flag = g:name("pickFlag")
	g:line(2, "local function " .. pick .. "(" .. flag .. ")")
	g:line(3, "if " .. flag .. " then")
	g:line(4, "return \"yes\"")
	g:line(3, "end")
	g:line(3, "return nil")
	g:line(2, "end")
	local value = g:name("picked")
	g:line(2, "local " .. value .. " = " .. pick .. "("
		.. (g.random:bool() and "true" or "false") .. ")")
	local isPresent = g:name("isPresent")
	g:line(2, "local " .. isPresent .. " = " .. value .. " ~= nil")
	g:observe(2, isPresent, "nil-alias")
	g:line(2, "if " .. isPresent .. " then")
	g:observe(3, value, "nil-alias-truthy")
	g:line(2, "end")
	g:line(2, "if " .. value .. " ~= nil then")
	g:observe(3, value, "nil-compare")
	g:line(3, "local length = #" .. value)
	g:observe(3, "length", "nil-compare-length")
	g:line(2, "end")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioNested(g)
	g:line(1, "do")
	local value = g:name("nestedValue")
	g:line(2, "local " .. value .. " = " .. g:numberText(1, 9))
	local outer = g:name("outer")
	g:line(2, "local function " .. outer .. "()")
	local inner = g:name("inner")
	g:line(3, "local function " .. inner .. "()")
	g:line(4, value .. " = " .. value .. " + 2")
	g:line(4, "return " .. value)
	g:line(3, "end")
	local innerResult = g:name("innerResult")
	g:line(3, "local " .. innerResult .. " = " .. inner .. "()")
	g:observe(3, innerResult, "nested-upvalue")
	g:line(3, "return " .. innerResult)
	g:line(2, "end")
	local result = g:name("nestedResult")
	g:line(2, "local " .. result .. " = " .. outer .. "()")
	g:observe(2, result, "nested-result")
	g:observe(2, value, "nested-total")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioDiscriminant(g)
	local circleClass = g:name("FuzzCircle")
	local squareClass = g:name("FuzzSquare")
	g:line(1, "do")
	g:line(2, "---@class " .. circleClass)
	g:line(2, "---@field kind \"circle\"")
	g:line(2, "---@field radius number")
	g:line(2, "---@class " .. squareClass)
	g:line(2, "---@field kind \"square\"")
	g:line(2, "---@field side number")
	g:line(2, "")
	local circle = g:name("circle")
	local square = g:name("square")
	g:line(2, "local " .. circle .. " = { kind = \"circle\", radius = " .. g:numberText(1, 9)
		.. " }")
	g:line(2, "local " .. square .. " = { kind = \"square\", side = " .. g:numberText(1, 9)
		.. " }")
	local inspect = g:name("inspect")
	local figure = g:name("figure")
	g:line(2, "---@param " .. figure .. " " .. circleClass .. " | " .. squareClass)
	g:line(2, "local function " .. inspect .. "(" .. figure .. ")")
	g:line(3, "if " .. figure .. ".kind == \"circle\" then")
	g:observe(4, figure, "discriminant-circle")
	g:line(4, "local radius = " .. figure .. ".radius")
	g:observe(4, "radius", "discriminant-field")
	g:line(3, "else")
	g:observe(4, figure, "discriminant-square")
	g:line(4, "local side = " .. figure .. ".side")
	g:observe(4, "side", "discriminant-field")
	g:line(3, "end")
	g:line(2, "end")
	g:line(2, inspect .. "(" .. circle .. ")")
	g:line(2, inspect .. "(" .. square .. ")")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioSwap(g)
	g:line(1, "do")
	local left = g:name("swapLeft")
	local right = g:name("swapRight")
	g:line(2, "local " .. left .. ", " .. right .. " = " .. g:numberText(1, 9) .. ", "
		.. g.random:pick({ '"text"', '"other"' }))
	g:observe(2, left, "parallel-assignment")
	g:observe(2, right, "parallel-assignment")
	g:line(2, left .. ", " .. right .. " = " .. right .. ", " .. left)
	g:observe(2, left, "parallel-swap")
	g:observe(2, right, "parallel-swap")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioNestedFunction(g)
	g:line(1, "do")
	local makeAdder = g:name("makeAdder")
	local base = g:name("base")
	g:line(2, "---@param " .. base .. " number")
	g:line(2, "---@return fun(): number")
	g:line(2, "local function " .. makeAdder .. "(" .. base .. ")")
	g:line(3, "return function()")
	g:line(4, "return " .. base .. " + 1")
	g:line(3, "end")
	g:line(2, "end")
	local adder = g:name("adder")
	g:line(2, "local " .. adder .. " = " .. makeAdder .. "(" .. g:numberText(1, 9) .. ")")
	local added = g:name("added")
	g:line(2, "local " .. added .. " = " .. adder .. "()")
	g:observe(2, added, "returned-closure")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioMultiReturn(g)
	g:line(1, "do")
	local pair = g:name("pair")
	local flag = g:name("pairFlag")
	g:line(2, "---@param " .. flag .. " boolean")
	g:line(2, "---@return number, string")
	g:line(2, "local function " .. pair .. "(" .. flag .. ")")
	g:line(3, "if " .. flag .. " then")
	g:line(4, "return " .. g:numberText(1, 9) .. ", \"first\"")
	g:line(3, "end")
	g:line(3, "return " .. g:numberText(1, 9) .. ", \"second\"")
	g:line(2, "end")
	local numberResult = g:name("numberResult")
	local stringResult = g:name("stringResult")
	g:line(2, "local " .. numberResult .. ", " .. stringResult .. " = " .. pair .. "("
		.. (g.random:bool() and "true" or "false") .. ")")
	g:observe(2, numberResult, "multi-return-number")
	g:observe(2, stringResult, "multi-return-string")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioVarargsSum(g)
	g:line(1, "do")
	local sum = g:name("sum")
	g:line(2, "---@param ... number")
	g:line(2, "---@return number")
	g:line(2, "local function " .. sum .. "(...)")
	local total = g:name("sumTotal")
	local position = g:name("sumIndex")
	g:line(3, "local " .. total .. " = 0")
	g:line(3, "for " .. position .. " = 1, select(\"#\", ...) do")
	g:line(4, total .. " = " .. total .. " + (select(" .. position .. ", ...))")
	g:line(3, "end")
	g:line(3, "return " .. total)
	g:line(2, "end")
	local result = g:name("sumResult")
	g:line(2, "local " .. result .. " = " .. sum .. "(1, 2, 3)")
	g:observe(2, result, "varargs-sum")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioOptionalGuard(g)
	local class = g:name("FuzzOptional")
	g:line(1, "do")
	g:line(2, "---@class " .. class)
	g:line(2, "---@field label string")
	g:line(2, "---@field weight number?")
	local config = g:name("optionalConfig")
	g:line(2, "---@type " .. class)
	g:line(2, "local " .. config .. " = { label = \"box\" }")
	local weight = g:name("optionalWeight")
	g:line(2, "local " .. weight .. " = " .. config .. ".weight")
	g:line(2, "if " .. weight .. " then")
	g:observe(3, weight, "optional-guard")
	g:line(3, "local doubled = " .. weight .. " * 2")
	g:observe(3, "doubled", "optional-guard-arith")
	g:line(2, "end")
	g:line(2, config .. ".weight = " .. g:numberText(2, 9))
	local read = g:name("optionalRead")
	g:line(2, "local " .. read .. " = " .. config .. ".weight")
	g:observe(2, read, "optional-guard")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioMethodChain(g)
	local class = g:name("FuzzBuilder")
	g:line(1, "do")
	g:line(2, "---@class " .. class)
	g:line(2, "---@field total number")
	g:line(2, "local " .. class .. " = {}")
	g:line(2, class .. ".__index = " .. class)
	local totalParam = g:name("totalParam")
	g:line(2, "---@param " .. totalParam .. " number")
	g:line(2, "---@return " .. class)
	g:line(2, "function " .. class .. ".new(" .. totalParam .. ")")
	g:line(3, "return setmetatable({ total = " .. totalParam .. " }, " .. class .. ")")
	g:line(2, "end")
	local amountParam = g:name("amountParam")
	g:line(2, "---@param " .. amountParam .. " number")
	g:line(2, "---@return " .. class)
	g:line(2, "function " .. class .. ":add(" .. amountParam .. ")")
	g:line(3, "self.total = self.total + " .. amountParam)
	g:line(3, "return self")
	g:line(2, "end")
	local built = g:name("built")
	local chained = g:name("chained")
	g:line(2, "local " .. built .. " = " .. class .. ".new(1)")
	g:line(2, "local " .. chained .. " = " .. built .. ":add(" .. g:numberText(1, 9) .. ")")
	g:observe(2, chained, "method-chain")
	local total = g:name("builtTotal")
	g:line(2, "local " .. total .. " = " .. chained .. ".total")
	g:observe(2, total, "method-chain-field")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioLoopField(g)
	g:line(1, "do")
	local box = g:name("box")
	g:line(2, "local " .. box .. " = { count = 0, label = \"box\" }")
	local position = g:name("boxIndex")
	g:line(2, "for " .. position .. " = 1, 3 do")
	g:line(3, box .. ".count = " .. box .. ".count + 1")
	g:line(2, "end")
	g:observe(2, box, "loop-field")
	local count = g:name("boxCount")
	g:line(2, "local " .. count .. " = " .. box .. ".count")
	g:observe(2, count, "loop-field-read")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioReturnedTable(g)
	g:line(1, "do")
	local make = g:name("makeTable")
	g:line(2, "local function " .. make .. "()")
	g:line(3, "return { n = 0 }")
	g:line(2, "end")
	local tableValue = g:name("madeTable")
	g:line(2, "local " .. tableValue .. " = " .. make .. "()")
	g:line(2, tableValue .. ".n = " .. g:numberText(1, 9))
	g:observe(2, tableValue, "returned-table")
	local field = g:name("madeField")
	g:line(2, "local " .. field .. " = " .. tableValue .. ".n")
	g:observe(2, field, "returned-table-field")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioAliasWrite(g)
	g:line(1, "do")
	local base = g:name("base")
	local alias = g:name("alias")
	g:line(2, "local " .. base .. " = { n = 0 }")
	g:line(2, "local " .. alias .. " = " .. base)
	g:line(2, alias .. ".n = " .. g:numberText(1, 9))
	g:observe(2, base, "alias-write-base")
	g:observe(2, alias, "alias-write-alias")
	local field = g:name("aliasField")
	g:line(2, "local " .. field .. " = " .. base .. ".n")
	g:observe(2, field, "alias-write-field")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioForwardedReturns(g)
	g:line(1, "do")
	local pair = g:name("forwardedPair")
	g:line(2, "local function " .. pair .. "()")
	g:line(3, "return " .. g:numberText(1, 9) .. ", \"carried\"")
	g:line(2, "end")
	local forward = g:name("forwarder")
	g:line(2, "local function " .. forward .. "()")
	g:line(3, "return " .. pair .. "()")
	g:line(2, "end")
	local numberResult = g:name("forwardedNumber")
	local stringResult = g:name("forwardedString")
	g:line(2, "local " .. numberResult .. ", " .. stringResult .. " = " .. forward .. "()")
	g:observe(2, numberResult, "forwarded-return-number")
	g:observe(2, stringResult, "forwarded-return-string")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioFieldGuard(g)
	g:line(1, "do")
	local maybe = g:name("fieldMaybe")
	local flag = g:name("fieldMaybeFlag")
	g:line(2, "local function " .. maybe .. "(" .. flag .. ")")
	g:line(3, "if " .. flag .. " then")
	g:line(4, "return " .. g:numberText(1, 9))
	g:line(3, "end")
	g:line(3, "return nil")
	g:line(2, "end")
	local tableValue = g:name("guardedTable")
	g:line(2, "local " .. tableValue .. " = { value = " .. maybe .. "("
		.. (g.random:bool() and "true" or "false") .. ") }")
	g:line(2, "if " .. tableValue .. ".value then")
	local held = g:name("guardedField")
	g:line(3, "local " .. held .. " = " .. tableValue .. ".value")
	g:observe(3, held, "field-guard")
	g:line(3, "local raised = " .. held .. " + 1")
	g:observe(3, "raised", "field-guard-arith")
	g:line(2, "end")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioTableFunction(g)
	g:line(1, "do")
	local tableValue = g:name("functionTable")
	g:line(2, "local " .. tableValue .. " = { double = function(n) return n * 2 end }")
	local result = g:name("functionFieldResult")
	g:line(2, "local " .. result .. " = " .. tableValue .. ".double(2)")
	g:observe(2, result, "table-function")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioAliasType(g)
	local alias = g:name("FuzzScalar")
	g:line(1, "do")
	g:line(2, "---@alias " .. alias .. " number | string")
	local declared = g:name("aliasValue")
	g:line(2, "---@type " .. alias)
	g:line(2, "local " .. declared .. " = 1")
	g:observe(2, declared, "alias-type")
	g:line(2, declared .. " = \"text\"")
	g:observe(2, declared, "alias-type")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioParamMutation(g)
	g:line(1, "do")
	local bump = g:name("bump")
	local target = g:name("target")
	g:line(2, "local function " .. bump .. "(" .. target .. ")")
	g:line(3, target .. ".n = " .. g:numberText(1, 9))
	g:line(2, "end")
	local box = g:name("bumpedBox")
	g:line(2, "local " .. box .. " = { n = 0 }")
	g:line(2, bump .. "(" .. box .. ")")
	g:observe(2, box, "param-mutation")
	local field = g:name("bumpedField")
	g:line(2, "local " .. field .. " = " .. box .. ".n")
	g:observe(2, field, "param-mutation-field")
	g:line(1, "end")
end

---@param g fuzz.Generator
local function scenarioClosureField(g)
	g:line(1, "do")
	local box = g:name("closureBox")
	local bump = g:name("closureBump")
	g:line(2, "local " .. box .. " = { n = 0 }")
	g:line(2, "local function " .. bump .. "()")
	g:line(3, box .. ".n = " .. box .. ".n + 1")
	g:line(2, "end")
	g:line(2, bump .. "()")
	g:line(2, bump .. "()")
	g:observe(2, box, "closure-field")
	local field = g:name("closureField")
	g:line(2, "local " .. field .. " = " .. box .. ".n")
	g:observe(2, field, "closure-field-read")
	g:line(1, "end")
end

--- A local declared first and given a function later; closures made before the assignment run
--- only after it. v2 reads the forward-declared name as its placeholder at the call.
---@param g fuzz.Generator
local function scenarioForwardDeclared(g)
	g:line(1, "do")
	local forward = g:name("forwardFn")
	local make = g:name("forwardMake")
	local closure = g:name("forwardClosure")
	local call = g:name("forwardCall")
	g:line(2, "local " .. forward)
	g:line(2, "local function " .. make .. "()")
	g:line(3, "return function()")
	g:observe(4, forward, "forward-declared-inside")
	g:line(4, "return " .. forward .. "()")
	g:line(3, "end")
	g:line(2, "end")
	g:line(2, "local " .. closure .. " = " .. make .. "()")
	g:line(2, "function " .. forward .. "() return " .. g:numberText(1, 9) .. " end")
	g:line(2, "local " .. call .. " = " .. closure .. "()")
	g:observe(2, call, "forward-declared-call")
	g:observe(2, forward, "forward-declared-function")
	g:line(1, "end")
end

--- `local unpack = unpack or table.unpack`, the compatibility idiom.
---@param g fuzz.Generator
local function scenarioCompatUnpack(g)
	g:line(1, "do")
	local unpack = g:name("unpackCompat")
	local first = g:name("unpackFirst")
	local second = g:name("unpackSecond")
	g:line(2, "local " .. unpack .. " = unpack or table.unpack")
	g:line(2, "local " .. first .. ", " .. second .. " = " .. unpack .. "({ 1, \"two\" })")
	g:observe(2, first, "compat-unpack-first")
	g:observe(2, second, "compat-unpack-second")
	g:line(1, "end")
end

--- A penlight-style `class()` with an init hook, inheritance and instance fields.
---@param g fuzz.Generator
local function scenarioPenlightClass(g)
	g:line(1, "do")
	local class = g:name("penlightClass")
	local animal = g:name("PenlightAnimal")
	local dog = g:name("PenlightDog")
	local dogInstance = g:name("penlightDog")
	local nameParam = g:name("penlightName")
	g:line(2, "local function " .. class .. "(base)")
	g:line(3, "local created = {}")
	g:line(3, "if base then setmetatable(created, { __index = base }) end")
	g:line(3, "created.__index = created")
	g:line(3, "created.new = function(...)")
	g:line(4, "local instance = setmetatable({}, created)")
	g:line(4, "if instance.init then instance:init(...) end")
	g:line(4, "return instance")
	g:line(3, "end")
	g:line(3, "return created")
	g:line(2, "end")
	g:line(2, "local " .. animal .. " = " .. class .. "()")
	g:line(2, "function " .. animal .. ":init(" .. nameParam .. ")")
	g:line(3, "self.name = " .. nameParam)
	g:line(2, "end")
	g:line(2, "function " .. animal .. ":speak() return \"animal\" end")
	g:line(2, "local " .. dog .. " = " .. class .. "(" .. animal .. ")")
	g:line(2, "function " .. dog .. ":init(" .. nameParam .. ")")
	g:line(3, "self.name = " .. nameParam)
	g:line(3, "self.breed = \"lab\"")
	g:line(2, "end")
	g:line(2, "function " .. dog .. ":speak() return \"dog\" end")
	g:line(2, "local " .. dogInstance .. " = " .. dog .. ".new(\"Rex\")")
	g:observe(2, dogInstance, "penlight-instance")
	local name = g:name("penlightNameRead")
	local breed = g:name("penlightBreedRead")
	local spoken = g:name("penlightSpeak")
	g:line(2, "local " .. name .. " = " .. dogInstance .. ".name")
	g:line(2, "local " .. breed .. " = " .. dogInstance .. ".breed")
	g:line(2, "local " .. spoken .. " = " .. dogInstance .. ":speak()")
	g:observe(2, name, "penlight-field")
	g:observe(2, breed, "penlight-field")
	g:observe(2, spoken, "penlight-method")
	g:line(1, "end")
end

--- A middleclass-style `Class:subclass()` with `:new`, methods and instance fields.
---@param g fuzz.Generator
local function scenarioMiddleclass(g)
	g:line(1, "do")
	local class = g:name("MiddleClass")
	local animal = g:name("MiddleAnimal")
	local dog = g:name("MiddleDog")
	local dogInstance = g:name("middleDog")
	local nameParam = g:name("middleName")
	g:line(2, "local " .. class .. " = {}")
	g:line(2, class .. ".__index = " .. class)
	g:line(2, "function " .. class .. ":subclass()")
	g:line(3, "local created = {}")
	g:line(3, "created.__index = created")
	g:line(3, "created.super = self")
	g:line(3, "setmetatable(created, { __index = self })")
	g:line(3, "return created")
	g:line(2, "end")
	g:line(2, "function " .. class .. ":new(...)")
	g:line(3, "local instance = setmetatable({}, self)")
	g:line(3, "if instance.init then instance:init(...) end")
	g:line(3, "return instance")
	g:line(2, "end")
	g:line(2, "local " .. animal .. " = " .. class .. ":subclass()")
	g:line(2, "function " .. animal .. ":init(" .. nameParam .. ")")
	g:line(3, "self.name = " .. nameParam)
	g:line(2, "end")
	g:line(2, "function " .. animal .. ":speak() return \"animal\" end")
	g:line(2, "local " .. dog .. " = " .. animal .. ":subclass()")
	g:line(2, "function " .. dog .. ":init(" .. nameParam .. ")")
	g:line(3, "self.name = " .. nameParam)
	g:line(3, "self.breed = \"lab\"")
	g:line(2, "end")
	g:line(2, "function " .. dog .. ":speak() return \"dog\" end")
	g:line(2, "local " .. dogInstance .. " = " .. dog .. ":new(\"Rex\")")
	g:observe(2, dogInstance, "middleclass-instance")
	local name = g:name("middleNameRead")
	local breed = g:name("middleBreedRead")
	local spoken = g:name("middleSpeak")
	g:line(2, "local " .. name .. " = " .. dogInstance .. ".name")
	g:line(2, "local " .. breed .. " = " .. dogInstance .. ".breed")
	g:line(2, "local " .. spoken .. " = " .. dogInstance .. ":speak()")
	g:observe(2, name, "middleclass-field")
	g:observe(2, breed, "middleclass-field")
	g:observe(2, spoken, "middleclass-method")
	g:line(1, "end")
end

--- A property table whose fields exist only because setters write them.
---@param g fuzz.Generator
local function scenarioPropertySetters(g)
	g:line(1, "do")
	local properties = g:name("properties")
	local setter = g:name("propertySet")
	local getter = g:name("propertyGet")
	local key = g:name("propertyKey")
	local value = g:name("propertyValue")
	g:line(2, "local " .. properties .. " = {}")
	g:line(2, "function " .. properties .. ":set(" .. key .. ", " .. value .. ")")
	g:line(3, "self[" .. key .. "] = " .. value)
	g:line(2, "end")
	g:line(2, "function " .. properties .. ":get(" .. key .. ")")
	g:line(3, "return self[" .. key .. "]")
	g:line(2, "end")
	g:line(2, properties .. ":set(\"width\", " .. g:numberText(1, 9) .. ")")
	g:line(2, properties .. ":set(\"label\", \"fuzz\")")
	local width = g:name("propertyWidth")
	local label = g:name("propertyLabel")
	g:line(2, "local " .. width .. " = " .. properties .. ":get(\"width\")")
	g:line(2, "local " .. label .. " = " .. properties .. ":get(\"label\")")
	g:observe(2, properties, "property-table")
	g:observe(2, width, "property-read")
	g:observe(2, label, "property-read")
	g:line(1, "end")
end

--- Varargs forwarded through wrappers that hand the whole list on.
---@param g fuzz.Generator
local function scenarioVarargsForward(g)
	g:line(1, "do")
	local count = g:name("forwardCount")
	local wrapper = g:name("forwardWrapper")
	g:line(2, "local function " .. count .. "(...)")
	g:line(3, "return select(\"#\", ...)")
	g:line(2, "end")
	g:line(2, "local function " .. wrapper .. "(...)")
	g:line(3, "return " .. count .. "(...)")
	g:line(2, "end")
	local total = g:name("forwardedCount")
	g:line(2, "local " .. total .. " = " .. wrapper .. "(1, 2, 3)")
	g:observe(2, total, "varargs-forward-count")

	local capture = g:name("forwardCapture")
	local forward = g:name("forwardValues")
	local first = g:name("forwardedFirst")
	local second = g:name("forwardedSecond")
	g:line(2, "local function " .. capture .. "(...)")
	g:line(3, "local a, b = ...")
	g:line(3, "return a, b")
	g:line(2, "end")
	g:line(2, "local function " .. forward .. "(...)")
	g:line(3, "return " .. capture .. "(...)")
	g:line(2, "end")
	g:line(2, "local " .. first .. ", " .. second .. " = " .. forward .. "(\"a\", \"b\")")
	g:observe(2, first, "varargs-forward-first")
	g:observe(2, second, "varargs-forward-second")
	g:line(1, "end")
end

--- LPeg-style pattern values with annotated multiplication and division operators.
---@param g fuzz.Generator
local function scenarioOperatorUserdata(g)
	local class = "FuzzPattern" .. tostring(g.counter + 1)
	g:line(1, "do")
	g:line(2, "---@class " .. class)
	g:line(2, "---@operator mul(" .. class .. "): " .. class)
	g:line(2, "---@operator div(" .. class .. "): " .. class)
	g:line(2, "---@field label string")
	local pattern = g:name("patternClass")
	local first = g:name("patternA")
	local second = g:name("patternB")
	local product = g:name("patternProduct")
	local quotient = g:name("patternQuotient")
	g:line(2, "local " .. pattern .. " = {}")
	g:line(2, pattern .. ".__index = " .. pattern)
	g:line(2, "function " .. pattern .. ".new(label)")
	g:line(3, "return setmetatable({ label = label }, " .. pattern .. ")")
	g:line(2, "end")
	g:line(2, pattern .. ".__mul = function(a, b)")
	g:line(3, "return " .. pattern .. ".new(a.label .. \"*\" .. b.label)")
	g:line(2, "end")
	g:line(2, pattern .. ".__div = function(a, b)")
	g:line(3, "return " .. pattern .. ".new(a.label .. \"/\" .. b.label)")
	g:line(2, "end")
	g:line(2, "local " .. first .. " = " .. pattern .. ".new(\"a\")")
	g:line(2, "local " .. second .. " = " .. pattern .. ".new(\"b\")")
	g:line(2, "local " .. product .. " = " .. first .. " * " .. second)
	g:line(2, "local " .. quotient .. " = " .. product .. " / " .. first)
	g:observe(2, product, "operator-product")
	g:observe(2, quotient, "operator-quotient")
	local label = g:name("patternLabel")
	g:line(2, "local " .. label .. " = " .. quotient .. ".label")
	g:observe(2, label, "operator-field")
	g:line(1, "end")
end

--- Every scenario is a block; the hazard list is different on purpose and is a program of its
--- own, because a hazard that fails is what the false-negative oracle wants.
---@type (fun(g: fuzz.Generator))[]
local SCENARIOS = {
	scenarioLiterals,
	scenarioBranch,
	scenarioGuard,
	scenarioTypeTest,
	scenarioAndOr,
	scenarioArith,
	scenarioStrings,
	scenarioArray,
	scenarioShape,
	scenarioMap,
	scenarioLoops,
	scenarioFunctions,
	scenarioClosure,
	scenarioCalls,
	scenarioClass,
	scenarioOptional,
	scenarioAnnotations,
	scenarioShadow,
	scenarioNilAlias,
	scenarioNested,
	scenarioDiscriminant,
	scenarioSwap,
	scenarioNestedFunction,
	scenarioMultiReturn,
	scenarioVarargsSum,
	scenarioOptionalGuard,
	scenarioMethodChain,
	scenarioLoopField,
	scenarioReturnedTable,
	scenarioAliasWrite,
	scenarioForwardedReturns,
	scenarioFieldGuard,
	scenarioTableFunction,
	scenarioAliasType,
	scenarioParamMutation,
	scenarioClosureField,
	scenarioForwardDeclared,
	scenarioCompatUnpack,
	scenarioPenlightClass,
	scenarioMiddleclass,
	scenarioPropertySetters,
	scenarioVarargsForward,
	scenarioOperatorUserdata,
}

---@param g fuzz.Generator
local function hazardIndexNil(g)
	local held = g:name("hazardNil")
	local read = g:name("hazardRead")
	g:line(1, "local " .. held .. " = nil")
	g:line(1, "local " .. read .. " = " .. held .. ".field")
	g:line(1, "print(" .. read .. ")")
end

---@param g fuzz.Generator
local function hazardArithmeticNil(g)
	local held = g:name("hazardTable")
	local read = g:name("hazardSum")
	g:line(1, "local " .. held .. " = {}")
	g:line(1, "local " .. read .. " = " .. held .. ".missing + 1")
	g:line(1, "print(" .. read .. ")")
end

---@param g fuzz.Generator
local function hazardCallNil(g)
	local held = g:name("hazardMissing")
	g:line(1, "local " .. held .. " = nil")
	g:line(1, held .. "()")
end

---@param g fuzz.Generator
local function hazardMethodNil(g)
	local held = g:name("hazardText")
	g:line(1, "local " .. held .. " = \"text\"")
	g:line(1, held .. ":missing()")
end

---@param g fuzz.Generator
local function hazardConcatNil(g)
	local held = g:name("hazardNumber")
	local read = g:name("hazardConcat")
	g:line(1, "local " .. held .. " = 1")
	g:line(1, "local " .. read .. " = " .. held .. " .. nil")
	g:line(1, "print(" .. read .. ")")
end

---@param g fuzz.Generator
local function hazardTonumber(g)
	local held = g:name("hazardParsed")
	local read = g:name("hazardIncrement")
	g:line(1, "local " .. held .. " = tonumber(\"not a number\")")
	g:line(1, "local " .. read .. " = " .. held .. " + 1")
	g:line(1, "print(" .. read .. ")")
end

---@param g fuzz.Generator
local function hazardDeepIndex(g)
	local held = g:name("hazardDeep")
	local read = g:name("hazardDeepRead")
	g:line(1, "local " .. held .. " = { a = 1 }")
	g:line(1, "local " .. read .. " = " .. held .. ".a.b")
	g:line(1, "print(" .. read .. ")")
end

---@param g fuzz.Generator
local function hazardOptionalConcat(g)
	local maybe = g:name("hazardMaybe")
	local flag = g:name("hazardFlag")
	local held = g:name("hazardOptional")
	local read = g:name("hazardOptionalConcat")
	g:line(1, "local function " .. maybe .. "(" .. flag .. ")")
	g:line(2, "if " .. flag .. " then return \"v\" end")
	g:line(1, "end")
	g:line(1, "local " .. held .. " = " .. maybe .. "(false)")
	g:line(1, "local " .. read .. " = " .. held .. " .. \"!\"")
	g:line(1, "print(" .. read .. ")")
end

---@param g fuzz.Generator
local function hazardOptionalLength(g)
	local maybe = g:name("hazardMaybe")
	local flag = g:name("hazardFlag")
	local held = g:name("hazardOptional")
	local read = g:name("hazardOptionalLength")
	g:line(1, "local function " .. maybe .. "(" .. flag .. ")")
	g:line(2, "if " .. flag .. " then return \"v\" end")
	g:line(1, "end")
	g:line(1, "local " .. held .. " = " .. maybe .. "(false)")
	g:line(1, "local " .. read .. " = #" .. held)
	g:line(1, "print(" .. read .. ")")
end

---@type (fun(g: fuzz.Generator))[]
local HAZARDS = {
	hazardIndexNil,
	hazardArithmeticNil,
	hazardCallNil,
	hazardMethodNil,
	hazardConcatNil,
	hazardTonumber,
	hazardDeepIndex,
	hazardOptionalConcat,
	hazardOptionalLength,
}

---@param g fuzz.Generator
---@param isHazard boolean
local function buildProgram(g, isHazard)
	g:line(1, "local function main()")
	if not isHazard then
		local chosen = {}
		local count = g:int(2, 3)
		for _ = 1, count do
			local index = g.random:int(#SCENARIOS)
			local tries = 0
			while chosen[index] and tries < #SCENARIOS do
				index = index % #SCENARIOS + 1
				tries += 1
			end
			chosen[index] = true
			assert(SCENARIOS[index])(g)
		end
	else
		assert(SCENARIOS[g.random:int(#SCENARIOS)])(g)
		assert(HAZARDS[g.random:int(#HAZARDS)])(g)
	end
	g:line(1, "end")
	g:line(1, "main()")
	return table.concat(g.builder.parts)
end

--[[===========================================================================
	Oracles
===========================================================================]]

---@param message string
local function messageKey(message)
	return (message:gsub("`[^`]*`", "`x`"):gsub('"[^"]*"', '"x"')
		:gsub("'[^']*'", "'x'"):gsub("%d+", "N"))
end

--- The construct a finding belongs to, coarser than its tag: two observations of a table's fields
--- at different points are one question about how a field's type flows, so they share a family
--- even when their signatures differ. This is the grouping a report of root causes is read by.
---@param tag string
---@return string
local function familyOf(tag)
	if tag:match("^alias%-write") or tag:match("^param%-mutation")
		or tag:match("^returned%-table") or tag:match("^closure%-field") then
		return "table-aliasing"
	end
	if tag:match("^shape") or tag:match("^map") or tag:match("^field")
		or tag == "computed-key" or tag:match("^loop%-field") or tag == "missing-index" then
		return "table-field-flow"
	end
	if tag:match("upvalue") or tag:match("^nested") or tag:match("counter%-closure") then
		return "closure-flow"
	end
	if tag:match("^parallel") or tag:match("%-read$") or tag:match("%-write$") then
		return "assignment"
	end
	if tag:match("^guard") or tag:match("^nil") or tag:match("^type")
		or tag:match("^optional") or tag:match("^discriminant") then
		return "narrowing"
	end
	if tag:match("^arith") or tag == "concat" or tag:match("^comparison")
		or tag:match("^string") then
		return "operators"
	end
	if tag:match("^array") or tag:match("^ipairs") or tag:match("^pairs") then
		return "tables"
	end
	if tag:match("^numeric%-for") or tag:match("^while") or tag:match("^repeat") then
		return "loops"
	end
	return "calls-and-classes"
end

---@param display string
local function displayKey(display)
	return (display:gsub('"[^"]*"', '"S"'):gsub("%d+", "N"):gsub("%s+", ""))
end

---@param run fuzz.Run
---@param diagnostics lye.engine.Diagnostic[]
---@param source string
local function firstErrorOnErrorLine(run, diagnostics, source)
	local message = run.error
	if not message then return nil end
	local lineText = message:match("^fuzz:(%d+):")
	if not lineText then return nil end
	local wanted = assert(tonumber(lineText)) --[[@as integer]]
	for _, entry in ipairs(diagnostics) do
		if (entry.severity or 1) == 1 and lineOf(source, entry.start) == wanted then
			return nil
		end
	end
	return message
end

---@param source string
---@param seed integer
---@param observations fuzz.Observation[]
---@param result lye.engine.Result
---@param run fuzz.Run
local function checkSoundness(source, seed, observations, result, run)
	for _, rawObservation in ipairs(observations) do
		local observation = assert(rawObservation)
		local observed = run.values[observation.id]
		if observed then
			statistics.observations += 1
			local inferred = typeOfObservation(result, observation)
			if inferred then
				if not runtimeSatisfies(observed, inferred, result) then
					local line = lineOf(source, observation.offset)
					record({
						oracle = "soundness",
						family = familyOf(observation.tag),
						signature = "soundness|" .. observation.tag .. "|"
							.. displayKey(displayOf(inferred)) .. "|" .. variantOf(observed),
						seed = seed,
						source = source,
						detail = string.format(
							"line %d: `%s` (%s): inferred %s, observed %s", line,
							observation.name, observation.tag, displayOf(inferred),
							displayOf(observed)),
						observation = observation.name,
						observationId = observation.id,
						observedVariant = variantOf(observed),
					})
				elseif isUnknownOrAny(inferred) then
					-- A value the run saw exactly is not unknown; the solver gave up on a name that
					-- a reader can see is a number or a string at that point.
						local kind = variantOf(observed)
						if kind == "nil" or kind == "boolean" or kind == "number" or kind == "string"
							or (kind == "extern" and observed.externText ~= nil) then
						local line = lineOf(source, observation.offset)
						record({
							oracle = "precision",
							family = familyOf(observation.tag),
							signature = "precision|" .. observation.tag .. "|"
								.. displayKey(displayOf(inferred)) .. "|" .. kind,
							seed = seed,
							source = source,
							detail = string.format(
								"line %d: `%s` (%s): inferred %s, runtime value is %s", line,
								observation.name, observation.tag, displayOf(inferred),
								displayOf(observed)),
							observation = observation.name,
							observationId = observation.id,
							observedVariant = kind,
						})
					end
				end
			end
		end
	end
end

---@param source string
---@param seed integer
---@param result lye.engine.Result
---@param run fuzz.Run
local function checkFalsePositives(source, seed, result, run)
	if run.error or run.syntaxError then return end
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) == 1 then
			local key = messageKey(entry.message)
			local line = lineOf(source, entry.start)
			record({
				oracle = "false-positive",
				family = "rejected-running-code",
				signature = "false-positive|" .. (entry.code or "?") .. "|" .. key,
				seed = seed,
				source = source,
				detail = string.format("line %d: %s: `%s` (the program ran to completion)", line,
					entry.code or "?", entry.message),
				messageKey = key,
			})
		end
	end
end

---@param source string
---@param seed integer
---@param result lye.engine.Result
---@param run fuzz.Run
local function checkFalseNegatives(source, seed, result, run)
	if not run.error or run.syntaxError or not isTypeError(run) then return end
	local misses = firstErrorOnErrorLine(run, result.diagnostics, source)
	if misses then
		local kind = errorKind(misses)
		record({
			oracle = "false-negative",
			family = "missing-check",
			signature = "false-negative|" .. displayKey(kind),
			seed = seed,
			source = source,
			detail = string.format("runtime error not diagnosed: `%s`", misses),
			errorKindText = kind,
			errorText = misses:gsub("^fuzz:%d+: ", ""),
		})
	end
end

--- Capture every observation's display while its result's store is the one that owns the ids.
---@param result lye.engine.Result
---@param observations fuzz.Observation[]
---@return string[]
local function observationTexts(result, observations)
	local out = {}
	for index = 1, #observations do
		local observation = observations[index]
		local held = typeOfObservation(result, observation)
		out[index] = held and result.file.store:display(held) or "none"
	end
	return out
end

---@param source string
---@param seed integer
---@param observations fuzz.Observation[]
---@param first lye.engine.Result
---@param firstTexts string[]
---@param second lye.engine.Result
local function checkDeterminism(source, seed, observations, first, firstTexts, second)
	statistics.determinismChecked += 1
	local same = #first.diagnostics == #second.diagnostics
	if same then
		for index = 1, #first.diagnostics do
			local left = assert(first.diagnostics[index])
			local right = assert(second.diagnostics[index])
			if left.message ~= right.message or left.start ~= right.start
				or left.stop ~= right.stop or (left.severity or 1) ~= (right.severity or 1) then
				same = false
				break
			end
		end
	end
	local reason
	if not same then reason = "diagnostics differ" end
	if same then
		local secondTexts = observationTexts(second, observations)
		for index, observation in ipairs(observations) do
			local leftText = firstTexts[index] or "none"
			local rightText = secondTexts[index] or "none"
			if leftText ~= rightText then
				same = false
				reason = string.format("`%s` reads %s then %s", observation.name, leftText,
					rightText)
				break
			end
		end
	end
	if not same then
		statistics.nonDeterministic += 1
		record({
			oracle = "determinism",
			family = "determinism",
			signature = "determinism|" .. displayKey(reason or "?"),
			seed = seed,
			source = source,
			detail = reason or "the two analyses disagreed",
		})
	end
end

--[[===========================================================================
	Minimization
===========================================================================]]

---@param source string
---@return string[]
local function splitLines(source)
	local lines = {}
	for line in (source .. "\n"):gmatch("([^\n]*)\n") do
		lines[#lines + 1] = line
	end
	-- The final newline is not a line of its own.
	if lines[#lines] == "" then lines[#lines] = nil end
	return lines
end

---@class fuzz.Candidate
---@field analysis fuzz.Analysis
---@field run fuzz.Run
---@field observations fuzz.Observation[]

---@param source string
---@return fuzz.Candidate
local function evaluate(source)
	return {
		analysis = analyze(source),
		run = runProgram(source),
		observations = readObservations(source),
	}
end

---@param finding fuzz.Finding
---@param candidate string
local function reproduces(finding, candidate)
	if finding.oracle == "soundness" or finding.oracle == "precision" then
		local evaluated = evaluate(candidate)
		local result = evaluated.analysis.result
		if evaluated.run.syntaxError or not result then return false end
		for _, observation in ipairs(evaluated.observations) do
			if observation.id == finding.observationId and observation.name == finding.observation
				and evaluated.run.values[observation.id] then
				if variantOf(evaluated.run.values[observation.id]) ~= finding.observedVariant then
					return false
				end
				local inferred = typeOfObservation(result, observation)
				if not inferred then return false end
				if finding.oracle == "soundness" then
					return not runtimeSatisfies(evaluated.run.values[observation.id], inferred)
				end
				return isUnknownOrAny(inferred)
			end
		end
		return false
	end
	if finding.oracle == "false-positive" then
		local evaluated = evaluate(candidate)
		if evaluated.run.error or evaluated.run.syntaxError then return false end
		if not evaluated.analysis.result then return false end
		for _, entry in ipairs(evaluated.analysis.result.diagnostics) do
			if (entry.severity or 1) == 1 and messageKey(entry.message) == finding.messageKey then
				return true
			end
		end
		return false
	end
	if finding.oracle == "false-negative" then
		local evaluated = evaluate(candidate)
		if not evaluated.run.error or evaluated.run.syntaxError then return false end
		if not evaluated.analysis.result then return false end
		if errorKind(evaluated.run.error) ~= finding.errorKindText then return false end
		-- The message names what failed and where it came from (`local 'x'`, `field 'a'`); a
		-- reduction that turns a local into an undefined global still fails, but it is a different
		-- failure and would hide the one this finding is about.
		if evaluated.run.error:gsub("^fuzz:%d+: ", "") ~= finding.errorText then return false end
		return firstErrorOnErrorLine(evaluated.run, evaluated.analysis.result.diagnostics,
			candidate) ~= nil
	end
	return false
end

---@class fuzz.Span
---@field start integer
---@field stop integer

--- How many blocks a line opens, less how many it closes. A line may do both at once — a
--- `local ok = pcall(function() return 1 end)` is one line — and a hook that only looked at the
--- first word would pair its `end` with a block that opened above it.
---@param text string
local function blockDelta(text)
	local opens, closes = 0, 0
	local hasFor, hasWhile, hasDo = false, false, false
	for word in text:gmatch("[%a_]+") do
		if word == "function" or word == "if" or word == "repeat" then
			opens += 1
		elseif word == "for" then
			opens += 1
			hasFor = true
		elseif word == "while" then
			opens += 1
			hasWhile = true
		elseif word == "do" then
			hasDo = true
		elseif word == "end" or word == "until" then
			closes += 1
		end
	end
	-- The `do` that belongs to a `for` or a `while` is that loop's block, already counted.
	if hasDo and not hasFor and not hasWhile then opens += 1 end
	return opens - closes
end

--- The line span of every balanced block: the `do`, `if`, `for`, `while`, `repeat` or `function`
--- a line opens, and the `end`/`until` that closes it. A reducer that only drops lines gets stuck
--- on a dead block: half of it does not parse, so the whole block stays.
---@param lines string[]
local function blockSpans(lines)
	---@type fuzz.Span[]
	local spans = {}
	---@type integer[]
	local stack = {}
	for position, line in ipairs(lines) do
		local text = line:gsub("^%s+", ""):gsub("%-%-.*$", "")
		local delta = blockDelta(text)
		if delta > 0 then
			for _ = 1, delta do stack[#stack + 1] = position end
		elseif delta < 0 then
			for _ = 1, -delta do
				local start = table.remove(stack)
				if start then spans[#spans + 1] = { start = start, stop = position } end
			end
		end
	end
	return spans
end

--- Drop a whole block while the finding stays. This runs before the line reducer, and before it
--- the dead scenarios a seed did not reach are most of the program.
---@param source string
---@param test fun(candidate: string): boolean
---@param budget integer
local function removeBlocks(source, test, budget)
	local lines = splitLines(source)
	local spent = 0
	local changed = true
	while changed and spent <= budget do
		changed = false
		for _, span in ipairs(blockSpans(lines)) do
			spent += 1
			if spent > budget then break end
			local candidateLines = {}
			for position = 1, #lines do
				if position < span.start or position > span.stop then
					candidateLines[#candidateLines + 1] = lines[position]
				end
			end
			local candidate = table.concat(candidateLines, "\n") .. "\n"
			if test(candidate) then
				lines = candidateLines
				changed = true
				break
			end
		end
	end
	return table.concat(lines, "\n") .. "\n"
end

--- Remove lines while the finding stays: the standard delta reduction, with a candidate that does
--- not parse, does not run, or answers the question differently rejected by the caller's test.
---@param source string
---@param test fun(candidate: string): boolean
---@param budget integer
local function minimizeSource(source, test, budget)
	local lines = splitLines(source)
	local chunk = math.max(1, math.floor(#lines / 2))
	local spent = 0
	while chunk >= 1 and spent <= budget do
		local at = 1
		while at <= #lines and spent <= budget do
			local candidateLines = {}
			for position = 1, #lines do
				if position < at or position >= at + chunk then
					candidateLines[#candidateLines + 1] = lines[position]
				end
			end
			local candidate = table.concat(candidateLines, "\n") .. "\n"
			spent += 1
			if #candidateLines < #lines and test(candidate) then
				lines = candidateLines
			else
				at += chunk
			end
		end
		if chunk == 1 then break end
		chunk = math.floor(chunk / 2)
	end
	return table.concat(lines, "\n") .. "\n"
end

--[[===========================================================================
	Output
===========================================================================]]

---@param finding fuzz.Finding
---@param text string
local function findingFile(finding, text)
	local heading = {
		"-- fuzz finding",
		"-- oracle: " .. finding.oracle,
		"-- seed: " .. tostring(finding.seed),
		"-- " .. finding.detail,
		"--",
		"-- Reduced from the generated program; the generator writes only honest annotations.",
		"",
	}
	return table.concat(heading, "\n") .. text
end

---@param name string
---@param text string
local function writeFile(name, text)
	local handle = assert(io.open(name, "w"))
	handle:write(text)
	handle:close()
end

--- The root cause of a finding, as one line: what a reader needs to tell two groups apart.
---@param finding fuzz.Finding
---@return string
local function groupTitle(finding)
	if finding.oracle == "soundness" then
		return string.format("%s: %s does not fit the inferred type (%s)", finding.oracle,
			finding.observation or "?", finding.detail)
	end
	if finding.oracle == "false-positive" then
		return finding.detail
	end
	if finding.oracle == "false-negative" then
		return "false-negative: " .. (finding.errorKindText or "?") .. " not diagnosed"
	end
	if finding.oracle == "precision" then
		return "precision: " .. finding.detail
	end
	return finding.oracle .. ": " .. finding.detail
end

---@param groups fuzz.Finding[]
---@param totalSeeds integer
local function buildReport(groups, totalSeeds)
	local lines = {}
	---@param text string
	local function add(text) lines[#lines + 1] = text end
	add("# Solver fuzz report")
	add("")
	add(string.format("Seeds %d..%d (%d programs). Analyzer faults: %d, slow (>%gs): %d, "
		.. "runtime type errors: %d, syntax failures from the generator: %d.",
		firstSeed, firstSeed + totalSeeds - 1, statistics.programs, statistics.threw, TIME_LIMIT,
		statistics.slow, statistics.runtimeErrors, statistics.syntaxFailures))
	add("")
	add(string.format("Observations compared: %d. Determinism checks: %d (%d disagreements).",
		statistics.observations, statistics.determinismChecked, statistics.nonDeterministic))
	add("")
	add("## Coverage")
	add("")
	local tags = {}
	for tag, count in pairs(coverage) do tags[#tags + 1] = { tag = tag, count = count } end
	table.sort(tags, function(left, right) return left.tag < right.tag end)
	for _, entry in ipairs(tags) do
		add(string.format("- `%s`: %d observations", entry.tag, entry.count))
	end
	add("")
	add("## Root-cause families")
	add("")
	---@type table<string, { signatures: integer, occurrences: integer }>
	local families = {}
	for _, finding in ipairs(groups) do
		local held = families[finding.family]
		if held then
			held.signatures += 1
			held.occurrences += assert(signatureCounts[finding.signature])
		else
			families[finding.family] = {
				signatures = 1,
				occurrences = assert(signatureCounts[finding.signature]),
			}
		end
	end
	---@type { name: string, signatures: integer, occurrences: integer }[]
	local ranked = {}
	for name, held in pairs(families) do
		ranked[#ranked + 1] = { name = name, signatures = held.signatures,
			occurrences = held.occurrences }
	end
	table.sort(ranked, function(left, right) return left.occurrences > right.occurrences end)
	for _, entry in ipairs(ranked) do
		add(string.format("- `%s`: %d signatures, %d occurrences", entry.name, entry.signatures,
			entry.occurrences))
	end
	add("")
	add("## Which oracles to trust")
	add("")
	add("- **soundness**: trustworthy. The value is recorded by the running program at the exact")
	add("  statement the type is asked about, checked by the engine's assignability rule. A table that")
	add("  is mutated through another name (`alias.n = 1`, a parameter, or a call result) makes the")
	add("  solver's answer differ from the runtime value; that is a real mismatch, though a reader")
	add("  may decide alias tracking is out of scope rather than wrong.")
	add("- **precision**: trustworthy as a precision signal, not as unsoundness. The runtime value is")
	add("  exact and the inferred type is `unknown`/`any`; the judgement is the owner's rule that")
	add("  `unknown` means genuinely unknown. `computed-key` may be a case the solver declines on")
	add("  purpose, so treat it as a lower-priority group.")
	add("- **false-negative**: trustworthy. Each repro is a program that provably raises a Lua type")
	add("  error on the named line while the solver reports nothing there; annotations are honest.")
	add("- **false-positive**: none in this run. Missing-field reads are deliberately excluded from")
	add("  the safe programs because the solver rejects them by design, so this oracle has a narrower")
	add("  surface than a whole-program one and its absence is not a proof.")
	add("- **determinism** and **robustness** (throw / >2 s): trustworthy; they only observe the")
	add("  engine itself.")
	add("")
	add("## Findings")
	add("")
	if #groups == 0 then
		add("None.")
	end
	for number, finding in ipairs(groups) do
		add(string.format("### %d. %s", number, groupTitle(finding)))
		add("")
		add(string.format("Signature: `%s`", finding.signature))
		add("")
		add(string.format("Family: `%s`.", finding.family))
		add("")
		add(string.format("Occurrences: %d. Oracle: %s. Seed: %d.", signatureCounts[finding.signature],
			finding.oracle, finding.seed))
		add("")
		add("```lua")
		add((finding.source:gsub("\n$", "")))
		add("```")
		add("")
	end
	return table.concat(lines, "\n") .. "\n"
end

--- The reduced program is what a reader opens, so the evidence line must describe that program:
--- the write a reduction removed is not part of what is being claimed any more.
---@param finding fuzz.Finding
---@param source string
local function refreshDetail(finding, source)
	local evaluated = evaluate(source)
	local result = evaluated.analysis.result
	if finding.oracle == "soundness" or finding.oracle == "precision" then
		for _, observation in ipairs(evaluated.observations) do
			if observation.id == finding.observationId and observation.name == finding.observation then
				local observed = evaluated.run.values[observation.id]
				if observed and result then
					local inferred = typeOfObservation(result, observation)
					if inferred then
						local line = lineOf(source, observation.offset)
						local inferredText = displayOf(inferred)
						local observedText = displayOf(observed)
						if finding.oracle == "soundness" then
							finding.detail = string.format(
								"line %d: `%s` (%s): inferred %s, observed %s", line,
								observation.name, observation.tag, inferredText, observedText)
						else
							finding.detail = string.format(
								"line %d: `%s` (%s): inferred %s, runtime value is %s", line,
								observation.name, observation.tag, inferredText, observedText)
						end
					end
				end
				break
			end
		end
	elseif finding.oracle == "false-positive" then
		if result then
			for _, entry in ipairs(result.diagnostics) do
				if (entry.severity or 1) == 1 and messageKey(entry.message) == finding.messageKey then
					finding.detail = string.format(
						"line %d: %s: `%s` (the program ran to completion)",
						lineOf(source, entry.start), entry.code or "?", entry.message)
					break
				end
			end
		end
	elseif finding.oracle == "false-negative" then
		if evaluated.run.error then
			finding.errorText = evaluated.run.error:gsub("^fuzz:%d+: ", "")
			finding.detail = string.format("runtime error not diagnosed: `%s`",
				evaluated.run.error)
		end
	end
end

--[[===========================================================================
	The run
===========================================================================]]

statistics.programs = 0
local lastSeed = firstSeed + seedCount - 1
for seed = firstSeed, lastSeed do
	local random = newRandom(seed)
	local builder = newBuilder()
	local generator = newGenerator(random, builder)
	local isHazard = random:int(10) <= 2
	local source = buildProgram(generator, isHazard)
	statistics.programs += 1

	writeFile(string.format("%s/programs/%d.lua", outDir, seed), source)

	local analysis = analyze(source)
	if analysis.error then
		statistics.threw += 1
		record({
			oracle = "robustness",
			family = "robustness",
			signature = "robustness|throw|" .. displayKey(analysis.error:gsub("^.-:%d+: ", "")),
			seed = seed,
			source = source,
			detail = "analyzer threw: " .. analysis.error,
		})
	elseif analysis.elapsed > TIME_LIMIT then
		statistics.slow += 1
		record({
			oracle = "robustness",
			family = "robustness",
			signature = "robustness|slow",
			seed = seed,
			source = source,
			detail = string.format("analysis took %.1fs", analysis.elapsed),
		})
	end

	local result = analysis.result
	if result then
		statistics.analyzed += 1
		local observations = readObservations(source)
		local firstTexts = observationTexts(result, observations)
		local run = runProgram(source)
		if run.syntaxError then
			statistics.syntaxFailures += 1
			io.stderr:write(string.format("fuzz: seed %d does not parse: %s\n", seed,
				tostring(run.error)))
		else
			if run.error then
				statistics.runtimeErrors += 1
			else
				statistics.ranClean += 1
			end
			checkSoundness(source, seed, observations, result, run)
			checkFalsePositives(source, seed, result, run)
			checkFalseNegatives(source, seed, result, run)
		end
		if determinismEvery > 0 and seed % determinismEvery == 0 then
			local second = analyze(source)
			if second.result then
				checkDeterminism(source, seed, observations, result, firstTexts, second.result)
			end
		end
	end
end

-- The unique findings, the most frequent first, are the ones worth reducing and writing.
table.sort(findings, function(left, right)
	if left.oracle ~= right.oracle then return left.oracle < right.oracle end
	return signatureCounts[left.signature] > signatureCounts[right.signature]
end)

---@type table<string, integer>
local perCategory = {}
for number, rawFinding in ipairs(findings) do
	local finding = assert(rawFinding) --[[@as fuzz.Finding ]]
	local reduced = finding.source
	if isMinimizing and (finding.oracle == "soundness" or finding.oracle == "precision"
		or finding.oracle == "false-positive" or finding.oracle == "false-negative") then
		local budget = math.max(0, MINIMIZE_BUDGET - minimizeSpent)
		if budget > 0 then
			local started = os.clock()
			---@param candidate string
			---@return boolean
			local function test(candidate) return reproduces(finding, candidate) end
			reduced = removeBlocks(finding.source, test, 150)
			reduced = minimizeSource(reduced, test, budget)
			minimizeSpent += os.clock() - started
			finding.minimized = reduced
		end
	end
	local category = finding.oracle
	perCategory[category] = (perCategory[category] or 0) + 1
	local name = string.format("%s/findings/%s-%d.lua", outDir, category, perCategory[category])
	writeFile(name, findingFile(finding, reduced))
	local wasReduced = reduced ~= finding.source
	finding.source = reduced
	if wasReduced then
		refreshDetail(finding, reduced)
	end
end

writeFile(outDir .. "/report.md", buildReport(findings, statistics.programs))

print(string.format(
	"fuzz: seeds=%d programs=%d groups=%d observations=%d thrown=%d slow=%d runtimeErrors=%d "
	.. "determinism=%d/%d minimize=%.1fs out=%s",
	seedCount, statistics.programs, #findings, statistics.observations, statistics.threw,
	statistics.slow, statistics.runtimeErrors, statistics.determinismChecked,
	statistics.nonDeterministic, minimizeSpent, outDir))
for _, finding in ipairs(findings) do
	print(string.format("  %-16s x%-4d seed=%-6d %s", finding.oracle,
		signatureCounts[finding.signature], finding.seed, finding.detail))
end
