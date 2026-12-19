require("lye-lexer.testing.setup")
local test = require("lde-test")
local json = require("lye-json")
local fs = require("fs")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local INPUT = SCRATCH .. "/engine-ordering-input.bin"
local CACHE = SCRATCH .. "/engine-ordering-cache"
local FIXTURE = TESTS_DIR .. "/fixtures/server.lua"
local runProcess = require("lye-lexer.testing.process")
local URI = "file:///f.lua"
fs.rmdir(CACHE)
local BEFORE = table.concat({ "local m = require(\"math\")\n", "local x = m.floor(1)\n", "return x\n" }, "")
local AFTER = BEFORE:gsub("floor%(1%)", "floor(2)")
---@param value unknown
---@return string
local function frame(value)
	local body = json.encode(value) --[[@as string]]
	return "Content-Length: " .. #body .. "\r\n\r\n" .. body
end
---@param text string
---@param change boolean
---@return table<string, unknown>
local function session(text, change)
	local steps = {}
	if change then
		steps[#steps + 1] = {
			jsonrpc = "2.0",
			method = "textDocument/didChange",
			params = { textDocument = { uri = URI, version = 2 }, contentChanges = { { text = AFTER } } }
		}
	end
	steps[#steps + 1] = {
		jsonrpc = "2.0",
		id = 11,
		method = "textDocument/hover",
		params = { textDocument = { uri = URI }, position = { line = 0, character = 12 } }
	}
	steps[#steps + 1] = {
		jsonrpc = "2.0",
		id = 12,
		method = "textDocument/definition",
		params = { textDocument = { uri = URI }, position = { line = 0, character = 12 } }
	}
	steps[#steps + 1] = {
		jsonrpc = "2.0",
		id = 13,
		method = "textDocument/completion",
		params = { textDocument = { uri = URI }, position = { line = 1, character = 13 } }
	}
	steps[#steps + 1] = {
		jsonrpc = "2.0",
		id = 14,
		method = "textDocument/semanticTokens/full",
		params = { textDocument = { uri = URI } }
	}
	local handle = assert(io.open(INPUT, "wb"))
	handle:write(frame({ jsonrpc = "2.0", id = 1, method = "initialize", params = { capabilities = {} } }))
	handle:write(frame({
		jsonrpc = "2.0",
		method = "textDocument/didOpen",
		params = { textDocument = { uri = URI, languageId = "lua", version = 1, text = text } }
	}))
	for _, step in ipairs(steps) do handle:write(frame(step)) end
	handle:write(frame({ jsonrpc = "2.0", method = "exit" }))
	handle:close()
	local output = runProcess({
		script = FIXTURE,
		input = INPUT,
		env = { "LYE_CACHE_DIR=" .. CACHE, "LYE_WORKER_DELAY_MS=80" }
	})
	---@type table<string, unknown>
	local byId = {}
	local at = 1
	while true do
		local _, stop = output:find("\r\n\r\n", at, true)
		if not stop then break end
		local length = tonumber(output:sub(at, stop - 4):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
		if not length then break end
		local message = json.decode(output:sub(stop + 1, stop + length)) --[[@as { id: integer|string?, method: string?, result: unknown }]]
		if message.id ~= nil and message.method == nil then byId[tostring(message.id)] = message.result end
		at = stop + 1 + length
	end
	return byId
end
---@param a unknown
---@param b unknown
---@return boolean
local function same(a, b)
	if type(a) ~= type(b) then return false end
	if type(a) ~= "table" then return a == b end
	local left = a --[[@as table<unknown, unknown>]]
	local right = b --[[@as table<unknown, unknown>]]
	for key, value in pairs(left) do if not same(value, right[key]) then return false end end
	for key in pairs(right) do if left[key] == nil then return false end end
	return true
end
---@param result unknown
---@return unknown
local function completionOrder(result)
	if type(result) ~= "table" then return result end
	local response = result --[[@as table<string, unknown>]]
	local listed = response.items --[[@as table<integer, unknown>?]]
	if type(listed) ~= "table" then return result end
	local items = {}
	for index, item in ipairs(listed) do items[index] = item end
	---@param left table<unknown, unknown>
	---@param right table<unknown, unknown>
	table.sort(
		items,
		|left, right| -> tostring(left.label) .. "\0" .. tostring(left.detail) < tostring(right.label) .. "\0" .. tostring(
			right.detail
		)
	)
	return { isIncomplete = response.isIncomplete, items = items }
end
test.it("answers every first request after an edit against the applied text", function()
	local cold = session(AFTER, false)
	local warm = session(BEFORE, true)
	cold["13"], warm["13"] = completionOrder(cold["13"]), completionOrder(warm["13"])
	test.truthy(cold["11"] and cold["11"].contents, "the cold hover has an answer")
	test.truthy(cold["12"] and cold["12"].uri, "the cold definition has an answer")
	for _, id in ipairs({ "11", "12", "13", "14" }) do
		test.truthy(same(cold[id], warm[id]), "request " .. id .. " agrees: " .. tostring(json.encode(warm[id])) .. " vs " .. tostring(json.encode(cold[id])))
	end
end)
