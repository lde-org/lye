--[[
	Regressions for the flow corrections: a write that cannot reach a read must not end a fact,
	and a condition name whose last write sits in another branch must keep the fact it named.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local URI = "file:///tmp/fpflow3.lua"

---@param source string
local function analyze(source)
	local result = lye.analyze(source, nil, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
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
---@param text string
local function countNilReads(result, text)
	local reported = 0
	for _, entry in ipairs(result.diagnostics) do
		if entry.message:match(text) then reported += 1 end
	end
	return reported
end

test.it("keeps a fact through a write in the branch the read is not in", function()
	-- The nil write is in the `then` clause; the read is in the `else` clause of the same `if`.
	-- The two can never both run, so the guard `if x` still holds where the read is.
	local source = table.concat({
		"---@param x string?\n---@param c boolean\n",
		"local function f(x, c)\n",
		"\tif x then\n",
		"\t\tif c then\n",
		"\t\t\tx = nil\n",
		"\t\telse\n",
		"\t\t\treturn x:upper()\n",
		"\t\tend\n",
		"\tend\n",
		"\treturn nil\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still cuts a fact at a write the read can reach", function()
	-- The write is in an enclosing block the read follows, so `x` may be nil there.
	local source = table.concat({
		"---@param x string?\n---@param c boolean\n",
		"local function f(x, c)\n",
		"\tif x then\n",
		"\t\tif c then x = nil end\n",
		"\t\treturn x:upper()\n",
		"\tend\n",
		"\treturn nil\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(countNilReads(result, "may be nil"), 1, messages(result))
end)

test.it("keeps the condition a name holds across a write in another branch", function()
	-- `same` is written in the `then` clause; its `elseif` clause is only reached when the first
	-- condition was false, so the write never ran and the declaration's condition still stands.
	local source = table.concat({
		"---@class Meta\n---@field digest string?\n",
		"---@class Item\n---@field cache Meta?\n",
		"---@param old Item?\n",
		"---@param signature string\n",
		"---@param stable boolean\n",
		"---@return boolean\n",
		"local function f(old, signature, stable)\n",
		"\tlocal cache = old and old.cache\n",
		"\t---@cast cache Meta?\n",
		"\tlocal same = old ~= nil and cache ~= nil and cache.digest == signature\n",
		"\tif same and stable then\n",
		"\t\tlocal deps = cache.digest\n",
		"\t\tif deps then return true end\n",
		"\t\tsame = cache.digest == signature\n",
		"\telseif same then\n",
		"\t\tsame = cache.digest == signature\n",
		"\tend\n",
		"\treturn same\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
end)
