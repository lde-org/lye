require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/engine-check-fixture"
local MAIN = PACKAGE_DIR .. "/src/main.lua"
local STDERR = SCRATCH .. "/engine-check-stderr.txt"
local runProcess = require("lye-lexer.testing.process")
---@param path string
---@param text string
local function write(path, text)
	local dir = assert(path:match("^(.*)/[^/]+$"))
	fs.mkdirAll(dir)
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
local function fixture()
	fs.rmdir(ROOT)
	write(ROOT .. "/lde.json", '{ "name": "engine-check-fixture", "version": "0.1.0" }\n')
	write(ROOT .. "/src/a.lua", table.concat({
		'---@alias Format "zip" | "tar"\n',
		"---@return Format\n",
		'local function pick() return "zip" end\n',
		"---@return Format\n",
		'local function broken() return "rar" end\n',
		"return pick, broken\n"
	}, ""))
end
---@return string
local function check()
	local output = runProcess({
		script = MAIN, args = { "check", ROOT .. "/src" }, cwd = PACKAGE_DIR, env = { "LYE_CACHE=off" }, stderr = STDERR
	})
	return output .. (fs.read(STDERR) or "")
end
local engine = require("lye-engine")
local directives = require("lye-doc.directives")
local doc = require("lye-doc")
local config = require("lye-lsp.config")
---@param path string
---@return lye.DiagnosticEntry[]
local function editorPublished(path)
	local text = assert(fs.read(path))
	local ws = engine.workspace({ root = ROOT })
	ws:open(path, text, false)
	local entries = directives.apply(
		ws:diagnostics(path),
		text,
		doc.parse(text, nil),
		config.policy(config.forPath(ROOT, ROOT))
	)
	ws:drop()
	return entries
end
test.it("suppresses a disabled missing field in check and editor", function()
	fixture()
	local source = table.concat({
		"---@class DisabledField",
		"local DisabledField = {}",
		"---@diagnostic disable-next-line: undefined-field",
		"local value = DisabledField.missing",
		"return value",
		""
	}, "\n")
	write(ROOT .. "/src/disabled.lua", source)
	local output = check()
	test.falsy(output:find("no field `missing`", 1, true), output)
	local found = false
	for _, entry in ipairs(editorPublished(ROOT .. "/src/disabled.lua")) do
		if entry.code == "missing-field" and entry.message:find("missing", 1, true) then found = true end
	end
	test.falsy(found, "the editor suppresses the disabled field too")
end)
