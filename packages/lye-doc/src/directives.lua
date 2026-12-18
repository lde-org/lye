--[[
	Diagnostic controls written in the source and in the workspace's `lye.json`.

	`---@diagnostic disable-next-line: unused-local` is a promise about a line; `disable` and
	`enable` open and close a range. A director with no codes applies to every diagnostic, and one
	with codes only to those codes. The same list applies a workspace policy: a code may be
	rewritten to another severity, or turned off.
]]

local directives = {}

-- Codes that hold code to more than the type rules do, so they say nothing unless a workspace opts
-- in: `any` is assignable everywhere and a bare `table` is a table, TypeScript's defaults.
-- `no-any` and `plain-table` report the written type, `unsafe-any` each use of an `any` value, and
-- `opaque-cdata` reports an `ffi.cdata*` annotation, which checks as `ffi.ptr<any>`. A project turns one
-- on by writing its severity in `lye.json`, or all of them with `"strict": true`.
local DEFAULT_OFF = {
	["no-any"] = true,
	["plain-table"] = true,
	["unsafe-any"] = true,
	["opaque-cdata"] = true,
	["untyped-param"] = true,
}

local ACTIONS = {
	["disable"] = true,
	["enable"] = true,
	["disable-line"] = true,
	["disable-next-line"] = true,
}

---@param text string
local function trim(text)
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param source string
---@param source string
---@return integer[]
local function lineStarts(source)
	local starts = { 1 }
	local at = 1
	while true do
		local found = source:find("\n", at, true)
		if not found then break end
		starts[#starts + 1] = found + 1
		at = found + 1
	end
	return starts
end

---@param starts integer[]
---@param offset integer
---@return integer
local function lineOf(starts, offset)
	local low, high = 1, #starts
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if starts[mid] <= offset then low = mid + 1 else high = mid - 1 end
	end
	return high
end

-- The names LuaLS uses for the same findings, so a directive written for it still says what it
-- means here: a file that silenced `assign-type-mismatch` silenced lye's `type`.
local CODE_ALIASES = {
	["assign-type-mismatch"] = "type",
	["undefined-field"] = "missing-field",
	["missing-fields"] = "missing-field",
	["inject-field"] = "missing-field",
}

--- The codes a directive names, or nil when it names none and applies to every code.
---@param text string?
---@return table<string, boolean>?
local function codesOf(text)
	local codes
	for part in (text or ""):gmatch("[^,]+") do
		local code = trim(part)
		if code ~= "" then
			codes = codes or {}
			codes[CODE_ALIASES[code] or code] = true
		end
	end
	return codes
end

--- One finding, as a directive and a policy see it: the parser's own problems and the analysis's
--- diagnostics both have this shape, and either may pass through unchanged.
---@alias lye.DiagnosticEntry { message: string, start: integer, stop: integer, severity: integer?, code: string?, data: table<unknown, unknown>?, notes: { kind: string, text: string }[]? }

---@class lye.DiagnosticPolicy
---@field severity table<string, integer|false>? code -> severity, false turns it off
---@field disable table<string, boolean>? codes a workspace turned off
---@field strict boolean? every default-off code is on, as an error

--- The diagnostics block of a `lye.json`: each code's severity and the codes a workspace turns
--- off or back on. A workspace may carry other keys, which are kept as written.
---@class lye.DiagnosticSettings
---@field severity table<string, string|integer>?
---@field disable string[]?
---@field enable string[]?
---@field [string] unknown

---@param severity string|integer|nil
local function severityOf(severity)
	if severity == "error" then return 1 end
	if severity == "warning" then return 2 end
	if severity == "hint" or severity == "information" then return 3 end
	if severity == "off" or severity == "none" then return false end
	if type(severity) == "number" then return severity end
	return nil
end

---@param value lye.DiagnosticSettings?
---@param strict boolean? the workspace's `strict`: turn every default-off code on
---@return lye.DiagnosticPolicy?
function directives.policy(value, strict)
	local policy = { strict = strict or nil }
	if type(value) ~= "table" then return strict and policy or nil end
	local severity = value.severity
	if type(severity) == "table" then
		policy.severity = {}
		for code, wanted in pairs(severity) do
			if type(code) == "string" then
				local held = severityOf(wanted)
				if held ~= nil then policy.severity[code] = held end
			end
		end
	end
	local disable = value.disable
	if type(disable) == "table" then
		policy.disable = {}
		for _, code in ipairs(disable) do
			if type(code) == "string" then policy.disable[code] = true end
		end
	end
	if not policy.severity and not policy.disable and not policy.strict then return nil end
	return policy
end

---@param entry lye.DiagnosticEntry an entry with a message, start, stop and optional severity/code
---@param policy lye.DiagnosticPolicy?
---@param keepDefaults boolean? keep a default-off code even when no policy turns it on
local function allowed(entry, policy, keepDefaults)
	local code = entry.code
	if not code then return true end
	if policy and policy.disable and policy.disable[code] then return false end
	local wanted = policy and policy.severity and policy.severity[code]
	if wanted == false then return false end
	if wanted then
		entry.severity = wanted
		return true
	end
	if not DEFAULT_OFF[code] then return true end
	-- A strict workspace asked for these to fail a check, so each is an error whatever severity
	-- the analysis gave it; `unsafe-any` is otherwise a hint. A code the workspace named was
	-- settled above, so `"no-any": "off"` keeps it off under `strict`.
	if policy and policy.strict then
		entry.severity = 1
		return true
	end
	return keepDefaults == true
end

--- Filter and re-severity a diagnostic list according to the source's directives and a policy.
--- The returned list is a new array; entries that stay are the caller's own tables, so the
--- element type a caller handed in is the one it gets back.
---@generic T: lye.DiagnosticEntry
---@param list T[] entries with a message, start, stop and optional severity/code
---@param source string
---@param annotations lye.doc.File?
---@param policy lye.DiagnosticPolicy?
---@param keepDefaults boolean? keep a default-off code, for a caller that applies the policy later
---@return T[]
function directives.apply(list, source, annotations, policy, keepDefaults)
	if not list or #list == 0 then return list end
	---@type { start: integer, line: integer, action: string, codes: table<string, boolean>? }[]
	local events = {}
	for _, annotation in ipairs(annotations and annotations.annotations or {}) do
		if annotation.tag == "diagnostic" and ACTIONS[annotation.name or ""] then
			events[#events + 1] = {
				start = annotation.start,
				line = 0,
				action = assert(annotation.name),
				codes = codesOf(annotation.type),
			}
		end
	end
	if #events == 0 and not policy then
		-- Without a directive or a workspace policy only a default-off code can change an entry;
		-- a document whose findings name none of them is returned as it is, and no line index is
		-- built for it.
		if keepDefaults then return list end
		local guarded = false
		for _, entry in ipairs(list) do
			if entry.code and DEFAULT_OFF[entry.code] then
				guarded = true
				break
			end
		end
		if not guarded then return list end
		local kept = {}
		for _, entry in ipairs(list) do
				if allowed(entry, nil, false) then kept[#kept + 1] = entry end
		end
		return kept
	end
	if #events == 0 then
		-- A policy with no directive in the file is a filter by code alone: no line index is
		-- built for a report whose findings name no directive.
		local kept = {}
		for _, entry in ipairs(list) do
				if allowed(entry, policy, keepDefaults) then kept[#kept + 1] = entry end
		end
		return kept
	end
	local starts = lineStarts(source)
	for _, event in ipairs(events) do event.line = lineOf(starts, event.start) end
	if #events > 0 then
		table.sort(events, function(left, right) return left.line < right.line end)
	end

	---@param line integer
	---@param code string?
	---@return boolean disabled
	local function disabled(line, code)
		-- A range directive applies from its own line onward. The state is rebuilt per diagnostic;
		-- there are a handful of directives and a report is not on the keystroke path.
		local all = 0
		---@type table<string, integer>
		local byCode = {}
		for _, event in ipairs(events) do
			if event.line > line then break end
			local applies = event.codes == nil or (code ~= nil and event.codes[code])
			if event.action == "disable" and applies then
				if event.codes then
					for held in pairs(event.codes) do byCode[held] = (byCode[held] or 0) + 1 end
				else
					all += 1
				end
			elseif event.action == "enable" and applies then
				if event.codes then
					for held in pairs(event.codes) do
						local count = byCode[held]
						if count and count > 0 then byCode[held] = count - 1 end
					end
				elseif all > 0 then
					all -= 1
				end
			end
		end
		if all > 0 then return true end
		if code and (byCode[code] or 0) > 0 then return true end
		for _, event in ipairs(events) do
			if (event.action == "disable-line" and event.line == line)
				or (event.action == "disable-next-line" and event.line + 1 == line) then
				if event.codes == nil or (code ~= nil and event.codes[code]) then return true end
			end
		end
		return false
	end

	local kept = {}
	for _, entry in ipairs(list) do
		local code = entry.code
		if not disabled(lineOf(starts, entry.start), code) and allowed(entry, policy, keepDefaults) then
			kept[#kept + 1] = entry
		end
	end
	return kept
end

return directives
