--[[
	A byte-for-byte record of what the analyzer says, so a change can be proven to say the same.

	Two runs of this tool must write the same file: once before a change and once after it. The
	record holds, for every document the repository check covers and for every program the fuzzer
	generated, each diagnostic the analysis produced — code, severity, offsets and message, as the
	analyzer made them and before any workspace policy, with the codes that are off unless a
	workspace names them left out, as every reporter leaves them out — and the displayed type of
	every name the document declares, read at the end of the scope that declares it.

	The documents are read through the check's own pipeline, so what a file is read against is what
	the command line hands it: the batch's declarations, its scopes, and the modules it requires.
	The fuzz programs are read the way the fuzzer reads them, in seed order, so the caches one
	analysis fills are the ones the next one reads.

		# once, to make the corpus the record reads
		lde run -C packages/lye-lsp ../../tools/fuzz.lua --seeds 2000 --start 1
		lde run -C packages/lye-lsp ../../tools/snapshot.lua --out /tmp/perf/snapshot-baseline.txt

	Options: --out <path> (default /tmp/perf/snapshot.txt), --fuzz-dir <path> (default
	/tmp/lye-fuzz/programs), --seeds <count> (default 2000), --start <seed> (default 1).
]]

local analyzer = require("lye-analyzer")
local types = require("lye-doc.type")
local directives = require("lye-analyzer.directives")
local check = require("lye-lsp.check")
local report = require("lye-lsp.report")
local cache = require("lye-lsp.cache")
local parallel = require("lye-lsp.parallel")
local rapidhash = require("rapidhash")
local defs = require("lye-defs") --[[@as table<string, string>]]

local outPath = "/tmp/perf/snapshot.txt"
local fuzzDir = "/tmp/lye-fuzz/programs"
local seedCount = 2000
local firstSeed = 1

local argv = { ... }
---@type string[]
local arguments = {}
for index = 1, #argv do arguments[#arguments + 1] = tostring(argv[index]) end

local index = 1
while index <= #arguments do
	local flag = arguments[index]
	if flag == "--out" then
		outPath = assert(arguments[index + 1])
		index += 2
	elseif flag == "--fuzz-dir" then
		fuzzDir = assert(arguments[index + 1])
		index += 2
	elseif flag == "--seeds" then
		seedCount = assert(tonumber(arguments[index + 1])) --[[@as integer]]
		index += 2
	elseif flag == "--start" then
		firstSeed = assert(tonumber(arguments[index + 1])) --[[@as integer]]
		index += 2
	else
		io.stderr:write("snapshot: unknown argument " .. flag .. "\n")
		os.exit(1)
	end
end

-- A field of the record ends at the end of its line: what a message or a type text writes inside
-- one is escaped, so two records can never be read as one.
---@param text string
local function oneLine(text)
	return (text:gsub("[\\\t\r\n]", { ["\\"] = "\\\\", ["\t"] = "\\t", ["\r"] = "\\r", ["\n"] = "\\n" }))
end

---@class lye.snapshot.Record
---@field label string
---@field phase string "check" for a document of the repository, "fuzz" for a generated program
---@field diagnostics lye.analyzer.Diagnostic[]
---@field parserDiagnostics lye.analyzer.Diagnostic[]
---@field result lye.analyzer.Result?

--- Every analysis, by the label it is recorded under. A module analysed for what `require` gives
--- back has no path of its own, so its text names it; two texts that hash alike are kept apart.
---@type table<string, lye.snapshot.Record>
local records = {}
---@type string[]
local labels = {}
---@type table<string, integer>
local moduleOrdinals = {}

--- The label the next analysis is recorded under, when the caller knows it and the options do not.
local pendingLabel
--- Whether the tool is reading its own fuzz programs rather than the repository.
local isFuzzPhase = false

---@param source string
---@param result lye.analyzer.Result
---@param options lye.analyzer.Options?
local function record(source, result, options)
	local label = pendingLabel or (options and options.uri)
	pendingLabel = nil
	if not label then
		local hash = rapidhash.hex(source)
		local ordinal = (moduleOrdinals[hash] or 0) + 1
		moduleOrdinals[hash] = ordinal
		label = "module:" .. hash .. ":" .. ordinal
	end
	-- The analyzer's own findings, copied: the check adds the diagnostics only it can make
	-- (a module that is not found, say) to the same list after the analysis returns, and what is
	-- recorded here is what the analysis said. The default-off codes are left out with no
	-- directive or workspace policy to name them: a record of what a reader would be told.
	local kept = directives.apply(result.diagnostics, source, nil, nil)
	local diagnostics = {}
	for position, entry in ipairs(kept) do
		diagnostics[position] = {
			message = entry.message, severity = entry.severity, code = entry.code,
			start = entry.start, stop = entry.stop,
		}
	end
	local parserDiagnostics = {}
	for position, entry in ipairs(result.parser and result.parser.diagnostics or {}) do
		parserDiagnostics[position] = {
			message = entry.message, severity = entry.severity, code = entry.code,
			start = entry.start, stop = entry.stop,
		}
	end
	records[label] = {
		label = label, phase = isFuzzPhase and "fuzz" or "check",
		diagnostics = diagnostics, parserDiagnostics = parserDiagnostics, result = result,
	}
	labels[#labels + 1] = label
end

local originalAnalyze = analyzer.analyze
---@param source string
---@param prepared lye.analyzer.Prelude?
---@param elsewhere table<string, boolean|lye.Type>?
---@param modules (fun(name: string): lye.Type?)?
---@param resume lye.parser.Resume?
---@param cachedAnnotations lye.doc.File?
---@param isModuleOnly boolean?
---@param isDefinition boolean?
---@param plugins lye.plugin.Spec[]?
---@param reportPlugin fun(message: string)?
---@param options lye.analyzer.Options?
analyzer.analyze = function(source, prepared, elsewhere, modules, resume, cachedAnnotations,
	isModuleOnly, isDefinition, plugins, reportPlugin, options)
	local result = originalAnalyze(source, prepared, elsewhere, modules, resume, cachedAnnotations,
		isModuleOnly, isDefinition, plugins, reportPlugin, options)
	record(source, result, options)
	return result
end

--- A diagnostic as one line: where it is, how loud it is, what code a directive would name, and
--- what it says.
---@param entry lye.analyzer.Diagnostic
local function diagnosisLine(entry)
	return string.format("%d-%d sev=%s code=%s %s", entry.start, entry.stop or entry.start,
		tostring(entry.severity), entry.code or "-", oneLine(entry.message or ""))
end

---@param left lye.analyzer.Diagnostic
---@param right lye.analyzer.Diagnostic
local function byPosition(left, right)
	if left.start ~= right.start then return left.start < right.start end
	if (left.stop or 0) ~= (right.stop or 0) then return (left.stop or 0) < (right.stop or 0) end
	return (left.message or "") < (right.message or "")
end

--- Write one phase's records in the directory's own order, not the order an analysis happened to
--- run in: a change may schedule the same work differently without changing what the work says.
--- A phase is written before the next one runs, so nothing a later analysis grows onto a shared
--- class can change what an earlier phase's types say.
---@param out file*
---@param phase string
local function write(out, phase)
	local sorted = {}
	for _, label in ipairs(labels) do
		if records[label].phase == phase then sorted[#sorted + 1] = label end
	end
	table.sort(sorted)
	local total = 0
	for _, label in ipairs(sorted) do
		local held = records[label] --[[@as lye.snapshot.Record ]]
		local diagnostics = held.diagnostics
		local parserDiagnostics = held.parserDiagnostics
		table.sort(diagnostics, byPosition)
		table.sort(parserDiagnostics, byPosition)
		out:write("== ", oneLine(label), " ==\n")
		out:write("diagnostics: ", #diagnostics, "\n")
		for _, entry in ipairs(diagnostics) do
			out:write("  ", diagnosisLine(entry), "\n")
			total += 1
		end
		out:write("syntax: ", #parserDiagnostics, "\n")
		for _, entry in ipairs(parserDiagnostics) do
			out:write("  ", diagnosisLine(entry), "\n")
			total += 1
		end
		local result = held.result
		if not result then
			out:write("no result\n")
		else
			out:write("module: ", result.module and oneLine(types.display(result.module)) or "-", "\n")
			-- The names the document declares, in declaration order, each read where its scope
			-- ends: that is the type a reader of the whole block is left with.
			local variables = {}
			for position, variable in ipairs(result.variables) do
				if not variable.isPrelude then variables[position] = variable end
			end
			out:write("variables: ", #variables, "\n")
			for _, variable in ipairs(variables) do
				-- A read may throw where an analysis left a type half-built; the record says so
				-- rather than stopping the run, so one broken name cannot hide the rest.
				local ok, shown = pcall(function()
					return types.display(analyzer.typeAt(result --[[@as lye.analyzer.Result ]], variable,
						variable.scope.stop))
				end)
				out:write("  ", variable.start, "-", variable.stop, " ", variable.name, " : ",
					oneLine(ok and shown or ("throw: " .. tostring(shown))), "\n")
			end
		end
	end
	out:write("records: ", #sorted, " diagnostics: ", total, "\n")
end

-- The repository's own files, through the check that `lye check --cold` runs, one process: the
-- cache is off so nothing an earlier run kept can answer for a file, and the batch is not split,
-- because a forked worker's analyses are not in this process's memory to be read back.
cache.setEnabled(false)
parallel.workers = function() return 1 end
local paths = check.discover(".")
---@type lye.Collector
local collector = report.collect()
check.files(paths, collector)
local findings = collector.collect

local out = assert(io.open(outPath, "wb"))
-- Reading the types is a many-times-repeated walk over the same large tables, which is what the
-- checks phase turns the display cache on for.
types.enableDisplayCache()
write(out, "check")

-- The generated programs, in seed order, read against one prelude the way the fuzzer reads them:
-- the second program sees the types the first one grew onto it.
isFuzzPhase = true
local PRELUDE = analyzer.prelude(defs)
for seed = firstSeed, firstSeed + seedCount - 1 do
	local file = string.format("%s/%d.lua", fuzzDir, seed)
	local handle = io.open(file, "r")
	if not handle then
		io.stderr:write(string.format("snapshot: %s is missing: run the fuzzer first\n", file))
		os.exit(1)
	end
	local source = handle:read("*a") --[[@as string]]
	handle:close()
	pendingLabel = string.format("fuzz:%d", seed)
	analyzer.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil,
		{ uri = "file:///tmp/lye-fuzz/program.lua" })
end

write(out, "fuzz")
types.disableDisplayCache()
out:close()
for _, finding in ipairs(findings) do
	if finding.err then io.stderr:write(finding.err .. "\n") end
end
io.stderr:write(string.format("snapshot: %d files, %d records, %d findings -> %s\n",
	#paths, #labels, #findings, outPath))
