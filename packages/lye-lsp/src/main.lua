--[[
	lye entry point.

	Serves the LSP over stdio by default and falls back to headless checking, so the same binary
	works in a build step.
]]

-- Loaded first so the `initialize` mark measures the command line's own startup too.
require("lye-lsp.timing")
local check = require("lye-lsp.check")
local report = require("lye-lsp.report")
local cache = require("lye-lsp.cache")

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
  --cold           check everything again, keeping nothing (as LYE_CACHE=off does)
  --no-color       report without colour, as a pipe or a log file wants
  --color          report with it, for a log that will render it
  --version        print the version
  --help           print this message
]]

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
local reporter = report.new()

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
	local dir = args[2] or "."
	local extensions = check.extensions(dir)
	for _, extension in ipairs(extensions) do print(extension) end
	return
elseif args[1] == "format" then
	local formatter = require("lye-lsp.format")
	local Parser = require("lye-parser")
	local editorconfig = require("lye-lsp.editorconfig")
	local fs = require("fs")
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
			io.stdout:write(USAGE)
			return
		elseif value:sub(1, 1) == "-" and value ~= "-" then
			io.stderr:write(string.format("lye: unknown format option '%s'\n", value) .. USAGE)
			os.exit(2)
		else
			named[#named + 1] = value
		end
		at += 1
	end
	if #named == 0 then named[1] = "." end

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
	for _, path in ipairs(check.expand(named)) do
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
	print(string.format("wrote %s: `plugins` is a list of the plugins this workspace reads with, "
		.. "`requirePaths` where its modules are, and `.lye/` to .gitignore", path))
	return
end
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
			io.stderr:write("lye: --cache needs a directory\n" .. USAGE)
			os.exit(2)
		end
		index += 1
		cache.setRoot(dir)
	elseif value == "--cold" then
		-- Everything again, as a first run does it, and nothing kept: what a run that wants to
		-- measure itself, or to distrust what was kept, asks for.
		cache.setEnabled(false)
	elseif value == "--version" or value == "-v" then
		print("lye " .. "0.1.0")
		return
	elseif value == "--help" or value == "-h" then
		io.stdout:write(USAGE)
		return
	elseif value == "--no-color" then
		report.plain(reporter)
	elseif value == "--color" then
		report.plain(reporter, true)
	elseif isClientOption(value) then
		-- Nothing to do: serving stdio is already the default.
	elseif value:sub(1, 1) == "-" then
		-- An unknown option is a mistake, not a file named after it.
		io.stderr:write(string.format("lye: unknown option '%s'\n", value) .. USAGE)
		os.exit(2)
	else
		paths[#paths + 1] = value
	end
end

-- A server is driven over a pipe, never by hand: with nothing named and a terminal watching, what
-- is wanted is the usage rather than a prompt that never comes back. This is also what `lye` with
-- no arguments looked like before — a hang.
if not isCheck and #paths == 0 and report.terminal() then
	io.stdout:write(USAGE)
	os.exit(0)
end

-- Files with no other instruction means a check: running the server would make no sense.
if isCheck or #paths > 0 then
	-- Nothing named means the working directory, which is what a build step wants: the check runs
	-- from the project root and finds its own files.
	local named = check.expand(#paths > 0 and paths or { "." })
	if #named == 0 then
		io.stderr:write("lye: no Lua files to check\n")
		os.exit(1)
	end
	-- A check is a process that exits when it is done, and it allocates steadily: every unit leaves
	-- a tree, its scopes and its facts for the collector to find later. Some collection has to
	-- happen; the question is when. Waiting until the heap has grown twelvefold (what this run
	-- used to do) leaves hundreds of megabytes of garbage standing at the safe points, and the
	-- arena's full walks then mark and sweep all of it. The collector's default pace keeps the
	-- heap near its live set, which measured both lower resident memory and a shorter run on this
	-- project. A worker thread starts its own state at that same default.
	collectgarbage("setpause", 200)
	-- What an earlier build left here cannot be read by this one: drop it before this run adds to
	-- the directory, so a cache is never more than one budget even when a check is interrupted.
	cache.startupSweep()
	-- The process exits after this check: its worker states have nothing to say to anyone else.
	local isOk = check.files(named, reporter, true)
	report.summary(reporter, #named)
	os.exit(isOk and 0 or 1)
end

require("lye-lsp.language").start()
