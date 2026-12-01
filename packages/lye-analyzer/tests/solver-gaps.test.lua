--[[
	Programs the solver answered with a type the code never had.

	Each test is a small program whose annotations are right: the checker reported something that
	is not there, or read a value as the one another declaration promised.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local URI = "file:///tmp/solver-gaps.lua"

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))

---@param path string
local function readFile(path)
	local handle = assert(io.open(path, "rb"))
	local text = handle:read("*a")
	handle:close()
	return text
end

--- The table library the checker really ships, so `table.insert` is the declaration a program uses.
local TABLE_DEFS = lye.prelude({
	table = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/table.d.lua"),
})

--- The basic definitions the checker ships, so a program reads `assert` through its real predicate.
local BASIC_DEFS = lye.prelude({
	basic = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/basic.d.lua"),
})

--- The ffi definitions the checker ships, so a `ffi.cdef` declaration is read through the same
--- classes a reader of the standard library gets.
--- The io library the checker ships: a file's formats and the seek method are LuaJIT's.
local IO_DEFS = lye.prelude({
	io = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/io.d.lua"),
})

local FFI_DEFS = lye.prelude({
	ffi = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/ffi.d.lua"),
})

--- The ffi and string.buffer definitions together: a buffer method names an ffi pointer, so the
--- class has to be built with the ffi definitions merged, whichever file is read first.
local BUFFER_DEFS = lye.prelude({
	ffi = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/ffi.d.lua"),
	buffer = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/string.buffer.d.lua"),
})

--- The few library declarations the flow tests call: a guard proves something about a read the
--- statement after it makes, and those reads are `string` methods and the iteration functions.
local STDLIB = lye.prelude({
	defs = table.concat({
		"---@class integer: number\n",
		"---@class stringlib\n",
		"---@field match fun(s: string|number, pattern: string|number, init?: integer): string?\n",
		"---@field sub fun(s: string, i: integer, j?: integer): string\n",
		"---@field rep fun(s: string, n: integer, sep?: string): string\n",
		"string = {}\n",
		"function ipairs<T>(t: T[]): fun(t: T[]): integer, T end\n",
		"function pairs<K, V>(t: table<K, V>): fun(t: table<K, V>): K, V end\n",
		"function next<K, V>(t: table<K, V>): K?, V? end\n",
		"function print(...: any) end\n",
		"---@param f function\n",
		"---@param ... any\n",
		"---@return boolean success\n",
		"---@return any result\n",
		"function pcall(f, ...) end\n",
	}, ""),
})

---@param source string
---@param prepared lye.analyzer.Prelude?
---@param modules (fun(name: string): lye.Type?)?
local function analyze(source, prepared, modules)
	local result = lye.analyze(source, prepared, nil, modules, nil, nil, nil, nil, nil, nil,
		{ uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global")
			and entry.code ~= "no-any" and entry.code ~= "plain-table" then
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
---@return string? type
local function typeOf(result, name)
	local types = require("lye-doc.type")
	---@type lye.analyzer.Variable?
	local found
	for _, variable in ipairs(result.variables) do
		if variable.name == name then found = variable end
	end
	return found and types.display(lye.typeAt(result, found, #result.parser.source))
end

test.it("checks a local function against the sibling-scoped declaration it is written in", function()
	-- Two sibling functions each declare `add`, with different parameter lists. `signatures` kept
	-- one record per name, so the later `add` answered the earlier call and its arity was wrong.
	local result = analyze([[
local function corpus()
	---@param name string
	---@param text string
	---@param uri string
	local function add(name, text, uri) return name .. text .. uri end
	add("a", "b", "c")
end
local function dump()
	---@param key string
	---@param value unknown
	local function add(key, value) return key, value end
	add("k", 1)
end
return corpus, dump
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("types a compound assignment as the operator's result", function()
	-- `i += suffixLength` stores `i + suffixLength`. The parser records only the right side as
	-- the assignment's value, so the name was given the literal `3` and the function promised to
	-- return it: `fn(any) -> 3` where `i = i + suffixLength` reads `fn(any) -> number`.
	local result = analyze([[
local function scan(i)
	local suffixLength = 3
	i += suffixLength
	return i
end
return scan
]])
	test.equal(typeOf(result, "scan"), "fn(number) -> number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not give a later function's return a constant's literal", function()
	-- `C.__index = C` changes the order the first typing round reaches these names. The loop body
	-- `at = at + BLOCK` folded to the literal `4096` in that round, and the declared return — a
	-- placeholder the body's answer is promoted into — kept it, though the body's answer is the
	-- number the loop leaves. Without the metatable write the same program was clean.
	local result = analyze([[
local C = {}
C.__index = C
local BLOCK = 4096
---@param a string
---@param b string
local function commonPrefix(a, b)
	local limit = math.min(#a, #b)
	local at = 0
	while at + BLOCK <= limit and a:sub(at + 1, at + BLOCK) == b:sub(at + 1, at + BLOCK) do at = at + BLOCK end
	return at
end
return commonPrefix("a", "b"), C
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "commonPrefix"), "fn(string, string) -> number")
end)

test.it("keeps a narrowed optional parameter's value in a loop with a compound step", function()
	-- `index -= 1` reads `index` before the statement's write. Reading it just before the
	-- statement joined the loop's back edge, which carries this very write: the value depended on
	-- itself, never settled, and every name it reached read as `unknown`. The statement's own
	-- target is a read inside the write, exactly as the right side of `index = index - 1` is.
	local result = analyze([[
---@param limit integer?
---@return integer?
local function count(limit)
	if not limit then return nil end
	local total, index = nil, limit - 1
	while index >= 0 do
		total = index
		index -= 1
	end
	return total
end
return count
]])
	test.equal(typeOf(result, "index"), "number")
	-- `total` starts nil and the loop may run zero times, so the value it holds is optional.
	test.equal(typeOf(result, "total"), "number?")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("types arithmetic on a number-or-string like the explicit assignment", function()
	-- `spanFrom += delta` where `spanFrom` came from a `(number|string)[]` element. Lua converts
	-- a numeric string and the sum is a number, never a string, so the compound form must agree
	-- with `spanFrom = spanFrom + delta` and answer `number` rather than `unknown`.
	local template = [[
---@param spans (number|string)[]
---@param delta number
local function shift(spans, delta)
	local spanFrom = spans[1]
	%s
	return spanFrom
end
return shift
]]
	local compound = analyze(string.format(template, "spanFrom += delta"))
	local plain = analyze(string.format(template, "spanFrom = spanFrom + delta"))
	test.equal(typeOf(compound, "shift"), "fn((number|string)[], number) -> number")
	test.equal(typeOf(plain, "shift"), "fn((number|string)[], number) -> number")
end)

--- The definitions a raising body is written against: `error` cannot come back, which is what
--- makes a body that ends in it a body that never hands a value back.
local definitions = table.concat({
	"---@param message any\n",
	"---@param level integer?\n",
	"---@return never\n",
	"function error(message, level) end\n",
	"---@generic T\n",
	"---@param value T\n",
	"---@param metatable any\n",
	"---@return T\n",
	"function setmetatable(value, metatable) end\n",
}, "")
local prelude = lye.prelude({ basic = definitions })

test.it("narrows a value after a call whose own body always raises", function()
	-- `error(...)` as the last line of a body is a body that cannot come back, and a call to it is
	-- a `never` call even though the declaration writes no `---@return`. A guard that ends in one
	-- therefore proves the name it tested for the rest of the block.
	local result = analyze([[
local function raise(msg)
	error(msg, 0)
end

local function stop(msg)
	raise(msg)
end

---@param x string?
local function f(x)
	if not x then stop("no value") end
	local shown = x
	return shown:rep(2)
end
return f
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "shown"), "string")
end)

test.it("does not read a body that can return as a call that never comes back", function()
	-- Only one path raises, so the call returns on the other one and the guard proves nothing.
	local result = analyze([[
local function maybe(c)
	if c then error("x") end
	return 1
end

---@param x string?
local function f(x)
	if not x then maybe(true) end
	return x:rep(2)
end
return f
]], prelude)
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(result.diagnostics[1].message:match("may be nil"), messages(result))
end)

test.it("reads a call through another file's function as never", function()
	-- The body is in the module, so the callee's type is the only place the answer lives. A guard
	-- that ends in the call still narrows the name for the rest of the block, and a statement
	-- after the call cannot run.
	local module = lye.analyze([[
local M = {}

---@param msg string
function M.raise(msg)
	error(msg, 0)
end

return M
]], prelude, nil, nil, nil, nil, true, nil, nil, nil, { uri = "file:///tmp/solver-gaps-module.lua" })
	local consumer = analyze([[
local M = require("gap-module")

---@param x string?
local function f(x)
	if not x then M.raise("no value") end
	local shown = x
	return shown:rep(2)
end

local function g()
	M.raise("stop")
	local dead = 1
	return dead
end

return f, g
]], prelude, function() return module.module end)
	test.equal(#consumer.diagnostics, 1, messages(consumer))
	test.truthy(consumer.diagnostics[1].message:match("M%.raise never returns"), messages(consumer))
	test.equal(typeOf(consumer, "shown"), "string")
end)

test.it("reads a field the constructor assigns as the value it stores", function()
	-- Every instance the constructor makes has the field by the time it is handed out, so a
	-- method that reads it has the value, not `value|nil`. `Box.__index = Box` makes the write
	-- through `made` describe the class.
	local result = analyze([[
---@class Box
local Box = {}
Box.__index = Box

---@param n number
function Box.new(n)
	local made = setmetatable({}, Box)
	made.n = n
	return made
end

function Box:twice()
	local shown = self.n
	return shown * 2
end

---@param box Box
local function read(box)
	local fromBox = box.n
	return fromBox
end
return Box, read
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "shown"), "number")
	test.equal(typeOf(result, "fromBox"), "number")
end)

test.it("keeps a field a method assigns optional", function()
	-- Nothing says an instance passed in went through the constructor, and a method that assigns
	-- the field may not have run: the read is the value or nil.
	local result = analyze([[
---@class Box
local Box = {}
Box.__index = Box

---@param n number
function Box:set(n) self.n = n end

---@param box Box
local function read(box)
	local shown = box.n
	return shown
end
return read, Box
]], prelude)
	test.equal(typeOf(result, "shown"), "number?")
end)

test.it("keeps a constructor's field optional when a method can also write it", function()
	-- The constructor gives it, but a write elsewhere means a value of the class may be built
	-- another way: the field stays optional rather than claiming every instance has it.
	local result = analyze([[
---@class Box
local Box = {}
Box.__index = Box

function Box.new()
	local made = setmetatable({}, Box)
	made.n = 1
	return made
end

function Box:reset() self.n = 2 end

---@param box Box
local function read(box)
	local shown = box.n
	return shown
end
return read, Box
]], prelude)
	test.equal(typeOf(result, "shown"), "number?")
end)

test.it("keeps a field written conditionally at module level optional", function()
	-- The write is at module level but under a branch, so a value of the class may be read
	-- without it. (The original form wrote it unconditionally, which the definite-field rule
	-- below makes `string`; keeping the branch preserves what this test is about.)
	local result = analyze([[
---@class Config
local Config = {}
local enabled = false
if enabled then Config.version = "1" end

---@param config Config
local function read(config)
	local shown = config.version
	return shown
end
return read, Config
]], prelude)
	test.equal(typeOf(result, "shown"), "string?")
end)

test.it("types a loop over a table another module annotated", function()
	-- `---@type string[] M.list = {}` is the field's contract. The table the literal built only
	-- knows `table`, and a reader in another file had an `unknown` element for that reason.
	local module = lye.analyze([[
local M = {}
---@type table<string, string>
M.map = {}
---@type string[]
M.list = {}
return M
]], prelude, nil, nil, nil, nil, true, nil, nil, nil, { uri = "file:///tmp/solver-gaps-module-b.lua" })
	local consumer = analyze([[
local mod = require("gap-module-b")
local function use()
	for _, v in ipairs(mod.list) do
		local shown = v
		print(shown:sub(1, 1))
	end
	for k, v in pairs(mod.map) do print(k, v:sub(1, 1)) end
end
return use
]], prelude, function() return module.module end)
	test.equal(#consumer.diagnostics, 0, messages(consumer))
	test.equal(typeOf(consumer, "shown"), "string")
end)

test.it("types the second result of another module's function", function()
	local module = lye.analyze([[
local M = {}
---@return boolean?
---@return string?
function M.two() return nil, nil end
return M
]], prelude, nil, nil, nil, nil, true, nil, nil, nil, { uri = "file:///tmp/solver-gaps-module-d.lua" })
	local consumer = analyze([[
local mod = require("gap-module-d")
local function use()
	local ok, err = mod.two()
	local shown = err
	return ok, shown
end
return use
]], prelude, function() return module.module end)
	test.equal(#consumer.diagnostics, 0, messages(consumer))
	test.equal(typeOf(consumer, "shown"), "string?")
end)

test.it("gives an accumulator the element type of what it is given", function()
	-- `local out = {}` has no shape of its own. Every value it is given through `table.insert` or
	-- `out[#out + 1]` is what a later `ipairs` hands a reader, and what `out[i]` is.
	local result = analyze([[
local function words()
	local inserted = {}
	table.insert(inserted, "a")
	local appended = {}
	appended[#appended + 1] = "b"
	local firstInserted = inserted[1]
	local firstAppended = appended[1]
	for _, held in ipairs(inserted) do local size = #held end
	for _, held in ipairs(appended) do local size = #held end
	return firstInserted, firstAppended
end
return words
]], TABLE_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "firstInserted"), "string")
	test.equal(typeOf(result, "firstAppended"), "string")
end)

test.it("reads a captured name as the enclosing function left it when the closure is created", function()
	-- `sleep` is declared without an initializer and assigned before `go` exists. A read inside a
	-- closure used to start from the declaration again, so it was `nil` no matter what the
	-- enclosing function had already stored — but nothing writes the name after the closure is
	-- created, so the value it was created with is the value it still holds when it runs.
	local result = analyze([[
local sleep
sleep = function(ms) end

local function go()
	sleep(1)
end
return go
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a narrowed parameter in a closure the enclosing function creates", function()
	-- `opts = opts or {}` is the enclosing function's flow, and `inner` is created after it.
	local result = analyze([[
---@class Opts
---@field size number

---@param opts Opts?
local function run(opts)
	opts = opts or {}
	local function inner()
		return opts.size
	end
	return inner
end
return run
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("lets a closure read a guard that holds where the closure is created", function()
	-- The closure is written in the `then` branch, so the guard that proved `name` is a string
	-- holds when the closure is made.
	local result = analyze([[
---@param name string?
local function make(name)
	if not name then return nil end
	return function()
		return name:upper()
	end
end
return make
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a closure's uninitialized upvalue as its writes, not as nil", function()
	-- The closure can only run after the assignment in practice and, as in TypeScript, a closure
	-- is not given a use-before-assignment error: an uninitialized declaration contributes no nil
	-- once the name has a write, so the callable is what the closure reads.
	local result = analyze([[
local sleep
local function go()
	sleep(1)
end
sleep = function(ms) end
return go
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a forward-declared local from the function written later", function()
	-- `function dropSorted` is sugar for `dropSorted = function`, so it writes the local that is
	-- in scope rather than declaring a global. The callback written above it reads that write.
	local result = analyze([[
local dropSorted
local function use()
	dropSorted(1)
end
function dropSorted(n)
	return n
end
return use
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not read a closure as a name another closure writes", function()
	-- `reset` can run at any time after `go` is created, so the enclosing state is not what a
	-- read of `sleep` may see.
	local result = analyze([[
local sleep
sleep = function(ms) end
local function reset()
	sleep = nil
end
local function go()
	sleep(1)
end
return go, reset
]])
	test.truthy(#result.diagnostics > 0, messages(result))
end)

test.it("grows an empty table through a generic list parameter", function()
	-- `table.insert(x, 5)` is `push(x, 5)` for `---@generic T ---@param list T[]`: the list has no
	-- element type until the call binds one, and the value is what it binds.
	local result = analyze([[
local x = {}
table.insert(x, 5)
local z = x
return z
]], TABLE_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "z"), "number[]")
end)

test.it("grows an empty table through the three-argument insert", function()
	local result = analyze([[
local x = {}
table.insert(x, 1, "a")
local z = x
return z
]], TABLE_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "z"), "string[]")
end)

test.it("grows an empty table through a user function written with a generic", function()
	-- Nothing about the name `push` is special: the declaration's own variable is what the call
	-- binds, and the empty list takes the element type the value gave it.
	local result = analyze([[
---@generic T
---@param list T[]
---@param value T
local function push(list, value) end
local x = {}
push(x, 5)
local z = x
return z
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "z"), "number[]")
end)

test.it("reports a value the list's own element type does not accept", function()
	-- The list knows its element type; the call binding `T` from both arguments must not widen it.
	local result = analyze([[
---@type number[]
local xs = {}
table.insert(xs, "a")
return xs
]], TABLE_DEFS)
	test.equal(1, #result.diagnostics, messages(result))
	test.truthy(result.diagnostics[1].message:match("expects number, got"), messages(result))
end)

test.it("narrows an elseif after a clause that `break` leaves", function()
	-- The elseif is tested only when the first clause failed, so the guard that ends in `break`
	-- proves the name for the test as well as for the code past the `if`.
	local result = analyze([[
---@param readByte fun(): string?
local function f(readByte)
	while true do
		local ch = readByte()
		if ch == nil then
			break
		elseif ch:match("%d") then
			return ch
		end
	end
end
return f
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows an elseif after a clause that `return`s", function()
	local result = analyze([[
---@param p string?
local function f(p)
	if p == nil then
		return nil
	elseif p:match("^https?://") then
		return p
	end
end
return f
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows past a `goto` guard", function()
	-- `goto continue` leaves the rest of the body, so the statement after the `if` only runs
	-- when the condition was false.
	local result = analyze([[
---@class Stat
---@field size number

---@param stat Stat?
local function f(stat)
	local hasChanged = false
	for _ = 1, 3 do
		if not stat then goto continue end
		hasChanged = stat.size > 0
		::continue::
	end
	return hasChanged
end
return f
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows a bracket index after a nil guard", function()
	-- `u["finish"]` names the same field `u.finish` does, so a guard on one narrows the other.
	local result = analyze([[
---@class U
---@field start number
---@field finish number?

---@param units U[]
local function f(units)
	for _, u in ipairs(units) do
		if u["finish"] ~= nil then
			return u["finish"] - u.start
		end
	end
end
return f
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a name non-nil through a disjunction of conjunctions", function()
	-- Both sides of the `or` require `c`, so the branch holds a `c` whichever side was true.
	local result = analyze([[
---@class C
---@field dir string?
---@field kind string?

---@return C?
local function content() end

local function f()
	local c = content()
	if (c and c.dir) or (c and c.kind == "clone") then
		if c.kind ~= "clone" then
			return c.dir
		end
	end
end
return f
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("types a function literal by the callable a local declares", function()
	-- The declared type is the only signature the body will ever be called with, so its
	-- parameters are what the annotation says rather than `any`.
	local result = analyze([[
---@type fun(at: integer, statementStart: integer): integer
local valueText
valueText = function(at, statementStart)
	at = at + 1
	return statementStart
end
return valueText
]])
	test.equal(#result.diagnostics, 0, messages(result))
	-- `integer` is a number's name in a display: what matters is that neither is `any`.
	test.equal(typeOf(result, "statementStart"), "number")
	test.equal(typeOf(result, "at"), "number")
end)

test.it("keeps the fields a table literal gives a declared class value", function()
	-- The literal a value is built from writes every key it names. A class does not list the
	-- extra keys, but they are the value's, exactly as a later `s.token = "t"` makes them.
	local result = analyze([[
---@class S
---@field batch string
---@field pending table<string, integer>

---@type S
local s = { batch = "b", pending = {}, token = "t", parts = 0 }

print(s.batch)
print(s.token)
print(s.parts)
return s
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a literal key of a map with the dot syntax", function()
	-- `t.k` is `t["k"]`, and a map keyed by the literal types that name `k` holds the value for it.
	local result = analyze([[
---@alias Color
--- | "reset"
--- | "red"

---@type table<Color, string>
local colors = { reset = "a", red = "b" }

local a = colors.reset
local b = colors["reset"]
return a, b
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "a"), "string")
	test.equal(typeOf(result, "b"), "string")
end)

test.it("compares two classes with one name by their shape", function()
	-- Two packages may declare a class with the same name. They are one class only when the
	-- fields say so: the name alone does not make a class without the target's field fit it.
	local types = require("lye-doc.type")
	local wanted = types.classType("Same")
	wanted:setField("x", types.NUMBER)
	local missing = types.classType("Same")
	missing:setField("y", types.STRING)
	test.falsy(types.satisfies(missing, wanted), "a class without x is not Same")
	local twin = types.classType("Same")
	twin:setField("x", types.NUMBER)
	test.truthy(types.satisfies(twin, wanted), "the same fields are the same class")
end)

test.it("merges two definitions that declare the same class", function()
	-- A class may be declared more than once: a build declares the part it uses, and the library
	-- it links declares the rest. Both field sets are the class.
	local prepared = lye.prelude({
		min = "---@class Dup\n---@field load fun(self: Dup, code: string): string\nlocal A = {}\n",
		full = "---@class Dup\n---@field L number?\n---@field eval fun(self: Dup, code: string): string\nlocal B = {}\n",
	})
	local result = analyze([[
---@param s Dup
local function use(s)
	return s.load, s.L, s.eval
end
return use
]], prepared)
	test.equal(#result.diagnostics, 0, messages(result))
end)

-- ---------------------------------------------------------------------------------------------
-- Correlated multiple results, class-table fields, nested field paths, grouped guards and
-- branches that raise. Each of these is a program whose annotations are right and whose reads
-- the checker answered with a nil nobody wrote.

--- The shipped string declarations, so `find` and `match` are the functions a program really calls.
local STRING_DEFS = lye.prelude({
	string = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/string.d.lua"),
})

test.it("narrows the sibling of a guarded result even when the call declares its returns", function()
	-- `decode` writes two answers: the list, and nil with a message. The `---@return` line is the
	-- promise a caller reads, but the answers are what the body gives, and one answer says `err`
	-- is the string where `ok` is nil.
	local result = analyze([[
---@param flag boolean
---@return string[]?, string?
local function decode(flag)
	if flag then return { "a" } end
	return nil, "boom"
end
local function load(flag)
	local ok, err = decode(flag)
	if not ok then
		error("decode failed: " .. err)
	end
	local size = #ok
	return size
end
return load
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("correlates a multi-value assignment the same way", function()
	local result = analyze([[
---@param flag boolean
---@return string[]?, string?
local function decode(flag)
	if flag then return { "a" } end
	return nil, "boom"
end
local function load(flag)
	local ok, err
	ok, err = decode(flag)
	if not ok then
		error("decode failed: " .. err)
	end
	return #ok
end
return load
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps an unguarded find's end optional", function()
	local result = analyze([[
local function f(s)
	local i, e = s:find("x")
	return e + 1
end
return f
]], STRING_DEFS)
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(result.diagnostics[1].message:match("may be nil"), messages(result))
end)

test.it("keeps a declared result list when the body gives its values together", function()
	-- `parts` gives all three or none. There is no value-or-error answer for a condition on one
	-- name to select among, so the declared optional types stay what the other names read — a
	-- body answer is never allowed to replace the contract.
	local result = analyze([[
---@return string?, string?, string?
local function parts(text)
	local a, b = text:match("^(%w+):(%w+)$")
	if not a then return nil end
	return a, b, "x"
end
local function read(text)
	local key, sourceText, valueText = parts(text)
	if key then
		local shown = sourceText
		print(shown, valueText)
	end
end
return read
]], STRING_DEFS)
	test.equal(typeOf(result, "sourceText"), "string?")
	test.equal(typeOf(result, "valueText"), "string?")
end)

test.it("reads a pcall result from the status's answer", function()
	-- `pcall` gives `true, T` or `false, err`. The `elseif` after `if not ok` is reached only on
	-- the success answer, so the value is the handler's return, not the error object.
	local result = analyze([[
---@param handler fun(text: string): string
local function run(handler)
	local ok, value = pcall(handler, "x")
	if not ok then
		error("failed: " .. tostring(value))
	elseif value ~= nil then
		local shown = value
		print(shown:upper())
	end
end
return run
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "shown"), "string")
end)

test.it("narrows the error from a literal status the declaration types as boolean", function()
	-- `return false, "failed"` writes the status `false`, and the declaration says `boolean`.
	-- Keeping the literal is what lets `if not ok` select the failure answer; the local, the
	-- module field and the two-value declaration are read the same way.
	local result = analyze([[
---@param flag boolean
---@return boolean
---@return string? err
local function a(flag)
	if flag then return true end
	return false, "failed"
end
local M = {}
---@param flag boolean
---@return boolean
---@return string? err
function M.b(flag)
	if flag then return true end
	return false, "failed"
end
---@param flag boolean
---@return boolean, string?
local function c(flag)
	if flag then return true end
	return false, "failed"
end
local ok, e = a(true)
if not ok then error("a " .. e) end
local ok2, e2 = M.b(true)
if not ok2 then error("b " .. e2) end
local ok3, e3 = c(true)
if not ok3 then error("c " .. e3) end
return M
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a wrapper's answers through its tail call", function()
	-- `return request(u)` hands the caller request's answers, so the wrapper keeps the failure
	-- answer `nil, "bad url"` rather than a position-wise union.
	local result = analyze([[
local lib = {}
---@param u string
---@return { body: string }|nil, string|nil
local function request(u)
	if u == "" then return nil, "bad url" end
	return { body = u }, nil
end
---@param u string
---@return { body: string }|nil, string|nil
function lib.get(u) return request(u) end
---@param u string
---@return { body: string }|nil, string|nil
function lib.direct(u)
	if u == "" then return nil, "bad url" end
	return { body = u }, nil
end
local r, err = lib.get("x")
if not r then error("get: " .. err) end
local r2, err2 = lib.direct("x")
if not r2 then error("direct: " .. err2) end
return lib
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a wrapper's answers through its tail call across modules", function()
	local module = lye.analyze([[
local lib = {}
---@param u string
---@return { body: string }|nil, string|nil
local function request(u)
	if u == "" then return nil, "bad url" end
	return { body = u }, nil
end
---@param u string
---@return { body: string }|nil, string|nil
function lib.get(u) return request(u) end
return lib
]], prelude, nil, nil, nil, nil, true, nil, nil, nil, { uri = "file:///tmp/solver-gaps-tail.lua" })
	local consumer = analyze([[
local lib = require("tail")
local r, err = lib.get("x")
if not r then error("get: " .. err) end
return r
]], prelude, function() return module.module end)
	test.equal(#consumer.diagnostics, 0, messages(consumer))
end)

test.it("bounds the answers of mutually recursive tail calls", function()
	-- Each body's tail call takes the other's answers, so every round used to append the other's
	-- lists again: the count doubled per round and per recursion level. A tail call into a body
	-- whose answers are being worked out is one position-wise answer, and a function keeps at most
	-- eight answers.
	local result = analyze([[
local a, b
function a(n)
	if n == 0 then return nil, "x" end
	return b(n - 1)
end
function b(n)
	if n == 0 then return 1 end
	return a(n - 1)
end
return a, b
]])
	local types = require("lye-doc.type")
	for _, name in ipairs({ "a", "b" }) do
		---@type lye.analyzer.Variable?
		local found
		for _, variable in ipairs(result.variables) do
			if variable.name == name then found = variable end
		end
		local held = found and lye.typeAt(result, found, #result.parser.source)
		local lists = held and types.typeListsOf(held:alternatives())
		test.truthy(lists ~= nil and #lists >= 1 and #lists <= 8,
			name .. " has " .. (lists and #lists or 0) .. " answers")
	end
end)

test.it("narrows a truthiness guard on a nested field path", function()
	local result = analyze([[
---@class Deep
---@field c fun()?
---@class Mid
---@field b Deep
---@class Root
---@field a Mid
---@param root Root
local function run(root)
	if root.a.b.c then
		root.a.b.c()
	end
end
return run
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not add a nil return for a branch that raises under a field condition", function()
	local result = analyze([[
---@class Raw
---@field deps table<string, string>
---@class L
---@field raw Raw
---@field version string
local L = {}
function L:getVersion() return self.version end
function L:get()
	if self:getVersion() == "1" then
		return self.raw.deps
	else
		error("boom")
	end
end
function L:use()
	return self:get()["a"]
end
return L
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("fits a class value to a target class by the fields it carries", function()
	-- `QueueState` is not declared as extending `OverlayState`; the base has no fields and an
	-- index signature, so every field of the value fits it. The generic constraint on `close`
	-- asks the same question, and the argument is the class spelling of the same value.
	local result = analyze([[
---@class OverlayState: table<string, any>
---@class OverlayInstance<S: OverlayState = OverlayState>
---@field name string
---@field state S
---@class App
local App = {}
---@generic S: OverlayState
---@param which OverlayInstance<S>|string
function App:close(which) end
---@class QueueState
---@field tracks number[]
---@param overlay OverlayInstance<QueueState>
---@param app App
local function use(app, overlay)
	app:close(overlay)
	---@type OverlayState
	local asTheClass = overlay.state
	return asTheClass
end
return use
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("fits a class with more fields to a narrower target class", function()
	-- `PageInstance` is a `PageKey` plus `state`; the target asks for the fields it names and
	-- does not mind the extra one, which is what the object literal written beside it already said.
	local result = analyze([[
---@class PageKey
---@field kind string
---@field id number?
---@field category string?
---@class PageInstance
---@field kind string
---@field id number?
---@field category string?
---@field state table<string, boolean>
---@param key PageKey
local function keyOf(key) return key.kind end
---@param page PageInstance
local function persist(page)
	return keyOf(page), keyOf({ kind = page.kind, id = page.id, category = page.category })
end
return persist
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("needs only a target's required fields and stops at a self-referencing class", function()
	-- An optional target field may be absent, and two classes that name each other are compared
	-- by assuming the pair being asked about fits, the way TypeScript does.
	local result = analyze([[
---@class NodeA
---@field value number
---@field next NodeA?
---@class NodeB
---@field value number
---@field next NodeB?
---@class Narrow
---@field value number
---@field label string?
---@class Wide
---@field value number
---@field extra string
---@param a NodeA
---@param n Narrow
local function take(a, n) return a.value, n.value end
---@param b NodeB
---@param w Wide
local function give(b, w) return take(b, w) end
return give
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps inheritance when a class is compared by the fields it carries", function()
	local result = analyze([[
---@class Parent
---@field tag string
---@class Child: Parent
---@field extra number
---@param p Parent
local function want(p) return p.tag end
---@param c Child
local function pass(c) return want(c) end
return pass
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a class's method as the receiver the target names", function()
	-- A `function Job:run(x)` is stored without its receiver; the interface's field writes
	-- `self: Runner`. The value's own class is what the method is called on, so the receivers need
	-- only be related one way — TypeScript's rule for methods.
	local result = analyze([[
---@class Runner
---@field run fun(self: Runner, x: number): string
---@class Job
---@field id number
local Job = {}
---@param x number
function Job:run(x) return tostring(x) end
---@param r Runner
local function take(r) return r end
---@param j Job
local function give(j) return take(j) end
return give
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("requires a target's fields and honours its index signature", function()
	-- A field the target requires is checked by type, and an index signature is a promise about
	-- every field the value carries.
	local result = analyze([[
---@class NumberMap: table<string, number>
---@class Named
---@field name string
---@param map NumberMap
local function takeMap(map) return map end
---@param named Named
local function giveMap(named) return takeMap(named) end
---@class Needs
---@field size number
---@class Has
---@field size string
---@param n Needs
local function takeSize(n) return n end
---@param h Has
local function giveSize(h) return takeSize(h) end
return giveMap, giveSize
]])
	test.equal(#result.diagnostics, 2, messages(result))
	test.truthy(messages(result):match("NumberMap"), messages(result))
	test.truthy(messages(result):match("Needs"), messages(result))
end)

test.it("keeps the literal a branch narrowed a returned tag to", function()
	-- `saved.kind` is a string; the branch holds only for the string `"home"`, so the returned
	-- table is `{ kind: "home" }` there, one of the declared route's shapes.
	local result = analyze([[
---@class Saved
---@field kind string
---@alias Route
--- | { kind: "home" }
--- | { kind: "search" }
---@class App
local App = {}
---@param saved Saved
---@return Route?
function App:route(saved)
	local kind = saved.kind
	if kind == "home" then return { kind = kind } end
	if kind == "search" then return { kind = kind } end
	return nil
end
return App
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("refuses a branch's literal that is not one of the declared returned shapes", function()
	-- The narrowed literal is what the return is checked against, not a licence to accept any:
	-- `"other"` is not a `Route`, so the second branch still is a mistake.
	local result = analyze([[
---@class Saved
---@field kind string
---@alias Route
--- | { kind: "home" }
--- | { kind: "search" }
---@class App
local App = {}
---@param saved Saved
---@return Route?
function App:route(saved)
	local kind = saved.kind
	if kind == "home" then return { kind = kind } end
	if kind == "other" then return { kind = kind } end
	return nil
end
return App
]])
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(messages(result):match("the result"), messages(result))
end)

test.it("reads a settled result where one path is only partly built", function()
	-- An early `return json.array()` hands back a container whose element type is not known yet;
	-- typing settles the joined answer as the declared list (a `---@cast` or a later write), and
	-- the path read at the check must not judge that half-built container on its own.
	local result = analyze([[
---@class Item
---@field name string
---@alias Items Item[]
---@param flag boolean
---@return Items
local function list(flag)
	if flag then
		---@type unknown[]
		local empty = {}
		return empty
	end
	---@type Items
	local items = {}
	items[#items + 1] = { name = "x" }
	return items
end
return list
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("distributes a literal-union tag over a union of shapes", function()
	-- `root == nil and "folders" or "home"` is one of the two literal kinds, and the table is
	-- always one of the declared shapes, whether the constructor is written at the declaration
	-- or stored in a local first.
	local accepted = analyze([[
---@alias Route
--- | { kind: "home" }
--- | { kind: "folders" }
---@param root string?
local function pageFor(root)
	local fallback = { kind = root == nil and "folders" or "home" }
	---@type Route
	local fromLocal = fallback
	---@type Route
	local inline = { kind = root == nil and "folders" or "home" }
	return fromLocal, inline
end
return pageFor
]])
	test.equal(#accepted.diagnostics, 0, messages(accepted))

	-- A tag outside the union is still refused, and so is a shape whose other fields fit no
	-- member: `size` is a string where both members ask for a number.
	local refused = analyze([[
---@alias Route
--- | { kind: "home" }
--- | { kind: "folders" }
---@param kind string
local function wrong(kind)
	---@type Route
	local route = { kind = kind == "home" and "home" or "other" }
	return route
end
---@alias Payload
--- | { kind: "a", size: number }
--- | { kind: "b", size: number }
---@param kind string
local function badSize(kind)
	---@type Payload
	local value = { kind = kind == "a" and "a" or "b", size = "big" }
	return value
end
return wrong, badSize
]])
	test.equal(#refused.diagnostics, 2, messages(refused))
	test.truthy(messages(refused):match("folders"), messages(refused))
	test.truthy(messages(refused):match("size"), messages(refused))
end)

test.it("fits an overload only when every missing argument is optional", function()
	local result = analyze([[
---@overload fun(format: "*t"): string
---@param format string
---@return string
local function render(format) return format end
local missing = render()
local fine = render("*t")
return missing, fine
]])
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(messages(result):match("missing argument"), messages(result))
end)

test.it("keeps the signature's result when an overload requires a missing argument", function()
	-- The overload needs a format the zero-argument call does not pass, so it is not the shape
	-- the call takes: no diagnostic appears and the result is the signature's, not the overload's.
	local result = analyze([[
---@overload fun(format: "*t"): "table"
---@param format? string
---@return "plain"
local function render(format) return "plain" end
local plain = render()
local tableResult = render("*t")
return plain, tableResult
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "plain"), '"plain"')
	test.equal(typeOf(result, "tableResult"), '"table"')
end)

test.it("checks a method call by the arguments the caller writes", function()
	-- A `:` method's signature leaves `self` out, so the receiver must not fill the first
	-- written parameter: `{ text = "x" }` is the `change` argument, not the receiver shifted onto
	-- `encoding`, and a string in its place is still refused.
	local result = analyze([[
---@class Change
---@field text string

---@class Doc
---@field text string
local Doc = {}
Doc.__index = Doc

---@param self Doc
---@param change Change
---@param encoding string?
function Doc:apply(change, encoding) end

---@param doc Doc
local function run(doc)
	doc:apply({ text = "x" })
	doc:apply("x")
	return doc
end
return run
]])
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(messages(result):match("Change"), messages(result))
end)

test.it("resolves os.date's no-argument and format overloads", function()
	local prepared = lye.prelude({
		os = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/os.d.lua"),
	})
	local result = analyze([[
local plain = os.date()
local formatted = os.date("%Y")
local at = os.date("*t")
return plain, formatted, at
]], prepared)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "plain"), "string")
	test.equal(typeOf(result, "formatted"), "string")
	test.equal(typeOf(result, "at"), "osdate")
end)

test.it("reads every result of calling an `any` as `any`", function()
	-- TypeScript's rule: a value of `any` is untyped in every respect, so calling one gives `any`
	-- at every result — a method and a plain call alike, and however many values are taken. The
	-- second result must not become `unknown`, which is what made a wrapper declared
	-- `---@return any` poison the error value `local ok, err = pkg:run()` binds.
	local result = analyze([[
---@return any
local function lazy() return nil end
local pkg = lazy()
---@cast pkg -nil
local ok, err = pkg:run()
local a, b, c = pkg()
local field = pkg.name
return ok, err, a, b, c, field
]])
	test.equal(typeOf(result, "ok"), "any")
	test.equal(typeOf(result, "err"), "any")
	test.equal(typeOf(result, "a"), "any")
	test.equal(typeOf(result, "b"), "any")
	test.equal(typeOf(result, "c"), "any")
	test.equal(typeOf(result, "field"), "any")
	for _, entry in ipairs(result.diagnostics) do
		test.equal(entry.code == "type", false, entry.message)
	end
end)

test.it("returns the result a field function's body settles when only its parameters are written", function()
	-- `function M.enabled(x)` names a parameter but no result, so the body's `return` is the whole
	-- promise. The class evolved the field from a second callable the signature built, and its
	-- result was the placeholder the signature started with: a call read against it before the
	-- body settled cached `unknown` for good, though the local it returns is declared `Def[]`.
	-- The same body without a parameter shared the body's own callable and was clean.
	local result = analyze([[
---@class Def
---@field deps string[]?
local M = {}
---@param x integer?
function M.enabled(x)
	---@type Def[]
	local on = {}
	return on
end
local r = M.enabled(1)
for _, def in ipairs(r) do print(def.deps) end
return M
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "r"), "Def[]")
	test.equal(typeOf(result, "def"), "Def")
end)

test.it("binds a generic from an `any` argument to `any`", function()
	-- TypeScript's rule: inference from an `any` argument gives `any` for the type variable.
	-- `ipairs(data.units)` with `units: any` must have a loop variable that is `any`, not a name
	-- nothing was bound to; a generic with no argument evidence at all stays `unknown`.
	local result = analyze([[
---@param data table
local function render(data)
	local units = data.units
	for _, unit in ipairs(units) do
		print(unit.duration > 1)
	end
	for key, value in pairs(units) do
		print(key, value)
	end
	---@generic T
	---@param input T
	---@return T
	local function same(input) return input end
	local passed = same(units)
	---@generic U
	---@return U
	local function none() return nil end
	local absent = none()
	return passed, absent
end
return render
]], STDLIB)
	for _, name in ipairs({ "unit", "key", "value", "passed" }) do
		test.equal(typeOf(result, name), "any", name)
	end
	test.equal(typeOf(result, "absent"), "unknown")
	for _, entry in ipairs(result.diagnostics) do
		test.equal(entry.code == "type", false, entry.message)
	end
end)

test.it("reads the argument a falsy predicate proves, not only a bare name", function()
	-- A predicate that takes false and nil out says the call does not come back unless its
	-- argument is truthy. What holds afterwards is therefore whatever that argument expression
	-- itself proves: a nil comparison, a field, or a conjunction, not only a bare name.
	local result = analyze([[
---@param value unknown
---@return value is -false|nil
local function truthy(value) end
---@class Holder
---@field portfile { name: string }?
---@type Holder
local holder = { portfile = nil }
truthy(holder.portfile)
local portName = holder.portfile.name
---@param x string?
local function comparison(x)
	truthy(x ~= nil)
	return #x
end
---@param a { name: string }?
---@param b { name: string }?
local function conjunction(a, b)
	truthy(a and b)
	return a.name, b.name
end
return portName, comparison, conjunction
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a falsy predicate's argument through a field call", function()
	local result = analyze([[
local T = {}
---@param value unknown
---@return value is -false|nil
function T.truthy(value) end
---@return string?
local function get() return nil end
local function use()
	local x = get()
	T.truthy(x ~= nil)
	return #x
end
return use
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows through the basic definitions' assert predicate", function()
	-- `assert` is a predicate call like any other now: the definition says it leaves false and nil
	-- out, so the argument expression decides what holds, and the special case in the solver is
	-- gone.
	local result = analyze([[
---@param x string?
local function comparison(x)
	assert(x ~= nil)
	return #x
end
---@param value unknown
local function kind(value)
	assert(type(value) == "string")
	return #value
end
	return comparison, kind
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a table field function's declared result through a sibling field function", function()
	-- `features` is a plain table, so the table pass learns its fields from the declarations, and
	-- it built each field's callable from the signature: two `@param` lines and no `@return`. That
	-- second callable kept the placeholder the signature started with, so `features.enabled(defs,
	-- nil)` inside `features.deps` read its result as unknown although the body returns a local
	-- declared `Def[]`. The class path had the same second callable; the body's own callable is
	-- the one every field must hold so the result it settles is read through the field.
	local result = analyze([[
---@class Def
---@field deps string[]?

local features = {}

---@param defs table<string, Def>?
---@param requested string[]?
function features.enabled(defs, requested)
	---@type Def[]
	local on = {}
	if not defs then return on end
	return on
end

---@param defs table<string, Def>?
function features.deps(defs)
	for _, def in ipairs(features.enabled(defs, nil)) do
		for _, alias in ipairs(def.deps or {}) do print(alias) end
	end
end
return features
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "def"), "Def")
end)

test.it("narrows an upvalue through a guard in the closure that writes it", function()
	-- The memoize shape: `value` is declared in `lazy`, but the returned closure is the function
	-- that both tests it and stores it. Inside that function the guard and the write narrow it
	-- exactly as they narrow a local, from the guard to the end of the body.
	local result = analyze([[
---@return string
local function make() return "x" end

---@return fun(): string
local function lazy()
	local value
	return function()
		if value == nil then value = make() end
		return value
	end
end
return lazy
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows a file-level upvalue through a guard in the function that reads it", function()
	-- `up` is declared at file scope and written by `viaUpvalue` itself, so the function's own
	-- guard and assignment narrow it for the rest of that flow.
	local result = analyze([[
---@return string
local function make() return "x" end

---@type string?
local up

---@return string
local function viaUpvalue()
	if up == nil then up = make() end
	return up
end
return viaUpvalue
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows a memoized field of self and of a module table", function()
	-- The same guard and write pattern over a field: the write in the guard's clause leaves the
	-- field non-nil for the rest of the function, through `self` and through the table's name.
	local result = analyze([[
---@return string
local function make() return "x" end

---@class Cache
---@field cache string?
local Cache = {}
Cache.__index = Cache

---@return string
function Cache:get()
	if self.cache == nil then self.cache = make() end
	return self.cache
end

local M = {}
---@type string?
M.cache = nil

---@return string
function M.get()
	if M.cache == nil then M.cache = make() end
	return M.cache
end
return Cache, M
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not carry an upvalue guard into a callback defined after it", function()
	-- `reset` may run at any time and write `up` back to nil, and `read` is its own function: the
	-- guard `go` ran does not narrow what the callback reads when it runs.
	local result = analyze([[
---@return string
local function make() return "x" end

---@type string?
local up

local function reset() up = nil end

local function go()
	if up == nil then up = make() end
	---@return string
	local function read()
		return up
	end
	return read, reset
end
return go
]])
	test.truthy(#result.diagnostics > 0, messages(result))
end)

test.it("does not give a function a nil result when only `repeat ... until false` leaves it by returning", function()
	-- `repeat ... until false` tests a condition that is never true, so it ends only by `return`
	-- (or `break`/`goto`) exactly as `while true do` does. Reading a fall-through added a nil the
	-- code never gives: `list` was reported as returning `integer[]?` beside its `---@return`.
	local result = analyze([[
---@param n integer
---@return integer[]
local function list(n)
	local out = {}
	repeat
		n = n - 1
		out[#out + 1] = n
		if n == 0 then return out end
	until false
end
---@param n integer
---@return integer[]
local function nilUntil(n)
	local out = {}
	repeat
		out[#out + 1] = n
		if n == 0 then return out end
	until nil
end
return list, nilUntil
]])
	test.equal(typeOf(result, "list"), "fn(number) -> number[]")
	test.equal(typeOf(result, "nilUntil"), "fn(number) -> number[]")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a type-guard subject's own type when the guard names no structure", function()
	-- `---@return x is fn` names a type the workspace does not define. The call proves nothing
	-- structural about `x`, so narrowing must not replace the value with the guard's own type:
	-- `fn | Thing` was assigned back into `called`, and the next `types.isFn(called)` was then
	-- reported as `expects Thing, got fn|Thing` although the code only ever holds a `Thing`.
	local result = analyze([[
---@class Holder
---@field value integer

---@param x Holder
---@return x is fn
local function isFn(x) return type(x) == "function" end

---@param x Holder
local function scan(x)
	local called = x
	for i = 1, 2 do
		local member = called
		if isFn(member) then called = member break end
	end
	if isFn(called) then return 1 end
	return 0
end
return scan
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("resolves a prelude's returns after every definition's classes are merged", function()
	-- A definition's return names a class another definition declares. Resolving it while the
	-- first file is read caches the class before the second exists, and the cache keeps the name
	-- nothing stood for: `make()` was the unresolved name `Second`, so `made.x` was `any` rather
	-- than the field. This is the order dependence that made a buffer's `ffi.ptr<…>` parameter
	-- sometimes fail to fit the value a `ffi.cast` gives.
	local early = table.concat({
		"---@class First",
		"---@field make fun(): Second",
		"---@return Second",
		"function make() end",
		"",
	}, "\n")
	local late = table.concat({ "---@class Second", "---@field x number", "" }, "\n")
	-- `pairs` order is the file order, and the definition whose return names the other file must
	-- be read first for the bug to show. Two keys and the order the runtime gives them make that
	-- the fixed order: the text goes on whichever key is met first.
	---@type table<string, string>
	local sources = { one = "", two = "" }
	local first, second
	for key in pairs(sources) do
		if first == nil then first = key else second = key end
	end
	assert(first ~= nil and second ~= nil)
	sources[first] = early
	sources[second] = late
	local prepared = lye.prelude(sources)
	local result = analyze([[
local made = make()
local x = made.x
return x
]], prepared)
	test.equal(typeOf(result, "x"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("passes a cdata pointer and array to string.buffer's putcdata", function()
	-- LuaJIT's `putcdata` takes any cdata. The definition named `ffi.ptr<ffi.cdata*>`, which a
	-- `void*` cast reports back as itself and which an array is not; a definition read before the
	-- ffi one also kept that spelling unresolved, so the same type did not even fit itself.
	local result = analyze([[
---@type ffilib
local ffi = {}
---@type string.bufferlib
local buffer = {}
local buf = buffer.new()
local a = ffi.new("char[4]")
buf:putcdata(a, 4)
buf:putcdata(ffi.cast("void*", a), 4)
return buf
]], BUFFER_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a field's guard across a call into the C namespace", function()
	-- A C function can read the Lua values handed to it but cannot write a table's fields, so
	-- `fopen(o.path, …)` says nothing about `o.path`. Counting every call as a disturbance made
	-- the narrowing end at the call and reported the concatenation as possibly nil. An undeclared
	-- symbol reached through `ffi.C` is a C function the same way.
	local result = analyze([=[
local ffi = require("ffi")
ffi.cdef [[
	typedef struct FILE FILE;
	FILE *fopen(const char *path, const char *mode);
]]
---@class O
---@field path string?

---@param o O
local function declared(o)
	if o.path then
		local fh = ffi.C.fopen(o.path, "wb")
		local text = "x" .. o.path
		return text, fh
	end
end

---@param o O
local function undeclared(o)
	if o.path then
		ffi.C.nope(o.path)
		local text = "x" .. o.path
		return text
	end
end
return declared, undeclared
 ]=])
	for _, entry in ipairs(result.diagnostics) do
		test.falsy(entry.message:match("may be nil"), entry.message)
	end
end)

test.it("reads a class string index signature for a literal key", function()
	-- `m["k"]` is `m[key]` with the key written out. The class's `[string]` signature answered a
	-- variable key but not a literal one, so the value read as `any` and a declared integer was
	-- never checked against the `Vec` the map holds. An index read gives the value, never `V?`.
	local result = analyze([[
---@class Vec
---@field x number

---@class MapVec
---@field [string] Vec

---@param m MapVec
local function f(m)
	---@type integer
	local literal = m["k"]
	return literal
end
return f
]])
	test.truthy(messages(result):match("literal is declared as number but is assigned Vec"),
		messages(result))
end)

test.it("passes a Lua string to a const byte pointer parameter of a C function", function()
	-- LuaJIT converts a string to `const char *`, and to `const void *` and the other const
	-- pointers to 8-bit types. A non-const pointer is not a string, so only that call is refused.
	local accepted = analyze([=[
---@type ffilib
local ffi = {}
ffi.cdef [[
	int memcmp(const void *a, const void *b, size_t n);
	int strncmp(const char *a, const char *b, size_t n);
	void take(const uint8_t *bytes);
]]
ffi.C.memcmp("abc", "abd", 3)
ffi.C.strncmp("abc", "abd", 3)
ffi.C.take("abc")
return 1
 ]=], FFI_DEFS)
	test.equal(#accepted.diagnostics, 0, messages(accepted))
	local refused = analyze([=[
---@type ffilib
local ffi = {}
ffi.cdef [[
	void fill(void *dst, int n);
]]
ffi.C.fill("abc", 3)
return 1
 ]=], FFI_DEFS)
	test.truthy(messages(refused):match("expects"), messages(refused))
end)

test.it("takes a gsub callback's results in the target's result union", function()
	-- `repl` is written `string|number|table|fun(...): string|number|false|nil`. Splitting that
	-- at every bar gave the callable the return `string` alone, so a callback returning a number
	-- or a format string was refused. A callable whose results fit the target's results fits.
	local result = analyze([[
local function f(s)
	return (string.gsub(s, ".", function(c)
		local b = string.byte(c)
		if b >= 32 then return c end
		return string.format("\\x%02x", b)
	end))
end
return f
]], STRING_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "c"), "string", "the match is a string, not a capture union")
end)

test.it("reads every match capture present when the first one is", function()
	-- The declarations type each capture on its own, so `params` stayed `string?` after a guard
	-- on `name`. The pattern says which values arrive together: a successful match has every
	-- capture, a failed one none.
	local result = analyze([[
local function f(src)
	local name, params = src:match("^local function (%w+)%(([^)]*)%)")
	if not name then return nil end
	for param in params:gmatch("[^,]+") do print(param) end
	return name
end
return f
]], STRING_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("gives an empty literal assigned to a declared name the declared type", function()
	-- `out = {}` is the declared `string[]?`, not the `any[]` the loop later writes into it. The
	-- empty literal has no shape of its own; the promise is the shape it takes.
	local result = analyze([[
local function f()
	local out ---@type string[]?
	out = {}
	if out then
		out[#out + 1] = "a"
	end
	return out
end
return f
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("finds a raising body written as a table field function", function()
	-- `M = { raise = function(msg) error(msg, 0) end }` is `M.raise = function …`, and a call
	-- writes the name `M.raise`. The name map read declarations and assignments, so this field
	-- was missed and a path ending in it looked like it fell through to nil.
	local result = analyze([[
local M = { raise = function(msg) error(msg, 0) end }
---@return string
local function build(host)
	if host == "github" then return "a"
	elseif host == "gitlab" then return "b" end
	M.raise("unknown host")
end
return build
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "build"), "fn(any) -> string")
end)

test.it("types a pairs key as the iterated key type", function()
	-- `table<integer|string, string>` has a two-word key, and `keyof` only knew the three words
	-- an index signature is usually written with: it answered an empty union, which read as a
	-- declared type of nothing. The key type is `integer|string`, which a string assignment fits.
	local result = analyze([[
---@param files table<integer|string, string>
local function f(files)
	for modname, src in pairs(files) do
		if type(modname) == "number" then
			modname = src
		end
		print(modname)
	end
end
return f
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a constructor's own shape instead of a parameter's element class", function()
	-- `out = {}` passed to `maxParallelism(list: U[])` took `U[]`, so the table the loop
	-- constructs was read as the unrelated `U` and its `end` stayed optional. A table already
	-- written into has the shape its writes give it.
	local result = analyze([[
---@class U
---@field start number
---@field end number?
---@type U[]?
local units = nil
---@param list U[]
local function maxParallelism(list) return #list end
---@return { maxParallelism: integer, units: { start: number, end: number, duration: number }[] }
local function data()
	local out = {}
	for _, u in ipairs(units or {}) do
		if u["end"] ~= nil then
			out[#out + 1] = { start = u.start, ["end"] = u["end"], duration = 1 }
		end
	end
	return { maxParallelism = maxParallelism(out), units = out }
end
return data
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads inline parameter types from a meta file used as a module", function()
	-- A `.lye/defs` module is a `---@meta` declaration read as an ordinary file. Inline parameter
	-- types were only folded into a signature when the caller passed `isDefinition`, so every
	-- method written that way took no arguments.
	local module = lye.analyze([[
---@meta string.buffer
---@class string.buffer
local buf = {}
function buf.new(): string.buffer end
function buf:reserve(size: integer) end
function buf:commit(used: integer): string.buffer end
return buf
]], nil, nil, nil, nil, nil, true, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-meta-buffer.lua" })
	local consumer = analyze([[
local buffer = require("string.buffer")
local b = buffer.new()
b:reserve(4096)
b:commit(1)
return b
]], nil, function() return module.module end)
	test.equal(#consumer.diagnostics, 0, messages(consumer))
end)

test.it("types rawget of a declared field as the field's type", function()
	-- `rawget<K, V>(table: table<K, V>, index: K): V?` asks the value to be a map; a class with a
	-- declared field is not one, so `V` stayed unbound. Indexing the first parameter by the
	-- second answers the field the key names.
	local result = analyze([[
---@class Json
---@field __doc string
---@param value Json
local function f(value)
	local doc = rawget(value, "__doc")
	local n = #doc
	return n
end
return f
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "doc"), "string")
end)

test.it("reads a safe-navigation call's receiver as present", function()
	-- `s?.:lower()` skips the call when `s` is nil, so the method is not called on a nil value.
	-- The result stays optional; the receiver a check sees is the present part.
	local result = analyze([[
---@type string?
local s = nil
local x = s?.:lower()
return x
]], STRING_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("takes tonumber's optional base in the call's arity", function()
	-- The declarations write the base as an `---@overload`, and a value of unknown type does not
	-- decide between shapes: the primary signature carries the optional base too, so two
	-- arguments are not too many.
	local result = analyze([[
---@param hex unknown
local function f(hex)
	return tonumber(hex, 16) or 0
end
return f
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "f"), "fn(unknown) -> number")
end)

test.it("does not let a call break a guard on the field it is handed", function()
	-- A call handed `opts.icon` receives the value, not the object holding it, so it cannot make
	-- the field nil. Only passing the object, or writing the field, disturbs the guard.
	local result = analyze([[
---@param p string
local function exists(p) return true end
---@param a string
local function use(a) end
---@param opts? { icon: string? }
local function f(opts)
	opts = opts or {}
	if opts.icon ~= nil then
		if not exists(opts.icon) then error("x") end
		use(opts.icon)
	end
end
return f
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a narrowing on both paths of a later write", function()
	-- `if not a then return end` narrows `a` to a string; a later `if c then a = c end` has a
	-- string on the branch that writes and on the branch that skips, so the join is still a
	-- string and reading it cannot be nil.
	local result = analyze([[
---@param a string?
---@param b integer?
local function f(a, b)
	if not a or not b then return end
	local c = "x"
	if c then a = c end
	local lower = a:lower()
	return lower
end
return f
]], STRING_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not call a body never when one of its paths returns", function()
	-- A body whose last statement raises does not fall off its end, but an earlier `return` still
	-- gives a value. A body is `never` only when no path returns at all.
	local result = analyze([[
local function one(name)
	if name == "x" then return name end
	error("no " .. name)
end
local function two(name)
	if name == "x" then return name end
	if name == "y" then return "y" end
	error("no " .. name)
end
local a = one("a")
local b = two("b")
return a, b
]], prelude)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "one"), "fn(number|string) -> string")
end)

test.it("narrows an annotated optional local filled with an empty table", function()
	-- The empty literal says nothing a shape could be inferred from, so an assignment to an
	-- explicitly annotated name has to take the promise's non-nil half as what it leaves behind.
	-- The inferred form of the same code has always narrowed; the online `---@type` did not.
	local result = analyze([[
---@param out table<string, table<string, integer>>
---@param owner string
local function viaIndex(out, owner)
	---@type table<string, integer>?
	local fields = out[owner]
	if not fields then
		fields = {}
		out[owner] = fields
	end
	---@type table<string, integer>
	local narrowed = fields
	if not fields["x"] then fields["x"] = 1 end
	return narrowed
end

---@param out table<string, table<string, integer>>
---@param owner string
local function viaNilTest(out, owner)
	---@type table<string, integer>?
	local fields = out[owner]
	if fields == nil then
		fields = {}
		out[owner] = fields
	end
	---@type table<string, integer>
	local narrowed = fields
	return narrowed
end
return viaIndex, viaNilTest
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads an assert over a field whose name is quoted", function()
	-- `---@field ["end"] T` names a field `end`, and `r["end"]` reads the same field. The
	-- declaration's assert result is that field's type, not unknown.
	local result = analyze([[
---@class Position
---@field line integer
---@class Range
---@field start Position
---@field ["end"] Position
---@param r Range
local function viaLocal(r)
	local stop = assert(r["end"])
	return stop.line
end
return viaLocal
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads an assert over a map read with a variable key", function()
	local result = analyze([[
local NAMES = { [1] = "a", [2] = "b" }
local M = { NAMES = NAMES }
---@param kind integer
local function arrayAssert(kind)
	local name = assert(NAMES[kind])
	return name .. "x"
end
---@param kind integer
local function fieldAssert(kind)
	local name = assert(M.NAMES[kind])
	return name .. "x"
end
return arrayAssert, fieldAssert
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads an assert over a call fetched from a table of functions", function()
	local result = analyze([[
---@class Node
---@field n integer
---@param node Node
---@param index integer
---@return Node?
local function childAt(node, index) return node end
---@param node Node
---@param index integer
---@return Node?
local function argAt(node, index) return node end
local ATS = { childAt = childAt, argAt = argAt }
---@param node Node
---@param method string
local function viaLocal(node, method)
	local held = assert(ATS[method](node, 1))
	return held.n
end
return viaLocal
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads an assert over a method attached with a self parameter", function()
	local result = analyze([[
---@class Server
---@field definitions table<string, integer>?
local Lye = {}
---@param self Server
---@return string?
function Lye:extra() return nil end
---@param s Server
local function use(s)
	local name = assert(s:extra())
	return name .. "x"
end
return use
]], BASIC_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a constrained generic variable as its constraint", function()
	-- `T: Entry` promises every `T` value is an `Entry`, so passing one to a parameter declared
	-- `Entry` is the whole of what the constraint says. The variable was left as a class named
	-- `T` and did not fit `Entry`, so every generic caller had to cast its element.
	local result = analyze([[
---@class Entry
---@field name string

---@class Registry
---@field entries Entry[]
---@field accept fun(entry: Entry): boolean

---@generic T: Entry
---@param item T
---@param registry Registry
---@return T
local function store(item, registry)
	local accepted = registry.accept(item)
	registry.entries[#registry.entries + 1] = item
	if accepted then return item end
	return item
end
return store
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still refuses a constrained generic variable where its constraint does not fit", function()
	-- Reading a constrained variable as its bound is a widening to the promise it made, not a
	-- claim that it fits anything: `T: Entry` is not an `Other`.
	local result = analyze([[
---@class Entry
---@field name string

---@class Other
---@field size integer

---@generic T: Entry
---@param item T
---@param take fun(other: Other): boolean
local function use(item, take)
	return take(item)
end
return use
]])
	test.equal(#result.diagnostics, 1, messages(result))
end)

test.it("keeps a guarded list's element type through ipairs", function()
	-- `type(asked) == "table"` selects the list the value already is. Narrowing it to the bare
	-- `table` the test names threw the element type away, so `ipairs` bound its value to `any`:
	-- every `entry` and every field of one read as `any` and checked nothing.
	local result = analyze([[
---@class Answer
---@field name string

---@return Answer[]?
local function get() return nil end

local asked = get()
if type(asked) == "table" then
	for _, entry in ipairs(asked) do
		local name = entry.name
		return name
	end
end
]], BASIC_DEFS)
	test.equal(typeOf(result, "entry"), "Answer")
	test.equal(typeOf(result, "name"), "string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a shape through a `type(x) ~= \"table\"` early return", function()
	-- The guard after the early return is the positive `type(changes) == "table"`: it has to
	-- keep the shape the field holds, so `ipairs` gives the record and its field type rather
	-- than the bare table and `any`.
	local result = analyze([[
---@param params { changes: { type: integer? }[]? }
local function f(params)
	local changes = params.changes
	if type(changes) ~= "table" then return end
	for _, change in ipairs(changes) do
		local kind = change.type
		return kind
	end
end
return f
]], BASIC_DEFS)
	test.equal(typeOf(result, "change"), "{ type: number? }")
	test.equal(typeOf(result, "kind"), "number?")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("binds a generic plain call that leaves out a trailing optional argument", function()
	-- `f(d)` passes one argument to a two-parameter generic. Counting the written arguments as
	-- `paramCount - 1` read the call as a `:` call whose receiver filled the first parameter, so
	-- the generic bound to nothing and the result was `unknown`.
	local result = analyze([[
---@generic T: { x: integer }
---@param list T[]
---@param flag boolean?
---@return T[]
local function f(list, flag) return list end

---@type { x: integer }[]
local d = {}

local omitted = f(d)
local supplied = f(d, nil)
local a = omitted[1].x
local b = supplied[1].x
return a, b
]])
	test.equal(typeOf(result, "a"), "number")
	test.equal(typeOf(result, "b"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("binds a generic method call that leaves out a trailing optional argument", function()
	-- The receiver is the first argument of a `:` call whether or not a later argument is left
	-- out; the call's syntax says so, not how many parameters the signature happens to have.
	local result = analyze([[
---@class Store
---@field take fun<T>(self: Store, value: T, flag?: boolean): T

---@param store Store
local function f(store)
	local r = store:take("a")
	return r
end
return f
]])
	test.equal(typeOf(result, "r"), "string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a required module's field function never into the caller", function()
	-- The body of `M.raise` lives in another document, so this document's signature map never
	-- saw it. The exported field is `fn(string) -> never`, and a call through it cannot come
	-- back: the path below it does not add a nil result.
	local module = lye.analyze([[
local M = {}
---@param msg string
function M.raise(msg)
	error(msg, 0)
end
return M
]], BASIC_DEFS, nil, nil, nil, nil, true, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-raise-module.lua" })
	local consumer = analyze([[
local raise = require("raise")
---@param host string
---@return string
local function build(host)
	if host == "github" then return "a"
	elseif host == "gitlab" then return "b" end
	raise.raise("unknown host")
end
return build
]], BASIC_DEFS, function() return module.module end)
	test.equal(#consumer.diagnostics, 0, messages(consumer))
	test.equal(typeOf(consumer, "build"), "fn(string) -> string")
end)

test.it("narrows the right operand of an or after a falsy and", function()
	-- `type(x) == "table" and x or { x }` runs the `or` side when that `and` is falsy: `x` is
	-- then the member the type test ruled out, so `{ x }` is `string[]` rather than a list of
	-- the whole `string|string[]`.
	local both = lye.prelude({
		basic = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/basic.d.lua"),
		string = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/string.d.lua"),
	})
	local result = analyze([[
---@param library string|string[]
local function f(library)
	local names = type(library) == "table" and library or { library }
	for _, name in ipairs(names) do print(name:lower()) end
end
return f
]], both)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "name"), "string")
end)

test.it("hints only on a return line that is exactly one type", function()
	-- A second value, a name, or a description is text the body never infers; dropping such a
	-- line loses it.
	local result = lye.analyze([[
---@return number?, string?
local function pair()
	return tonumber("1"), nil
end
---@return string name
local function named()
	return string.rep("x", 1)
end
---@return number? # nil when unreadable
local function documented()
	return tonumber("1")
end
pair()
named()
documented()
]], BASIC_DEFS, nil, nil, nil, nil, nil, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-redundant.lua" })
	local hints = {}
	for _, entry in ipairs(result.diagnostics) do
		if entry.code == "redundant-return" then hints[#hints + 1] = entry.message end
	end
	test.equal(#hints, 0, table.concat(hints, "; "))
end)

test.it("makes a field a module writes unconditionally at its top level definite", function()
	-- `Config.version = "1"` is a statement the module runs every time it loads, so the field is
	-- there on the class and on values reading through it.
	local result = analyze([[
---@class Config
local Config = {}
Config.version = "1"

---@param config Config
local function read(config)
	local shown = config.version
	return shown
end
return read, Config
]], prelude)
	test.equal(typeOf(result, "shown"), "string")
end)

test.it("makes a top-level class field definite for instances through __index", function()
	-- The instance has no `size` of its own; it reads the class's, and the class's write ran when
	-- the module loaded.
	local result = analyze([[
---@class Thing
local Thing = {}
Thing.size = 1

---@return Thing
function Thing.new()
	local self = setmetatable({}, { __index = Thing })
	return self
end
local made = Thing.new()
local size = made.size
return size
]], prelude)
	test.equal(typeOf(result, "size"), "number")
end)

test.it("keeps a field definite across a required module's top-level write", function()
	local module = lye.analyze([[
---@class img.Image
---@field width integer
local Image = {}
---@param w integer
---@return img.Image
function Image.new(w) return setmetatable({ width = w }, { __index = Image }) end

---@class img
local module = {}
module.Image = Image
module.new = Image.new
return module
]], prelude, nil, nil, nil, nil, true, nil, nil, nil, { uri = "file:///tmp/solver-gaps-img.lua" })
	local consumer = analyze([[
local img = require("img")
local made = img.new(3)
return made.width
]], prelude, function() return module.module end)
	test.equal(#consumer.diagnostics, 0, messages(consumer))
	test.equal(typeOf(consumer, "made"), "img.Image")
end)

test.it("keeps a nil or a conditional top-level write optional", function()
	local nilWrite = analyze([[
---@class Cfg
local Cfg = {}
Cfg.version = "1"
Cfg.version = nil

---@param cfg Cfg
local function read(cfg)
	local shown = cfg.version
	return shown
end
return read, Cfg
]], prelude)
	test.equal(typeOf(nilWrite, "shown"), "string?")
	local branched = analyze([[
---@class Cfg
local Cfg = {}
local ready = false
if ready then Cfg.version = "1" end

---@param cfg Cfg
local function read(cfg)
	local shown = cfg.version
	return shown
end
return read, Cfg
]], prelude)
	test.equal(typeOf(branched, "shown"), "string?")
end)

test.it("reads a written fun(...) with no result as returning nothing, not any", function()
	-- LuaLS's `fun(canvas: number)` returns no values. Reading the missing `: T` as an implicit
	-- `any` made a type the program writes without `any` trip the no-any rule, and only when the
	-- function type was nested inside another type rather than written as a bare annotation.
	local source = [=[
---@type table<string, fun(canvas: number)>
local typed = {}
local cast = {} --[[@as table<string, fun(canvas: number)>]]
return typed, cast
]=]
	local result = lye.analyze(source, nil, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	for _, entry in ipairs(result.diagnostics) do
		test.falsy(entry.message:match("turns off checking"), entry.message)
	end
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps an open string discriminant after a negative branch", function()
	-- `if m.type == "one" then return end` says only that `m` is not the `"one"` member; the
	-- member whose `type` is the open `string` still may be here, so comparing it with an unknown
	-- literal in the next guard is not a mistake. Dropping it left only the `"two"` member and
	-- made the comparison look like a typo.
	local result = analyze([[
---@class A
---@field type "one"

---@class B
---@field type "two"

---@class C
---@field type string
---@field custom true

---@alias M A|B|C

---@param m M
local function f(m)
	if m.type == "one" then return end
	local after = m
	if m.type == "three" then return end
	return after
end
return f
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "after"), "B|C")
end)

test.it("keeps a declared method's receiver when the method value is extracted", function()
	-- Reading `source.seek` through `.` hands back the function itself, with its receiver
	-- parameter: Lua binds nothing there. Only a `:` call supplies the receiver, so the extracted
	-- value is called with the source written first.
	-- The method body replaces the field the class declares, so the class's stored callable is the
	-- one written with `:` — and that is the one a `.` read hands back with its receiver.
	local result = analyze([[
---@class seeker.Source
---@field seek fun(self: seeker.Source, frame: number): boolean
local Source = {}

---@param frame number
---@return boolean
function Source:seek(frame) return frame > 0 end

---@param source seeker.Source
local function probe(source)
	local seek = source.seek
	local ok = seek(source, 1)
	local also = source.seek(source, 2)
	return ok, also
end
return probe
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "seek"), "fn(seeker.Source, number) -> boolean")
	local wrong = analyze([[
---@class seeker.Source
---@field seek fun(self: seeker.Source, frame: number): boolean
local Source = {}

---@param frame number
---@return boolean
function Source:seek(frame) return frame > 0 end

---@param source seeker.Source
local function probe(source)
	return source.seek(1)
end
return probe
]])
	test.equal(#wrong.diagnostics, 1, messages(wrong))
end)

test.it("keeps the receiver of a method written with a colon when its value is extracted", function()
	-- `function C:m(frame)` is stored without its receiver so a `:` call need not fill it. A `.`
	-- read gives the function Lua stores, which takes the receiver first.
	local result = analyze([[
---@class cue.C
local C = {}

---@param frame number
---@return boolean
function C:m(frame) return frame > 0 end

---@type cue.C
local c = {}
local m = c.m
local ok = m(c, 1)
local also = c:m(2)
local direct = c.m(c, 3)
return ok, also, direct
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "m"), "fn(cue.C, number) -> boolean")
end)

test.it("leaves a field function's parameters alone when its value is extracted", function()
	-- A field's function has no receiver to give back: every parameter is written by the caller.
	local result = analyze([[
---@class tools.Bag
---@field size fun(x: number): number

---@param bag tools.Bag
local function probe(bag)
	local size = bag.size
	return size(2)
end
return probe
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "size"), "fn(number) -> number")
end)

test.it("keeps a method's receiver when its class is declared in another module", function()
	-- A method written in the module that owns the class binds `self` there: the consumer's `:`
	-- call fills the receiver, and the first written argument is the first annotated parameter.
	local module = lye.analyze([[
---@class plug.Window
---@field width number
---@field height number

---@class plug.UI
---@field tickers table[]
local UI = {}
UI.__index = UI

---@param window plug.Window
---@param self plug.UI
function UI:resume(window) print(#self.tickers + window.width) end

---@class plug
local module = {}

---@type plug.UI
module.ui = setmetatable({ tickers = {} }, UI)
return module
]], prelude, nil, nil, nil, nil, true, nil, nil, nil, { uri = "file:///tmp/solver-gaps-ui.lua" })
	local consumer = analyze([[
local plug = require("plug")
plug.ui:resume({ width = 1, height = 2 })
return plug
]], prelude, function() return module.module end)
	test.equal(#consumer.diagnostics, 0, messages(consumer))
	-- The argument is checked against its own parameter, `window`, rather than a receiver taking
	-- the first position: the diagnostic names that parameter and points at the argument.
	local wrongSource = [[
local plug = require("plug")
local window = 5
plug.ui:resume(window)
return plug
]]
	local wrong = analyze(wrongSource, prelude, function() return module.module end)
	test.equal(#wrong.diagnostics, 1, messages(wrong))
	local entry = wrong.diagnostics[1]
	test.truthy(entry.message:find("expects plug.Window", 1, true), entry.message)
	test.equal(entry.start, wrongSource:find("window)", 1, true))
end)

test.it("does not give a function a nil result when every branch of a nested if returns", function()
	-- `return r or "."` is `string` whatever `r` holds, so the body's answer is `string` on every
	-- path. A branch that ends in an `if` returning on every clause was read as able to run off
	-- its end, which added a nil no path produces. The same body written with an early return, or
	-- with the `or` stored in a local first, did not.
	local result = analyze([[
---@param p string
---@return string?
local function root(p) return nil end

---@param p string
---@return string
local function normalize(p)
	local r = root(p)
	local parts = {}
	if #parts == 0 then
		return r or "."
	else
		local result = table.concat(parts, "/")
		if r and r == "/" then
			return r .. result
		else
			return result
		end
	end
end
return normalize
]], TABLE_DEFS)
	test.equal(typeOf(result, "normalize"), "fn(string) -> string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads callable parameters strictly, contravariantly, with any permissive", function()
	-- A callable's parameter is a promise about what its body may receive. `unknown` as the target
	-- says the caller may hand anything, so a value demanding a narrower parameter cannot serve
	-- there; the general `fits(unknown, X)` rule is for passing values, not for a promise. `any`
	-- stays permissive both ways, as TypeScript's `strictFunctionTypes` reads it.
	local result = analyze([[
---@class PlayMessage
---@field kind string

---@param m PlayMessage
local function narrow(m) end

---@param m unknown
local function wide(m) end

---@param m any
local function permissive(m) end

---@type fun(m: PlayMessage)
local takesNarrow = wide

---@type fun(m: unknown)
local takesWide = narrow

---@type fun(m: any)
local takesAny = narrow

---@type fun(m: PlayMessage)
local anyIntoNarrow = permissive
]])
	local wideRefused = {}
	for _, entry in ipairs(result.diagnostics) do
		if entry.message:find("takesWide", 1, true) then wideRefused[#wideRefused + 1] = entry end
	end
	test.equal(#wideRefused, 1, messages(result))
	test.equal(#result.diagnostics, 1, messages(result))
end)

test.it("keeps a settled unknown from binding a generic parameter away", function()
	-- `unknown` is strict where a table shape is wanted: passing a settled unknown to `ipairs`
	-- reports it even though the callable's `T: table` is a generic the call could bind. `any`
	-- stays permissive, and a real list binds its element type as before.
	local unknownArg = analyze([[
---@param u unknown
local function f(u)
	for _ in ipairs(u) do end
end
return f
]], BASIC_DEFS)
	test.truthy(messages(unknownArg):match("ipairs expects table, got unknown"), messages(unknownArg))

	local anyArg = analyze([[
---@param a any
local function f(a)
	for _ in ipairs(a) do end
end
return f
]], BASIC_DEFS)
	test.falsy(messages(anyArg):match("ipairs expects"), messages(anyArg))

	local list = analyze([[
---@param xs number[]
local function f(xs)
	local sum = 0
	for _, value in ipairs(xs) do sum += value end
	return sum
end
return f
]], BASIC_DEFS)
	test.equal(#list.diagnostics, 0, messages(list))
	test.equal(typeOf(list, "value"), "number")
end)

test.it("reaches a required module's ffi.cdef functions through ffi.C", function()
	-- LuaJIT keeps one C namespace: a function the module this file requires cdef'd is callable
	-- through `ffi.C` here once the file requires that module. A symbol nothing reachable declared
	-- stays unknown, and no read of one is reported as nil.
	local types = require("lye-doc.type")
	---@param result lye.analyzer.Result
	local function kept(result)
		local list = {}
		for _, entry in ipairs(result.diagnostics) do
			if (entry.severity or 1) <= 2 and not entry.message:match("^unused local")
				and not entry.message:match("^undefined global")
				and entry.code ~= "no-any" and entry.code ~= "plain-table" then
				list[#list + 1] = entry.message
			end
		end
		return table.concat(list, "\n")
	end
	-- The ffi module's own type: the plugin answers `ffi.C` by name, and a value nothing knows is
	-- not asked at all, so the require has to give something.
	local ffiLib = types.classType("ffi", nil, {
		cdef = types.fn({ types.STRING }, types.VOID, true),
		C = types.classType("ffi.namespace", nil, {}),
	})
	---@param name string
	local function ffiModule(name) return name == "ffi" and ffiLib or nil end
	local module = lye.analyze([=[
local ffi = require("ffi")
ffi.cdef[[int tcgetattr(int fd, void *termios_p);]]
return {}
]=], FFI_DEFS, nil, ffiModule, nil, nil, nil, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-ffi-module.lua", methods = {} })
	---@param name string
	local function consumerModules(name)
		if name == "ffi" then return ffiLib end
		if name == "posix" then return module.module end
	end
	local consumer = lye.analyze([=[
local ffi = require("ffi")
ffi.cdef[[int isatty(int fd);]]
local posix = require("posix")
local named = ffi.C.isatty(0)
local reached = ffi.C.tcgetattr(0, nil)
local nowhere = ffi.C.notDeclaredAnywhere
return named, reached, nowhere, posix
]=], FFI_DEFS, nil, consumerModules, nil, nil, nil, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-ffi-consumer.lua", methods = {} })
	test.equal(kept(consumer), "", kept(consumer))
	test.equal(typeOf(consumer, "named"), "number")
	test.equal(typeOf(consumer, "reached"), "number")
	-- The C namespace has no unknown symbols: the definitions describe every name in it as a
	-- function, so one nothing cdef'd is a function and a call through it is allowed.
	test.equal(typeOf(consumer, "nowhere"), "function")
	local undeclared = lye.analyze([=[
local ffi = require("ffi")
local posix = require("posix")
local called = ffi.C.notDeclaredAnywhere(1)
return posix, called
]=], FFI_DEFS, nil, consumerModules, nil, nil, nil, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-ffi-undeclared.lua", methods = {} })
	test.equal(kept(undeclared), "", kept(undeclared))
end)

test.it("accumulates a field's literal disjunction into a union", function()
	-- `a.tag == "private" or a.tag == "protected" or a.tag == "public"` says the field is one of
	-- the three literals, exactly as the same disjunction on a parameter does. Each comparison was
	-- a separate fact before, so the second narrowed the literal the first left and the branch
	-- read as an open `string` instead of the union it proved.
	local result = analyze([[
---@alias Tag "type"|"param"|"private"|"protected"|"public"|"unknown"
---@alias Visibility "private"|"protected"|"public"

---@class Annotation
---@field tag Tag

---@param annotation Annotation
---@param allowed Visibility
local function take(annotation, allowed) end

---@param annotation Annotation
local function f(annotation)
	if annotation.tag == "private" or annotation.tag == "protected" or annotation.tag == "public" then
		local tagged = annotation.tag
		take(annotation, tagged)
		return tagged
	end
end
return f
]])
	-- The read that initializes `tagged` is the narrowed field, and it is what the call hands on.
	local types = require("lye-doc.type")
	---@type lye.analyzer.Variable?
	local tagged
	for _, variable in ipairs(result.variables) do
		if variable.name == "tagged" then tagged = variable end
	end
	assert(tagged)
	test.equal(types.display(assert(tagged.initializer)), "\"private\"|\"protected\"|\"public\"")
	local at = assert(result.parser.source:find("take(annotation, tagged)", 1, true))
	test.equal(types.display(lye.typeAt(result, tagged, at + 17)),
		"\"private\"|\"protected\"|\"public\"")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("binds a generic the arguments left unbound from the declared target", function()
	-- `array<T>(t?: T[]): T[]` called with no argument says nothing about `T`. The declaration
	-- the result is stored in is what does: `---@type integer[]` makes the call's answer a list
	-- of integers rather than the unknown element an unbound variable would leave behind.
	local result = analyze([[
---@generic T
---@param t T[]?
---@return T[]
local function array(t) return t or {} end

---@type integer[]
local values = array()
values[1] = 1
return values
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("binds a target-bound generic through a callee read from a table", function()
	-- A function reached as a field — `json.array()`, any module's export — has no signature
	-- entry of its own; its generics are on the callable, and the declared target binds them.
	local result = analyze([[
local M = {}
---@generic T
---@param t T[]?
---@return T[]
function M.array(t) return t or {} end

---@type integer[]
local values = M.array()
values[1] = 1
return values
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("types a comparator by the list's element type when the list is built by writes", function()
	-- `table.sort(order, function(left, right) … end)` binds `T` from `order`. The list is built
	-- by writing into it, so its element type settles in the checks, after the callback literal
	-- was contextually typed with the declaration's raw `T`. The call's own binding is what the
	-- literal's parameters stand for, and the comparison must read them that way.
	local defs = lye.prelude({
		ffi = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/ffi.d.lua"),
		table = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/table.d.lua"),
	})
	local result = analyze([[
local function f(n)
	local at, kind = {}, {}
	for i = 1, n do at[i] = i; kind[i] = i end
	local order = {}
	for position = 1, n do order[position] = position end
	table.sort(order, function(left, right)
		if at[left] ~= at[right] then return at[left] < at[right] end
		return kind[left] < kind[right]
	end)
	return order
end
return f
]], defs)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reports a comparator's misuse of the element a list built by writes holds", function()
	-- The list's element type settles after the callback was first typed, so the parameters
	-- stay open for that round. Once the list has its elements they bind, and a use of them
	-- that the element cannot be is reported; an open parameter would accept anything.
	local defs = lye.prelude({
		ffi = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/ffi.d.lua"),
		table = readFile(PACKAGE_DIR .. "/../lye-defs/src/meta/table.d.lua"),
	})
	local result = analyze([[
---@param id number
local function start(id) return id end
local ids = {}
for id = 1, 3 do ids[#ids + 1] = id end
table.sort(ids, function(left, right)
	---@type string
	local wrong = left
	return start(left) < start(right)
end)
return ids
]], defs)
	local shown = messages(result)
	test.truthy(shown:match("wrong is declared as string but is assigned number"), shown)
	test.falsy(shown:match("expects number, got T"), shown)
end)

test.it("reads a table built in an `and` arm through `ipairs` without its nil", function()
	-- The inline argument is typed while the list's element type still carries the nil of the
	-- optional field it copied. `ipairs` stops before a nil, so the loop's value is the present
	-- parent: `use(w)` asks for a string and gets one. Through a local the expression settled
	-- differently, which is why only the inline form was reported.
	local result = analyze([[
---@class F
---@field parent string?
---@field parents string[]?

---@param s string
local function use(s) return s end

---@return F?
local function find() return nil end

local function e()
	local found = find()
	if not found then return end
	for _, w in ipairs((found.parent and { found.parent }) or {}) do use(w) end
end
return e
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a name written with a field's literal disjunction in its union", function()
	-- A name that starts as one literal and is written with the field's narrowed union must not
	-- widen to `string`: every value it can hold is one of the three the comparison proved, so a
	-- call asking for that union is safe even when the loop below may have written it earlier.
	local result = analyze([[
---@alias Tag "class"|"private"|"protected"|"public"|"unknown"
---@alias Visibility "private"|"protected"|"public"

---@class Annotation
---@field tag Tag

---@param annotation Annotation
---@param visibility Visibility
local function readField(annotation, visibility) end

---@param annotations Annotation[]
---@return Visibility
local function f(annotations)
	local visibility = "public"
	for index = 1, #annotations do
		local annotation = annotations[index]
		if annotation.tag == "class" then
			readField(annotation, visibility)
		elseif annotation.tag == "private" or annotation.tag == "protected" or annotation.tag == "public" then
			visibility = annotation.tag
		end
	end
	return visibility
end
return f
]])
	local types = require("lye-doc.type")
	---@type lye.analyzer.Variable?
	local visibility
	for _, variable in ipairs(result.variables) do
		if variable.name == "visibility" then visibility = variable end
	end
	assert(visibility)
	test.equal(#result.diagnostics, 0, messages(result))
	local union = false
	for _, assignment in ipairs(visibility.assignments) do
		if types.display(assignment.type) == "\"private\"|\"protected\"|\"public\"" then union = true end
	end
	test.truthy(union, "the write from the disjunction holds the union the comparisons proved")
end)


test.it("runs every call after a safe navigation on a present receiver", function()
	-- `s?.:lower():find(…)` short-circuits the whole chain when `s` is absent: the later calls read
	-- a receiver that is there, and the chain's own result is nil when the guarded value was.
	local result = analyze([[
---@param s string?
local function contains(s)
	return s?.:sub(1, 2):rep(2) ~= nil
end
return contains
]], STDLIB)
	test.equal(#result.diagnostics, 0, messages(result))
	local optional = analyze([[
---@param s string?
local function repeated(s)
	return s?.:sub(1, 2):rep(2)
end
return repeated
]], STDLIB)
	test.equal(#optional.diagnostics, 0, messages(optional))
	test.equal(typeOf(optional, "repeated"), "fn(string?) -> string?")
end)

test.it("reads a required module's cdefs written as a table of strings", function()
	-- A pool declares its syscalls a piece at a time and hands each to `pcall(ffi.cdef, …)`. The
	-- declarations are the same as one block: the module's interface carries them, and a file that
	-- requires it calls them through `ffi.C`. A C namespace has no unknown symbols — the
	-- definitions describe every name in it as a function — so one nothing declared still reads as
	-- a function rather than as a value that cannot be used.
	local types = require("lye-doc.type")
	---@param result lye.analyzer.Result
	local function kept(result)
		local list = {}
		for _, entry in ipairs(result.diagnostics) do
			if (entry.severity or 1) <= 2 and not entry.message:match("^unused local")
				and not entry.message:match("^undefined global")
				and entry.code ~= "no-any" and entry.code ~= "plain-table" then
				list[#list + 1] = entry.message
			end
		end
		return table.concat(list, "\n")
	end
	local ffiLib = types.classType("ffi", nil, {
		cdef = types.fn({ types.STRING }, types.VOID, true),
		C = types.classType("ffi.namespace", nil, {}),
	})
	---@param name string
	local function ffiModule(name) return name == "ffi" and ffiLib or nil end
	local module = lye.analyze([=[
local ffi = require("ffi")
local defs = {
	"int pipe(int *fds);",
	"int close(int fd);",
}
for _, declaration in ipairs(defs) do
	pcall(ffi.cdef, declaration)
end
return {}
]=], FFI_DEFS, nil, ffiModule, nil, nil, nil, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-ffi-table-module.lua", methods = {} })
	---@param name string
	local function consumerModules(name)
		if name == "ffi" then return ffiLib end
		if name == "posix" then return module.module end
	end
	local consumer = lye.analyze([=[
local ffi = require("ffi")
local posix = require("posix")
local closeFn = ffi.C.close
local closed = ffi.C.close(1)
local forked = ffi.C.fork()
return posix, closeFn, closed, forked
]=], FFI_DEFS, nil, consumerModules, nil, nil, nil, nil, nil, nil,
		{ uri = "file:///tmp/solver-gaps-ffi-table-consumer.lua", methods = {} })
	test.equal(kept(consumer), "", kept(consumer))
	test.equal(typeOf(consumer, "closeFn"), "fn(number) -> number")
	test.equal(typeOf(consumer, "closed"), "number")
	test.equal(typeOf(consumer, "forked"), "any")
end)

test.it("types a table constructor argument against the parameter it is passed to", function()
	-- A constructor's inferred type widens its literals — a table is a mutable location — so
	-- `{ usages = { "VERTEX" } }` was `{ usages: string[] }`. The values the writer chose are what
	-- the parameter is checked against, as a declared shape types a constructor contextually.
	local source = [=[
---@alias usage "VERTEX" | "INDEX" | "COPY_DST"
---@class Desc
---@field size number
---@field usages usage[]

---@param d Desc
local function create(d) return d end
create({ size = 16, usages = { "VERTEX", "COPY_DST" } })

---@class cfg
---@field backend "vulkan" | "opengl"
---@field flags ("headless" | "validate")[]?
---@param c cfg
local function init(c) return c end
init({ backend = "opengl", flags = { "headless" } })

---@class Band
---@field frequency number
---@field gain number
---@class Bands: table<integer, Band>
---@param bands Bands
local function equalize(bands) return bands end
equalize({ { frequency = 100, gain = 3 }, { frequency = 200, gain = -2 } })
return create, init, equalize
]=]
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	-- A value that is not one of the alias's is still the check's report.
	local wrong = analyze([[
---@alias usage "VERTEX" | "INDEX"
---@class Desc
---@field size number
---@field usages usage[]
---@param d Desc
local function create(d) return d end
create({ size = 16, usages = { "BOGUS" } })
return create
]])
	test.equal(#wrong.diagnostics, 1, messages(wrong))
	-- A required field the literal leaves out is still a mistake.
	local missing = analyze([[
---@alias usage "VERTEX" | "INDEX"
---@class Desc
---@field size number
---@field usages usage[]
---@param d Desc
local function create(d) return d end
create({ size = 16 })
return create
]])
	test.equal(#missing.diagnostics, 1, messages(missing))
end)

test.it("reads LuaJIT's io formats and seek arity", function()
	-- LuaJIT's `file:seek(whence?, offset?)` takes both arguments, and its `file:read` accepts
	-- "*all" beside "*a". The definitions left the method looking like a one-argument call and the
	-- format list without the spelling the engine accepts.
	local result = analyze([[
local f = assert(io.open("x", "rb"))
local at = f:seek("set", 0)
local all = f:read("*all")
return at, all, f
]], IO_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps the fields an intersection cast's value grew by assignment", function()
	-- `---@cast a a & b` adds b to what `a` already is. The class's own `f` was learned from
	-- `a.f = C.f`, not written as an `---@field`, so replacing the value with the cast's `a`
	-- (the declaration alone) made `a.f` unknown.
	local result = analyze([[
---@class a
local a = {}
local C = {}
---@type table<string, function>
C = { f = function(x) end }
a.f = C.f
function a.h(x) end
---@class b
---@field z number
---@cast a a & b
a.f(1)
a.h(1)
return a
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("calls an ffi callback's own method as a matcher with its receiver", function()
	-- LuaJIT's callback methods are written `function cb:free()` with `---@param self ffi.cb*`
	-- above them: the definition's parameter list holds the receiver, and a `:` call fills it.
	local result = analyze([[
local ffi = require("ffi")
---@type ffi.cb?
local cb = nil
if cb ~= nil then
	cb:free()
end
return cb
]], FFI_DEFS)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a tuple literal's written position instead of the list's element type", function()
	-- `{ "a", pageA }` is a list of three different things. Every later write makes it one array,
	-- but a written index is the value the constructor put there: `mode[1]` is the name and
	-- `mode[2]` the factory, not the union of everything the row holds.
	local result = analyze([[
---@param name string
---@param factory fun(state: { offset: number }): fun(): string
local function measure(name, factory) end

local function pageA(state) return function() return "a" end end
local function pageB(state) return function() return "b" end end

local modes = {
	{ "a", pageA },
	{ "b", pageB },
}

for _, mode in ipairs(modes) do
	measure(mode[1], mode[2])
end
return modes
]])
	test.equal(#result.diagnostics, 0, messages(result))
	-- A position that is not what the parameter wants is still the check's report.
	local wrong = analyze([[
---@param factory fun(): string
local function measure(factory) end
local modes = { { 1, "x" }, { 2, "y" } }
for _, mode in ipairs(modes) do
	measure(mode[1])
end
return modes
]])
	test.equal(#wrong.diagnostics, 1, messages(wrong))
end)
