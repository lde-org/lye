--[[
	Diagnostic rows for a file: the integer identity of a diagnostic's code, the merge that
	drops duplicate `(start, stop, code, message)` entries, and the signature layer's findings
	kept per signature version.
]]

local sigQuery = require("lye-signature.query")
local diag = require("lye-check.diag")
local platform = require("lye-doc.platform")

local diagnostics = {}

-- Diagnostic identity for the per-edit merge is `(start, stop, code id)`, kept as integers:
-- string keys were three concatenations per published diagnostic on every edit.
---@type table<string, integer>
local DIAGNOSTIC_CODE_IDS = {}
for id, name in pairs(diag.NAME) do DIAGNOSTIC_CODE_IDS[name] = id end
---@type table<string, integer>
local UNKNOWN_CODE_IDS = {}
local nextUnknownCodeId = 1000

---@param entry lye.engine.Diagnostic
---@return integer
local function diagnosticCodeId(entry)
	local id = entry.codeId
	if id ~= nil then return id end
	local code = entry.code
	id = DIAGNOSTIC_CODE_IDS[code]
	if id == nil then
		id = UNKNOWN_CODE_IDS[code]
		if id == nil then
			id = nextUnknownCodeId
			nextUnknownCodeId = id + 1
			UNKNOWN_CODE_IDS[code] = id
		end
	end
	entry.codeId = id
	return id
end

--- Merge a source's entries into `out`, dropping an entry whose (start, stop, code id) was
--- already published. `seen` maps start -> stop -> code id.
---@param out lye.engine.Diagnostic[]
---@param seen table<integer, table<integer, table<string, boolean>>>
---@param list lye.engine.Diagnostic[]
---@return nil
function diagnostics.merge(out, seen, list)
	for index = 1, #list do
		local entry = list[index]
		local start = entry.start or 0
		local stop = entry.code == "unsafe-any" and 0 or (entry.stop or 0)
		local byStart = seen[start]
		if byStart == nil then byStart = {}; seen[start] = byStart end
		local byStartTable = assert(byStart) --[[@as table<integer, table<string, boolean>>]]
		local byStop = byStartTable[stop]
		if byStop == nil then byStop = {}; byStartTable[stop] = byStop end
		local byStopTable = assert(byStop) --[[@as table<string, boolean>]]
		local codeId = tostring(diagnosticCodeId(entry)) .. "\0" .. (entry.message or "")
		if not byStopTable[codeId] then
			byStopTable[codeId] = true
			out[#out + 1] = entry
		end
	end
end

--- The signature layer's findings for the current signature version. They are queried once per
--- `setFile` result, not once per edit: `file.sigFile` is a fresh record after every edit.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@return lye.engine.Diagnostic[]
function diagnostics.signature(file, workspace)
	local diagVersion = workspace.sig.diagVersionByFile
		and workspace.sig.diagVersionByFile[file.sigFile.index] or nil
	if file.sigDiagSource == file.sigFile and file.sigDiagVersion == diagVersion
		and file.sigDiagTextHash == file.contentHash then
		return assert(file.sigDiagnostics)
	end
	-- An edit inside a body that left every signature hash alone cannot change a signature
	-- finding: only its source position moves. Shifting the cached rows avoids gathering and
	-- re-merging the whole signature diagnostic set per keystroke.
	if file.sigDiagShift ~= nil and file.sigDiagnostics ~= nil
		and file.sigDiagVersion == diagVersion and file.sigDiagTextHash == file.contentHash then
		-- The rows were moved by `Workspace:change`; only the reuse signal remains.
		file.sigDiagShift, file.sigDiagFrom = nil, nil
		file.sigDiagSource = file.sigFile
		file.sigDiagVersion = diagVersion
		file.sigDiagTextHash = file.contentHash
		return assert(file.sigDiagnostics)
	end
	file.sigDiagShift, file.sigDiagFrom = nil, nil
	-- A require in a branch the target cannot run is not part of the program. Resolving it would
	-- ask the module resolver for a module the built program never loads and could report a
	-- missing module that no target in this analysis reads.
	local inactive = file.platformInactive
		or platform.inactiveForTree(file.tree, workspace.opts and workspace.opts.target)
	---@param offset integer
	local function inactiveAt(offset)
		return platform.covers(inactive, offset)
	end
	local held = sigQuery.diagnosticsOf(workspace.sig, file.sigFile.index, inactiveAt)
	local entries = {}
	if held ~= nil then
		local count = 0
		for index = 1, #held do
			local entry = held[index]
			-- A configured module callback answers `nil` for "this resolver does not know it",
			-- not for "the file is missing": v2 reported nothing there, and a plugin/test
			-- resolver is the intended reader.
			if entry.code == "unresolved-module" and workspace.opts.modules ~= nil then
				-- unknown to the resolver
			else
				count = count + 1
				entries[count] = {
					code = entry.code, message = entry.message or entry.code,
					severity = entry.severity or 1, start = entry.start or 0, stop = entry.stop or 0,
					lint = entry.lint == true, notes = entry.notes,
				}
			end
		end
	end
	file.sigDiagSource = file.sigFile
	file.sigDiagVersion = diagVersion
	file.sigDiagTextHash = file.contentHash
	file.sigDiagnostics = entries
	return entries
end

return diagnostics
