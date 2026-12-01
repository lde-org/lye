--[[
	Tests that a collection between two analyses does not change what the second one says.

	`lye-doc.type` keeps the arena's name interner beside its column bindings, and `Arena:collect`
	renumbers the names of the rows it keeps. A reader left on the sweep's old map resolves every
	field after the collection through an id no field map stores, so a tagged-union narrowing
	keeps the wrong member and later reads of the field it narrowed through degrade to `unknown`.
	This test analyses the same second document with and without a collection in between, and
	requires the same displayed types: a renumbered arena must not change an answer.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")
local arena = require("lye-doc.arena")

-- The first document is read against a prelude that fills the interner: a definition file is
-- what a document is read through, and the names of its types are the junk a collection between
-- documents reclaims. The second document is the tagged union from the review that motivated the
-- fix: `else` of `if f.kind == "c"` reads `S.side`, which needs `kind` resolved by name.
local FIRST = table.concat({
	"---@param held ArenaRebindDefinedType1\n",
	"local function take(held) return held end\n",
	"take({})\n",
}, "")
local SECOND = table.concat({
	"---@class C ---@field kind \"c\" ---@field radius number\n",
	"---@class S ---@field kind \"s\" ---@field side number\n",
	"---@param f C|S\n",
	"local function inspect(f)\n",
	"  if f.kind == \"c\" then local r = f.radius\n",
	"  else local s = f.side end\n",
	"end\n",
	"inspect({kind=\"c\",radius=4}); inspect({kind=\"s\",side=9})\n",
}, "")

local firstPrelude = {}
for index = 1, 100 do
	firstPrelude[#firstPrelude + 1] = "function arenaRebindDefined" .. index
		.. "(x: ArenaRebindDefinedType" .. index .. "): ArenaRebindDefinedResult" .. index .. " end"
end
local FIRST_PRELUDE = table.concat(firstPrelude, "\n") .. "\n"
local SECOND_PRELUDE = "function arenaRebindSmallPrelude() end\n"

--- The displayed type of every name a document declares, at the end of its scope.
---@param source string
---@param preludeText string
---@return table<string, string?>
local function analyzeShown(source, preludeText)
	-- A prelude of its own per analysis: the class definitions a document is read against are
	-- cached per prelude, and one shared by every analysis would keep the first document's names
	-- alive through the collection this test is about.
	local prepared = lye.prelude({ basic = preludeText })
	local result = lye.analyze(source, prepared)
	local shown = {}
	for _, variable in ipairs(result.variables) do
		shown[variable.name] = types.display(lye.typeAt(result, variable, variable.scope.stop))
	end
	return shown
end

test.it("shows the same types whether or not a collection ran between documents", function()
	analyzeShown(FIRST, FIRST_PRELUDE)
	local plain = analyzeShown(SECOND, SECOND_PRELUDE)
	local before = arena.global():stats().names

	analyzeShown(FIRST, FIRST_PRELUDE)
	-- Both analyses are unreachable from Lua now, but a trace that read one of their rows keeps
	-- that row alive for a collector that cannot see it. The memory bound flushes the traces for
	-- the same reason before it walks the arena.
	jit.flush()
	local stats = arena.global():collect()
	test.truthy(stats.names < before, "the collection reclaimed the names the first analysis used")

	local collected = analyzeShown(SECOND, SECOND_PRELUDE)
	for name, shown in pairs(plain) do
		test.equal(collected[name], shown, "the collected arena shows `" .. name .. "` the same")
	end
	test.equal(plain.s, "number", "the negative branch keeps the square's field")
end)
