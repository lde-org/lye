--[[
	The diagnostics of one parsed file in the new engine. It is kept apart from the CLI and from
	the worker job so both paths call exactly the same code.
]]

local sigQuery = require("lye-signature.query")
local lower = require("lye-lower")
local checkRun = require("lye-check.run")
local checkDiag = require("lye-check.diag")
local capture = require("lye-check.capture")
local doc = require("lye-doc")
local directives = require("lye-doc.directives")
local parser = require("lye-parser")
local plugins = require("lye-lsp.check.plugins")
local shared = require("lye-lsp.check.shared")
local platform = require("lye-lsp.check.platform")
local guards = require("lye-lsp.check.guard")
local types = require("lye-types")

local engineFile = {}

---@param tree lye.Tree
---@param text string the lowered text
---@param built lye.skeleton.Skeleton
---@param file lye.sig.File
---@param ws lye.sig.Workspace
---@param options lye.check.Options
---@param source string? the document the editor wrote
---@param map lye.plugin.Map?
---@param path string?
---@param store lye.types.Store
---@return lye.DiagnosticEntry[]
local function entriesIn(tree, text, built, file, ws, options, source, map, path, store)
	path = path or options.path or file.path
	if plugins.isInactiveFile(path) then return {} end
	local platformTree = tree
	if source and source ~= text then
		platformTree = parser.new(source, nil, shared.isDefinitionPath(path)):parse()
	end
	local root = options.root or shared.packageOf(path) or shared.moduleRoot(path)
	local inactive = platform.inactive(platformTree, root, options.target)
	---@param offset integer
	---@return boolean
	local function inactiveAt(offset)
		if map and not map:isEmpty() then offset = map:toOriginalRange(offset, offset) end
		return platform.covers(inactive, offset)
	end
	local entries = {}
	for _, diagnostic in ipairs(tree.diagnostics or {}) do
		entries[#entries + 1] = {
			code = diagnostic.code, message = diagnostic.message,
			severity = diagnostic.severity, start = diagnostic.start, stop = diagnostic.stop,
		}
	end
	-- A definition file has no bodies to check: its annotations are the declaration.
	if not shared.isDefinitionPath(path) then
		lower.reserveCapacity(tree:nodeCount())
		local lowered = lower.file(tree)
		---@type { record: lye.lower.Body, fn: integer }[]
		local bodies = {}
		---@type table<integer, integer>
		local functionDepth = {}
		---@param fn integer
		---@return integer
		local function depthOf(fn)
			local held = functionDepth[fn]
			if held == nil then
				held = 0
				local parent = built.functions[fn] and built.functions[fn].parent or 0
				while parent ~= 0 do
					held = held + 1
					parent = built.functions[parent] and built.functions[parent].parent or 0
				end
				functionDepth[fn] = held
			end
			return held
		end
		for body = 1, lowered.bodyCount do
			local record = lowered.bodies[body]
			if record == nil then error("lye check: lowered body is missing") end
			local fn = 0
			if record.fnNode ~= 0 then
				for at = 1, #built.functions do
					if built.functions[at].start == tree:start(record.fnNode) then
						fn = at
						break
					end
				end
			end
			bodies[#bodies + 1] = { record = record, fn = fn }
		end
		-- A context literal records its parameters on the parent's result. Check parents first:
		-- depth is enough because a child's parent is always at a lower depth.
		---@param left { fn: integer }
		---@param right { fn: integer }
		table.sort(bodies, function(left, right)
			if left.fn == 0 then return right.fn ~= 0 end
			if right.fn == 0 then return false end
			local leftDepth, rightDepth = depthOf(left.fn), depthOf(right.fn)
			if leftDepth ~= rightDepth then return leftDepth < rightDepth end
			return left.fn < right.fn
		end)
		local results, irByFn = {}, {}
		for body = 1, #bodies do
			local held = bodies[body]
			local record, fn = held.record, held.fn
			local parent = fn ~= 0 and (built.functions[fn].parent or 0) or 0
			local parentResult = results[parent]
			local override = parentResult and parentResult.overrideParams
				and parentResult.overrideParams[fn] or nil
			-- An `ffi.cast` callback is checked against the header's callable, returns included,
			-- as the engine's on-demand check does.
			local signatures = parentResult and parentResult.overrideSignature
			local signatureOverride = signatures and signatures[fn] and signatures[fn][1] or nil
			local upvalueTypes
			if fn ~= 0 and parent ~= 0 and parentResult ~= nil and irByFn[parent] ~= nil then
				-- A nested body reads its captures through the parent's columns, exactly as the
				-- engine's on-demand check does. Without this the CLI and editor disagreed on
				-- findings inside nested function literals.
				upvalueTypes = capture.upvalueTypes(parentResult, irByFn[parent], record,
					parent, built.functions[fn].start, built.captures)
			end
			local positivePaths
			if fn ~= 0 and parentResult ~= nil and irByFn[parent] ~= nil then
				positivePaths = capture.positivePaths(parentResult, irByFn[parent], record,
					parent, built.functions[fn].start)
			end
			local result = checkRun.body({
				ws = ws, file = file.index, fn = fn, ir = record,
				store = store, options = options, tree = tree,
				paramOverride = override, signatureOverride = signatureOverride, upvalueTypes = upvalueTypes,
				positivePaths = positivePaths,
				-- A check publishes findings and never resumes a body from a checkpoint.
				checkpoints = false,
			})
			results[fn], irByFn[fn] = result, record
			for index = 1, result.diagCount do
				local severity = result.dSeverity[index]
				-- A checker row is published only when the policy keeps it: default-off codes
				-- (`unsafe-any`) arrive with their default severity and their code, so the
				-- directive/policy filter below is the one place that decides visibility.
				if severity ~= 0 then
					entries[#entries + 1] = {
						code = checkDiag.NAME[result.dCode[index]] or "unknown",
						message = checkDiag.message(result, index),
						severity = severity,
						start = result.dStart[index], stop = result.dStop[index],
						notes = checkDiag.notes(result, index), data = checkDiag.data(result, index),
					}
				end
			end
		end
	end
	-- The signature layer's written-type findings are produced by the body queries that resolve
	-- those types, so read them only after every body has run. Reading them first missed the lazy
	-- `unknown-type` row for an inline cast (`--[[@as T]]`) that the bodies reached; the editor's
	-- drain reads after its checks and publishes it.
	for _, diagnostic in ipairs(sigQuery.diagnosticsOf(ws, file.index, inactiveAt) or {}) do
		entries[#entries + 1] = {
			code = diagnostic.code, message = diagnostic.message,
			severity = diagnostic.severity or 1,
			start = diagnostic.start, stop = diagnostic.stop,
			notes = diagnostic.notes,
		}
	end
	local resolveGuard = guards.resolver(ws, file, built)
	---@param offset integer
	---@return lye.platform.Guard?
	local function guardAt(offset)
		if map and not map:isEmpty() then offset = map:toOriginalRange(offset, offset) end
		return platform.guardAt(platformTree, offset, resolveGuard)
	end
	local modules = plugins.featureModuleFindings(tree, path, inactiveAt, guardAt)
	if #modules > 0 then
		local featureStarts = {}
		for _, finding in ipairs(modules) do
			featureStarts[finding.start] = true
		end
		local kept = {}
		for _, entry in ipairs(entries) do
			if entry.code == "unresolved-module" and featureStarts[entry.start] then
				-- The signature layer found no file for the same call; the feature reason says
				-- why, without a second finding at the same site.
			else
				kept[#kept + 1] = entry
			end
		end
		entries = kept
		for _, finding in ipairs(modules) do
			entries[#entries + 1] = {
				code = "unresolved-module", message = finding.message,
				severity = 1, start = finding.start, stop = finding.stop,
			}
		end
	end
	source = source or text
	if map and not map:isEmpty() then
		for index = 1, #entries do
			local entry = entries[index]
			local from, to = map:toOriginalRange(entry.start, entry.stop or entry.start)
			entry.start, entry.stop = from, to
		end
	end
	local applied = entries
	if #entries > 0 then
		-- Directives only filter findings. A clean file needs no annotation parse here; the
		-- preparation pass already parsed them once to build its declarations.
		local annotations = doc.parse(source, source == text and tree.tokens or nil)
		local policy
		if options.strict then policy = { strict = true } end
		if options.severities ~= nil and next(options.severities) ~= nil then
			local severity, disable = {}, {}
			for code, wanted in pairs(options.severities) do
				if wanted == 0 or wanted == false then disable[code] = true
				else severity[code] = wanted end
			end
			if next(severity) ~= nil then
				policy = policy or {}
				policy.severity = severity
			end
			if next(disable) ~= nil then
				policy = policy or {}
				policy.disable = disable
			end
		end
		applied = directives.apply(entries, source, annotations, policy) or entries
	end
	-- One finding per span, code and message. Several IR readers can reach the same use (or the
	-- same body can be checked through more than one path); the editor and the CLI must count it
	-- once.
	local seen, kept = {}, {}
	for index = 1, #applied do
		local entry = applied[index]
		local key
		if entry.code == "unsafe-any" then
			-- One any-use per source position: the same read is reached through several
			-- enclosing operations and their node stops differ.
			key = string.format("%d\0%s\0%s", entry.start or 0, tostring(entry.code),
				entry.message or "")
		else
			key = string.format("%d\0%d\0%s\0%s", entry.start or 0, entry.stop or 0,
				tostring(entry.code), entry.message or "")
		end
		if not seen[key] then
			seen[key] = true
			kept[#kept + 1] = entry
		end
	end
	return kept
end

--- The findings of one file. The check's own type rows are a local store: the signature
--- workspace's global ids remain readable, and the rows every body of this one file interned are
--- given back when it is done. A batch that kept them all held the type graph of every file it
--- had already checked.
---@param tree lye.Tree
---@param text string
---@param built lye.skeleton.Skeleton
---@param file lye.sig.File
---@param ws lye.sig.Workspace
---@param options lye.check.Options
---@param source string?
---@param map lye.plugin.Map?
---@param path string?
---@return lye.DiagnosticEntry[]
function engineFile.entries(tree, text, built, file, ws, options, source, map, path)
	local store = types.newStore()
	local ok, answer = xpcall(function()
		return entriesIn(tree, text, built, file, ws, options, source, map, path, store)
	end, function(err) return err end)
	store:drop()
	if not ok then error(answer, 0) end
	return answer
end

return engineFile
