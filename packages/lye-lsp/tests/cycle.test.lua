--[[
	A require cycle read as a whole must give the same answers as reading one of its files.

	A module that `require`s its way back to the one being read gets a placeholder; a value stored
	from that placeholder while the other module was still being read is unknown. The run reads a
	unit's members again once their cycle has settled, so `p.runtime` is the module a one-file
	check sees, and the whole project reports no finding the single file does not.
]]

local test = require("lde-test")
local check = require("lye-lsp.check")
local report = require("lye-lsp.report")
local cache = require("lye-lsp.cache")
local fs = require("fs")
local shared = require("lye-lsp.check.shared")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR) .. "/cycle"
cache.setEnabled(false)

---@param files table<string, string> by relative path
local function writeTree(files)
	fs.rmdir(SCRATCH)
	fs.mkdirAll(SCRATCH)
	for path, source in pairs(files) do
		---@cast path string
		local dir = path:match("^(.*)/[^/]+$")
		if dir then fs.mkdirAll(SCRATCH .. "/" .. dir) end
		fs.write(SCRATCH .. "/" .. path, source)
	end
end

--- Everything one run leaves in this process, dropped: the next run reads the files from
--- scratch rather than answering from the run before it.
local function forget()
	shared.analysesByText = {}
	shared.moduleOnlyByText = {}
	shared.interfacesByText = {}
	shared.cyclePlaceholders = {}
	shared.docsByText = {}
	shared.publishedInterfaces = {}
	shared.analysisConsumers = {}
	shared.declarationsByKey = {}
	shared.methodsByText = {}
end

--- The findings a run reports, as `path:line:column: message`.
---@param paths string[]
local function findingsOf(paths)
	forget()
	local collector = report.collect()
	check.files(paths, collector)
	local lines = {} ---@type string[]
	for _, entry in ipairs(collector.collect) do
		---@cast entry lye.Report.Entry
		lines[#lines + 1] = string.format("%s:%d:%d: %s", entry.path, entry.line or 1,
			entry.column or 1, entry.message or "")
	end
	return lines
end

test.it("a module a require cycle assigns exports a type in both modes", function()
	writeTree({
		["lde.json"] = '{\n\t"name": "cycle",\n\t"version": "0.1.0"\n}\n',
		-- The lazy field lde writes in an `if false` block, typed by the language server.
		["p/init.lua"] = table.concat({
			"local p = {}",
			"",
			"p.isQuiet = false",
			"",
			"if false then",
			'\tp.runtime = require("p.runtime")',
			"end",
			"",
			"return p",
			"",
		}, "\n"),
		-- Requires the module that requires it back, and reads a field of that placeholder.
		["p/runtime.lua"] = table.concat({
			'local lde = require("p")',
			"",
			"local runtime = {}",
			"",
			"---@return boolean",
			"function runtime.isQuiet()",
			"\treturn lde.isQuiet",
			"end",
			"",
			"---@return integer",
			"function runtime.run()",
			"\treturn 1",
			"end",
			"",
			"return runtime",
			"",
		}, "\n"),
		["tests/use.lua"] = table.concat({
			'local lde = require("p")',
			"",
			"return lde.runtime.run()",
			"",
		}, "\n"),
	})
	local init = SCRATCH .. "/p/init.lua"
	local runtime = SCRATCH .. "/p/runtime.lua"
	local use = SCRATCH .. "/tests/use.lua"

	local single = findingsOf({ use })
	local whole = findingsOf({ init, runtime, use })
	test.equal(#single, 0, table.concat(single, "\n"))
	test.equal(#whole, #single, table.concat(whole, "\n"))
	for index = 1, #single do test.equal(whole[index], single[index]) end

	-- The graph is planned from the batch's paths, so the order a run is handed them in must not
	-- change what it says.
	local shuffled = findingsOf({ use, init, runtime })
	test.equal(#shuffled, #single, table.concat(shuffled, "\n"))
end)
