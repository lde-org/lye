require("lye-lexer.testing.setup")
local test = require("lde-test")
local json = require("lye-json")
local fs = require("fs")
local TESTS_DIR = assert(debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local FIXTURE = TESTS_DIR .. "/fixtures/server.lua"
local URI = "file:///tmp/lye-incremental.lua"
local RUN = 0
---@type string
local RUN_TAG
do
	local ok, value = pcall(function()
		local ffi = require("ffi")
		pcall(ffi.cdef, "int getpid(void);")
		return tonumber(ffi.C.getpid())
	end)
	RUN_TAG = tostring(ok and value and tostring(value) or tostring({}):match("0x(%x+)") or "0") .. "-" .. tostring(
		os.time()
	) .. "-" .. tostring(math.random(1, 1e9))
end
local LOCK
if os.execute("command -v flock >/dev/null 2>&1") == 0 then
	LOCK = "flock " .. string.format("%q", SCRATCH .. "/.session-lock")
end
---@class lye.test.IncrementalFrame
---@field jsonrpc string
---@field id integer?
---@field method string?
---@field result lye.test.IncrementalResult?
---@field params lye.test.IncrementalParams?
---@class lye.test.IncrementalResult
---@field data integer[]?
---@class lye.test.IncrementalParams
---@field diagnostics lye.test.IncrementalDiagnostic[]?
---@field uri string?
---@field version integer?
---@field contentChanges lye.test.IncrementalChange[]?
---@class lye.test.IncrementalDiagnostic
---@field message string
---@field range lye.test.IncrementalRange
---@class lye.test.IncrementalPosition
---@field line integer
---@field character integer
---@class lye.test.IncrementalRange
---@field start lye.test.IncrementalPosition
---@field ["end"] lye.test.IncrementalPosition
---@class lye.test.IncrementalChange
---@field range lye.test.IncrementalRange?
---@field text string
---@param value unknown
local function frame(value)
	local body = json.encode(value)
	return "Content-Length: " .. #body .. "\r\n\r\n" .. body
end
---@return lye.test.IncrementalFrame
local function initialize()
	return { jsonrpc = "2.0", id = 1, method = "initialize", params = { capabilities = {} } }
end
---@param output string
---@return lye.test.IncrementalFrame[]
local function parseFrames(output)
	local frames, at = {}, 1
	while true do
		local _, stop = output:find("\r\n\r\n", at, true)
		if not stop then break end
		local length = tonumber(output:sub(at, stop - 4):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
		if not length then break end
		frames[#frames + 1] = json.decode(output:sub(stop + 1, stop + length))
		at = stop + 1 + length
	end
	return frames
end
---@param messages lye.test.IncrementalFrame[]
---@param options { incremental: boolean?, timing: boolean? }?
---@return lye.test.IncrementalFrame[] frames
---@return integer exitCode
---@return string stderr
local function run(messages, options)
	options = options or {}
	RUN = RUN + 1
	local input = SCRATCH .. "/incremental-input-" .. RUN_TAG .. "-" .. RUN .. ".bin"
	local stderrPath = SCRATCH .. "/incremental-stderr-" .. RUN_TAG .. "-" .. RUN .. ".txt"
	local cacheDir = SCRATCH .. "/incremental-cache-" .. RUN_TAG .. "-" .. RUN
	fs.rmdir(cacheDir)
	local handle = assert(io.open(input, "wb"))
	handle:write(frame(initialize()))
	for _, message in ipairs(messages) do handle:write(frame(message)) end
	handle:close()
	local env = { "LYE_CACHE_DIR=" .. string.format("%q", cacheDir), "LYE_CACHE=off" }
	if options.incremental == false then env[#env + 1] = "LYE_INCREMENTAL=0" end
	if options.timing then env[#env + 1] = "LYE_TRACE=timing" end
	local lock = LOCK and (LOCK .. " ") or ""
	local pipe = assert(
		io.popen(
			string.format(
				"cd %q && cat %q | %s %slde run %q 2> %q; echo \"EXIT:$?\"",
				PACKAGE_DIR,
				input,
				table.concat(env, " "),
				lock,
				FIXTURE,
				stderrPath
			)
		)
	)
	local output = pipe:read("*a")
	pipe:close()
	local code = tonumber(output:match("EXIT:(%d+)%s*$")) or 0
	output = output:gsub("EXIT:%d+%s*$", "")
	local frames = parseFrames(output)
	local stderr = fs.read(stderrPath) or ""
	fs.rmdir(cacheDir)
	fs.delete(input)
	fs.delete(stderrPath)
	return frames, code, stderr
end
local canonical
---@param value table<unknown, unknown>
local function canonicalTable(value)
	if #value > 0 then
		local parts = {}
		for index = 1, #value do parts[index] = canonical(value[index]) end
		return "[" .. table.concat(parts, ",") .. "]"
	end
	local keys = {}
	for key in pairs(value) do keys[#keys + 1] = key end
	---@diagnostic disable-next-line: untyped-param
	table.sort(keys, |a, b| -> tostring(a) < tostring(b))
	local parts = {}
	for _, key in ipairs(keys) do
		parts[#parts + 1] = tostring(key) .. "=" .. canonical(value[key])
	end
	return "{" .. table.concat(parts, ",") .. "}"
end
---@param value unknown
function canonical(value)
	local kind = type(value)
	if kind == "table" then return canonicalTable(value) end
	if kind == "number" then return string.format("%.17g", value) end
	return tostring(value)
end
---@param text string
---@param at string? the document to open, defaulting to the file these tests edit
---@return lye.test.IncrementalFrame
local function didOpen(text, at)
	return {
		jsonrpc = "2.0",
		method = "textDocument/didOpen",
		params = { textDocument = { uri = at or URI, languageId = "lua", version = 1, text = text } }
	}
end
---@param line integer
---@param character integer
---@param at string? the document to ask about
---@param id integer? the request id, 10 for the single-document tests
---@return lye.test.IncrementalFrame
local function hover(line, character, at, id)
	return {
		jsonrpc = "2.0",
		id = id or 10,
		method = "textDocument/hover",
		params = { textDocument = { uri = at or URI }, position = { line = line, character = character } }
	}
end
---@param messages lye.test.IncrementalFrame[]
local function endingWithShutdown(messages)
	messages[#messages + 1] = { jsonrpc = "2.0", id = 2, method = "shutdown" }
	messages[#messages + 1] = { jsonrpc = "2.0", method = "exit" }
	return messages
end
test.it("trims on-demand analyses even when no document is dirty", function()
	local uris = {}
	local messages = {}
	for index = 1, 6 do
		uris[index] = "file:///tmp/lye-budget-" .. index .. ".lua"
		messages[#messages + 1] = didOpen("local value = " .. index .. "\nreturn value\n", uris[index])
	end
	for index = 1, 6 do
		messages[#messages + 1] = hover(1, 7, uris[index], 100 + index)
	end
	local _, code, stderr = run(endingWithShutdown(messages), { timing = true })
	test.equal(code, 0, "the session ended normally")
	local marks = {}
	for line in stderr:gmatch("[^\n]+") do
		if line:match("^lye timing: cache=") then
			marks[#marks + 1] = {
				analyses = tonumber(line:match(" analyses=(%d+)")),
				entries = tonumber(line:match(" entries=(%d+)")),
				bytes = tonumber(line:match(" bytes=(%d+)"))
			}
		end
	end
	test.truthy(#marks >= 12, "an idle pass with nothing dirty still enforces the budget: " .. tostring(#marks) .. " marks")
	local last = assert(marks[#marks])
	test.truthy((last.analyses or 0) <= 4, "the analysis count is held while only requests arrive (last analyses=" .. tostring(last.analyses) .. ", bytes=" .. tostring(last.bytes) .. ")")
	test.truthy((last.bytes or 0) <= 32 * 1024 * 1024, "and so is the byte budget (last analyses=" .. tostring(last.analyses) .. ", bytes=" .. tostring(last.bytes) .. ")")
end)
return true
