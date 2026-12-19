--[[
	What a check says and how it says it.

	A diagnostic is one line — `path:line:col: message` — so it can be read by eye, by `grep`, and
	by anything that already parses a compiler's output. On a terminal the severity and the path
	are coloured and the message is not, because the message is the part being read. In GitHub
	Actions the same line is emitted as a workflow command as well, which is what turns it into an
	annotation on the commit rather than a line of log nobody scrolls back to.
]]

local ansi = require("lye-lsp.ansi")

local report = {}

--- Severity, by the number the analyzer gives a diagnostic: 1 is an error, 2 a warning, and 3 or
--- more a hint. A parser diagnostic carries no number, and a syntax error is the loudest thing
--- there is.
local SEVERITY = {
	[1] = "error",
	[2] = "warning",
	[3] = "hint",
}

local PAINT = {
	error   = "red",
	warning = "yellow",
	hint    = "gray",
	path    = "cyan",
	good    = "green",
	bad     = "red",
	dim     = "gray",
}

--- Whether anything is watching: a terminal, rather than a pipe or a file.
---@return boolean
function report.terminal()
	return ansi.isTTY
end

---@param self lye.Report
---@param name string
---@param text string
local function paint(self, name, text)
	if not self.color then return text end
	return ansi.colorize(PAINT[name] or name, text)
end

---@param kind string
---@return string
local function noteColor(kind)
	return kind == "help" and "green" or "cyan"
end

--- A workflow command escapes `%`, a newline and a carriage return; a property escapes the two
--- that separate properties and end them. GitHub's own rule, and the only way a path with a comma
--- or a message with a newline arrives intact.
---@param text string
---@param isProperty boolean?
local function escape(text, isProperty)
	local out = text:gsub("%%", "%%25"):gsub("\r", "%%0D"):gsub("\n", "%%0A")
	if isProperty then out = out:gsub(":", "%%3A"):gsub(",", "%%2C") end
	return out
end

--- What reports a diagnostic, given where the output goes.
---@class lye.Report
---@field color boolean
---@field github boolean
---@field counts table<string, integer>
---@field codes boolean
---@field pretty boolean
---@field failed integer files that could not be read or answered
---@field crashed integer? files the checker itself failed on
---@field collect lye.Report.Finding[]? findings kept instead of printed, for a worker process

--- One diagnostic as a worker hands it over: the place it belongs to and what it says.
---@alias lye.Report.Note { kind: string, text: string }
---@alias lye.Report.Entry { path: string, line: integer?, column: integer?, severity: integer?, code: string?, message: string, notes: lye.Report.Note[]?, endColumn: integer?, lineText: string? }

--- What a worker hands over: a diagnostic, or the file it is about when it could not be read —
--- a diagnostic is about a position, and a file that would not open has none. A check that runs
--- its files in several processes has each worker keep these, and the process that started them
--- prints them the way one process would have.
---@alias lye.Report.Finding lye.Report.Entry|{ path: string, err: string }

---@return lye.Report
function report.new()
	return {
		color = ansi.hasColor,
		codes = false,
		pretty = false,
		failed = 0,
		github = os.getenv("GITHUB_ACTIONS") == "true",
		counts = { error = 0, warning = 0, hint = 0 },
	}
end

--- A report that keeps what it is told rather than printing it, and counts it all the same: the
--- findings are in `collect`, where whoever started the worker reads them.
---@class lye.Collector: lye.Report
---@field collect lye.Report.Finding[]

---@return lye.Collector
function report.collect()
	local collector = report.new()
	-- The table is a report that gains the findings list below; it is not built as a Collector,
	-- which is a class describing the shape it ends up with.
	---@cast collector lye.Collector
	collector.collect = {}
	return collector
end

--- Include the stable diagnostic code in each line, for `--codes`.
---@param self lye.Report
---@param wanted boolean?
---@return nil
function report.codes(self, wanted) self.codes = wanted == true end

--- Use the multi-line rustc layout, for `--pretty`.
---@param self lye.Report
---@param wanted boolean?
---@return nil
function report.pretty(self, wanted) self.pretty = wanted == true end

--- A message with its notes after it, one per line: what a single-string consumer sees.
---@param message string
---@param notes lye.Report.Note[]?
---@return string
local function withNotes(message, notes)
	if notes == nil or #notes == 0 then return message end
	local parts = { message }
	for index = 1, #notes do
		local note = notes[index]
		parts[#parts + 1] = note.kind .. ": " .. note.text
	end
	return table.concat(parts, "\n")
end

--- Turn colour off, for `--no-color`, and on, for a log that will render it.
---@param self lye.Report
---@param wanted boolean?
---@return nil
function report.plain(self, wanted) self.color = wanted == true end

--- One diagnostic, on its own line.
---@param self lye.Report
---@param path string
---@param line integer
---@param column integer
---@param severity integer?
---@param message string
---@param code string?
---@param notes lye.Report.Note[]?
---@param endColumn integer? 1-based exclusive, on `line`
---@param sourceLine string? the line's text, for the caret layout
---@return nil
function report.diagnostic(self, path, line, column, severity, message, code, notes, endColumn, sourceLine)
	local name = SEVERITY[severity or 1] or "error"
	self.counts[name] = (self.counts[name] or 0) + 1

	local collected = self.collect
	if collected then
		collected[#collected + 1] = {
			path = path, line = line, column = column, severity = severity, message = message,
			code = code, notes = notes, endColumn = endColumn, lineText = sourceLine,
		}
		return
	end

	if self.github then
		-- `notice` rather than `warning` for a hint: an annotation that does not ask for anything
		-- should not be one more thing a reviewer has to dismiss.
		local command = name == "error" and "error" or name == "warning" and "warning" or "notice"
		-- A path the walk wrote with a `./` on the front is still the path from the repository
		-- root, and that is what an annotation is placed against.
		io.stdout:write(string.format("::%s file=%s,line=%d,col=%d,title=%s::%s\n", command,
			escape((path:gsub("^%./", "")), true), line, column, escape("lye", true),
			escape(withNotes(message, notes))))
	end

	local severityColor = name == "error" and "red" or name == "warning" and "yellow" or "gray"
	local label = paint(self, severityColor, name)
	if self.codes and code and code ~= "" then
		label = label .. paint(self, "dim", "[" .. code .. "]")
	end
	if self.pretty then
		local lineNumber = tostring(line)
		-- The snippet shows one line at a time, so its widest line number is this line's; the
		-- arrow, pipe and caret line all stand in that gutter like rustc's.
		local gutterWidth = #lineNumber
		local gutter = string.rep(" ", gutterWidth)
		local pipeIndent = string.rep(" ", gutterWidth + 1)
		io.stdout:write(label .. ": " .. message .. "\n")
		io.stdout:write(gutter .. paint(self, "blue", "-->") .. " " .. paint(self, "path", path)
			.. ":" .. paint(self, "dim", line .. ":" .. column) .. "\n")
		io.stdout:write(paint(self, "dim", pipeIndent .. "|") .. "\n")
		if sourceLine ~= nil then
			io.stdout:write(paint(self, "dim", lineNumber) .. " | " .. paint(self, "white", sourceLine) .. "\n")
			local caretWidth = endColumn ~= nil and endColumn - column or 1
			local room = #sourceLine - column + 1
			if room < 1 then room = 1 end
			if caretWidth < 1 then caretWidth = 1 end
			if caretWidth > room then caretWidth = room end
			local indent = column > 1 and string.rep(" ", column - 1) or ""
			io.stdout:write(gutter .. " | " .. indent
				.. paint(self, severityColor, string.rep("^", caretWidth)) .. "\n")
		end
		if notes ~= nil then
			for index = 1, #notes do
				local note = notes[index]
				io.stdout:write("    " .. paint(self, "dim", "=") .. " "
					.. paint(self, noteColor(note.kind), note.kind) .. ": " .. note.text .. "\n")
			end
		end
		return
	end
	io.stdout:write(paint(self, "path", path) .. ":" .. paint(self, "dim", line .. ":" .. column)
		.. ": " .. label .. ": " .. message .. "\n")
	if notes ~= nil then
		for index = 1, #notes do
			local note = notes[index]
			io.stdout:write("  " .. paint(self, "dim", "=") .. " "
				.. paint(self, noteColor(note.kind), note.kind) .. ": " .. note.text .. "\n")
		end
	end
end

--- A file that could not be read: a report that collects findings keeps it beside a diagnostic,
--- so the process that started a worker can print it in the batch's own order. One that prints
--- writes it to stderr, where a fault about the run rather than the text has always gone.
---@param self lye.Report
---@param path string
---@param message string
---@return nil
function report.error(self, path, message)
	self.counts.error = (self.counts.error or 0) + 1
	self.failed = (self.failed or 0) + 1
	local collected = self.collect
	if collected then
		collected[#collected + 1] = { path = path, err = message }
		return
	end
	io.stderr:write(paint(self, "error", "error") .. ": " .. message .. "\n")
end

--- A file the checker failed on: a fault in lye, not in the file. It is reported like a file
--- that could not be read, and counted so the run exits with the crash status.
---@param self lye.Report
---@param path string
---@param message string
---@return nil
function report.crash(self, path, message)
	self.crashed = (self.crashed or 0) + 1
	report.error(self, path, "internal error while checking " .. path .. " (a bug in lye; please report it): " .. message)
end

--- What was checked and what came of it, where a reader looks for it: last.
---@param self lye.Report
---@param files integer
---@return nil
function report.summary(self, files)
	local counts = self.counts
	local colors = { error = "red", warning = "yellow", hint = "gray" }
	local parts = {}
	for _, name in ipairs({ "error", "warning", "hint" }) do
		if counts[name] > 0 then
			local text = string.format("%d %s%s", counts[name], name, counts[name] == 1 and "" or "s")
			parts[#parts + 1] = paint(self, colors[name] or "red", text)
		end
	end
	local found
	if #parts > 0 then
		found = table.concat(parts, ", ")
	else
		found = paint(self, "good", "nothing to report")
	end
	-- The diagnostics went to stdout, which is buffered when it is a pipe, and this goes to stderr,
	-- which is not: without the flush the summary arrives first in any log that merges the two.
	io.stdout:flush()
	local prefix = paint(self, "bold", "lye:") .. " " .. paint(self, "cyan", tostring(files))
		.. (files == 1 and " file checked, " or " files checked, ")
	io.stderr:write(prefix .. found .. "\n")
end

return report
