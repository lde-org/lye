--[[
	Checking one file: what its analysis found, carried back to the document the reader wrote.

	A file is read against its package's scope and the batch's declarations; then, when it has to be
	analysed, its plugins lower the text and every finding travels back through the lowering map.
	A `require` the package cannot resolve is reported too, because a value the analysis cannot type
	would otherwise become a silent unknown.
]]

local report = require("lye-lsp.report")
local analyzer = require("lye-analyzer")
local platform = require("lye-analyzer.platform")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local directives = require("lye-analyzer.directives")
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")
local analyze = require("lye-lsp.check.analyze")
local farm = require("lye-lsp.check.farm")
local interface = require("lye-lsp.check.interface")
local findings = require("lye-lsp.check.report")
local requiresModule = require("lye-lsp.requires")

local sourceCheck = {}

---@return boolean? isOk
---@return string? err
---@param path string
---@param elsewhere table<string, boolean|lye.Type>? what the other files in this batch declare
---@param modules table<string, { type: lye.Type? }>? what each module came to, shared across the batch
---@param reporter lye.Report? where what is found is written
---@param scopes table<string, table<string, boolean|lye.Type>>? what each package's links declare, merged
---@param source string?
---@param key string?
---@param isRead boolean
---@param store lye.check.Store? what this run keeps between runs, when it keeps anything
---@param batch table<string, string>? the files being checked, by their text
---@param mustProduce boolean? the file's interface is needed, so a cached finding is not enough
function sourceCheck.checkSource(path, elsewhere, modules, reporter, scopes, source, key, isRead, store, batch, mustProduce)
	reporter = reporter or report.new()
	-- A name the package's linked modules declare is not a typo, so the file is read against them
	-- as well as against the batch. Merged once per package rather than once per file.
	local owner = shared.packageOf(path)
	if owner then elsewhere = farm.scopeFor(owner, scopes or {}, elsewhere, store) end
	if not isRead then source = shared.readSource(path) end
	-- A directory reads as nothing and `--check` is pointed at folders all the time: say so
	-- instead of handing the parser nothing to work with.
	if type(source) ~= "string" then
		return nil, string.format("%s: not a readable file", path)
	end

	-- The plugins the file's package asked for: what lye reads is the lowered text, and every
	-- finding is carried back to the file the reader wrote before it is reported or kept.
	local written, map = plugins.lowered(path, source)
	key = key or plugins.analysisKey(path, written)

	-- What a previous run found for this file, when nothing it was read against has changed:
	-- reported as it stands, with no analysis at all. A unit that has to produce the file's
	-- interface cannot take that road: the analysis is what produces it, and its findings are
	-- the same ones the entry holds.
	if store and not mustProduce then
		local held = store:hit(path, key, owner)
		if held then return findings.entries(reporter, path, source, held.diagnostics) end
	end

	-- Annotation type errors belong in the same report as syntax errors, so a declaration
	-- contradicting its `---@type` fails the check.
	-- This file counts as being read: a module it requires that requires it back would otherwise
	-- be followed for as long as the stack lasts, which is the whole run for a package cycle.
	local analysing = { [key] = true }
	local names = shared.analysesByText[key]
	if names == nil or shared.moduleOnlyByText[key] then
		shared.stats.analyses += 1
		shared.recordComputed(key, path)
		---@param name string
		local function moduleFor(name)
			return analyze.moduleOf(path, name, modules or {}, analysing, elsewhere, scopes, batch, store)
		end
		---@param message string
		local function reportPlugin(message) io.stderr:write("check: " .. message .. "\n") end
		analyze.enter(key)
		names = analyzer.analyze(written, shared.prelude(), elsewhere, moduleFor, nil,
			shared.docsByText[key] --[[@as lye.doc.File? ]],
			nil, shared.isDefinitionPath(path), plugins.pluginsFor(path), reportPlugin,
			interface.publicationOptions(key, path, written, store,
				{ uri = path, root = owner, target = plugins.targetOf(path) }))
		analyze.leave()
		shared.analysesByText[key] = names
		shared.moduleOnlyByText[key] = nil
		-- The full analysis says what `require` of this file gives back as well, and it is the
		-- richer answer: a module another file reaches afterwards takes it rather than being
		-- analysed a second time.
		shared.interfacesByText[key] = { type = names.module }
		if store and owner and not shared.publishedInterfaces[key] then
			local keptStore = store --[[@as lye.check.Store ]]
			if interface.save(key, keptStore, shared.textKey(written), names.module) then
				shared.stats.interfaces.stored += 1
			end
		end
	end
	shared.interfacesByText[key] = shared.interfacesByText[key] or { type = names.module }
	-- A `require` naming a module that is neither linked into the package nor one of the
	-- definitions is not something the analysis can type. Saying so is better than letting every
	-- use of the value become a silent unknown.
	local tree = names.parser
	for at = 1, tree:kindCount(AST_KIND.call) do
		local node = tree:kindAt(AST_KIND.call, at)
		if tree:calleeId(node) == AST_STR.require and tree:argCount(node) >= 1 then
			local argument = tree:argAt(node, 1)
			local argumentName = tree:value(argument)
			local root = assert(owner or shared.moduleRoot(path), "a checked file has a root")
			if tree:kind(argument) == AST_KIND.string and type(argumentName) == "string"
			and not plugins.modulePath(root, argumentName)
			and not plugins.binaryModulePath(root, argumentName)
			and not plugins.builtinModule(argumentName)
			-- A failure `pcall` catches is not a fault, and a branch this target cannot run is
			-- not part of the program: neither is told the module is missing.
			and not requiresModule.isGuarded(tree, node)
			and not platform.covers(names.inactive or {}, tree:start(node)) then
				local writtenName = argumentName
				-- A module a feature flag gated is not missing by accident: say which flag opens it.
				local message = plugins.unavailableMessage(root, writtenName)
				if not message then
					local suggestion
					if owner then
						local package = plugins.packageNameOf(owner)
						if package and package ~= "" and writtenName ~= package then
							local qualified = package .. "." .. writtenName
							if plugins.modulePath(owner, qualified) then suggestion = qualified end
						end
					end
					message = suggestion
					and string.format("module `%s` is not found; did you mean `%s`?", writtenName, suggestion)
					or string.format("module `%s` is not found", writtenName)
				end
				names.diagnostics[#names.diagnostics + 1] = {
					message = message,
					severity = 1, code = "missing-module",
					start = tree:start(argument), stop = tree:stop(argument),
				}
			end
		end
	end

	-- The analysis parsed the file already: its own parse carries the syntax errors, so a file is
	-- read by the parser once per check rather than twice.
	---@type lye.DiagnosticEntry[]
	local all = {}
	local parsed = names.parser
	---@type lye.parser.Problem[]
	local problems = parsed and parsed.diagnostics or {}
	for _, entry in ipairs(problems) do
		all[#all + 1] = {
			message = entry.message, severity = entry.severity,
			start = entry.start, stop = entry.stop, code = entry.code or "syntax",
		}
	end
	for _, entry in ipairs(names.diagnostics) do all[#all + 1] = entry end
	-- A directive written in the file is part of what the file says, so it is applied before
	-- findings are carried back to the document the reader wrote. The workspace policy is not:
	-- it is applied where findings are reported, so a cached answer holds `unsafe-any` and a
	-- later `lye.json` can still turn the code on.
	all = directives.apply(all, written, names.doc, nil, true)
	-- Every finding travels back to the file it was found in, as a copy: what is held here is the
	-- analysis of the *lowered* text, and a finding of it that a report has already carried back
	-- would be carried back again the next time the same text is checked in this run.
	local mapped = {} ---@type lye.DiagnosticEntry[]
	for _, entry in ipairs(all) do
		local from, to = map:toOriginalRange(entry.start, entry.stop or entry.start)
		mapped[#mapped + 1] = {
			message = entry.message, severity = entry.severity, code = entry.code,
			start = from, stop = to,
		}
	end
	all = mapped
	table.sort(all, function(a, b) return a.start < b.start end)
	---@cast all lye.DiagnosticEntry[]

	local isOk = findings.entries(reporter, path, source, all)
	if store then
		local keeper = store --[[@as lye.check.Store ]]
		keeper:keep(path, key, owner, all --[[@as lye.DiagnosticEntry[] ]])
	end
	return isOk
end

---@param path string
---@param elsewhere table<string, boolean|lye.Type>?
---@param modules table<string, { type: lye.Type? }>?
---@param reporter lye.Report?
---@param scopes table<string, table<string, boolean|lye.Type>>?
function sourceCheck.check(path, elsewhere, modules, reporter, scopes)
	return sourceCheck.checkSource(path, elsewhere, modules, reporter, scopes, nil, nil, false)
end

return sourceCheck
