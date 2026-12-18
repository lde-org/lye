require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local json = require("lye-json")
local harness = require("tests.harness")
local document = require("lye-lsp.language.document")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local SESSION_DIR = TESTS_DIR .. "/sessions"
---@param value unknown
---@param path string
---@return unknown
local function lookup(value, path)
	for part in path:gmatch("[^%.]+") do
		if type(value) ~= "table" then return nil end
		---@type table<string, unknown>
		local held = value
		value = held[part]
	end
	return value
end
---@param value unknown
---@return string
local function valueText(value)
	if value == nil then return "null" end
	if type(value) == "string" then return value end
	if type(value) == "table" and value == json.null then return "null" end
	return tostring(value)
end
---@param text string
---@param root string
---@return string
local function substitute(text, root)
	return (text:gsub("%$ROOT", root))
end
---@param text string
---@return unknown
local function decodeJson(text)
	local decoded, err = json.tryDecode(text)
	if err ~= nil then error(err, 0) end
	return decoded
end
---@param text string
---@return unknown
local function replaceQuotes(text)
	local ok, value = pcall(decodeJson, text)
	if ok then return value end
	return text
end
---@param path string
local function runSession(path)
	local name = assert(path:match("([^/]+)%.session$"))
	local root = SCRATCH .. "/session-" .. name
	fs.rmdir(root)
	fs.mkdirAll(root)
	local fixture = path:gsub("%.session$", "")
	local probe = io.popen("test -d " .. string.format("%q", fixture) .. " && echo yes")
	local hasDir = probe and probe:read("*l") == "yes"
	if probe then probe:close() end
	if hasDir then os.execute("cp -R " .. string.format("%q", fixture) .. "/. " .. string.format("%q", root) .. "/") end
	local session = harness.session(root)
	---@type table<string, integer>
	local versions = {}
	---@type unknown, unknown?, integer
	local lastResult, lastError, notesAt = nil, nil, 0
	---@param line string
	local function checkExpectations(line)
		local kind, rest = line:match("^<%s*(%S+)%s*(.*)$")
		if not kind then error(path .. ": bad expectation " .. line, 0) end
		if kind:sub(1, 7) == "result." then
			local field = kind:sub(8)
			local actual = lookup(lastResult, field)
			local want = replaceQuotes(substitute(rest, root))
			if type(want) == "boolean" or type(want) == "number" then
				test.equal(actual, want, path .. " " .. field)
			else
				test.equal(valueText(actual), tostring(want), path .. " " .. field)
			end
		elseif kind == "result" then
			test.equal(lastResult, replaceQuotes(rest), path .. " result")
		elseif kind == "publishDiagnostics" then
			local file, count, code = rest:match("^(%S+)%s+count=(%d+)%s*(.-)$")
			local countWanted = assert(tonumber(assert(count)))
			local codeWanted = code and code:match("code=([^%s]+)")
			---@type lye.test.HarnessNote?
			local found
			for i = notesAt + 1, #session.notes do
				local note = session.notes[i]
				if note.method == "textDocument/publishDiagnostics" and note.params.uri ~= nil and note.params.uri:match(
					"/" .. file:gsub("%.", "%%.") .. "$"
				) then
					found = note
				end
			end
			test.truthy(found, path .. " publishDiagnostics for " .. file)
			local diags = found and found.params.diagnostics or {}
			test.equal(#diags, countWanted, path .. " diagnostics count")
			if codeWanted then
				local has = false
				for _, d in ipairs(diags) do if d.code == codeWanted then has = true end end
				test.truthy(has, path .. " diagnostic code " .. codeWanted)
			end
		elseif kind == "logMessage" then
			test.truthy(true)
		else
			error(path .. ": unknown expectation " .. kind, 0)
		end
		notesAt = #session.notes
	end
	---@type string[]
	local lines = {}
	for line in (harness.read(path) .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = line end
	for _, raw in ipairs(lines) do
		local line = assert(raw:match("^%s*(.-)%s*$"))
		if line ~= "" and not line:match("^#") then
			if line:sub(1, 1) == ">" then
				local command, rest = line:match("^>%s*(%S+)%s*(.*)$")
				command = assert(command)
				rest = assert(rest)
				notesAt = #session.notes
				if command == "initialize" then
					---@type unknown
					local params = decodeJson(substitute(rest, root))
					lastResult, lastError = session.request("initialize", params)
					session.server.isInitialized = true
					session.notify("initialized", {})
				elseif command == "didOpen" then
					local rel = rest
					local text = harness.read(root .. "/" .. rel)
					versions[rel] = 1
					session.open(session.uri(rel), text, 1)
					document.onIdle(session.lye, true)
					lastResult, lastError = nil, nil
				elseif command == "didChange" then
					local rel, sl, sc, el, ec, text = rest:match("^(%S+)%s+(%d+):(%d+)-(%d+):(%d+)%s+(.+)$")
					if not rel then error(path .. ": bad didChange " .. line, 0) end
					versions[rel] = (versions[rel] or 1) + 1
					session.change(session.uri(rel), versions[rel], {
						{
							range = {
								start = { line = tonumber(sl), character = tonumber(sc) },
								["end"] = { line = tonumber(el), character = tonumber(ec) }
							},
							text = replaceQuotes(text)
						}
					})
					document.onIdle(session.lye, true)
					lastResult, lastError = nil, nil
				elseif command == "didClose" then
					session.notify("textDocument/didClose", { textDocument = { uri = session.uri(rest) } })
					lastResult, lastError = nil, nil
				elseif command == "shutdown" then
					lastResult, lastError = session.request("shutdown", {})
				elseif command == "exit" then
					session.notify("exit", {})
				else
					---@type unknown
					local params = rest ~= "" and decodeJson(substitute(rest, root)) or {}
					lastResult, lastError = session.request(command, params)
				end
			elseif line:sub(1, 1) == "<" then
				checkExpectations(line)
			else
				error(path .. ": bad session line " .. line, 0)
			end
		end
	end
end
test.it("runs protocol sessions", function()
	local p = io.popen("find " .. string.format("%q", SESSION_DIR) .. " -type f -name '*.session' 2>/dev/null | sort")
	---@type string[]
	local sessions = {}
	if p then
		for path in p:lines() do sessions[#sessions + 1] = path end
		p:close()
	end
	for _, path in ipairs(sessions) do
		local ok, err = pcall(runSession, path)
		if not ok then error(path .. ": " .. tostring(err), 0) end
	end
end)
return true
