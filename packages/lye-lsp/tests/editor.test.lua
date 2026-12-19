require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local position = require("lye-framework.position")
local harness = require("tests.harness")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local EDITOR_DIR = TESTS_DIR .. "/editor"
---@class lye.test.Marker
---@field line integer
---@field character integer
---@class lye.test.Query
---@field kind string
---@field marker string
---@field expected string
---@class lye.test.Section
---@field name string
---@field lines string[]
---@class lye.test.FixtureFile
---@field name string
---@field source string
---@field markers table<string, lye.test.Marker>
---@field queries lye.test.Query[]
---@param dir string
---@return string[]
local function listFixtures(dir)
	-- `fs.scan`, not a shell `find`: Windows' `find` searches text, so a shell walk listed nothing
	-- there and every fixture was skipped without a failure.
	---@type string[]
	local out = {}
	for path in fs.scan(dir, "**/*.lua", { absolute = true }) do
		path = path:gsub("\\", "/")
		if not path:match("%.expected%.lua$") then out[#out + 1] = path end
	end
	table.sort(out)
	test.greater(#out, 0, "fixtures found under " .. dir)
	return out
end
---@param path string
---@return lye.test.FixtureFile[]
local function parseFixture(path)
	local source = harness.read(path)
	---@type lye.test.Section[]
	local sections = { { name = "main.lua", lines = {} } }
	-- A Windows checkout writes `\r\n`; the `\r` is not part of a query's expected text.
	for line in (source .. "\n"):gmatch("(.-)\r?\n") do
		local file = line:match("^%-%-%- file:%s*(.+)$")
		if file then
			sections[#sections + 1] = { name = assert(file:match("^%s*(.-)%s*$")), lines = {} }
		else
			local held = assert(sections[#sections])
			held.lines[#held.lines + 1] = line
		end
	end
	---@type lye.test.FixtureFile[]
	local files = {}
	for _, section in ipairs(sections) do
		if #section.lines > 0 or #sections > 1 then
			---@type table<string, lye.test.Marker>
			local markers = {}
			---@type lye.test.Query[]
			local queries = {}
			for index, line in ipairs(section.lines) do
				local name, caret = line:match("^%-%-@%s*(%S+)%s*(.*)$")
				if name and caret then
					local col = line:find("^", 1, true)
					if col and index > 1 then
						markers[name] = { line = index - 2, character = col - 2 }
					end
				end
				local query = line:match("^%-%-%?%s*(.+)$")
				if query then
					local kind, name2, expected = query:match("^(%w+)@(%S+):%s*(.*)$")
					if kind and name2 and expected then
						queries[#queries + 1] = { kind = kind, marker = name2, expected = expected }
					end
				end
			end
			files[#files + 1] = {
				name = section.name,
				source = table.concat(section.lines, "\n") .. "\n",
				markers = markers,
				queries = queries
			}
		end
	end
	return files
end
---@param result lye.test.HarnessResponse?
---@return string
local function textOfHover(result)
	if result == nil then return "<none>" end
	local contents = result.contents
	if type(contents) == "string" then return contents end
	if type(contents) == "table" then
		if type(contents.value) == "string" then return contents.value end
		---@type string[]
		local lines = {}
		for i = 1, #contents do
			local value = contents[i]
			if type(value) == "string" then lines[#lines + 1] = value end
		end
		if #lines > 0 then return table.concat(lines, "\n") end
	end
	return tostring(contents)
end
---@param result lye.test.HarnessResponse?
---@param root string
---@return string
local function locationText(result, root)
	if result == nil then return "<none>" end
	---@type lye.test.HarnessLocation?
	local held = nil
	if result.uri and result.range then
		held = { uri = result.uri, range = result.range }
	else
		local first = result[1]
		if first and first.uri and first.range then held = { uri = first.uri, range = first.range } end
	end
	if held == nil then return "<none>" end
	local path = held.uri:gsub("^file://", "")
	if path:sub(1, #root + 1) == root .. "/" then path = path:sub(#root + 2) end
	return string.format("%s:%d:%d", path, held.range.start.line + 1, held.range.start.character + 1)
end
---@param path string
local function runFixture(path)
	local files = parseFixture(path)
	local name = assert(path:match("([^/]+)%.lua$"))
	local root = SCRATCH .. "/editor-" .. name:gsub("[^%w]+", "-")
	fs.rmdir(root)
	local session = harness.session(root)
	session.initialize({ rootUri = "file://" .. root, capabilities = {} })
	for _, file in ipairs(files) do
		harness.write(root .. "/" .. file.name, file.source)
		session.open(session.uri(file.name), file.source)
	end
	for _, file in ipairs(files) do
		for _, query in ipairs(file.queries) do
			local marker = assert(file.markers[query.marker], path .. ": no marker " .. query.marker)
			local pos = { line = marker.line, character = marker.character }
			if query.kind == "hover" then
				local result = session.request("textDocument/hover", {
					textDocument = { uri = session.uri(file.name) },
					position = pos
				})
				local actual = textOfHover(result)
				test.truthy(actual:find(query.expected, 1, true) ~= nil, path .. " hover: " .. actual)
			elseif query.kind == "definition" then
				local result = session.request("textDocument/definition", {
					textDocument = { uri = session.uri(file.name) },
					position = pos
				})
				test.equal(locationText(result, root), query.expected, path .. " definition")
			elseif query.kind == "completion" then
				local result = session.request("textDocument/completion", {
					textDocument = { uri = session.uri(file.name) },
					position = pos
				})
				---@type string[]
				local labels = {}
				for _, item in ipairs(result and result.items or {}) do labels[#labels + 1] = item.label end
				local actual = table.concat(labels, ", ")
				local at = 1
				for wanted in query.expected:gmatch("[^,]+") do
					local trimmed = assert(wanted:match("^%s*(.-)%s*$"))
					local found = assert(actual:find(trimmed, at, true), path .. " completion missing " .. trimmed)
					at = found + #trimmed
				end
			elseif query.kind == "signature" then
				local result = session.request("textDocument/signatureHelp", {
					textDocument = { uri = session.uri(file.name) },
					position = pos
				})
				local signatures = result and result.signatures
				local index = result and result.activeSignature and (result.activeSignature + 1) or 1
				local sig = signatures and signatures[index]
				local actual = sig and sig.label or "<none>"
				test.truthy(actual:find(query.expected, 1, true) ~= nil, path .. " signature: " .. actual)
			elseif query.kind == "tokens" then
				local result = session.request("textDocument/semanticTokens/full", {
					textDocument = { uri = session.uri(file.name) }
				})
				local actual = result and result.data and #result.data > 0 and "tokens" or "none"
				test.truthy(actual:find(query.expected, 1, true) ~= nil, path .. " tokens: " .. actual)
			end
		end
	end
	session.request("shutdown", {})
end
test.it("runs editor fixtures", function()
	for _, path in ipairs(listFixtures(EDITOR_DIR .. "/features")) do
		local ok, err = pcall(runFixture, path)
		if not ok then error(path .. ": " .. tostring(err), 0) end
	end
end)
return true
