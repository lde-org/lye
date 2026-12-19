require("lye-lexer.testing.setup")
local test = require("lde-test")
local engine = require("lye-engine")
test.it("keeps the first analysis display stable across a second analysis", function()
	local source = [[
local value = "x"
-- @obs:0 value literal-read
value = 3.5
-- @obs:1 value reassign-read
]]
	local start = assert(source:find("@obs:0"))
	local first = engine.analyze(source, { uri = "file:///tmp/engine-det-1.lua" })
	local variable = assert(engine.lookupAt(first, "value", assert(start - 2)))
	local id = assert(engine.typeAt(first, variable, assert(start - 2)))
	local before = assert(first.file).store:display(id)
	local second = engine.analyze(source, { uri = "file:///tmp/engine-det-2.lua" })
	assert(engine.lookupAt(second, "value", assert(start - 2)))
	test.equal(assert(first.file).store:display(id), before, "the first store still displays its own id")
	test.equal(before, '"x"')
end)
test.it("keeps a map observation stable across two analyses", function()
	local source = [[	local function main()
	do
		local map1 = { a = 1, b = 2 } ; local mapTotal2 = 0 ; for mapKey3, mapValue4 in pairs(map1) do
			mapTotal2 = mapTotal2 + mapValue4
		end
		map1.c = 2 ; local mapRead5 = map1.c ; local dynamic6 = "d" ; map1[dynamic6] = 1 ; local dynamicRead7 = map1[dynamic6]
	end
do
	local forwardFn12 ; local function forwardMake13()
		return function()
			return forwardFn12()
		end
	end
	local forwardClosure14 = forwardMake13() ; function forwardFn12() return 8 end ; local forwardCall15 = forwardClosure14()
end
end
main()
]]
	local observations = {}
	local at = 1
	while true do
		local start, stop, name = source:find("%-%- @obs:%d+ ([%w_]+)", at)
		if not start then break end
		observations[#observations + 1] = { name = name, offset = start - 2 }
		at = stop + 1
	end
	local function texts()
		local result = engine.analyze(source, { uri = "file:///tmp/engine-det-two.lua" })
		local out = {}
		for index, observation in ipairs(observations) do
			local variable = engine.lookupAt(result, observation.name, observation.offset)
			local id = variable and engine.typeAt(result, variable, observation.offset)
			out[index] = id and result.file.store:display(id) or "none"
		end
		return out
	end
	local first = texts()
	local second = texts()
	for index = 1, #first do
		test.equal(second[index], first[index], "observation " .. assert(observations[index]).name)
	end
end)
local fs = require("fs")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("lye-lexer.testing.scratch")(PACKAGE_DIR)
---@param path string
---@param text string
---@return nil
local function write(path, text)
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
test.it("hashes a declared type identically under two workspace root names", function()
	local sig = require("lye-signature")
	local sigWorkspace = require("lye-signature.workspace")
	local sigPersist = require("lye-signature.persist")
	local sigFields = require("lye-signature.fields")
	local resolve = require("lye-resolve")
	local preludeBytes = require("lye-prelude")
	local source = table.concat({
		"---@class RootIndependent\n",
		"---@field value integer\n",
		"local RootIndependent = {}\n",
		"return RootIndependent\n",
	})
	---@param root string
	---@return { hash: integer, canonical: string }
	local function info(root)
		fs.mkdirAll(root)
		write(root .. "/decl.lua", source)
		local ws = sigWorkspace.new(resolve.config(root), preludeBytes, nil)
		local file = assert(sigPersist.ensureFile(ws, root .. "/decl.lua"))
		local id = assert(sigFields.classOf(ws, file.index, "RootIndependent"))
		return { hash = ws.store:hashOf(id), canonical = ws.store:canonicalKey(id) }
	end
	local short = info(SCRATCH .. "/det-root-a")
	local long = info(SCRATCH .. "/det-root-b-with-a-longer-name")
	test.equal(short.hash, long.hash, "declaration row hash")
	test.equal(short.canonical, long.canonical, "declaration canonical key")
end)
test.it("gives identical diagnostics under two workspace root names", function()
	local source = table.concat({
		"---@class Scope\n",
		"---@field branch string?\n",
		"---@field children Scope[]\n",
		"---@param scope Scope\n",
		"local function walk(scope)\n",
		"\tlocal children = scope.children\n",
		"\tlocal index = 1\n",
		"\twhile index <= #children do\n",
		"\t\tlocal child = children[index]\n",
		"\t\tif child.branch then\n",
		"\t\t\tlocal group = {}\n",
		"\t\t\tlocal nextIndex = index\n",
		"\t\t\twhile nextIndex <= #children do\n",
		"\t\t\t\tlocal candidate = children[nextIndex]\n",
		"\t\t\t\tlocal branch = candidate.branch\n",
		"\t\t\t\tif not branch then break end\n",
		"\t\t\t\tgroup[#group + 1] = candidate\n",
		"\t\t\t\tnextIndex += 1\n",
		"\t\t\t\tif branch == \"else\" then break end\n",
		"\t\t\tend\n",
		"\t\t\tfor _, clause in ipairs(group) do walk(clause) end\n",
		"\t\t\tindex = nextIndex\n",
		"\t\telse\n",
		"\t\t\twalk(child)\n",
		"\t\t\tindex = index + 1\n",
		"\t\tend\n",
		"\tend\n",
		"end\n",
		"return walk\n",
	})
	---@param root string
	---@return string
	local function findings(root)
		local result = engine.analyze(source, { root = root, uri = "file://" .. root .. "/walk.lua" })
		local out = {}
		for index, diagnostic in ipairs(result.diagnostics or {}) do
			out[index] = tostring(diagnostic.code) .. ":" .. tostring(diagnostic.message)
		end
		local workspace = result.workspace
		if workspace ~= nil then workspace:drop() end
		return table.concat(out, "\n")
	end
	local short = findings(SCRATCH .. "/det-source-a")
	local long = findings(SCRATCH .. "/det-source-b-with-a-longer-name")
	test.equal(short, long, "diagnostics match across roots")
	test.equal(short, "", "the report is clean")
end)
test.it("parks a document and reopens it with the same display", function()
	local root = SCRATCH .. "/park-determinism"
	fs.mkdirAll(root .. "/lib")
	write(root .. "/lib/box.lua", table.concat({
		"---@class Box\n",
		"---@field kind string\n",
		"local Box = {}\n",
		"function Box.new()\n",
		"\treturn setmetatable({ kind = 'box' }, { __index = Box })\n",
		"end\n",
		"return Box\n"
	}))
	local source = table.concat({
		"local Box = require('lib.box')\n",
		"local made = Box.new()\n",
		"local function read()\n",
		"\t-- @obs:0 made\n",
		"\treturn made\n",
		"end\n",
		"return read\n"
	})
	local uri = "file://" .. root .. "/use.lua"
	write(root .. "/use.lua", source)
	local offset = assert(source:find("@obs:0")) - 2
	---@param result lye.engine.Result
	---@return string
	local function hovered(result)
		local variable = assert(engine.lookupAt(result, "made", offset))
		local id = assert(engine.typeAt(result, variable, offset))
		return assert(result.file).store:display(id)
	end
	local ws = engine.workspace({ root = root })
	local expected
	for iteration = 1, 50 do
		local opened = assert(ws:open(uri, source))
		local before = hovered(opened)
		if expected == nil then expected = before end
		test.equal(before, expected, "the live display, iteration " .. iteration)
		assert(ws:park(uri), "the document parked")
		test.equal(ws:analysis(uri), nil, "a parked document is not live")
		collectgarbage("collect")
		local reopened = assert(ws:open(uri, source))
		test.equal(hovered(reopened), before, "the display after park and reopen, iteration " .. iteration)
	end
	ws:drop()
end)

test.it("keeps two workspaces with the same relative layout and different classes apart", function()
	local base = SCRATCH .. "/relative-isolation"
	local rootA, rootB = base .. "/a", base .. "/b"
	local cacheDir = SCRATCH .. "/relative-isolation-cache"
	pcall(fs.rmdir, base)
	pcall(fs.rmdir, cacheDir)
	fs.mkdirAll(rootA .. "/src")
	fs.mkdirAll(rootB .. "/src")
	write(rootA .. "/src/a.lua", table.concat({
		"---@class Shared\n",
		"---@field alpha integer\n",
		"---@class OnlyA\n",
		"---@field gamma boolean\n",
		"local Shared = {}\n",
		"return Shared\n",
	}))
	write(rootB .. "/src/a.lua", table.concat({
		"---@class Shared\n",
		"---@field beta string\n",
		"---@class OnlyB\n",
		"---@field delta boolean\n",
		"local Shared = {}\n",
		"return Shared\n",
	}))
	local mainA = table.concat({
		"local Shared = require(\"src.a\")\n",
		"---@param thing Shared\n",
		"---@param only OnlyA\n",
		"local function read(thing, only)\n",
		"\tlocal alpha = thing.alpha\n",
		"\tlocal gamma = only.gamma\n",
		"\treturn alpha + (gamma and 1 or 0)\n",
		"end\n",
		"return read\n",
	})
	local mainB = table.concat({
		"local Shared = require(\"src.a\")\n",
		"---@param thing Shared\n",
		"---@param only OnlyB\n",
		"local function read(thing, only)\n",
		"\tlocal beta = thing.beta\n",
		"\tlocal delta = only.delta\n",
		"\treturn beta .. (delta and \"!\" or \"?\")\n",
		"end\n",
		"return read\n",
	})
	write(rootA .. "/src/use.lua", mainA)
	write(rootB .. "/src/use.lua", mainB)
	local uriA = "file://" .. rootA .. "/src/use.lua"
	local uriB = "file://" .. rootB .. "/src/use.lua"
	---@param ws lye.engine.Workspace
	---@param uri string
	---@return string
	local function findings(ws, uri)
		local out = {}
		for _, diagnostic in ipairs(ws:diagnostics(uri, true)) do
			out[#out + 1] = tostring(diagnostic.code) .. ":" .. tostring(diagnostic.message)
		end
		return table.concat(out, " | ")
	end
	---@param result lye.engine.Result
	---@param source string
	---@param name string
	---@return string
	local function hovered(result, source, name)
		local offset = assert(source:find(name, 1, true))
		local variable = assert(engine.lookupAt(result, name, offset))
		local id = assert(engine.typeAt(result, variable, offset))
		return assert(result.file).store:display(id)
	end
	---@param ws lye.engine.Workspace
	---@return integer
	local function persist(ws)
		local count = 0
		while ws:persistStep() do count = count + 1 end
		return count
	end
	---@param ws lye.engine.Workspace
	---@param root string
	---@return boolean
	local function cached(ws, root)
		local index = ws.sig.fileByPath[root .. "/src/a.lua"]
		local record = index and ws.sig.files[index]
		return record ~= nil and record.cacheValidated == true
	end
	local wsA = engine.workspace({ root = rootA, cacheDir = cacheDir })
	local wsB = engine.workspace({ root = rootB, cacheDir = cacheDir })
	local openedA = assert(wsA:open(uriA, mainA))
	local openedB = assert(wsB:open(uriB, mainB))
	test.equal(engine.modulePath(uriA, "src.a"), rootA .. "/src/a.lua")
	test.equal(engine.modulePath(uriB, "src.a"), rootB .. "/src/a.lua")
	-- Interleave diagnostics and type queries while both workspaces stay live.
	test.equal(findings(wsA, uriA), "", "root A is clean")
	test.equal(findings(wsB, uriB), "", "root B is clean")
	test.equal(hovered(openedA, mainA, "alpha"), "integer")
	test.equal(hovered(openedB, mainB, "beta"), "string")
	test.equal(findings(wsA, uriA), "", "root A stays clean after root B checks")
	test.equal(findings(wsB, uriB), "", "root B stays clean after root A checks")
	test.equal(hovered(openedA, mainA, "gamma"), "boolean")
	test.equal(hovered(openedB, mainB, "delta"), "boolean")
	test.truthy(persist(wsA) > 0, "root A wrote its dependency cache")
	test.truthy(persist(wsB) > 0, "root B wrote its dependency cache")
	wsA:drop()
	wsB:drop()
	-- Reopen both roots warm against the same cache directory, interleaving reads.
	local warmA = engine.workspace({ root = rootA, cacheDir = cacheDir })
	local warmB = engine.workspace({ root = rootB, cacheDir = cacheDir })
	local warmOpenedA = assert(warmA:open(uriA, mainA, true))
	local warmOpenedB = assert(warmB:open(uriB, mainB, true))
	test.equal(engine.modulePath(uriA, "src.a"), rootA .. "/src/a.lua")
	test.equal(engine.modulePath(uriB, "src.a"), rootB .. "/src/a.lua")
	test.truthy(cached(warmA, rootA), "root A read its dependency from cache")
	test.truthy(cached(warmB, rootB), "root B read its dependency from cache")
	---@param ws lye.engine.Workspace
	local function finish(ws)
		while true do
			local _, worked = ws:checkStep()
			if not worked then break end
		end
	end
	finish(warmA)
	finish(warmB)
	test.equal(findings(warmA, uriA), "", "warm root A is clean")
	test.equal(findings(warmB, uriB), "", "warm root B is clean")
	test.equal(hovered(warmOpenedA, mainA, "alpha"), "integer")
	test.equal(hovered(warmOpenedB, mainB, "beta"), "string")
	test.equal(findings(warmA, uriA), "", "warm root A stays clean after root B checks")
	test.equal(findings(warmB, uriB), "", "warm root B stays clean after root A checks")
	warmA:drop()
	warmB:drop()
end)
