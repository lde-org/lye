--[[
	Values whose type the program does determine must not come out `unknown`.

	The solver left three families unknown that the code itself answers: the element of a list
	built by `t[#t + 1] = v` read before the write was folded, the literal list a `for` walks,
	and the second result of a method that annotates its parameters but not its `@return`.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local URI = "file:///tmp/round2-unknowns.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class tablelib\n",
		"---@field insert fun(list: table, value: any)\n",
		"table = {}\n",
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

test.it("reads a loop name over a list filled by appending as the element", function()
	-- `files[#files + 1] = path` teaches the list its element type; the `ipairs(files)` after the
	-- loops names that element. It used to settle as unknown because the read was typed before
	-- the writes were folded.
	local result = analyze([[
---@param paths string[]
local function collect(paths)
	local files = {}
	for _, path in ipairs(paths) do
		if path:match("%.lua$") then files[#files + 1] = path end
	end
	for _, path in ipairs(files) do
		local name = path:sub(1, 1)
	end
	return files
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps the literals of a list a loop was written over", function()
	-- `for _, kind in ipairs({ "workspace", "package" })` names the literals it walks. Reading
	-- them as a plain `string` made `{ kind = kind }` a `{ kind: string }` and refused it where
	-- the literal union was promised.
	local result = analyze([[
---@param opts { kind: "workspace"|"package"? }
local function open(opts) end

local function visit()
	for _, kind in ipairs({ "workspace", "package" }) do
		open({ kind = kind })
	end
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads the second result of a method that names its parameters only", function()
	-- `function Server:items(uri)` writes `@param` lines and no `@return`: the body's own result
	-- list is the class field's, so `local ok, found = self:items(uri)` has `found` and not
	-- unknown. The field used to keep the placeholder result the signature started with.
	local result = analyze([[
---@class Item
---@field name string

---@class Store
local Store = {}
Store.__index = Store

---@param self Store
---@param key string
function Store:find(key)
	if key == "" then return nil end
	return true, { name = key }
end

---@param self Store
---@param key string
function Store:use(key)
	local ok, found = self:find(key)
	if not ok or not found then return end
	local name = found.name
	return name
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)
