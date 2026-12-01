--[[
	annotations helpers.
]]

local rapidhash = require("rapidhash")

local annotationEdits = {}
---@param changes lye.framework.Change[]?
---@param text string?
---@param index lye.framework.LineIndex?
function annotationEdits.changeTouchesAnnotation(changes, text, index)
	if not changes or not text or not index then return true end
	if #changes == 0 then return true end
	---@param line integer
	local function lineIsAnnotation(line)
		local start = index.starts[line + 1]
		if not start then return false end
		local stop = (index.starts[line + 2] or (index.length + 1)) - 1
		local written = text:sub(start, stop)
		if written:match("^%s*%-%-%-") then return true end
		if written:match("^%s*%-%-%[=*%[") then
			local close = text:find("]]", start, true)
			local window = text:sub(start, close and (close + 1) or math.min(#text, start + 4096))
			return window:find("@class", 1, true) ~= nil or window:find("@alias", 1, true) ~= nil
		end
		return false
	end
	for _, change in ipairs(changes) do
		local written = change.text or ""
		if written:find("%-%-%-", 1) or written:find("%-%-%[=*%[", 1) then return true end
		local range = change.range
		if not range then return true end
		local first, last = range.start.line, range["end"].line
		for line = first, last do
			if lineIsAnnotation(line) then return true end
		end
		-- A newline that joins an annotation line to the line before it is written at the end of
		-- the range, so the line after the range is the one to ask about.
		if lineIsAnnotation(last + 1) then return true end
	end
	return false
end

--- The annotation blocks of a text, as one hash. Classes and aliases are what another document's
--- `require` reads this one for, and they are written as annotation comments; an edit that leaves
--- those blocks alone cannot change what this file declares. A block is a run of `---` lines:
--- an ordinary comment between two of them splits the run, so an edit that changes which
--- declaration a `---@field` lands on is seen as a change.
---@param text string
function annotationEdits.annotationFingerprint(text)
	-- Only lines that could be annotations are visited. Splitting every line of a large file was
	-- the cost of deciding whether an edit left the annotations alone, which is a question asked
	-- on every keystroke. A line's offset is part of the hash, so moving an annotation relative to
	-- the code around it is a change like any other.
	local parts = {}
	local at = 1
	while true do
		local found = text:find("---", at, true)
		if not found then break end
		local lineStart = found
		while lineStart > 1 and text:byte(lineStart - 1) ~= 10 do lineStart -= 1 end
		if text:sub(lineStart, found - 1):match("^[ \t]*$") then
			local lineStop = text:find("\n", found, true) or (#text + 1)
			local written = text:sub(found, lineStop - 1):gsub("%s+$", "")
			parts[#parts + 1] = tostring(lineStart) .. ":" .. written
		end
		at = found + 3
	end
	-- A class may also be written in a long comment, whose lines do not start with `---`. Only
	-- one that carries an annotation is kept: an ordinary long comment declares nothing.
	local at = 1
	while true do
		local start, stop, equals = text:find("%-%-%[(=*)%[", at)
		if not start or not stop then break end
		local terminator = "]" .. (equals or "") .. "]"
		local finish = text:find(terminator, stop + 1, true)
		if not finish then break end
		at = finish + #terminator
		local held = text:sub(start, at - 1)
		if held:find("@class", 1, true) or held:find("@alias", 1, true) then
			parts[#parts + 1] = held
		end
	end
	return rapidhash.hex(table.concat(parts, "\0"))
end


return annotationEdits
