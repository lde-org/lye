--[[
	A `:` method's body has `self` before the parameters its `---@param` lines name, and the
	signature those lines make leaves the receiver out. A parameter written `any`, or not written
	at all, took the type of the parameter after it: `message` was checked as a `winit.Window`.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

--- The messages the analysis reports for a method with `annotations` above it.
---@param annotations string the `---@param` lines above the method
---@return string[]
local function messages(annotations)
	local source = table.concat({
		"---@class Win\n",
		"---@field size number\n",
		"---@class App\n",
		"local App = {}\n",
		annotations,
		"function App:handle(message, window)\n",
		"\tlocal kind = message.type\n",
		"\tlocal size = window.size\n",
		"\tlocal missing = window.missing\n",
		"\treturn kind, size, missing\n",
		"end\n",
		"return App\n",
	}, "")
	local out = {}
	for _, entry in ipairs(lye.analyze(source).diagnostics) do out[#out + 1] = entry.message end
	return out
end

--- Whether a message names `type` as a field `Win` lacks, which is `message` read as a window.
---@param found string[]
local function readsMessageAsWindow(found)
	for _, message in ipairs(found) do
		if message:find("`type` is not a field of Win", 1, true) then return true end
	end
	return false
end

--- Whether `window` is still a window: its missing field is reported.
---@param found string[]
local function readsWindowAsWindow(found)
	for _, message in ipairs(found) do
		if message:find("`missing` is not a field of Win", 1, true) then return true end
	end
	return false
end

test.it("a parameter written any keeps its own type in a method", function()
	local found = messages("---@param message any\n---@param window Win\n")
	test.falsy(readsMessageAsWindow(found), table.concat(found, "; "))
	test.truthy(readsWindowAsWindow(found), table.concat(found, "; "))
end)

test.it("a receiver written after the parameters does not move them", function()
	local found = messages("---@param message any\n---@param window Win\n---@param self App\n")
	test.falsy(readsMessageAsWindow(found), table.concat(found, "; "))
	test.truthy(readsWindowAsWindow(found), table.concat(found, "; "))
end)

test.it("an unwritten parameter does not take the next one's type", function()
	local found = messages("---@param window Win\n")
	test.falsy(readsMessageAsWindow(found), table.concat(found, "; "))
end)
