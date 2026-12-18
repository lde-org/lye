require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
---@param path string
---@param content string
local function write(path, content)
	local dir = path:match("^(.*)/[^/]+$")
	fs.mkdirAll(assert(dir))
	local handle = assert(io.open(path, "wb"))
	handle:write(content)
	handle:close()
end
---@param dir string
---@return string[]
local function keptFiles(dir)
	local found = {}
	local pipe = assert(
		io.popen(string.format("find %q -type f \\( -name '*.entry' -o -name '*.sig' \\) 2>/dev/null | sort", dir))
	)
	for line in pipe:lines() do found[#found + 1] = line end
	pipe:close()
	return found
end
---@param dir string
---@return integer
local function entries(dir)
	return #keptFiles(dir)
end
---@param output string
---@return string
local function findings(output)
	return (output:gsub("\nlye: %d+ files checked[^\n]*\n?$", ""))
end
test.it("one budget covers every kind of entry and every version directory", function()
	local cache = require("lye-lsp.cache")
	local dir = SCRATCH .. "/cache-one-budget"
	fs.rmdir(dir)
	local previousRoot = cache.root()
	local wasEnabled = cache.enabled()
	cache.setEnabled(true)
	cache.setRoot(dir)
	cache.setVersion("one-budget")
	local oldDir = dir .. "/0123456789abcdef"
	write(oldDir .. "/deadbeefdeadbeef.entry", "LYE2 an older build was here")
	local payload = string.rep("x", 600 * 1024)
	local kinds = {
		prepass = { version = "one-budget", text = "a", analysis = "b", annotations = { payload } },
		interface = { text = "a", key = "one-budget", module = { variant = "class", payload } },
		findings = { text = "a", key = "one-budget", diagnostics = { { message = payload } } },
		index = { schema = 1, root = "/x", codeVersion = "one-budget", files = { ["/x/a.lua"] = { payload } } },
		module = { text = "a", key = "one-budget", typeHash = "c", requires = { payload } }
	}
	local keys = {}
	for kind, value in pairs(kinds) do
		local key = cache.key("one-budget", kind)
		keys[kind] = key
		test.equal(cache.save(key, value), true, "the " .. kind .. " entry is written")
	end
	local budget = 2 * 1024 * 1024
	local function held()
		local bytes = 0
		for _, entry in ipairs(cache.entries()) do bytes = bytes + entry.size end
		return bytes
	end
	test.truthy(held() > budget, "the entries of every kind together are over the budget")
	local result = assert(cache.sweep(budget), "the sweep runs")
	test.equal(result.versions, 1, "one older build's directory was removed")
	test.equal(fs.isdir(oldDir), false, "an older build's directory is gone, not kept")
	test.truthy(held() <= budget, "and what this version kept fits the one budget: " .. tostring(held()))
	local kept = 0
	for _, key in pairs(keys) do
		if cache.load(key) ~= nil then kept = kept + 1 end
	end
	test.truthy(kept > 0, "the newest entries are kept")
	test.truthy(kept < 5, "the oldest are the ones dropped")
	cache.setVersion(nil)
	cache.setEnabled(wasEnabled)
	cache.setRoot(previousRoot)
end)
return true
