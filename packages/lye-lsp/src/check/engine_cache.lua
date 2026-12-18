--[[
	The final findings a completed `lye check` file left, kept for the next run.

	The new checker signs a batch before it checks it, so a warm run that reads this cache can
	answer an unchanged tree before it parses or lowers anything. A hit is the batch's own text,
	the file's text, and every option the analysis was read under. A change to any batch text is a
	miss for the batch: a name another file declares, a global another file writes, or a linked
	member is not something a file-local hash can see. The conservative key is what keeps a warm
	answer from surviving a change that could have reached it.
]]

local fs = require("fs")
local cache = require("lye-lsp.cache")
local shared = require("lye-lsp.check.shared")
local engineOptions = require("lye-lsp.check.engine_options")

-- `fs` matches a glob against a path spelled with the platform's separator and leaves the
-- separator in the pattern as written, so `**/*.lua` matches nothing on Windows.
local sep = string.sub(package.config, 1, 1)

local engineCache = {}

local VERSION = "engine-diagnostics3"

--- The options a file is analysed under, as a stable key: strictness, severity overrides, target
--- and package root. Plugin and feature inputs are already in the analysis key.
---@param path string
---@return string
local function optionsKey(path)
	local options = engineOptions.keyOf(path)
	local severities = {}
	for code, severity in pairs(options.severities or {}) do
		severities[#severities + 1] = tostring(code) .. "=" .. tostring(severity)
	end
	table.sort(severities)
	local target = options.target or {}
	return table.concat({
		options.root or "", options.strict and "1" or "0",
		tostring(target.os or ""), tostring(target.arch or ""),
		table.concat(severities, ","),
	}, "\0")
end

---@class lye.check.EngineCache
---@field keys table<string, string> each file's raw source key
---@field batch string the digest of every path and text in the batch
---@field sources table<string, string> the sources read while building the key

--- Read the batch's texts and make the key a per-file entry is stored under.
---@param paths string[]
---@return lye.check.EngineCache
function engineCache.prepare(paths)
	local keys, sources, parts = {}, {}, {}
	local roots = {}
	for _, path in ipairs(paths) do
		local source = shared.readSource(path)
		local key = type(source) == "string" and shared.textKey(source) or ""
		keys[path] = key
		if type(source) == "string" then sources[path] = source end
		parts[#parts + 1] = path .. "\0" .. key
		local root = shared.packageOf(path) or shared.moduleRoot(path)
		if root ~= nil then roots[root] = true end
	end
	-- A package's links are inputs no batch path names: a class or module can change there while
	-- every file being checked stands still. Hash what `target/` exposes and the configuration each
	-- package reads, so a dependency edit is a miss rather than a stale finding.
	local dependencyParts = {}
	local rootList = {}
	for root in pairs(roots) do rootList[#rootList + 1] = root end
	table.sort(rootList)
	---@param path string
	local function addDependency(path)
		local source = shared.readSource(path)
		if type(source) == "string" then
			dependencyParts[#dependencyParts + 1] = path .. "\0" .. shared.textKey(source)
		end
	end
	for _, root in ipairs(rootList) do
		addDependency(root .. "/lye.json")
		local target = root .. "/target"
		local linked = {}
		if fs.isdir(target) then
			for file in fs.scan(target, "**" .. sep .. "*.lua", {
				absolute = true, followSymlinks = true, ignore = function() return false end,
			}) do linked[#linked + 1] = file end
		end
		table.sort(linked)
		for _, file in ipairs(linked) do addDependency(file) end
	end
	table.sort(dependencyParts)
	parts[#parts + 1] = table.concat(dependencyParts, "\1")
	return {
		keys = keys, sources = sources,
		batch = cache.key(VERSION, table.concat(parts, "\1")),
	}
end

---@param path string
---@param batch lye.check.EngineCache
---@return string
function engineCache.keyFor(path, batch)
	local source = batch.sources[path] or ""
	return cache.key(VERSION, cache.codeVersion(), path, batch.keys[path] or "",
		batch.batch, optionsKey(path))
end

--- The findings a previous run kept for this file, when the whole batch and its options still
--- agree. Nil is a miss, never an empty answer.
---@param path string
---@param batch lye.check.EngineCache
---@return lye.DiagnosticEntry[]?
function engineCache.load(path, batch)
	if not cache.enabled() then return nil end
	local source = batch.sources[path]
	if source == nil then return nil end
	local entry = cache.load(engineCache.keyFor(path, batch))
	if type(entry) ~= "table" or entry.text ~= batch.keys[path] or entry.batch ~= batch.batch then
		return nil
	end
	return entry.diagnostics
end

--- Keep one checked file's final findings. Called only after the analysis completed; an error
--- leaves no entry, so a failed run is not reported as a cached pass.
---@param path string
---@param batch lye.check.EngineCache
---@param entries lye.DiagnosticEntry[]
---@return nil
function engineCache.keep(path, batch, entries)
	if not cache.enabled() then return end
	local stored = {}
	for index, entry in ipairs(entries) do
		stored[index] = {
			code = entry.code, message = entry.message, severity = entry.severity,
			start = entry.start, stop = entry.stop, notes = entry.notes, data = entry.data,
		}
	end
	cache.save(engineCache.keyFor(path, batch), {
		text = batch.keys[path], batch = batch.batch, diagnostics = stored,
	})
end

return engineCache
