--[[
	Annotation-text lints: a type written `any` or a bare `table`. The verdict for a text is
	computed once and cached on the workspace; an edit shifts the cached entries with the
	annotations, so a body edit re-lints nothing.
]]

local fmt = require("lye-types.format")

---@class lye.sig.LintApi
local lint = {}

---@class lye.sig.Lint
---@field code string
---@field message string
---@field severity integer
---@field from integer? first byte of the word inside the written text
---@field to integer? last byte of the word inside the written text


--- Replace quoted string literal types with spaces of the same length, so a literal word such as
--- `"any"` or `"table"` is not mistaken for the loose type of that spelling. Offsets stay aligned.
---@param text string
---@return string
local function maskQuoted(text)
	local first = text:find("['\"`]")
	if first == nil then return text end
	local parts, at = {}, 1
	while true do
		local open = text:find("['\"`]", at)
		if open == nil then parts[#parts + 1] = text:sub(at); break end
		parts[#parts + 1] = text:sub(at, open - 1)
		local quote = text:sub(open, open)
		local cursor = open + 1
		while cursor <= #text do
			local char = text:sub(cursor, cursor)
			if char == "\\" then cursor = cursor + 2
			elseif char == quote then cursor = cursor + 1; break
			else cursor = cursor + 1 end
		end
		parts[#parts + 1] = string.rep(" ", cursor - open)
		at = cursor
	end
	return table.concat(parts)
end

--- The verdict for one written type text: which loose words it contains. Computed once per unique
--- text on the workspace.
---@param text string
---@return lye.sig.Lint[]
local function compile(text)
	local out = {}
	text = maskQuoted(text)
	-- `ffi.cdata*` is an opaque pointer: it behaves as `ffi.ptr<any>` and says nothing about what
	-- the pointer holds. Strict code names the pointee, an array length or a cdef struct instead.
	local opaqueAt = 1
	while true do
		local from, to = text:find("ffi%s*%.%s*cdata%s*%*", opaqueAt)
		if from == nil or to == nil then break end
		local before = from > 1 and text:sub(from - 1, from - 1) or ""
		local after = text:sub(to + 1, to + 1)
		if not before:match("[%w_%.]") and not after:match("[%w_]") then
			out[#out + 1] = {
				code = "opaque-cdata", severity = 1,
				message = fmt.MSG.opaqueCdata,
				notes = { { kind = "help", text = fmt.MSG.opaqueCdataHelp } },
				from = from, to = to,
			}
		end
		opaqueAt = to + 1
	end
	local at, angle = 1, 0
	local told = {}
	while true do
		local from, to, word = text:find("([%a_][%w_]*)", at)
		if from == nil or to == nil or word == nil then break end
		for marker in text:sub(at, from - 1):gmatch("[<>]") do
			if marker == "<" then angle = angle + 1
			elseif angle > 0 then angle = angle - 1 end
		end
		local before = from > 1 and text:sub(from - 1, from - 1) or ""
		local after = to + 1
		while text:sub(after, after):match("%s") do after = after + 1 end
		local nextChar = text:sub(after, after)
		if angle == 0 and before ~= "." and before ~= "-" and nextChar ~= ":" then
			if word == "any" and not told.any then
				told.any = true
				out[#out + 1] = {
					code = "no-any", severity = 1, message = fmt.MSG.noAny,
					notes = { { kind = "help", text = fmt.MSG.noAnyHelp } },
				}
			elseif word == "table" and nextChar ~= "<" and not told.table then
				told.table = true
				out[#out + 1] = {
					code = "plain-table", severity = 1,
					message = fmt.MSG.plainTable,
					notes = { { kind = "help", text = fmt.MSG.plainTableHelp } },
				}
			end
		end
		at = to + 1
	end
	return out
end

---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@return lye.sig.Lint[]
local function verdictOf(ws, file, text)
	local caches = ws.lintTextCache
	if caches == nil then caches = {}; ws.lintTextCache = caches end
	local cache = caches[file]
	if cache == nil then cache = {}; caches[file] = cache end
	local held = cache[text]
	if held == nil then held = compile(text); cache[text] = held end
	return held
end

---@param out lye.sig.Diagnostic[]
---@param seen table<string, boolean>
---@param ws lye.sig.Workspace
---@param file integer
---@param text string?
---@param start integer
---@param stop integer
---@param definition boolean
---@return nil
local function emitText(out, seen, ws, file, text, start, stop, definition)
	if text == nil or text == "" then return end
	-- A definition file describes a library someone else wrote, whose API may really take anything;
	-- it is not the code being held to the rule.
	if not definition then
		local verdict = verdictOf(ws, file, text)
		for index = 1, #verdict do
			local item = verdict[index]
			-- A word lint has its own span inside the written type (`ffi.cdata*`), not the whole type.
			local itemStart = item.from and (start + item.from - 1) or start
			local itemStop = item.to and (start + item.to - 1) or stop
			local key = item.code .. "\0" .. itemStart
			if not seen[key] then
				seen[key] = true
				out[#out + 1] = {
					code = item.code, file = file, start = itemStart, stop = itemStop,
					message = item.message, kind = 0, subKey = 0, severity = item.severity,
					lint = true, notes = item.notes,
				}
			end
		end
	end
end

--- Lint one file's annotations and inline types. Returns the entries it wrote; an edit reuses
--- them shifted (`lint.shift`) unless a comment changed.
---@param ws lye.sig.Workspace
---@param file integer
---@param source string
---@param annotations lye.doc.File
---@param tree lye.Tree
---@param definition boolean?
---@return lye.sig.Diagnostic[]
function lint.check(ws, file, source, annotations, tree, definition)
	local caches = ws.lintTextCache
	if caches == nil then caches = {}; ws.lintTextCache = caches end
	-- The verdicts describe one pass of one file; dropping them here keeps the cache bounded by
	-- the annotation texts that file writes now, not by every text it ever wrote.
	caches[file] = {}
	-- Bundled definitions and the generated `.lye/defs` are the standard library being described,
	-- not user code held to a strict style. They are skipped whole, not filtered entry by entry.
	local record = ws.files[file]
	local path = record and record.path or ""
	local isDefinition = definition == true or path:find("/.lye/defs/", 1, true) ~= nil
	local out, seen = {}, {}
	local list = annotations.annotations
	for index = 1, #list do
		local annotation = list[index]
		if annotation.tag ~= "generic" then
			emitText(out, seen, ws, file, annotation.type or annotation.typeText,
				annotation.typeStart or annotation.start, annotation.typeStop or annotation.stop,
				isDefinition)
		end
	end
	local ast = require("lye-parser.ast")
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local text = declaration:inlineType()
		local start, stop = declaration:inlineTypeStart(), declaration:inlineTypeStop()
		if text and text ~= "" and start ~= nil and stop ~= nil then
			emitText(out, seen, ws, file, text, start, stop, isDefinition)
		end
	end
	local functionCount = tree:kindCount(ast.KIND["function"])
	for index = 1, functionCount do
		local node = tree:kindAt(ast.KIND["function"], index)
		local returns = tree:inlineReturns(node)
		local start, stop = tree:inlineReturnsStart(node), tree:inlineReturnsStop(node)
		if returns and returns ~= "" and start ~= nil and stop ~= nil then
			emitText(out, seen, ws, file, returns, start, stop, isDefinition)
		end
	end
	ws.diagnostics[file] = out
	return out
end

--- The cached entries after an edit that does not touch a comment: positions after the edit
--- shift, and an entry that overlapped it is dropped (the text it described no longer exists).
---@param list lye.sig.Diagnostic[]
---@param editStart integer
---@param editStop integer
---@param delta integer
---@return lye.sig.Diagnostic[]
function lint.shift(list, editStart, editStop, delta)
	local out = {}
	local count = 0
	for index = 1, #list do
		local entry = list[index]
		local start = entry.start
		local stop = entry.stop
		if stop < editStart then
			count = count + 1
			out[count] = entry
		elseif start > editStop then
			count = count + 1
			out[count] = {
				code = entry.code, file = entry.file, start = start + delta,
				stop = stop + delta, message = entry.message, kind = 0, subKey = 0,
				severity = entry.severity, lint = entry.lint, notes = entry.notes,
			}
		end
	end
	return out
end

--- Put cached entries back after `setFile` dropped the file's diagnostics.
---@param ws lye.sig.Workspace
---@param file integer
---@param list lye.sig.Diagnostic[]
---@return nil
function lint.restore(ws, file, list)
	local held = {}
	for index = 1, #list do held[index] = list[index] end
	ws.diagnostics[file] = held
end

return lint
