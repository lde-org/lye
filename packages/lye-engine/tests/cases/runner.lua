local engine = require("lye-engine")
local ast = require("lye-parser.ast")
local fs = require("fs")
local lyeTypes = require("lye-types")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG

local M = {}
local RUNNER_DIR = tostring(assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$")))
local TESTS_DIR = tostring(assert(RUNNER_DIR:match("^(.*)/cases$")))
local PACKAGE_DIR = tostring(assert(TESTS_DIR:match("^(.*)/tests$")))
local CASES_DIR = RUNNER_DIR
local scratchBase = tostring((os.getenv("TMPDIR") or "/tmp"):gsub("/+$", ""))
local scratchTemporary = os.tmpname()
os.remove(scratchTemporary)
local scratchToken = tostring(tostring(scratchTemporary:gsub("\\", "/")):match("([^/]+)$") or os.time())
local packageToken = tostring(tostring(PACKAGE_DIR:gsub("[^%w]+", "-")):gsub("^%-", ""))
local scratchValue = scratchBase .. "/lye-tests/" .. packageToken .. "-" .. scratchToken
local SCRATCH = tostring(scratchValue)
fs.mkdirAll(SCRATCH)
local SHARED_PRELUDE = engine.prelude()
local COVERAGE = os.getenv("LYE_COVERAGE") == "1"
local COVERAGE_OUT = os.getenv("LYE_COVERAGE_OUT") or "/tmp/case-coverage.jsonl"
local currentCoverage = nil
if COVERAGE then
	local function mapSource(source)
		source = (source or ""):gsub("^@", "")
		local pkg, rest = source:match("/target/(lye%-[^/]+)/(.+)$")
		if pkg and rest then return "packages/" .. pkg .. "/src/" .. rest end
		local direct = source:match("packages/(lye%-[^/]+/src/[^/]+%.lua)")
		if direct then return "packages/" .. direct end
		return nil
	end
	local functionSources = setmetatable({}, { __mode = "k" })
	debug.sethook(function(event, line)
		if event ~= "line" or currentCoverage == nil then return end
		local coverage = currentCoverage
		local info = debug.getinfo(2, "f")
		local func = info and info.func
		if type(func) ~= "function" then return end
		local source = functionSources[func]
		if source == nil then
			local sinfo = debug.getinfo(func, "S")
			source = mapSource(sinfo and sinfo.source) or false
			functionSources[func] = source
		end
		if type(source) == "string" then coverage.lines[source .. ":" .. tostring(line)] = true end
	end, "l")
end
local function jsonString(text)
	return '"' .. text:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t") .. '"'
end
local function messageTemplate(msg)
	return (msg:gsub("`[^`]*`", "`X`"):gsub('"[^"]*"', '"S"'):gsub("'[^']*'", "'S'"):gsub("%f[%w_]%d+%f[%W]", "N"))
end
local function recordCoverageDiags(actualDiags)
	if not currentCoverage then return end
	for _, held in ipairs(actualDiags) do
		currentCoverage.diags[tostring(held.code) .. "|" .. messageTemplate(held.message or "")] = true
	end
end
local function recordCoverageQueries(file)
	if not currentCoverage then return end
	for _, marker in ipairs(file.queryMarkers) do
		currentCoverage.queries[marker.expected or ""] = true
	end
end
local SEVERITY_NUMBER = { error = 1, warning = 2, hint = 3, info = 3, information = 3 }
local SEVERITY_NAME = { [1] = "error", [2] = "warning", [3] = "hint", [4] = "hint" }
local function trim(text)
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end
local function rtrim(text)
	return (text:gsub("%s+$", ""))
end
local function readFile(path)
	return assert(fs.read(path))
end
local function writeFile(path, text)
	local dir = path:match("^(.*)/[^/]+$")
	if dir and dir ~= "" then fs.mkdirAll(dir) end
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
local function splitTextLines(text)
	local lines, pos = {}, 1
	while pos <= #text do
		local stop = text:find("\n", pos, true)
		local row = stop and text:sub(pos, stop - 1) or text:sub(pos)
		if row:sub(-1) == "\r" then row = row:sub(1, -2) end
		lines[#lines + 1] = row
		if not stop then break end
		pos = stop + 1
	end
	if #text == 0 then lines[1] = "" end
	return lines
end
local function discoverCases(path)
	local names = {}
	for relative in fs.scan(path, "**/*.lua", { ignore = || -> false }) do
			if relative ~= "runner.lua" and relative:sub(1, 1) ~= "_" then
			names[#names + 1] = relative
		end
	end
	table.sort(names)
	return names
end
local OPTION_FLAGS = {
	strict = "strict", defer = "defer", ["defer-drain"] = "defer",
	compact = "compact", ["query-first"] = "queryFirst", ["no-cold"] = "noCold",
}
local function parseOption(body, options, where)
	local flag = OPTION_FLAGS[body]
	if flag then
		options[flag] = true
		if body == "defer-drain" then options.deferDrain = true end
		return
	end
	local name, value = body:match("^(%S+)%s+(.+)$")
	if name == "hide" then
		for code in value:gmatch("[^,%s]+") do options.hide[code] = true end
	elseif name == "severity" then
		for pair in value:gmatch("[^,%s]+") do
			local code, level = pair:match("^([^=]+)=(.+)$")
			if not code then error(where .. ": bad severity option '" .. body .. "'", 0) end
			local raw = tonumber(level) or SEVERITY_NUMBER[level]
			if raw == nil and (level == "off" or level == "none" or level == "false") then raw = 0 end
			if raw == nil then error(where .. ": bad severity level '" .. level .. "'", 0) end
			options.severities[code] = math.floor(raw)
		end
	elseif name == "requirePath" or name == "requirePaths" then
		for pattern in value:gmatch("%S+") do options.requirePaths[#options.requirePaths + 1] = pattern end
	elseif name == "libraryRoots" then
		for library in value:gmatch("%S+") do options.libraryRoots[#options.libraryRoots + 1] = library end
	elseif name == "repeat" then
		local count, template = value:match("^(%d+)%s+(.*)$")
		if not count then error(where .. ": unknown option '" .. body .. "'", 0) end
		template = template:gsub("\\t", "\t"):gsub("\\n", "\n")
		options.repeater = { count = math.floor(assert(tonumber(count))), template = template }
	else
		error(where .. ": unknown option '" .. body .. "'", 0)
	end
end
local function lineStartsOf(source, lineCount)
	local starts = {}
	local pos = 1
	for index = 1, lineCount do
		starts[index] = pos
		local nl = source:find("\n", pos, true)
		pos = nl and nl + 1 or #source + 1
	end
	return starts
end
local function codeWithoutMarkers(line)
	local diagAt = line:find("--!", 1, true)
	local queryAt = line:find("--?", 1, true)
	local cut = diagAt
	if queryAt and (not cut or queryAt < cut) then cut = queryAt end
	if cut then line = line:sub(1, cut - 1) end
	return (line:gsub("%s+$", ""))
end
local function isPatchBlock(lines)
	local sawLine, sawChange = false, false
	for _, line in ipairs(lines) do
		if line ~= "" then
			sawLine = true
			local first = line:sub(1, 1)
			if first == "@" then
				if not line:match("^@@%s*%-%d+[^%s]*%s+%+%d+[^%s]*%s*@@$") then return false end
				sawChange = true
			elseif first == "+" or (first == "-" and line:sub(2, 2) ~= "-") then sawChange = true
			elseif first ~= "-" and first ~= " " then return false end
		end
	end
	return sawLine and sawChange
end
local function parsePatchHunks(lines)
	local hunks = {}
	local current ---@type lye.test.PatchHunk?
	for _, text in ipairs(lines) do
		if text:sub(1, 1) == "@" then
			local oldStart = text:match("^@@%s*%-(%d+)[^%s]*%s+%+%d+[^%s]*%s*@@$")
			assert(oldStart, "bad patch header: " .. text)
			current = { oldStart = math.floor(assert(tonumber(oldStart))), lines = {} }
			hunks[#hunks + 1] = current
		else
			if not current then
				current = { oldStart = nil, lines = {} }
				hunks[#hunks + 1] = current
			end
			local op = text:sub(1, 1)
			local raw = (op == "+" or op == "-" or op == " ") and text:sub(2) or text
			if op ~= "+" and op ~= "-" and op ~= " " then op = " " end
			current.lines[#current.lines + 1] = { op = op, raw = raw, code = codeWithoutMarkers(raw) }
		end
	end
	return hunks
end
local function matchesAt(current, expected, at)
	for offset, code in ipairs(expected) do
		if current[at + offset - 1] ~= code then return false end
	end
	return true
end
local function applyPatchHunk(current, hunk, where)
	local expected, replacement = {}, {}
	for _, entry in ipairs(hunk.lines) do
		if entry.op ~= "+" then expected[#expected + 1] = entry.code end
		if entry.op ~= "-" then replacement[#replacement + 1] = entry.raw end
	end
	local start
	if hunk.oldStart then
		start = hunk.oldStart - 1
		if not matchesAt(current, expected, start + 1) then
			error(where .. ": patch context mismatch near line " .. tostring(hunk.oldStart), 0)
		end
	else
		assert(#expected > 0, where .. ": patch has no context")
		for at = 1, #current - #expected + 1 do
			if matchesAt(current, expected, at) then
				assert(not start, where .. ": patch matches more than once")
				start = at - 1
			end
		end
		assert(start, where .. ": patch does not match")
	end
	local out = {}
	for index = 1, start do out[#out + 1] = current[index] end
	for _, raw in ipairs(replacement) do out[#out + 1] = raw end
	for index = start + #expected + 1, #current do out[#out + 1] = current[index] end
	return out
end
local function applyPatch(lines, patchLines, where)
	local hunks = parsePatchHunks(patchLines)
	if #hunks > 1 or (hunks[1] and hunks[1].oldStart ~= nil) then
		table.sort(hunks, |left, right| -> assert(left.oldStart) > assert(right.oldStart))
	end
	for _, hunk in ipairs(hunks) do lines = applyPatchHunk(lines, hunk, where) end
	return lines
end
local function resolveEditPatches(sections, editBlocks, path)
	local current = {} ---@type table<integer, table<string, string[]>>
	local function clean(texts)
		local out = {}
		for _, row in ipairs(texts) do out[#out + 1] = codeWithoutMarkers(row) end
		return out
	end
	for _, section in ipairs(sections) do
		local workspace = section.workspace or 1
		current[workspace] = current[workspace] or {}
		current[workspace][section.name] = clean(section.texts)
	end
	local ordered = {}
	for _, block in ipairs(editBlocks) do ordered[#ordered + 1] = block end
	table.sort(ordered, |left, right| -> (left.workspace or 1) < (right.workspace or 1) or ((left.workspace or 1) == (right.workspace or 1) and left.order < right.order))
	for _, block in ipairs(ordered) do
		if block.kind == "edit" then
			local workspace = block.workspace or 1
			local target = block.target
			local where = path .. ": edit " .. tostring(block.order) .. " " .. target
			current[workspace] = current[workspace] or {}
			if isPatchBlock(block.texts) then
				block.texts = applyPatch(assert(current[workspace][target], where .. ": patch target is not open"), block.texts, where)
			end
			current[workspace][target] = clean(block.texts)
		end
	end
end
local parseMarkers
-- Returns kind, order, target name, workspace root. Unrecognised lines return nil.
local function directiveOf(text)
	local kind, colon, rest = text:match("^%s*%-%-%-%s+(%a+)%s*(:?)%s*(.-)%s*$")
	if not kind then return nil end
	if kind == "workspace" then
		if colon ~= ":" and not (colon == "" and rest == "") then return nil end
		local _, root = rest:match("^(.-)%s+root=(.+)$")
		return "workspace", nil, nil, root
	elseif kind == "file" or kind == "disk" then
		if colon == ":" then return kind, nil, rest, nil end
	elseif kind == "edit" or kind == "write" or kind == "invalidate" then
		local order, target = rest:match("^(%d+)%s*(.*)$")
		if colon == ":" and order then return kind, math.floor(assert(tonumber(order))), target, nil end
	end
	return nil
end
local function parseCase(path)
	local rawLines = splitTextLines(readFile(path))
	local options = { severities = {}, requirePaths = {}, libraryRoots = {}, hide = {} }
	local headerEnd = 0
	for index = 1, #rawLines do
		local body = rawLines[index]:match("^%s*%-%-%#%s*(.-)%s*$")
		if body then
			parseOption(body, options, path .. ":" .. index)
			headerEnd = index
		elseif rawLines[index]:match("%S") then
			break
		end
	end
	local sections, editBlocks, workspaceRoots = {}, {}, {}
	local pending, current, currentEdit = {}, nil, nil
	local workspaceId, sawDirective = 1, false
	local function begin()
		if not sawDirective then
			local hasText = false
			for _, row in ipairs(pending) do
				if row:match("%S") then hasText = true; break end
			end
			if hasText then sections[#sections + 1] = { name = "main.lua", texts = pending, workspace = workspaceId } end
			pending, sawDirective = {}, true
		end
		current = nil
	end
	for index = headerEnd + 1, #rawLines do
		local text = rawLines[index]
		local kind, order, name, root = directiveOf(text)
		if kind == "workspace" then
			begin()
			currentEdit = nil
			workspaceId = workspaceId + 1
			if root then workspaceRoots[workspaceId] = root end
		elseif kind == "edit" or kind == "write" or kind == "invalidate" then
			begin()
			local target = name or ""
			currentEdit = { kind = kind, order = assert(order), target = target ~= "" and target or "main.lua", texts = {}, workspace = workspaceId }
			editBlocks[#editBlocks + 1] = currentEdit
		elseif kind == "file" or kind == "disk" then
			begin()
			currentEdit = nil
			current = { name = assert(name), texts = {}, workspace = workspaceId, diskOnly = kind == "disk" }
			sections[#sections + 1] = current
		elseif currentEdit then currentEdit.texts[#currentEdit.texts + 1] = text
		elseif current then current.texts[#current.texts + 1] = text
		else pending[#pending + 1] = text end
	end
	if not sawDirective then sections = { { name = "main.lua", texts = pending, workspace = 1 } } end
	assert(#sections > 0, path .. ": no files in case")
	local repeater = options.repeater
	if repeater then
		local function expand(texts)
			local expanded = {}
			for _, row in ipairs(texts) do
				if row:match("^%s*%-%-%[%[repeat%]%]%s*$") then
					for index = 1, repeater.count do
						expanded[#expanded + 1] = (repeater.template:gsub("{i}", tostring(index)))
					end
				else
					expanded[#expanded + 1] = row
				end
			end
			return expanded
		end
		for _, section in ipairs(sections) do section.texts = expand(section.texts) end
		for _, block in ipairs(editBlocks) do block.texts = expand(block.texts) end
	end
	resolveEditPatches(sections, editBlocks, path)
	local function makeFile(name, lines, workspace, diskOnly)
		local source = table.concat(lines, "\n") .. (#lines > 0 and "\n" or "")
		local markerLists = {}
		for index = 1, #lines do markerLists[index] = {} end
		return {
			name = name, lines = lines, source = source, lineStarts = lineStartsOf(source, #lines),
			codePrefix = {}, markerLists = markerLists, markers = {}, diagMarkers = {},
			queryMarkers = {}, commentOnly = {}, workspace = workspace, diskOnly = diskOnly,
		}
	end
	local files, edits, seen = {}, {}, {}
	for _, section in ipairs(sections) do
		local workspace = section.workspace or 1
		local key = tostring(workspace) .. ":" .. section.name
		assert(not seen[key], path .. ": duplicate file section " .. section.name)
		seen[key] = true
		files[#files + 1] = makeFile(section.name, section.texts, workspace, section.diskOnly)
	end
	for _, block in ipairs(editBlocks) do
		local workspace = block.workspace or 1
		edits[#edits + 1] = {
			kind = block.kind or "edit", order = block.order, target = block.target, workspace = workspace,
			file = makeFile(string.format("%s#%d", block.target, block.order), block.texts, workspace),
		}
	end
	table.sort(edits, |left, right| -> left.order < right.order)
	local hasDiskOps = false
	for _, edit in ipairs(edits) do
		if edit.kind ~= "edit" then hasDiskOps = true; break end
	end
	local case = { path = path, options = options, files = files, edits = edits, workspaceRoots = workspaceRoots, hasDiskOps = hasDiskOps }
	for _, file in ipairs(files) do parseMarkers(case, file) end
	for _, edit in ipairs(edits) do parseMarkers(case, edit.file) end
	local function sanitize(file)
		local clean = {}
		for index = 1, #file.lines do clean[index] = rtrim(file.codePrefix[index] or file.lines[index]) end
		file.openSource = table.concat(clean, "\n") .. (#clean > 0 and "\n" or "")
		file.lineStarts = lineStartsOf(file.openSource, #clean)
	end
	for _, file in ipairs(files) do sanitize(file) end
	for _, edit in ipairs(edits) do sanitize(edit.file) end
	return case
end
local function previousCodeLine(file, index)
	for at = index - 1, 1, -1 do
		local markers = assert(file.markerLists[at])
		local markerLine = #markers > 0
		if not markerLine and assert(file.lines[at]):match("%S") then return at end
		if markerLine and assert(file.codePrefix[at]):find("%S") then return at end
	end
	return nil
end
parseMarkers = function(case, file)
	local lines = file.lines
	for index = 1, #lines do
		local text = lines[index]
		local where = string.format("%s:%s:%d", case.path, file.name, index)
		file.markerLists[index], file.codePrefix[index] = {}, text
		file.commentOnly[index] = text:match("^%s*%-%-") ~= nil or not text:find("%S")
		local positions = {}
		local pos = 1
		while true do
			local a, b = text:find("--!", pos, true), text:find("--?", pos, true)
			local at, kind
			if a and (not b or a <= b) then at, kind = a, "diag" elseif b then at, kind = b, "query" end
			if not at then break end
			positions[#positions + 1] = { at = at, kind = kind }
			pos = at + 3
		end
		if #positions == 0 then goto continue end
		local prefix = text:sub(1, positions[1].at - 1)
		file.codePrefix[index] = prefix
		local inline = prefix:find("%S") ~= nil
		local prefixTrimmed = trim(prefix)
		file.commentOnly[index] = prefixTrimmed == "" or prefixTrimmed:sub(1, 2) == "--"
		for which, entry in ipairs(positions) do
			local nextPos = positions[which + 1]
			local segment = rtrim(text:sub(entry.at, nextPos and (nextPos.at - 1) or #text))
			local marker
			if entry.kind == "diag" then
				local rest, line = segment:sub(4), index
				if not inline then
					local carets, after = rest:match("^(%^+)(.*)$")
					if not carets then error(where .. ": standalone --! needs ^ carets", 0) end
					line, rest = index - #carets, after
				end
				if line < 1 then error(where .. ": marker points above the file", 0) end
				local severity, code, after = rest:match("^%s*([%a_][%w_%-]*)%[([^%]]+)%](.*)$")
				local number = severity and SEVERITY_NUMBER[severity:lower()]
				if not severity or not number then error(where .. ": unknown severity in '" .. segment .. "'", 0) end
				local col, tail = after:match("^%s*@(%d+)(.*)$")
				if not col then tail = after end
				tail = trim(tail)
				if tail:sub(1, 1) == ":" then tail = trim(tail:sub(2)) end
				marker = {
					kind = "diag", line = line, matched = false, severity = severity:lower(),
					severityNumber = number, code = code, pinColumn = col and tonumber(col) or nil, fragment = tail,
				}
			else
				local after = segment:sub(4)
				marker = { kind = "local", line = inline and index or (previousCodeLine(file, index) or index), matched = false }
				local exportType = after:match("^%s*export%s*:%s*(.-)%s*$")
				local caretAt = not inline and after:find("^", 1, true) or nil
				if exportType then
					marker.kind, marker.expected = "export", trim(exportType)
				elseif caretAt and after:sub(1, caretAt - 1):match("^%s*$") then
					local target = previousCodeLine(file, index)
					if not target then error(where .. ": --? ^ has no previous code line", 0) end
					marker.kind, marker.line = "caret", target
					marker.caretColumn, marker.rawToCaret = entry.at + caretAt + 2, segment:sub(1, caretAt + 2)
					marker.expected = trim(after:sub(caretAt + 1))
				else
					local base, fieldName, fieldCol, fieldExpected = after:match("^%s*field%s+([%a_][%w_]*)%.([%a_][%w_]*)%s*@%s*(%d+)%s*:%s*(.-)%s*$")
					local nodeCol, nodeExpected = after:match("^%s*node%s*@%s*(%d+)%s*:%s*(.-)%s*$")
					local widenName, widenCol, widenExpected = after:match("^%s*widen%s+([%a_][%w_]*)%s*@%s*(%d+)%s*:%s*(.-)%s*$")
					local className, classExpected = after:match("^%s*class%s+([%w_%.]+)%s*:%s*(.-)%s*$")
					local stepKind, stepExpected = after:match("^%s*(rechecked)%s*:%s*(%d+)%s*$")
					if not stepKind then stepKind, stepExpected = after:match("^%s*(relowered)%s*:%s*(%d+)%s*$") end
					if stepKind then
						marker.kind, marker.expected = stepKind, assert(stepExpected)
					elseif className then
						marker.kind, marker.name, marker.expected = "class", className, trim(classExpected)
					elseif widenName then
						marker.kind, marker.name, marker.expected = "widen", widenName, trim(widenExpected)
						marker.queryColumn = math.floor(assert(tonumber(widenCol)))
					elseif base then
						marker.kind, marker.name, marker.field, marker.expected = "field", base, fieldName, trim(fieldExpected)
						marker.queryColumn = math.floor(assert(tonumber(fieldCol)))
					elseif nodeCol then
						marker.kind, marker.queryColumn, marker.expected = "node", math.floor(assert(tonumber(nodeCol))), trim(nodeExpected)
					else
						local name, column, expected = after:match("^%s*([%a_][%w_]*)%s*@%s*(%d+)%s*:%s*(.-)%s*$")
						if not name then name, expected = after:match("^%s*([%a_][%w_]*):%s*(.-)%s*$") end
						if not name then error(where .. ": bad query marker '" .. segment .. "'", 0) end
						marker.kind, marker.name, marker.expected = "local", name, trim(expected)
						if column then marker.queryColumn = math.floor(assert(tonumber(column))) end
					end
				end
			end
			marker.at, marker.markerLine, marker.inline, marker.markerColumn = entry.at, index, inline, entry.at
			file.markers[#file.markers + 1] = marker
			local list = marker.kind == "diag" and file.diagMarkers or file.queryMarkers
			list[#list + 1] = marker
			file.markerLists[index][#file.markerLists[index] + 1] = marker
		end
		::continue::
	end
end
local function expressionTypeAt(result, offset)
	local tree = result.parser
	local function field(base, target, fieldName, safe)
		if safe then
			base = engine.narrowTruthy(base)
			if base == nil or base == 0 then return nil end
		end
		local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
		local id = engine.fieldTypeAt(result, base, baseName, fieldName, offset)
		if id ~= nil and id ~= 0 then return id end
	end
	local function returnsOf(called)
		if called and engine.isFn(called) then return engine.returnsOf(called) end
	end
	local function typeOf(idx)
		if not idx or idx == 0 then return nil end
		local checked = engine.typeAtNode(result, idx)
		if checked ~= nil and checked ~= 0 then return checked end
		local kind = tree:kind(idx)
		if kind == AST_KIND.prefix then
			local group, callee = tree:group(idx), tree:callee(idx)
			if group then return typeOf(group) end
			local variable = result.byStart and result.byStart[tree:start(idx)] or nil
			if not variable and callee then variable = engine.lookupAt(result, callee, offset) end
			if variable then
				local id = engine.typeAt(result, variable, offset)
				if id ~= nil and id ~= 0 then return id end
			end
		elseif kind == AST_KIND.string then return lyeTypes.STRING
		elseif kind == AST_KIND.number then return lyeTypes.NUMBER
		elseif kind == AST_KIND.literal then return lyeTypes.BOOLEAN
		elseif kind == AST_KIND.index then
			local target, fieldName = tree:target(idx), tree:field(idx)
			if target and fieldName then
				local base = typeOf(target)
				if base then return field(base, target, fieldName, tree:is(idx, AST_FLAG.SAFE)) end
			end
		elseif kind == AST_KIND.binary then
			local left, right = typeOf(tree:left(idx)), typeOf(tree:right(idx))
			if left and right then
				local id = engine.binaryResult(tree:op(idx) or "", left, right)
				if id ~= nil and id ~= 0 then return id end
			end
		elseif kind == AST_KIND.call then
			local bound = result.callTypes and result.callTypes[idx]
			if bound and bound ~= 0 then return bound end
			local target, fieldName = tree:target(idx), tree:field(idx)
			if fieldName and target then
				local base = typeOf(target)
				if base then return returnsOf(field(base, target, fieldName, tree:is(idx, AST_FLAG.SAFE))) end
			elseif target and tree:kind(target) == AST_KIND.index and tree:field(target) then
				local owner = tree:target(target)
				local base = owner and typeOf(owner)
				if base then return returnsOf(field(base, owner, assert(tree:field(target)), false)) end
			else
				local callee = tree:callee(idx)
				local variable = callee and engine.lookupAt(result, callee, offset)
				if variable then return returnsOf(engine.typeAt(result, variable, offset)) end
			end
		end
		return nil
	end
	local found, foundStart, foundSpan
	for node = 1, tree:nodeCount() do
		local kind = tree:kind(node)
		local value = kind == AST_KIND.prefix or kind == AST_KIND.index or kind == AST_KIND.call or kind == AST_KIND.string or kind == AST_KIND.literal or kind == AST_KIND.number or kind == AST_KIND.table or kind == AST_KIND.unary or kind == AST_KIND.binary or kind == AST_KIND.ternary
		if value then
			local startAt, stopAt = tree:start(node), tree:stop(node)
			local span = stopAt - startAt
			if startAt <= offset and offset <= stopAt + 1 and (not found or startAt > foundStart or (startAt == foundStart and span < foundSpan)) then
				found, foundStart, foundSpan = node, startAt, span
			end
		end
	end
	if found then return typeOf(found) end
end
local function lineOfOffset(file, offset)
	local low, high, found = 1, #file.lines, 1
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if file.lineStarts[middle] <= offset then
			found = middle
			low = middle + 1
		else
			high = middle - 1
		end
	end
	return found
end
local function unifiedDiff(expected, actual)
	local prefix = 0
	while prefix < #expected and prefix < #actual and expected[prefix + 1] == actual[prefix + 1] do prefix = prefix + 1 end
	local pe, pa, suffix = #expected, #actual, 0
	while pe > prefix and pa > prefix and expected[pe] == actual[pa] do
		suffix = suffix + 1
		pe, pa = pe - 1, pa - 1
	end
	if prefix == #expected and prefix == #actual then return "" end
	local out = { "--- expected", "+++ actual" }
	for index = 1, prefix do out[#out + 1] = " " .. expected[index] end
	for index = prefix + 1, pe do out[#out + 1] = "-" .. expected[index] end
	for index = prefix + 1, pa do out[#out + 1] = "+" .. actual[index] end
	for index = 1, suffix do out[#out + 1] = " " .. expected[pe + index] end
	return table.concat(out, "\n")
end
local function evaluateQueries(file, result)
	local failures = {}
	local function localType(marker)
		local lineStart = assert(file.lineStarts[marker.line])
		local offset = lineStart + (marker.queryColumn and (marker.queryColumn - 1) or #rtrim(file.codePrefix[marker.line] or ""))
		local variable = engine.lookupAt(result, assert(marker.name), offset)
		if not variable then return "<missing local>" end
		local id = engine.typeAt(result, variable, offset)
		if marker.kind == "field" then
			id = id and id ~= 0 and engine.fieldTypeAt(result, id, nil, assert(marker.field), offset) or nil
		elseif marker.kind == "widen" and id and id ~= 0 and engine.widenLiterals then
			id = engine.widenLiterals(id)
		end
		return id and id ~= 0 and engine.display(id) or "nil"
	end
	local function expressionAt(offset, fallback)
		local id = expressionTypeAt(result, offset)
		return id and id ~= 0 and engine.display(id) or fallback
	end
	for _, marker in ipairs(file.queryMarkers) do
		local actual
		if marker.kind == "local" or marker.kind == "widen" or marker.kind == "field" then
			actual = localType(marker)
		elseif marker.kind == "caret" or marker.kind == "node" then
			local lineStart = assert(file.lineStarts[marker.line])
			local offset
			if marker.kind == "caret" then
				offset = math.max(0, math.min(assert(marker.caretColumn) - 1, #assert(file.lines[marker.line])))
			else
				offset = math.max(0, assert(marker.queryColumn) - 1)
			end
			actual = expressionAt(lineStart + offset, "<no expression>")
		elseif marker.kind == "class" then
			local found = engine.classLocation(result, assert(marker.name))
			if not found then
				actual = "<none>"
			else
				local path = tostring(found.uri):gsub("^file://", "")
				local rel = path:match("([^/]+/[^/]+)$") or path
				actual = rel .. ":" .. tostring(found.start) .. ":" .. tostring(found.stop)
			end
		elseif marker.kind == "rechecked" or marker.kind == "relowered" then
			local counts = file.stepCounts
			actual = counts and tostring(counts[marker.kind]) or "<no step>"
		elseif marker.kind == "export" then
			actual = engine.moduleOf(result) or "nil"
		else
			actual = "<bad query>"
		end
		marker.actual = actual
		if actual ~= marker.expected then failures[#failures + 1] = { marker = marker, actual = actual } end
	end
	return failures
end
local function matchDiagnostics(markers, actualDiags)
	local mismatches = {}
	for _, actual in ipairs(actualDiags) do
		local found
		for _, marker in ipairs(markers) do
			local fragment = marker.fragment or ""
			local lineMatch = marker.line == actual.line and marker.code == actual.code and marker.severityNumber == actual.severityNumber
			local colMatch = marker.pinColumn == nil or marker.pinColumn == actual.column
			if not marker.matched and lineMatch and colMatch and (fragment == "" or actual.message:find(fragment, 1, true)) then
				found = marker
				break
			end
		end
		if found then
			found.matched = true
		else
			mismatches[#mismatches + 1] = { actual = actual }
		end
	end
	for _, marker in ipairs(markers) do
		if not marker.matched then mismatches[#mismatches + 1] = { marker = marker } end
	end
	return mismatches
end
local function diagText(marker)
	local pin = marker.pinColumn and ("@" .. tostring(marker.pinColumn)) or ""
	local fragment = marker.fragment and marker.fragment ~= "" and (": " .. marker.fragment) or ""
	return "--! " .. assert(marker.severity) .. "[" .. assert(marker.code) .. "]" .. pin .. fragment
end
local function queryText(marker, actual)
	if marker.kind == "local" then
		local at = marker.queryColumn and ("@" .. tostring(marker.queryColumn)) or ""
		return "--? " .. assert(marker.name) .. at .. ": " .. actual
	elseif marker.kind == "node" then
		return "--? node@" .. tostring(assert(marker.queryColumn)) .. ": " .. actual
	elseif marker.kind == "widen" then
		return "--? widen " .. assert(marker.name) .. "@" .. tostring(assert(marker.queryColumn)) .. ": " .. actual
	elseif marker.kind == "class" then
		return "--? class " .. assert(marker.name) .. ": " .. actual
	elseif marker.kind == "rechecked" or marker.kind == "relowered" then
		return "--? " .. marker.kind .. ": " .. actual
	elseif marker.kind == "field" then
		return "--? field " .. assert(marker.name) .. "." .. assert(marker.field) .. "@" .. tostring(assert(marker.queryColumn)) .. ": " .. actual
	elseif marker.kind == "export" then
		return "--? export: " .. actual
	end
	return assert(marker.rawToCaret) .. " " .. actual
end
local function annotationDiffLines(file, diagnostics, queryFailures, mismatches)
	local expected, actual = {}, {}
	for _, entry in ipairs(mismatches) do
		if entry.marker then
			local marker = entry.marker
			expected[#expected + 1] = string.format("%s@%d: %s", file.name, marker.line, diagText(marker))
		else
			local held = assert(entry.actual)
			actual[#actual + 1] = string.format("%s@%d: --! %s[%s]@%d: %s", file.name, held.line, SEVERITY_NAME[held.severityNumber] or "error", held.code, held.column, held.message)
		end
	end
	for _, entry in ipairs(queryFailures) do
		local marker = entry.marker
		expected[#expected + 1] = string.format("%s@%d: %s", file.name, marker.line, queryText(marker, marker.expected or ""))
		actual[#actual + 1] = string.format("%s@%d: %s", file.name, marker.line, queryText(marker, entry.actual))
	end
	return expected, actual
end
local function visibleDiagnostics(case, diagnostics)
	if not case.options.hide then return diagnostics or {} end
	local kept = {}
	for _, diagnostic in ipairs(diagnostics or {}) do
		if not case.options.hide[diagnostic.code or "unknown"] then
			kept[#kept + 1] = diagnostic
		end
	end
	return kept
end
local function drainDeferred(ws)
	if ws.checkStep then
		while ws:checkStep() do end
	end
end
local function compactWorkspace()
	local ok, wsmod = pcall(require, "lye-engine.workspace")
	if ok and wsmod and wsmod.compact then wsmod.compact() end
end
local function newProfile()
	return {
		lower = {}, capture = {}, checkRun = {}, record = {}, nodeTypes = {}, parse = {},
		annotations = {}, skeleton = {}, setFile = {}, publish = {}, dirty = {}, check = {},
		diagnostics = {}, sigDiag = {},
	}
end
local function collectActualDiags(file, diagnostics)
	local actualDiags = {}
	for _, diagnostic in ipairs(diagnostics or {}) do
		local start = diagnostic.start or 1
		if start < 1 then start = 1 end
		local lineIndex = lineOfOffset(file, start)
		local column = start - assert(file.lineStarts[lineIndex]) + 1
		local severity = diagnostic.severity or 1
		local number = severity == 2 and 2 or severity == 3 and 3 or severity == 4 and 3 or 1
		actualDiags[#actualDiags + 1] = {
			line = lineIndex,
			column = column,
			code = diagnostic.code or "unknown",
			message = diagnostic.message or "",
			severityNumber = number,
			start = diagnostic.start,
			stop = diagnostic.stop
		}
	end
	return actualDiags
end
local function diagSignature(actualDiags)
	local rows = {}
	for index = 1, #actualDiags do
		local held = actualDiags[index]
		rows[index] = string.format("%d:%d:%s:%s:%d", held.start or 0, held.stop or 0, held.code, held.message, held.severityNumber)
	end
	table.sort(rows)
	return table.concat(rows, "|")
end
local function quoted(text)
	return '"' .. text:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end
local function writeCaseFiles(case, root, files)
	for _, file in ipairs(files) do
		writeFile(root .. "/" .. file.name, file.openSource or file.source)
	end
	if #case.options.requirePaths > 0 or #case.options.libraryRoots > 0 then
		local patterns, libraries = {}, {}
		for index, pattern in ipairs(case.options.requirePaths) do patterns[index] = quoted(pattern) end
		for index, library in ipairs(case.options.libraryRoots) do libraries[index] = quoted(library) end
		writeFile(root .. "/lye.json", '{"requirePaths":[' .. table.concat(patterns, ",") .. '],"libraryRoots":[' .. table.concat(libraries, ",") .. ']}\n')
	end
end
local function workspaceOptions(case, root)
	return {
		root = root,
		prelude = SHARED_PRELUDE,
		strict = case.options.strict == true,
		severities = case.options.severities,
		-- A case reads `jit.os`/`jit.arch` against one platform, not the host's, so its expected
		-- folds and diagnostics hold wherever the suite runs. Linux/x64 is the checker's default.
		target = { os = "Linux", arch = "x64" },
		deferContextClosure = false,
		deferClosures = false,
	}
end
local function spliceEdit(old, new)
	local prefix = 0
	local shorter = #old < #new and #old or #new
	while prefix < shorter and old:byte(prefix + 1) == new:byte(prefix + 1) do prefix = prefix + 1 end
	local suffix = 0
	while suffix < #old - prefix and suffix < #new - prefix and old:byte(#old - suffix) == new:byte(#new - suffix) do suffix = suffix + 1 end
	return { start = prefix + 1, delete = #old - prefix - suffix, text = new:sub(prefix + 1, #new - suffix) }
end
local function appendAnnotationDiff(expectedLines, actualLines, file, diagnostics, queryFailures, mismatches)
	if #queryFailures == 0 and #mismatches == 0 then return end
	local expected, actual = annotationDiffLines(file, diagnostics, queryFailures, mismatches)
	for _, row in ipairs(expected) do expectedLines[#expectedLines + 1] = row end
	for _, row in ipairs(actual) do actualLines[#actualLines + 1] = row end
end
local function inspectFile(case, file, result, ws, uri, expectedLines, actualLines)
	local queryFailures
	if case.options.queryFirst == true then queryFailures = evaluateQueries(file, result) end
	local diagnostics = visibleDiagnostics(case, ws:diagnostics(uri) or {})
	local actualDiags = collectActualDiags(file, diagnostics)
	recordCoverageDiags(actualDiags)
	if case.options.queryFirst ~= true then queryFailures = evaluateQueries(file, result) end
	local mismatches = matchDiagnostics(file.diagMarkers, actualDiags)
	appendAnnotationDiff(expectedLines, actualLines, file, diagnostics, queryFailures, mismatches)
	return actualDiags, diagnostics
end
local function runCase(case, root)
	local workspaceIds = {}
	local groups = {}
	for _, file in ipairs(case.files) do
		local id = file.workspace or 1
		local group = groups[id]
		if not group then
			group = {}
			groups[id] = group
			workspaceIds[#workspaceIds + 1] = id
		end
		group[#group + 1] = file
	end
	table.sort(workspaceIds)
	local multipleWorkspaces = #workspaceIds > 1
	local ok, failure = pcall(function()
		local expectedLines, actualLines = {}, {}
		for _, file in ipairs(case.files) do recordCoverageQueries(file) end
		for _, edit in ipairs(case.edits or {}) do recordCoverageQueries(edit.file) end
		for _, workspaceId in ipairs(workspaceIds) do
			local wsRoot = case.workspaceRoots[workspaceId]
			local groupRoot = wsRoot and (root .. "/" .. wsRoot) or (multipleWorkspaces and (root .. "/w" .. tostring(workspaceId)) or root)
			fs.mkdirAll(groupRoot)
			local groupFiles = assert(groups[workspaceId])
			writeCaseFiles(case, groupRoot, groupFiles)
			local opts = workspaceOptions(case, groupRoot)
			local ws = engine.workspace(opts)
			local results = {}
			local texts = {}
			for index, file in ipairs(groupFiles) do
				if not file.diskOnly then
					local openedSource = file.openSource or file.source
					results[index] = ws:open(groupRoot .. "/" .. file.name, openedSource, case.options.defer == true)
					if case.options.deferDrain == true then drainDeferred(ws) end
					texts[file.name] = openedSource
				end
			end
			for index, file in ipairs(groupFiles) do
				if not file.diskOnly then
					inspectFile(case, file, assert(results[index]), ws, groupRoot .. "/" .. file.name, expectedLines, actualLines)
				end
			end
			for _, edit in ipairs(case.edits or {}) do
				if (edit.workspace or 1) == workspaceId then
					local kind = edit.kind or "edit"
					if kind == "write" then
						local new = edit.file.openSource or edit.file.source
						writeFile(groupRoot .. "/" .. edit.target, new)
						texts[edit.target] = new
					elseif kind == "invalidate" then
						local paths = {}
						for path in tostring(edit.target):gmatch("[^,]+") do paths[#paths + 1] = groupRoot .. "/" .. path end
						if #paths > 1 then
							ws:invalidatePaths(paths)
						elseif #paths == 1 then
							ws:invalidatePath(paths[1])
						end
					else
						local old = assert(texts[edit.target], case.path .. ": edit target " .. edit.target .. " not opened")
						local new = edit.file.openSource or edit.file.source
						local splice = spliceEdit(old, new)
						local uri = groupRoot .. "/" .. edit.target
						local profile = newProfile()
						ws.profile = profile
						local openedEdit = ws:change(uri, splice, case.options.defer == true)
						if case.options.deferDrain == true then drainDeferred(ws) end
						rawset(ws, "profile", nil)
						edit.file.stepCounts = { rechecked = #profile.checkRun, relowered = #profile.lower }
						if case.options.compact == true then compactWorkspace() end
						texts[edit.target] = new
						local actualDiags = inspectFile(case, edit.file, openedEdit, ws, uri, expectedLines, actualLines)
						local warmQueries = {}
						for index, marker in ipairs(edit.file.queryMarkers) do warmQueries[index] = marker.actual end
						if not case.hasDiskOps and case.options.queryFirst ~= true and case.options.noCold ~= true then
							local cold = engine.workspace(workspaceOptions(case, groupRoot))
							local coldResults = {}
							for _, initial in ipairs(groupFiles) do
								if not initial.diskOnly then
									coldResults[initial.name] = cold:open(groupRoot .. "/" .. initial.name, assert(texts[initial.name]), case.options.defer == true)
									if case.options.deferDrain == true then drainDeferred(cold) end
								end
							end
							for _, initial in ipairs(groupFiles) do
								if not initial.diskOnly then
									local checkFile = initial.name == edit.target and edit.file or initial
									local fileUri = groupRoot .. "/" .. initial.name
									local warmRows = initial.name == edit.target and actualDiags or collectActualDiags(checkFile, visibleDiagnostics(case, ws:diagnostics(fileUri) or {}))
									local coldRows = collectActualDiags(checkFile, visibleDiagnostics(case, cold:diagnostics(fileUri) or {}))
									if diagSignature(warmRows) ~= diagSignature(coldRows) then
										expectedLines[#expectedLines + 1] = string.format("%s: warm diagnostics == cold diagnostics", checkFile.name)
										actualLines[#actualLines + 1] = string.format("%s: warm [%s] cold [%s]", checkFile.name, diagSignature(warmRows), diagSignature(coldRows))
									end
								end
							end
							local coldResult = assert(coldResults[edit.target])
							local coldFailures = evaluateQueries(edit.file, coldResult)
							if #coldFailures > 0 then
								local expected, actual = annotationDiffLines(edit.file, visibleDiagnostics(case, cold:diagnostics(uri) or {}), coldFailures, {})
								for _, row in ipairs(expected) do expectedLines[#expectedLines + 1] = row .. " (cold)" end
								for _, row in ipairs(actual) do actualLines[#actualLines + 1] = row .. " (cold)" end
							end
							for index, marker in ipairs(edit.file.queryMarkers) do
								local coldActual = marker.actual
								if coldActual ~= warmQueries[index] then
									expectedLines[#expectedLines + 1] = string.format("%s@%d: %s", edit.file.name, marker.line, queryText(marker, warmQueries[index] or ""))
									actualLines[#actualLines + 1] = string.format("%s@%d: %s", edit.file.name, marker.line, queryText(marker, coldActual or ""))
								end
							end
							cold:drop()
							engine.forget(cold)
						end
					end
				end
			end
			pcall(ws.drop, ws)
			engine.forget(ws)
		end
		if #expectedLines + #actualLines > 0 then
			local diff = unifiedDiff(expectedLines, actualLines)
			if diff == "" then diff = "annotations differ" end
			error(diff, 0)
		end
	end)
	if not ok then error(failure, 0) end
end
local function jsonArray(rows)
	local out = {}
	for _, row in ipairs(rows) do out[#out + 1] = jsonString(row) end
	return table.concat(out, ",")
end
local function writeCoverage(name, coverage)
	local rows = { lines = {}, diags = {}, queries = {} }
	for field, set in pairs(coverage) do
		local list = rows[field]
		for key in pairs(set) do list[#list + 1] = key end
		table.sort(list)
	end
	local handle = assert(io.open(COVERAGE_OUT, "a"))
	handle:write('{"name":' .. jsonString(name) .. ',"lines":[' .. jsonArray(rows.lines) .. '],"diags":[' .. jsonArray(rows.diags) .. '],"queries":[' .. jsonArray(rows.queries) .. ']}\n')
	handle:close()
end
function M.register(test)
	test.afterAll(function() fs.rmdir(SCRATCH) end)
	local names = discoverCases(CASES_DIR)
	local cases = {}
	for _, name in ipairs(names) do
		cases[#cases + 1] = { name = name, case = parseCase(CASES_DIR .. "/" .. name) }
	end
	for index = 1, #cases do
		local entry = assert(cases[index])
		test.it("cases/" .. entry.name, function()
			local root = SCRATCH .. "/case-" .. tostring(index)
			fs.mkdirAll(root)
			if COVERAGE then currentCoverage = { lines = {}, diags = {}, queries = {} } end
			local ok, failure = pcall(runCase, entry.case, root)
			if COVERAGE then
				local coverage = assert(currentCoverage)
				currentCoverage = nil
				writeCoverage("cases/" .. entry.name, coverage)
			end
			if not ok then error(failure, 0) end
		end)
	end
end

return M
