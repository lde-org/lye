--[[
	End-to-end tests for `lye-lsp`.

	These drive the real server the way an editor does: framed bytes in, framed bytes
	out. Every unit of this package works when it is called directly, so only a session
	can catch a fault in how they are wired together.
]]

local test = require("lde-test")
local json = require("lye-json")
local fs = require("fs")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local FIXTURE = TESTS_DIR .. "/fixtures/server.lua"

--- This process's own id. `math.random` alone is not enough: two copies started in the same second
--- seed it identically, so both would write the same files.
local function processId()
	local ok, value = pcall(function()
		local ffi = require("ffi")
		pcall(ffi.cdef, "int getpid(void);")
		return tonumber(ffi.C.getpid())
	end)
	if ok and value then return tostring(value) end
	return tostring({}):match("0x(%x+)") or "0"
end

-- A tag no other test process shares: two acceptance runs of this file must not write the same
-- input or cache files, or one session reads another one's bytes. Within this process the tag is
-- constant, so the suite's own directory still carries an entry from one test to the next.
local RUN_TAG = processId() .. "-" .. tostring(os.time()) .. "-" .. tostring(math.random(1, 1e9))
local CACHE = SCRATCH .. "/session-cache-" .. RUN_TAG

---@param path string
local function quote(path)
	return string.format("%q", path)
end

-- The fixture projects the suite opens are writable: a session leaves `.lye` beside them, a test
-- writes a linked module and another wipes the directory. Each process gets its own copy so two
-- runs never write the same tree.
local WORK = SCRATCH .. "/session-" .. RUN_TAG
fs.rmdir(WORK)
fs.mkdirAll(WORK)
for _, name in ipairs({ "workspace", "package", "interface" }) do
	local status = os.execute("cp -a " .. quote(TESTS_DIR .. "/fixtures/" .. name) .. " " .. quote(WORK .. "/."))
	assert(status == 0 or status == true, "cannot copy fixture " .. name)
	fs.rmdir(WORK .. "/" .. name .. "/.lye")
end

local WORKSPACE = WORK .. "/workspace"
local PACKAGE_PROJECT = WORK .. "/package"
local INTERFACE = WORK .. "/interface"

-- Every session of the suite reads and writes under one directory of its own, wiped first: the
-- entries and the definitions are written there rather than beside the workspace the session was
-- handed, and the first test that reaches a module reads it while the ones after it read the
-- answer, so the whole file runs the same way every time rather than depending on what an earlier
-- run — or another session — left behind.
fs.rmdir(CACHE)
local INPUT = SCRATCH .. "/lsp-test-input-" .. RUN_TAG .. ".bin"

-- `lde` relinks a package's dependencies into the shared `target/` when it thinks they are stale,
-- and two relinks at once can leave a module half written. The lock serialises just that step, so
-- two copies of this file can run at once; where `flock` is absent the command runs unlocked.
local LOCK
if os.execute("command -v flock >/dev/null 2>&1") == 0 then
	LOCK = "flock " .. string.format("%q", SCRATCH .. "/.session-lock")
end

local URI = "file:///tmp/lye-session.lua"

--- A decoded protocol message: the envelope a request or answer carries. What `params` and
--- `result` hold depends on the method, so they are read through the helpers below rather than
--- guessed here.
---@class lye.diagnostics.Message
---@field jsonrpc string?
---@field id integer?
---@field method string?
---@field params unknown
---@field result unknown

---@class lye.diagnostics.Position
---@field line integer
---@field character integer

---@class lye.diagnostics.Range
---@field start lye.diagnostics.Position
---@field ["end"] lye.diagnostics.Position

--- A finding as the server published it.
---@class lye.diagnostics.Diagnostic
---@field message string
---@field code string?
---@field severity integer?
---@field source string?
---@field range lye.diagnostics.Range

--- The params of a `textDocument/publishDiagnostics` notification.
---@class lye.diagnostics.PublishParams
---@field uri string
---@field version integer?
---@field diagnostics lye.diagnostics.Diagnostic[]

--- The options a `client/registerCapability` registration carries, for the extension this test
--- registers: the document selector, the sync kind, and the semantic-token legend.
---@class lye.diagnostics.RegisterOptions
---@field documentSelector { scheme: string, pattern: string }[]
---@field syncKind integer?
---@field legend { tokenTypes: string[] }?

--- One registration of a `client/registerCapability` request.
---@class lye.diagnostics.Registration
---@field method string
---@field registerOptions lye.diagnostics.RegisterOptions

--- One file's findings in a `workspace/diagnostic` answer.
---@class lye.diagnostics.WorkspaceItem
---@field uri string
---@field items lye.diagnostics.Diagnostic[]

---@class lye.diagnostics.WorkspaceAnswer
---@field items lye.diagnostics.WorkspaceItem[]

---@class lye.diagnostics.DocumentAnswer
---@field kind string
---@field items lye.diagnostics.Diagnostic[]

--- A decoded value known to be a table, for the readers below: JSON gives `unknown`, and every
--- field is validated as it is read.
---@param value unknown
---@return table<unknown, unknown>?
local function asTable(value)
	if type(value) ~= "table" then return nil end
	return value
end

---@param value unknown
---@return lye.diagnostics.Position?
local function asPosition(value)
	local raw = asTable(value)
	if not raw then return nil end
	local line, character = raw.line, raw.character
	if type(line) ~= "number" or type(character) ~= "number" then return nil end
	return { line = line, character = character }
end

---@param value unknown
---@return lye.diagnostics.Range?
local function asRange(value)
	local raw = asTable(value)
	if not raw then return nil end
	local start = asPosition(raw.start)
	local stop = asPosition(raw["end"])
	if not start or not stop then return nil end
	return { start = start, ["end"] = stop }
end

---@param value unknown
---@return lye.diagnostics.Diagnostic?
local function asDiagnostic(value)
	local raw = asTable(value)
	if not raw then return nil end
	local message = raw.message
	local range = asRange(raw.range)
	if type(message) ~= "string" or not range then return nil end
	local code, severity, source = raw.code, raw.severity, raw.source
	return {
		message = message,
		range = range,
		code = type(code) == "string" and code or nil,
		severity = type(severity) == "number" and severity or nil,
		source = type(source) == "string" and source or nil,
	}
end

---@param value unknown
---@return lye.diagnostics.Diagnostic[]
local function asDiagnostics(value)
	local list = asTable(value)
	local out = {}
	if not list then return out end
	for index = 1, #list do
		local diagnostic = asDiagnostic(list[index])
		if diagnostic then out[#out + 1] = diagnostic end
	end
	return out
end

---@param value unknown
---@return lye.diagnostics.PublishParams?
local function asPublishParams(value)
	local raw = asTable(value)
	if not raw then return nil end
	local uri, version = raw.uri, raw.version
	if type(uri) ~= "string" then return nil end
	return {
		uri = uri,
		version = type(version) == "number" and version or nil,
		diagnostics = asDiagnostics(raw.diagnostics),
	}
end

--- The encoded token data of a semantic-tokens answer: five integers per token.
---@param value unknown
local function asTokenData(value)
	local raw = asTable(value)
	local list = raw and asTable(raw.data)
	if not list then return nil end
	local data = {}
	for index = 1, #list do
		local number = list[index]
		if type(number) ~= "number" then return nil end
		data[index] = number
	end
	return data
end

---@param value unknown
---@return lye.diagnostics.RegisterOptions?
local function asRegisterOptions(value)
	local raw = asTable(value)
	if not raw then return nil end
	local selectors = {}
	local listed = asTable(raw.documentSelector)
	if listed then
		for index = 1, #listed do
			local entry = asTable(listed[index])
			local scheme, pattern = entry and entry.scheme, entry and entry.pattern
			if type(scheme) == "string" and type(pattern) == "string" then
				selectors[#selectors + 1] = { scheme = scheme, pattern = pattern }
			end
		end
	end
	local tokenTypes = {}
	local legend = asTable(raw.legend)
	local types = legend and asTable(legend.tokenTypes)
	if types then
		for index = 1, #types do
			local name = types[index]
			if type(name) == "string" then tokenTypes[#tokenTypes + 1] = name end
		end
	end
	local syncKind = raw.syncKind
	return {
		documentSelector = selectors,
		syncKind = type(syncKind) == "number" and syncKind or nil,
		legend = { tokenTypes = tokenTypes },
	}
end

---@param value unknown
---@return lye.diagnostics.Registration[]
local function asRegistrations(value)
	local raw = asTable(value)
	local list = raw and asTable(raw.registrations)
	local out = {}
	if not list then return out end
	for index = 1, #list do
		local entry = asTable(list[index])
		local method = entry and entry.method
		local options = entry and asRegisterOptions(entry.registerOptions)
		if type(method) == "string" and options then
			out[#out + 1] = { method = method, registerOptions = options }
		end
	end
	return out
end

---@param value unknown
---@return lye.diagnostics.WorkspaceAnswer?
local function asWorkspaceDiagnostics(value)
	local raw = asTable(value)
	local listed = raw and asTable(raw.items)
	if not listed then return nil end
	local items = {}
	for index = 1, #listed do
		local entry = asTable(listed[index])
		local uri = entry and entry.uri
		if type(uri) == "string" then
			items[#items + 1] = { uri = uri, items = asDiagnostics(entry and entry.items) }
		end
	end
	return { items = items }
end

---@param value unknown
---@return lye.diagnostics.DocumentAnswer?
local function asDocumentDiagnostics(value)
	local raw = asTable(value)
	if not raw then return nil end
	local kind = raw.kind
	if type(kind) ~= "string" then return nil end
	return { kind = kind, items = asDiagnostics(raw.items) }
end

local BROKEN = "local x = 1\nlocal = 2\n"
local VALID = "local x = 1\nlocal y = 2\n"

---@param value unknown
local function frame(value)
	local body = json.encode(value)
	return "Content-Length: " .. #body .. "\r\n\r\n" .. body
end

--- Drive a session. `initialize` is always prepended: a notification sent before the
--- handshake is dropped, so a session that forgot it would assert on silence.
---@param messages (lye.diagnostics.Message|fun(): lye.diagnostics.Message)[]
---@param root string? a workspace to open, for what a document names without requiring it
---@param cache boolean|string? where the session keeps what it works out — the suite's own
--- directory, one it names, or `false` for none named at all, which leaves the workspace's own
---@param capabilities table<string, unknown>? what the client says it can do, for a dynamic registration
---@return lye.diagnostics.Message[] frames
---@return integer exitCode
local function run(messages, root, cache, capabilities)
	local handle = assert(io.open(INPUT, "wb"))
	handle:write(frame({
		jsonrpc = "2.0",
		id = 1,
		method = "initialize",
		params = { capabilities = capabilities or {}, rootUri = root and ("file://" .. root) or nil },
	}))
	for _, message in ipairs(messages) do
		if type(message) == "function" then message = message() end
		handle:write(frame(message))
	end
	handle:close()

	-- `lde run` resolves package dependencies from the working directory, and `io.popen`
	-- close reports the shell's status rather than the child's, so the child prints its
	-- own exit code as the final line. Two sessions at once may make `lde` relink the
	-- package's shared `target/`, which is not concurrent-safe; a lock file keeps one
	-- process's links whole while the other waits its turn.
	local env = cache == false and "" or ("LYE_CACHE_DIR=" .. string.format("%q", cache or CACHE))
	local lock = LOCK and (LOCK .. " ") or ""
	local pipe = assert(io.popen(string.format(
		"cd %q && cat %q | %s %slde run %q 2>/dev/null; echo \"EXIT:$?\"",
		PACKAGE_DIR, INPUT, env, lock, FIXTURE
	)))
	local output = pipe:read("*a")
	pipe:close()

	local code = tonumber(output:match("EXIT:(%d+)%s*$")) or 0
	output = output:gsub("EXIT:%d+%s*$", "")

	local frames, i = {}, 1
	while true do
		local _, stop = output:find("\r\n\r\n", i, true)
		if not stop then break end
		local length = tonumber(output:sub(i, stop - 4):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
		if not length then break end
		frames[#frames + 1] = json.decode(output:sub(stop + 1, stop + length))
		i = stop + 1 + length
	end
	return frames, code
end

--- Write a file a test needs. The scratch directory is outside the repository, so a fixture's
--- linked module is written when the suite runs and never kept in the tree.
---@param path string
---@param content string
local function writeFile(path, content)
	local dir = path:match("^(.*)/[^/]+$")
	fs.mkdirAll(dir)
	local handle = assert(io.open(path, "wb"))
	handle:write(content)
	handle:close()
end

--- A real session ends with `shutdown` then `exit`, and the exit code proves both arrived.
---@param messages lye.diagnostics.Message[]
local function endingWithShutdown(messages)
	messages[#messages + 1] = { jsonrpc = "2.0", id = 2, method = "shutdown" }
	messages[#messages + 1] = { jsonrpc = "2.0", method = "exit" }
	return messages
end

---@param text string
---@param uri string? the document to open, for what its types resolve against
---@return lye.diagnostics.Message
local function didOpen(text, uri)
	return {
		jsonrpc = "2.0",
		method = "textDocument/didOpen",
		params = { textDocument = { uri = uri or URI, languageId = "lua", version = 1, text = text } },
	}
end

--- A change with no range replaces the whole document.
---@param version integer
---@param text string
---@return lye.diagnostics.Message
local function didReplace(version, text)
	return {
		jsonrpc = "2.0",
		method = "textDocument/didChange",
		params = {
			textDocument = { uri = URI, version = version },
			contentChanges = { { text = text } },
		},
	}
end

--- Replace all of line 1, which held a valid statement.
---@param version integer
---@param text string
---@return lye.diagnostics.Message
local function didEdit(version, text)
	return {
		jsonrpc = "2.0",
		method = "textDocument/didChange",
		params = {
			textDocument = { uri = URI, version = version },
			contentChanges = {
				{
					range = {
						start = { line = 1, character = 0 },
						["end"] = { line = 1, character = 11 },
					},
					text = text,
				},
			},
		},
	}
end

---@param frames lye.diagnostics.Message[]
---@param method string
local function findMethod(frames, method)
	for _, message in ipairs(frames) do
		if message.method == method then return message end
	end
end

--- The diagnostics an editor shows as a problem, in the order they were published. An unused
--- local, whose warning every snippet here would otherwise carry, is dropped by name: these tests
--- are about the diagnostics of the code itself.
---@param frames lye.diagnostics.Message[]
---@return lye.diagnostics.PublishParams[]
local function publishedDiagnostics(frames)
	local published = {}
	for _, message in ipairs(frames) do
		if message.method == "textDocument/publishDiagnostics" then
			local params = asPublishParams(message.params)
			if params then
				local kept = {}
				for _, entry in ipairs(params.diagnostics) do
					if not entry.message:match("^unused local") then kept[#kept + 1] = entry end
				end
				params.diagnostics = kept
				published[#published + 1] = params
			end
		end
	end
	return published
end

test.it("reads a lowered document, and reports where the reader wrote it", function()
	-- The fixture plugin compiles `let name: type = value` to a `---@type` annotation over a
	-- `local`. The annotation is text the plugin wrote, so the fault lye finds inside it has to
	-- come back to the line the reader wrote — and the tokens the plugin coloured come back with it.
	local workspace = TESTS_DIR .. "/fixtures/syntax"
	local uri = "file://" .. workspace .. "/main.toy"
	local source = "let holding: number = \"not a number\"\nlet plain: number = 1\n"
	local frames = run(endingWithShutdown({
		didOpen(source, uri),
		{
			jsonrpc = "2.0", id = 7, method = "textDocument/semanticTokens/full",
			params = { textDocument = { uri = uri } },
		},
	}), workspace)

	local params = assert(publishedDiagnostics(frames)[1])
	test.equal(#params.diagnostics, 1, "the value contradicts the type the line declares")
	test.truthy(params.diagnostics[1].message:find("number", 1, true), params.diagnostics[1].message)
	test.equal(params.diagnostics[1].range.start.line, 0, "reported on the line the reader wrote")
	test.equal(params.diagnostics[1].range["end"].line, 0, "and within it")

	-- What the plugin coloured is in the lowered text's offsets and is answered in the reader's.
	local answer
	for _, message in ipairs(frames) do
		if message.id == 7 then answer = message.result end
	end
	local data = assert(asTokenData(answer), "the token answer")
	local lines = {}
	for piece in (source .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = piece end
	local seen, marked = {}, {}
	local line, character = 0, 0
	for index = 1, #data, 5 do
		line = line + data[index]
		character = data[index] == 0 and (character + data[index + 1]) or data[index + 1]
		local text = lines[line + 1] and lines[line + 1]:sub(character + 1, character + data[index + 2])
		seen[data[index + 3]] = true
		marked[#marked + 1] = { line = line, text = text, kind = data[index + 3] }
	end
	test.equal(seen[11], true, "a property is coloured, which is the plugin's own kind")
	test.equal(seen[1], nil, "and nothing lye read out of the text the plugin wrote is sent: a "
		.. "string that exists in the lowered line has no place in the one the reader wrote")

	local names = {}
	for _, token in ipairs(marked) do
		if token.line == 0 then names[#names + 1] = token.text end
	end
	test.equal(table.concat(names, " "), "holding",
		"the name the plugin coloured, in the reader's own offsets")
end)

test.it("registers a plugin's file extension dynamically", function()
	-- A client's document selector is chosen before the server starts, so it cannot know that this
	-- workspace's plugin turns `.toy` into a document lye reads. The server registers the extension
	-- with a client that supports dynamic registration; the client then sends those files through
	-- the same sync and feature handlers as a `.lua` one.
	local project = TESTS_DIR .. "/fixtures/syntax"
	local capabilities = {
		textDocument = {
			synchronization = { dynamicRegistration = true },
			hover = { dynamicRegistration = true },
			completion = { dynamicRegistration = true },
			semanticTokens = { dynamicRegistration = true },
		},
	}
	local frames = run(endingWithShutdown({
		{ jsonrpc = "2.0", method = "initialized", params = {} },
	}), project, nil, capabilities)

	local registration = assert(findMethod(frames, "client/registerCapability"),
		"the extension registration is sent")
	test.truthy(registration, "the extension registration is sent")
	local byMethod = {}
	for _, entry in ipairs(asRegistrations(registration.params)) do
		byMethod[entry.method] = entry.registerOptions
	end
	local open = assert(byMethod["textDocument/didOpen"], "document sync is registered for the extension")
	test.equal(open.documentSelector[1].scheme, "file")
	test.equal(open.documentSelector[1].pattern, "**/*.toy")
	local change = byMethod["textDocument/didChange"]
	test.equal(change.syncKind, 2, "the registration keeps the server's incremental sync")
	test.truthy(byMethod["textDocument/hover"], "hover is registered for the extension")
	test.truthy(byMethod["textDocument/completion"], "completion is registered for the extension")
	local tokens = byMethod["textDocument/semanticTokens"]
	test.truthy(tokens, "semantic tokens are registered for the extension")
	test.truthy(tokens.legend and tokens.legend.tokenTypes, "with the legend the client needs")
end)

test.it("answers initialize with a capabilities object", function()
	local frames = run(endingWithShutdown({}))
	test.equal(frames[1].id, 1)
	local initialized = assert(asTable(frames[1].result), "initialize is answered")
	test.truthy(initialized.capabilities, "capabilities is required by every client")
end)

test.it("publishes a syntax diagnostic when a document with an error is opened", function()
	local frames = run(endingWithShutdown({ didOpen(BROKEN) }))

	test.truthy(findMethod(frames, "textDocument/publishDiagnostics"), "didOpen must publish")
	local params = assert(publishedDiagnostics(frames)[1])
	test.equal(params.uri, URI)
	test.equal(params.version, 1)
	test.equal(#params.diagnostics, 1, "`local = 2` is a syntax error")
	test.equal(params.diagnostics[1].source, "lye")
	test.equal(params.diagnostics[1].severity, 1)
	test.equal(params.diagnostics[1].range.start.line, 1)
	test.equal(params.diagnostics[1].range.start.character, 6)
end)

test.it("publishes the hint that `fun(...):...` says what `function` says", function()
	-- The permissive callable written out is not wrong, so it is published as a hint at the type
	-- it is written in rather than as something to fix.
	local source = "---@param cb fun(...):...\nlocal function take(cb) end\nreturn take\n"
	local frames = run(endingWithShutdown({ didOpen(source) }))

	local params = assert(publishedDiagnostics(frames)[1])
	test.equal(#params.diagnostics, 1, "the hint, and nothing wrong with the code")
	test.equal(params.diagnostics[1].severity, 3, "a hint rather than a warning")
	test.equal(params.diagnostics[1].message,
		"`fun(...):...` is identical to `function`")
	test.equal(params.diagnostics[1].range.start.line, 0)
	test.equal(params.diagnostics[1].range.start.character, 13, "the type is what is marked")
	test.equal(params.diagnostics[1].range["end"].character, 25)
end)

test.it("clears diagnostics when the document is fixed", function()
	local frames = run(endingWithShutdown({ didOpen(BROKEN), didReplace(2, VALID) }))

	local published = publishedDiagnostics(frames)
	test.equal(#published, 2, "an open and a change each publish a full replacement set")
	test.equal(#published[2].diagnostics, 0)
	test.equal(published[2].version, 2)
end)

test.it("publishes a diagnostic after an incremental change introduces an error", function()
	-- The ranged edit changes line 1 from a valid statement into `local = 2`.
	local frames = run(endingWithShutdown({ didOpen(VALID), didEdit(2, "local = 2") }))

	local published = publishedDiagnostics(frames)
	test.equal(#published, 2)
	test.equal(#published[1].diagnostics, 0, "the opening text is valid")
	test.equal(#published[2].diagnostics, 1)
	test.equal(published[2].diagnostics[1].range.start.line, 1)
	test.equal(published[2].diagnostics[1].range.start.character, 6)
end)

test.it("resolves a class another workspace file declares for a document that never requires it", function()
	-- The editor opens one document at startup and has read no other: a parameter typed as
	-- another file's class has to mean that class all the same, or every table built for it is
	-- refused. No document is opened here, so only the workspace scan can know it — which is what
	-- `lye check` reads the pair of files as too.
	local workspace = WORKSPACE
	local uri = "file://" .. workspace .. "/use.lua"
	local source = table.concat({
		"---@param p Point\n",
		"local function f(p)\n",
		"\treturn p.x\n",
		"end\n",
		"f({ x = 1, y = 2 })\n",
	}, "")
	local published = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), workspace))

	test.equal(#published, 1, "opening the document publishes its diagnostics")
	test.equal(#published[1].diagnostics, 0,
		"a table built for the class fits it: "
			.. (published[1].diagnostics[1] and published[1].diagnostics[1].message or "none"))
end)

test.it("resolves a class the document's package has linked into target", function()
	-- `target/` is left out of the workspace walk — it mirrors other packages — and what a
	-- document can reach is what lde linked into its own package: the same resolution a check
	-- does for the package's links.
	local project = PACKAGE_PROJECT
	local uri = "file://" .. project .. "/src/use.lua"
	local source = table.concat({
		"---@param d Dep\n",
		"local function f(d)\n",
		"\treturn d.amount\n",
		"end\n",
		"f({ amount = 1 })\n",
	}, "")
	local published = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))

	test.equal(#published, 1, "opening the document publishes its diagnostics")
	test.equal(#published[1].diagnostics, 0,
		"a table built for the linked class fits it: "
			.. (published[1].diagnostics[1] and published[1].diagnostics[1].message or "none"))
end)

test.it("keeps what a module came to for the session after it", function()
	-- The first session analyses `dep` to answer `require`; the second reads that answer instead
	-- of the file. Both must report the same thing about the caller.
	local project = INTERFACE
	local uri = "file://" .. project .. "/src/use.lua"
	local source = table.concat({
		"local dep = require(\"dep\")\n",
		"local total = dep() + 1\n",
		"return total\n",
	}, "")
	writeFile(project .. "/target/dep.lua", "local function value() return \"x\" end\nreturn value\n")

	local cold = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	local warm = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))

	test.equal(#cold, 1, "the first session publishes on open")
	test.equal(#cold[1].diagnostics, 1, "a string is refused where a number is")
	test.truthy(cold[1].diagnostics[1].message:find("needs numbers", 1, true))
	test.equal(#warm, 1, "so does the second")
	test.equal(warm[1].diagnostics[1].message, cold[1].diagnostics[1].message,
		"and the answer it kept says the same thing")
end)

test.it("reads a module again when the file it names has changed", function()
	-- What a session keeps for a module is only the answer for the links it read it against, so a
	-- dependency that changed on disk is read again rather than answered for.
	local project = INTERFACE
	local uri = "file://" .. project .. "/src/use.lua"
	local module = project .. "/target/dep.lua"
	local source = table.concat({
		"local dep = require(\"dep\")\n",
		"local total = dep() + 1\n",
		"return total\n",
	}, "")

	local text = "local function value() return \"x\" end\nreturn value\n"
	writeFile(module, text)
	local cold = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))

	writeFile(module, "local function value() return 7 end\nreturn value\n")
	local changed = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	writeFile(module, text)

	test.equal(#cold[1].diagnostics, 1, "a string is refused where a number is")
	test.equal(#changed[1].diagnostics, 0, "and the module that now gives a number is read again")
end)

test.it("keeps what it works out beside the workspace it was handed", function()
	-- No directory named: an editor session writes beside the project it opened, so a session
	-- after it on the same project reads what this one worked out, definitions and all.
	local project = INTERFACE
	local uri = "file://" .. project .. "/src/use.lua"
	local source = "local ffi = require(\"ffi\")\nreturn ffi\n"
	local beside = project .. "/.lye"
	fs.rmdir(beside)

	local published = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project, false))

	test.equal(#published, 1, "opening the document publishes its diagnostics")
	test.equal(fs.isdir(beside), true, "the session kept its answers beside the workspace")
	test.equal(fs.isdir(beside .. "/defs"), true, "and the definitions a client opens are there too")
	fs.rmdir(beside)
end)

test.it("holds a `.d.lua` document to its annotations, not to bodies it does not have", function()
	-- A definition file has no bodies: `---@return true?` over `function file:write(...) end` is the
	-- whole of that function, and a name ending `.d.lua` says so without a `---@meta` marker.
	local source = "---@type string\nlocal held = 1\nreturn held\n"
	local asDefinition = publishedDiagnostics(
		run(endingWithShutdown({ didOpen(source, "file:///tmp/held.d.lua") }), nil))
	test.equal(#asDefinition, 1, "the document publishes")
	test.equal(#asDefinition[1].diagnostics, 0, "and a definition file reports nothing")

	local asSource = publishedDiagnostics(
		run(endingWithShutdown({ didOpen(source, "file:///tmp/held.lua") }), nil))
	test.equal(#asSource[1].diagnostics, 1,
		"while the same text in a `.lua` file is held to what it writes")
end)

test.it("reads ffi types only while the ffi plugin is on", function()
	-- The analyzer has no cdef code left in it: the shipped ffi plugin contributes the classes a
	-- block declares and the type of `ffi.new`. Turning it off in `lye.json` removes both, which is
	-- the proof that a dialect can be a plugin rather than a branch in the analyzer.
	local project = WORK .. "/ffi-toggle"
	fs.rmdir(project)
	writeFile(project .. "/lye.json", "{\"plugins\":[\"!ffi\"]}\n")
	local uri = "file://" .. project .. "/main.lua"
	local source = table.concat({
		"local ffi = require(\"ffi\")\n",
		"ffi.cdef[[ typedef struct { int x; } Vec; ]]\n",
		"local v = ffi.new(\"Vec\")\n",
		"v.nope = 1\n",
		"return v\n",
	}, "")

	---@param published lye.diagnostics.PublishParams[]
	---@return boolean
	local function reportsVec(published)
		for _, message in ipairs(published) do
			for _, entry in ipairs(message.diagnostics) do
				if entry.message:match("`nope` is not a field of Vec") then return true end
			end
		end
		return false
	end

	local off = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.falsy(reportsVec(off), "without the plugin the generated class is not there")

	writeFile(project .. "/lye.json", "{\"plugins\":[]}\n")
	local on = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.truthy(reportsVec(on), "with it, the member the block never declared is reported")
	fs.rmdir(project)
end)

test.it("answers workspace and document pull diagnostics", function()
	-- An editor asks for diagnostics itself when it supports pull diagnostics: once for the open
	-- document and once for the whole workspace. The workspace answer has to come from a real
	-- check of files the server never opened, or a closed file can never appear in the Problems list.
	local project = WORK .. "/pull"
	fs.rmdir(project)
	local broken = "local x = \"s\"\nlocal y = x + 1\nreturn y\n"
	writeFile(project .. "/broken.lua", broken)
	writeFile(project .. "/clean.lua", "return 1\n")
	local brokenUri = "file://" .. project .. "/broken.lua"

	local frames = run(endingWithShutdown({
		{
			jsonrpc = "2.0", id = 4, method = "workspace/diagnostic",
			params = { previousResultIds = {} },
		},
		didOpen(broken, brokenUri),
		{
			jsonrpc = "2.0", id = 5, method = "textDocument/diagnostic",
			params = { textDocument = { uri = brokenUri } },
		},
	}), project)

	local workspace
	local document
	for _, message in ipairs(frames) do
		if message.id == 4 then workspace = message.result end
		if message.id == 5 then document = message.result end
	end
	local answer = assert(asWorkspaceDiagnostics(workspace), "workspace/diagnostic is answered")
	local found
	for _, item in ipairs(answer.items) do
		if item.uri == brokenUri then found = item end
	end
	local unopened = assert(found, "the unopened broken file is in the workspace answer")
	test.truthy(#unopened.items > 0, "with the diagnostic a check found in it")
	local pulled = assert(asDocumentDiagnostics(document), "textDocument/diagnostic is answered")
	test.equal(pulled.kind, "full")
	test.truthy(#pulled.items > 0, "with the open document's diagnostic")
	fs.rmdir(project)
end)

test.it("honours diagnostic directives written in the document", function()
	local project = WORK .. "/directives"
	fs.rmdir(project)
	local uri = "file://" .. project .. "/main.lua"
	local source = table.concat({
		"---@diagnostic disable-next-line\n",
		"local x = 1 + \"s\"\n",
		"---@diagnostic disable\n",
		"local y = 1 + \"t\"\n",
		"---@diagnostic enable\n",
		"local z = 1 + \"u\"\n",
		"return x, y, z\n",
	}, "")
	local published = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#published, 1, "the open document publishes once")
	local entries = published[1] and published[1].diagnostics or {}
	test.equal(#entries, 1, "the two disabled lines were kept out and the enabled one was not")
	test.truthy(entries[1].message:find("+", 1, true), "and the one left is the arithmetic fault")
	fs.rmdir(project)
end)

test.it("applies the workspace's diagnostic severity and disable list", function()
	local project = WORK .. "/severity"
	fs.rmdir(project)
	local uri = "file://" .. project .. "/main.lua"
	local source = "local x = 1 + \"s\"\nreturn x\n"
	writeFile(project .. "/lye.json", "{\"diagnostics\":{\"severity\":{\"operator\":\"hint\"}}}\n")
	local hinted = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#hinted, 1, "the document is published")
	test.equal(#hinted[1].diagnostics, 1, "the operator fault is still reported")
	test.equal(hinted[1].diagnostics[1].severity, 3, "at the severity the workspace asked for")

	writeFile(project .. "/lye.json", "{\"diagnostics\":{\"disable\":[\"operator\"]}}\n")
	local off = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#off, 1, "the document is still published")
	test.equal(#off[1].diagnostics, 0, "and the disabled code is not")
	fs.rmdir(project)
end)

test.it("reports uses of any only when the workspace turns unsafe-any on", function()
	local project = WORK .. "/unsafe-any"
	fs.rmdir(project)
	local uri = "file://" .. project .. "/main.lua"
	-- `dofile` is declared as returning `any`: the file it runs can hand back anything. Adding to
	-- that value is allowed by the type rules, and only the optional rule names the use.
	local source = "local value = dofile(\"nothing\")\nreturn value + 1\n"
	local quiet = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#quiet, 1, "the document is published")
	test.equal(#quiet[1].diagnostics, 0, "the code is off until a workspace names it")

	writeFile(project .. "/lye.json", "{\"diagnostics\":{\"severity\":{\"unsafe-any\":\"error\"}}}\n")
	local loud = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#loud, 1, "the document is published again")
	test.equal(#loud[1].diagnostics, 1, "the use of any is reported")
	test.equal(loud[1].diagnostics[1].code, "unsafe-any")
	test.equal(loud[1].diagnostics[1].severity, 1, "at the severity the workspace asked for")
	fs.rmdir(project)
end)

test.it("accepts a written any and a bare table unless the workspace is strict", function()
	local project = WORK .. "/strict"
	fs.rmdir(project)
	local uri = "file://" .. project .. "/main.lua"
	-- `dofile` returns `any`, so adding to its value is a use of an any.
	local source = "---@param a any\n---@param b table\nlocal function f(a, b) return a, b end\n"
		.. "return f, dofile(\"x\") + 1\n"
	local quiet = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#quiet[1].diagnostics, 0, "both are accepted by default")

	writeFile(project .. "/lye.json", "{\"strict\":true}\n")
	local strict = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	local list = strict[1].diagnostics
	test.equal(#list, 3, "strict turns every rule on")
	local codes = {}
	for index = 1, #list do
		local code = list[index].code
		if code then codes[#codes + 1] = code end
		test.equal(list[index].severity, 1, "each is an error under strict")
	end
	table.sort(codes)
	test.equal(table.concat(codes, " "), "no-any plain-table unsafe-any", "strict turns every rule on")

	writeFile(project .. "/lye.json", "{\"strict\":true,\"diagnostics\":{\"severity\":{\"no-any\":\"off\",\"unsafe-any\":\"off\"}}}\n")
	local named = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#named[1].diagnostics, 1, "a code the workspace names keeps its own severity")
	test.equal(named[1].diagnostics[1].code, "plain-table")
	fs.rmdir(project)
end)

test.it("types a C array whose element type is computed at run time", function()
	-- The element type is a string built at run time, so the ffi plugin cannot read it as a type
	-- name and the call falls back to the shipped definitions. Their overload has to say a made
	-- value is cdata: the copy is a use of an any only if it does not.
	local project = WORK .. "/ffi-computed"
	fs.rmdir(project)
	local uri = "file://" .. project .. "/main.lua"
	local source = table.concat({
		'local ffi = require("ffi")\n',
		"---@param elementType string\n",
		"---@param count integer\n",
		"local function grow(elementType, count)\n",
		'\tlocal array = ffi.new(elementType .. "[?]", count)\n',
		"\tffi.copy(array, array, count)\n",
		"\treturn array\n",
		"end\n",
		'return grow("int", 4)\n',
	}, "")
	writeFile(project .. "/lye.json", "{\"diagnostics\":{\"severity\":{\"unsafe-any\":\"error\"}}}\n")
	local published = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#published, 1, "the document is published")
	test.equal(#published[1].diagnostics, 0, "the definitions say a made value is cdata, not any")
	fs.rmdir(project)
end)

test.it("types os.date by the format it is given", function()
	-- `os.date` answers a table only for the two formats that ask for one, and a string for every
	-- other, including no format at all. A single `string|osdate|nil` result makes reading a field
	-- of the table a use of a value that may be nil.
	local project = WORK .. "/os-date"
	fs.rmdir(project)
	local uri = "file://" .. project .. "/main.lua"
	local source = table.concat({
		'local t = os.date("*t")\n',
		"print(t.year + 1)\n",
		'local u = os.date("!*t")\n',
		"print(u.year)\n",
		'local s = os.date("%Y")\n',
		"print(s:upper())\n",
		"print(os.date():upper())\n",
	}, "")
	local published = publishedDiagnostics(run(endingWithShutdown({ didOpen(source, uri) }), project))
	test.equal(#published, 1, "the document is published")
	test.equal(#published[1].diagnostics, 0, "the format decides the result's type")
	fs.rmdir(project)
end)

test.it("exits 0 when exit follows shutdown", function()
	local _, code = run(endingWithShutdown({}))
	test.equal(code, 0)
end)

-- These paths belong to this process alone, and the cache has already carried what the module
-- tests needed from one session to the next; the last test can take them away again.
test.afterAll(function()
	fs.rmdir(WORK)
	fs.delete(INPUT)
	fs.rmdir(CACHE)
end)

return true
