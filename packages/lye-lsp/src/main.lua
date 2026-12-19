--[[
	lye entry point.

	Serves the LSP over stdio by default and falls back to headless checking, so the same binary
	works in a build step.
]]

-- Commands load the modules they need after the command line has been read. Help, version and
-- the other dispatch decisions before that load no Lua modules at all.

local USAGE = [[
usage: lye [options] [files...]

  (no arguments)   serve the language server over stdio
  --stdio          the same, and what editors pass
  init [dir]       write a lye.json there, or in the working directory, if there is not one already
  check [paths...] check every Lua file under the paths, or the working directory
  format [paths...] lay out Lua files in place; `-` reads stdin and writes stdout
  extensions [dir] print the file extensions the workspace's plugins claim
  --check <file>   the same for the files named, kept for scripts that pass it
  --cache <dir>    keep what a run worked out there, instead of ./.lye
  --exclude <glob> skip files a check would otherwise walk; repeatable, relative to each path
  --cold           check everything again, keeping nothing (as LYE_CACHE=off does)
  --no-color       report without colour, as a pipe or a log file wants
  --codes          include the stable diagnostic code in each line
  --pretty         the rustc-style layout: code, path, source line and caret
  --color          report with it, for a log that will render it
  --version        print the version
  --help           print this message
]]

---@class lye.Cli.ReportModule
---@field new fun(): lye.Report
---@field codes fun(self: lye.Report, wanted: boolean?): nil
---@field pretty fun(self: lye.Report, wanted: boolean?): nil
---@field plain fun(self: lye.Report, wanted: boolean?): nil
---@field terminal fun(): boolean
---@field summary fun(self: lye.Report, files: integer): nil

---@class lye.Cli.CacheModule
---@field setRoot fun(dir: string): nil
---@field setEnabled fun(value: boolean): nil
---@field startupSweep fun(): { entries: integer, bytes: integer, removed: integer, versions: integer }?

---@type lye.Cli.ReportModule?
local report
---@type lye.Report?
local reporter
---@type lye.Cli.CacheModule?
local cache

--- The report module, loaded when color or a flag first needs it.
---@return lye.Cli.ReportModule
local function loadedReport()
	if report == nil then
		report = require("lye-lsp.report")
	end
	return report
end

--- The report this run prints through, loaded on its first use.
---@return lye.Report
local function currentReporter()
	if reporter == nil then reporter = loadedReport().new() end
	return reporter
end

--- The cache module, loaded when a cache flag or a check needs it.
---@return lye.Cli.CacheModule
local function loadedCache()
	if cache == nil then
		cache = require("lye-lsp.cache")
	end
	return cache
end

--- The subcommands the command line dispatches by name; a first positional argument that is not
--- one of these is a file path only when it exists.
local SUBCOMMANDS = { "check", "format", "init", "extensions" }

--- The edit distance between two words, for suggesting a mistyped subcommand.
---@param left string
---@param right string
---@return integer
local function editDistance(left, right)
	local previous = {}
	for index = 0, #right do previous[index] = index end
	for row = 1, #left do
		local current = { [0] = row }
		for column = 1, #right do
			local cost = left:sub(row, row) == right:sub(column, column) and 0 or 1
			local deletion = assert(previous[column]) + 1
			local insertion = assert(current[column - 1]) + 1
			local substitution = assert(previous[column - 1]) + cost
			current[column] = math.min(deletion, insertion, substitution)
		end
		previous = current
	end
	return previous[#right]
end

--- The closest subcommand to a mistyped word, when it is close enough to suggest.
---@param word string
---@return string?
local function suggestCommand(word)
	local bestName, bestDistance = nil, math.huge
	for _, name in ipairs(SUBCOMMANDS) do
		local distance = editDistance(word, name)
		if distance < bestDistance then
			bestName, bestDistance = name, distance
		end
	end
	if bestName ~= nil and bestDistance <= 2 then return bestName end
	return nil
end

--- The help text, colourised with the shared palette when colour is enabled.
---@param color boolean?
---@return string
local function usageText(color)
	if not color then return USAGE end
	local ansi = require("lye-lsp.ansi")
	local lines = {}
	for line in (USAGE .. "\n"):gmatch("(.-)\n") do
		if line:match("^usage:") then
			lines[#lines + 1] = ansi.colorize("bold", ansi.colorize("blue", "usage:")) .. line:sub(7)
		elseif line:match("^  %-%-") then
			local head, rest = line:match("^(  %-%-%S+)(.*)$")
			lines[#lines + 1] = head and (ansi.colorize("cyan", head) .. rest) or line
		elseif line:match("^  %a") then
			local head, rest = line:match("^(  [%w_]+)(.*)$")
			lines[#lines + 1] = head and (ansi.colorize("green", head) .. rest) or line
		else
			lines[#lines + 1] = line
		end
	end
	return table.concat(lines, "\n")
end

--- What `lye init` writes: the file lye reads, with every key it knows about and nothing said yet.
--- A workspace that wants a plugin or a search path of its own edits this rather than remembering
--- the shape of it.
local STARTER = [[
{
	"$schema": "https://raw.githubusercontent.com/lde-org/lye/master/schemas/lye.schema.json",
	"plugins": [],
	"requirePaths": []
}
]]

local args = arg or {}
local paths = {}
local isCheck = false

--- Options an editor adds on its own account. `vscode-languageclient` appends these to whatever
--- arguments it was given, so a server that accepts only silence treats them as files to check
--- and dies on start — which the client then reports as the server crashing. The pid is not
--- needed: the read loop sees end of file when the editor goes away.
---@param value string
local function isClientOption(value)
	return value == "--stdio" or value:sub(1, 18) == "--clientProcessId="
end

local index = 1
if args[1] == "check" then
	isCheck = true
	index = 2
elseif args[1] == "extensions" then
	-- A language client needs the extensions before it can attach to a `.moon` or `.toy` buffer;
	-- print them one per line so a shell, an editor script or a health check can read them.
	require("lye-lexer.jit")
	local dir = args[2] or "."
	local extensions = require("lye-lsp.check.expand").extensions(dir)
	for _, extension in ipairs(extensions) do print(extension) end
	return
elseif args[1] == "format" then
	local checkOnly, toStdout, named = false, false, {}
	local at = 2
	while args[at] do
		local value = args[at]
		if value == "--check" then
			checkOnly = true
		elseif value == "--stdout" then
			toStdout = true
		elseif value == "--no-color" or value == "--color" then
			-- A formatter has no report to colour.
		elseif value == "-h" or value == "--help" then
			io.stdout:write(usageText(currentReporter().color))
			return
		elseif value:sub(1, 1) == "-" and value ~= "-" then
			io.stderr:write(string.format("lye: unknown format option '%s'\n", value) .. usageText(currentReporter().color))
			os.exit(2)
		else
			named[#named + 1] = value
		end
		at += 1
	end
	if #named == 0 then named[1] = "." end

	require("lye-lexer.jit")
	require("lye-lsp.trace").installJit()
	local formatter = require("lye-lsp.format")
	local Parser = require("lye-parser")
	local editorconfig = require("lye-lsp.editorconfig")
	local fs = require("fs")

	---@param path string
	---@param source string
	local function layout(path, source)
		local dir = path:match("^(.*)/[^/]*$") or "."
		local settings = editorconfig.forFile(dir, path)
		local parsed = Parser.new(source):parse()
		return formatter.text(source, parsed, settings)
	end

	if #named == 1 and named[1] == "-" then
		local source = io.stdin:read("*a") or ""
		local formatted = layout("-", source)
		if checkOnly then os.exit(formatted == source and 0 or 1) end
		io.stdout:write(formatted)
		return
	end
	if toStdout and #named > 1 then
		io.stderr:write("lye: --stdout takes one file, or `-` for stdin\n")
		os.exit(2)
	end

	local files = {}
	for _, path in ipairs(require("lye-lsp.check.expand").run(named)) do
		if path:match("%.lua$") then files[#files + 1] = path end
	end
	if #files == 0 then
		io.stderr:write("lye: no Lua files to format\n")
		os.exit(1)
	end
	local changed = 0
	for _, path in ipairs(files) do
		local source = fs.read(path)
		if type(source) == "string" then
			local formatted = layout(path, source)
			if formatted ~= source then
				changed += 1
				if checkOnly then
					print(path)
				elseif toStdout then
					io.stdout:write(formatted)
				else
					fs.write(path, formatted)
				end
			elseif toStdout then
				io.stdout:write(source)
			end
		end
	end
	if checkOnly then os.exit(changed == 0 and 0 or 1) end
	return
elseif args[1] == "init" then
	-- A workspace says what it wants in a file beside it, and the file has a shape worth getting
	-- right: this writes it, and never over one that is already there — a configuration is
	-- somebody's work, not an output. A directory may be named, since the file belongs beside what
	-- it configures rather than where a shell happens to be.
	local dir = args[2] or "."
	if dir:sub(-1) == "/" then dir = dir:sub(1, -2) end
	if dir == "" then dir = "." end
	local path = dir .. "/lye.json"
	local handle = io.open(path, "rb")
	if handle then
		handle:close()
		io.stderr:write(string.format("lye: %s is already here, and is yours to edit\n", path))
		os.exit(1)
	end
	local write, err = io.open(path, "wb")
	if not write then
		io.stderr:write(string.format("lye: cannot write %s: %s\n", path, err or "?"))
		os.exit(1)
	end
	write:write(STARTER)
	write:close()
	-- A check writes `.lye/` beside the project; a generated cache directory should not appear
	-- as untracked work after the first run.
	local ignorePath = dir .. "/.gitignore"
	local ignore = io.open(ignorePath, "rb")
	local ignored = ignore and ignore:read("*a") or ""
	if ignore then ignore:close() end
	if not ignored:match("(^|\n)%.lye/?%s*(\n|$)") then
		local append = io.open(ignorePath, "ab")
		if append then
			if ignored ~= "" and ignored:sub(-1) ~= "\n" then append:write("\n") end
			append:write(".lye/\n")
			append:close()
		end
	end
	print(
		string.format(
			"wrote %s: `plugins` is a list of the plugins this workspace reads with, " .. "`requirePaths` where its modules are, and `.lye/` to .gitignore",
			path
		)
	)
	return
end
local excludes = {}
while args[index] do
	local value = args[index]
	index += 1
	if value == "--check" then
		isCheck = true
	elseif value == "--cache" then
		-- Where this run keeps what it works out. A build that wants its own directory, or one
		-- that has a shared cache for a whole tree, says so here.
		local dir = args[index]
		if not dir then
			io.stderr:write("lye: --cache needs a directory\n" .. usageText(currentReporter().color))
			os.exit(2)
		end
		index += 1
		loadedCache().setRoot(dir)
	elseif value == "--jobs" then
		local count = tonumber(args[index])
		if count == nil or count < 1 then
			io.stderr:write("lye: --jobs needs a positive number\n" .. usageText(currentReporter().color))
			os.exit(2)
		end
		require("lye-lsp.parallel").setWorkers(math.floor(count))
		index += 1
	elseif value == "--exclude" then
		local pattern = args[index]
		if not pattern or pattern == "" then
			io.stderr:write("lye: --exclude needs a glob\n" .. usageText(currentReporter().color))
			os.exit(2)
		end
		index += 1
		excludes[#excludes + 1] = pattern
	elseif value == "--cold" then
		-- Everything again, as a first run does it, and nothing kept: what a run that wants to
		-- measure itself, or to distrust what was kept, asks for.
		loadedCache().setEnabled(false)
	elseif value == "--version" or value == "-v" then
		print("lye " .. "0.2.1")
		return
	elseif value == "--help" or value == "-h" then
		io.stdout:write(usageText(currentReporter().color))
		return
	elseif value == "--codes" then
		loadedReport().codes(currentReporter(), true)
	elseif value == "--pretty" then
		loadedReport().pretty(currentReporter(), true)
	elseif value == "--no-color" then
		loadedReport().plain(currentReporter())
	elseif value == "--color" then
		loadedReport().plain(currentReporter(), true)
	elseif isClientOption(value) then
		-- Nothing to do: serving stdio is already the default.
	elseif value:sub(1, 1) == "-" then
		-- An unknown option is a mistake, not a file named after it.
		io.stderr:write(string.format("lye: unknown option '%s'\n", value) .. usageText(currentReporter().color))
		os.exit(2)
	else
		-- A path enters lye here in the shell's spelling; lye's own is the one `Uri.toPath` writes,
		-- `/` separators and a lower-case drive, which every walk over a path splits on.
		paths[#paths + 1] = require("lye-resolve.uri").toPath(value)
	end
end

-- A first positional word before a check is a subcommand typo unless a file or directory of that
-- name exists: `lye chekc` must say so, while `lye some/file.lua` still checks the file.
if not isCheck and #paths > 0 then
	local fs = require("fs")
	local first = paths[1]
	if not (fs.exists(first) or fs.isdir(first)) then
		local suggestion = suggestCommand(first)
		local color = currentReporter().color
		local ansi = require("lye-lsp.ansi")
		local head = color and (ansi.colorize("bold", "lye:") .. " " .. ansi.colorize("red", "unknown command")) or "lye: unknown command"
		local word = color and ansi.colorize("yellow", "'" .. first .. "'") or ("'" .. first .. "'")
		io.stderr:write(head .. " " .. word .. "\n")
		if suggestion then
			local lead = color and ansi.colorize("gray", "did you mean") or "did you mean"
			local name = color and ansi.colorize("green", "`" .. suggestion .. "`") or ("`" .. suggestion .. "`")
			io.stderr:write(lead .. " " .. name .. "?\n")
		end
		local shortUsage = usageText(color):match("^[^\n]*") or USAGE:match("^[^\n]*")
		io.stderr:write(shortUsage .. "\n")
		os.exit(2)
	end
end

-- A server is driven over a pipe, never by hand: with nothing named and a terminal watching, what
-- is wanted is the usage rather than a prompt that never comes back. This is also what `lye` with
-- no arguments looked like before — a hang.
if not isCheck and #paths == 0 and loadedReport().terminal() then
	io.stdout:write(usageText(currentReporter().color))
	os.exit(0)
end

-- Files with no other instruction means a check: running the server would make no sense.
if isCheck or #paths > 0 then
	require("lye-lexer.jit")
	-- Loaded before the checker so the `initialize` mark measures the command line's own startup too.
	local trace = require("lye-lsp.trace")
	local check = require("lye-lsp.check")
	local autosync = require("lye-lsp.autosync")
	trace.installJit()
	local reportModule = loadedReport()
	local reporter = currentReporter()
	local cache = loadedCache()
	-- Nothing named means the working directory, which is what a build step wants: the check runs
	-- from the project root and finds its own files.
	require("lye-lsp.check.expand").setExcludes(excludes)
	-- Dependencies are lde's to materialize. Do it synchronously before a check can resolve a
	-- target link that is missing; the command's own output is captured by autosync.
	autosync.syncForPaths(#paths > 0 and paths or { "." }, function(line)
		io.stderr:write(line .. "\n")
	end)
	local named = check.expand(#paths > 0 and paths or { "." })
	if #named == 0 then
		io.stderr:write("lye: no Lua files to check\n")
		os.exit(1)
	end
	-- A batch check allocates steadily, but its safe points are file boundaries. Keep the
	-- automatic collector as a backstop and let the budget collect only after real Lua growth.
	require("lye-lsp.gcbudget").configure("parent", #named)
	-- What an earlier build left here cannot be read by this one: drop it before this run adds to
	-- the directory, so a cache is never more than one budget even when a check is interrupted.
	cache.startupSweep()
	-- The process exits after this check: its worker states have nothing to say to anyone else.
	local ok, isOk = xpcall(|| -> check.files(named, reporter), err -> debug.traceback(tostring(err), 2))
	if not ok then
		io.stderr:write("lye: check failed: " .. tostring(isOk) .. "\n")
		os.exit(2)
	end
	local checked = #named - (reporter.failed or 0)
	if checked < 0 then checked = 0 end
	reportModule.summary(reporter, checked)
	trace.printJit(25)
	-- A file the checker failed on is lye's fault: the documented crash status, so a build step
	-- can tell a broken checker from findings in the code.
	if (reporter.crashed or 0) > 0 then os.exit(2) end
	local isClean = isOk and reporter.counts.error == 0
	os.exit(isClean and 0 or 1)
end

require("lye-lexer.jit")
-- Loaded before the language server so the `initialize` mark measures the command line's own
-- startup too.
require("lye-lsp.trace").installJit()
require("lye-lsp.language").start()
