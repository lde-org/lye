--[[
	The pre-pass: every file of the batch is lowered, its annotations are read, its methods are
	scanned and its plugins are asked what it declares, before any analysis runs. What a file came
	to needs no other file, so a cold run hands the work to its workers and reads their answers
	back from the cache a warm run reads its own from.

	The entry is keyed by every input — the text, the plugins that read it, and the code that
	worked it out — so a hit is an answer and a miss is the only other outcome. On a miss the text
	is tokenized once for both readers.
]]

local env = require("env")
local cache = require("lye-lsp.cache")
local Index = require("lye-lsp.index")
local doc = require("lye-doc")
local lexer = require("lye-lexer")
local methodIndex = require("lye-lsp.method_index")
local schedule = require("lye-lsp.schedule")
local timing = require("lye-lsp.timing")
local plugin = require("lye-plugin")
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")

local prepass = {}

--- The roots a batch can find a persisted index under: the directory the run was started in, the
--- directory the batch lives under, and each package its files belong to. A root is only ever
--- asked for an entry; a check never builds one, because building it is the reading this is here
--- to avoid.
---@param paths string[]
---@return string[]
local function indexRoots(paths)
	local roots, seen = {}, {}
	---@param root string?
	local function addRoot(root)
		if type(root) ~= "string" or root == "" then return end
		local held = root:gsub("[/\\]+$", "")
		if held == "" then held = "/" end
		if seen[held] then return end
		seen[held] = true
		roots[#roots + 1] = held
	end
	addRoot(env.cwd())
	addRoot(shared.commonRoot(paths))
	for _, path in ipairs(paths) do addRoot(shared.packageOf(path)) end
	return roots
end

--- The index records a loaded entry holds for the files being checked, by absolute path. The
--- entry for a workspace describes its sources; the entry for a package root describes the files
--- linked into its `target/`, which a batch can name as well. Both are read, each once, and an
--- entry that is missing, corrupt or from another version is simply not there: `open` never
--- builds, syncs or writes.
---@param paths string[]
local function indexedFiles(paths)
	if #paths == 0 then return nil end
	local wanted, remaining = {}, 0
	for _, path in ipairs(paths) do
		local at = shared.absolute(path)
		if not wanted[at] then
			wanted[at] = true
			remaining += 1
		end
	end
	if remaining == 0 then return nil end

	local records = {}
	local index = Index.new()
	for _, root in ipairs(indexRoots(paths)) do
		if remaining == 0 then break end
		for _, kind in ipairs({ "workspace", "package" }) do
			local entry = index:open(root, { kind = kind })
			for path, record in pairs(entry and entry.files or {}) do
				if wanted[path] and records[path] == nil then
					records[path] = record
					remaining -= 1
				end
			end
		end
	end
	return records
end

--- What an index record says a document annotates, in the shape `doc.parse` returns: the
--- annotations the analyzer and `classes.declare` read, and nothing that would need the source.
--- The record's own tables are used as they are: a worker state reads them after the copy into
--- because nothing in a check writes to an annotation.
---@param record lye.lsp.IndexFile
---@return lye.doc.File
local function annotationDoc(record)
	return {
		annotations = record.annotations --[[@as lye.doc.Annotation[] ]],
		isDefinition = record.isDefinition == true,
	}
end

--- Whether an entry is one this code wrote, in the shape the pre-pass reads. A truncated entry
--- that still reads, or one some other writer put under a key this run shares, is a miss rather
--- than a crash in `classes.declare`: every field is one the run itself will index.
---@param entry table<string, unknown>
local function isPreparedEntry(entry)
	if type(entry.version) ~= "string" or type(entry.text) ~= "string"
		or type(entry.analysis) ~= "string" then
		return false
	end
	if type(entry.isParsed) ~= "boolean" then return false end
	if entry.lowered ~= nil and type(entry.lowered) ~= "string" then return false end
	if entry.annotations ~= nil and type(entry.annotations) ~= "table" then return false end
	if entry.isParsed then
		if type(entry.annotations) ~= "table" then return false end
		for _, annotation in ipairs(entry.annotations --[[@as lye.doc.Annotation[] ]]) do
			if type(annotation) ~= "table" then return false end
		end
	end
	for _, field in ipairs({ "methods", "declarations", "stages" }) do
		local list = entry[field]
		if list ~= nil then
			if type(list) ~= "table" then return false end
			for _, value in ipairs(list --[[@as table<unknown, unknown>[] ]]) do
				if type(value) ~= "table" then return false end
			end
		end
	end
	local requires = entry.requires
	if requires ~= nil then
		if type(requires) ~= "table" then return false end
		for _, name in ipairs(requires --[[@as string[] ]]) do
			if type(name) ~= "string" then return false end
		end
	end
	return true
end

--- The annotations an entry holds, in the shape `doc.parse` answers with. `false` is the answer
--- of a text that could not be read as one, which has no annotations to hand to a batch.
---@param entry table<string, unknown>
---@return lye.doc.File|false
local function annotationFrom(entry)
	if entry.isParsed ~= true then return false end
	return {
		annotations = entry.annotations --[[@as lye.doc.Annotation[] ]],
		isDefinition = entry.isDefinition == true,
	}
end

--- What the pre-pass worked out about a file, kept between runs: the lowered text and the way back
--- to the document, its annotations, its methods and what its plugins declare. Every input is in
--- the key — the text, the plugins that read it, the code that worked it out — so an entry found
--- there is an answer and a miss is the only other outcome; nothing else has to invalidate it.
---
--- On a miss the text is tokenized once for both readers: `doc.parse` takes the tokens it already
--- has, and `methodIndex.scan` takes the same ones, where each would otherwise lex the file alone.
---@param path string
---@param source string
---@param records table<string, lye.lsp.IndexFile>? the declaration index's records, when the run could read them
---@param isRead boolean whether a kept entry may answer: a warm run, or this run's own workers
---@param isStored boolean? whether a miss is written for another process of this run to read; a caller that reads kept entries without saying otherwise writes what it works out
---@return string written the text lye reads
---@return lye.plugin.Map map the way a finding comes back to the document
---@return string key the analysis key of the text
---@return lye.doc.File|false annotations the text's annotations, or `false` when it has none to read
---@return lye.WorkspaceMethod[] methods the methods the file declares
---@return lye.doc.File[] declarations what its plugins declare for the workspace
---@return boolean isLoaded whether a previous run or the index answered, rather than this one reading the text
---@return string[]? requires the literal names the text requires, when the tokens were read here
local function prepared(path, source, records, isRead, isStored)
	local specs = plugins.pluginsFor(path)
	local digest = plugin.digest(specs)
	-- The lowering depends on the plugins, but the answer kept beside it also carries the analysis
	-- key, which the feature flags take part in. A flag turned on in `lye.json` is a different key
	-- and so a different entry.
	local preparedDigest = digest .. "\0" .. plugins.featureKey(path)
	local entry = isRead and cache.loadPrepared(source, preparedDigest) or nil
	if type(entry) == "table" and isPreparedEntry(entry --[[@as table<string, unknown> ]])
		and entry.version == cache.codeVersion() and entry.text == shared.textKey(source) then
		local written, map = plugins.rebuildLowering(source, entry.stages --[[@as lye.plugin.Edit[][]? ]])
		-- The entry has to rebuild the text it says it holds: a lowered text with no way back, or
		-- stages that rebuild another text, are a corrupt answer rather than a usable one.
		if written and entry.lowered == (written ~= source and written or nil) then
			local annotations = annotationFrom(entry)
			local key = type(entry.analysis) == "string" and entry.analysis
			or plugins.analysisKey(path, written)
			local methods = entry.methods or {}
			local declarations = entry.declarations or {}
			shared.docsByText[key] = annotations
			-- The same parse, methods and declarations are what the farm looks up, by the text and
			-- the plugins rather than by this path: a linked module is this text under another
			-- name. A run whose workers worked the text out wrote them under the key they read
			-- them with, and this run reads them back here.
			if type(annotations) == "table" then
				shared.docsByText[shared.textKey(written)] = annotations
				shared.methodsByText[shared.textKey(written)] = methods
				shared.declarationsByKey[key] = declarations
			end
			---@cast map lye.plugin.Map
			plugins.rememberLowering(path, source, digest, written, map)
			return written, map, key, annotations, methods, declarations, true,
			entry.requires --[[@as string[]? ]]
		end
	end

	local written, map = plugins.lowered(path, source)
	local key = plugins.analysisKey(path, written)
	local annotations ---@type lye.doc.File|false
	local methods = {} ---@type lye.WorkspaceMethod[]
	local isLoaded = false
	local requires ---@type string[]?
	-- A lowered text is not the text the index read, and its annotations are the ones the plugin
	-- wrote rather than the ones in the file: those are parsed as they are.
	local record = records and written == source and records[shared.absolute(path)] or nil
	local tokens ---@type lye.lexer.Tokens?
	if record and record.hash == shared.textKey(source) then
		annotations = annotationDoc(record)
		methods = methodIndex.scan(written, annotations.annotations)
		isLoaded = true
	else
		local isTokenized, scanned = pcall(lexer.tokenize, written)
		if isTokenized then
			tokens = scanned --[[@as lye.lexer.Tokens ]]
			-- The schedule needs the literal requires, and the tokens are here anyway: reading them
			-- now saves the scheduler from lexing the same text again before any analysis runs.
			requires = schedule.requiresIn(tokens --[[@as lye.lexer.Tokens ]])
			local isParsed, parsed = pcall(doc.parse, written, tokens)
			if isParsed then
				annotations = parsed
				methods = methodIndex.scan(written, parsed.annotations, tokens)
			else
				annotations = false
			end
		else
			annotations = false
		end
	end
	local declarations = {} ---@type lye.doc.File[]
	if type(annotations) == "table" then
		declarations = plugins.pluginDeclarations(path, written, annotations, tokens)
	end
	shared.docsByText[key] = annotations
	-- The same parse and what it declares are what the farm looks up, by the text and the plugins
	-- rather than by this path: a linked module is this text under another name.
	if type(annotations) == "table" then
		shared.docsByText[shared.textKey(written)] = annotations
		shared.methodsByText[shared.textKey(written)] = methods
		shared.declarationsByKey[key] = declarations
	end
	if isStored == nil then isStored = isRead end
	if isStored then
		cache.savePrepared(source, preparedDigest, {
			version = cache.codeVersion(),
			text = shared.textKey(source),
			analysis = key,
			isParsed = type(annotations) == "table",
			isDefinition = type(annotations) == "table" and annotations.isDefinition == true or false,
			annotations = type(annotations) == "table" and annotations.annotations or nil,
			methods = methods,
			declarations = declarations,
			lowered = written ~= source and written or nil,
			stages = plugins.loweringStages(map),
			requires = requires,
		})
	end
	return written, map, key, annotations, methods, declarations, isLoaded, requires
end

---@class lye.check.Prepass
---@field sourcesByPath table<string, string>
---@field keysByPath table<string, string>
---@field writtenByPath table<string, string>
---@field requiresByPath table<string, string[]|nil>
---@field parsedFiles lye.doc.File[]
---@field methodLists lye.WorkspaceMethod[][]
---@field filesByRoot table<string, lye.doc.File[]> the batch's files, by the package they belong to
---@field methodsByRoot table<string, lye.WorkspaceMethod[][]> each package's method lists
---@field records table<string, lye.lsp.IndexFile>?
---@field loaded integer
---@field parsed integer

--- Read every file of the batch and work out what lye reads of it. A cold run hands the work to
--- its workers when it can, so their answers are in the cache the parent reads back.
---@param paths string[]
---@param isKept boolean whether a previous run's entries may answer
---@return lye.check.Prepass
function prepass.run(paths, isKept)
	local records = cache.enabled() and indexedFiles(paths) or nil
	local started = timing.detailed() and timing.now() or nil
	local sourcesByPath = {} ---@type table<string, string>
	local keysByPath, writtenByPath, requiresByPath = {}, {}, {}
	local parsedFiles = {} ---@type lye.doc.File[]
	local methodLists = {} ---@type lye.WorkspaceMethod[][]
	-- What each package of the batch declares. A package reads the classes its own files write
	-- and the ones its `target/` links; another package's file in the same batch is not part of
	-- that answer, and merging the whole batch gave a package's class a stub from elsewhere.
	local filesByRoot = {} ---@type table<string, lye.doc.File[]>
	local methodsByRoot = {} ---@type table<string, lye.WorkspaceMethod[][]>
	local loaded, parsed = 0, 0

	-- The texts are read here, so a worker parses what this process already holds rather than
	-- reading the files again. A read is cheap; the parse that follows is not.
	for _, path in ipairs(paths) do
		local source = shared.readSource(path)
		if type(source) == "string" then sourcesByPath[path] = source end
	end

	-- A cold run keeps what it works out in its private directory, and a warm one reads the
	-- entries an earlier run kept. Either way the same loop below asks `prepared`, which reads a
	-- kept entry when there is one and writes a miss on its way out.
	local isRead = isKept

	for _, path in ipairs(paths) do
		local source = sourcesByPath[path]
		if type(source) == "string" then
			local written, _, key, held, methods, declarations, isLoaded, requires =
			prepared(path, source, records, isRead)
			writtenByPath[path] = written
			keysByPath[path] = key
			requiresByPath[path] = requires
			if isLoaded then loaded += 1 else parsed += 1 end
			if type(held) == "table" then
				parsedFiles[#parsedFiles + 1] = held
				-- A method is a field of its class to the files that read it, and annotations
				-- carry only the fields written as `---@field`: `function Thing:run` is read from
				-- the source, the way a dependency's is. Without it a file in the batch calling
				-- another's method is refused for a field the class does have.
				methodLists[#methodLists + 1] = methods
				local root = shared.packageOf(path) or shared.absolute(path)
				local rootFiles = filesByRoot[root]
				if not rootFiles then
					rootFiles = {}
					filesByRoot[root] = rootFiles
				end
				rootFiles[#rootFiles + 1] = held
				local rootMethods = methodsByRoot[root]
				if not rootMethods then
					rootMethods = {}
					methodsByRoot[root] = rootMethods
				end
				rootMethods[#rootMethods + 1] = methods
				for _, declaration in ipairs(declarations) do
					parsedFiles[#parsedFiles + 1] = declaration
					rootFiles[#rootFiles + 1] = declaration
				end
			end
		end
	end
	shared.stats.documents.loaded += loaded
	shared.stats.documents.parsed += parsed
	if started then timing.detail("check-index", started, "loaded=%d parsed=%d", loaded, parsed) end

	return {
		sourcesByPath = sourcesByPath, keysByPath = keysByPath, writtenByPath = writtenByPath,
		requiresByPath = requiresByPath, parsedFiles = parsedFiles, methodLists = methodLists,
		records = records, loaded = loaded, parsed = parsed,
		filesByRoot = filesByRoot, methodsByRoot = methodsByRoot,
	}
end

return prepass
