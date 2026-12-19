--[[
	Runs a Lua script under `lde run` as a child process whose stdin is a pipe fed from a file,
	and returns what it wrote to stdout with its exit code. Its stdout goes to a temporary file
	and is read back in binary, since Windows' text-mode pipes would rewrite `\r\n` in the frames.
	The command is built for the host's shell, `sh` on POSIX and `cmd.exe` on Windows, so a test
	never spells a pipeline only one of them parses. The input goes through `feed.lua` rather than
	`cat` or `dd`: Windows has neither, and a pipe (not a redirected file) is what an editor hands
	the server.
]]

local isWindows = jit.os == "Windows"
local FEED = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$")) .. "/feed.lua"

---@class lye.testing.ProcessOptions
---@field script string the Lua file `lde run` executes
---@field input string? a file whose bytes become the child's stdin; an empty stdin when absent
---@field args string[]? arguments after `--`, which the script reads as `arg`
---@field chunk integer? bytes per write into the pipe; the whole file at once when absent
---@field cwd string? directory the child runs in; the caller's when absent
---@field env string[]? `NAME=value` entries set for the child only
---@field stderr string? file that receives the child's stderr; discarded when absent
---@field prefix string? command placed before the child's `lde`, such as a lock wrapper

---@param value string
---@return string
local function quote(value)
	-- `lde run` on Windows reads `C:/x` as relative to the working directory; `C:\x` it knows.
	if isWindows then return '"' .. value:gsub("/", "\\") .. '"' end
	return "'" .. value:gsub("'", "'\\''") .. "'"
end

---@param options lye.testing.ProcessOptions
---@return string stdout
---@return integer exitCode
return function(options)
	local discard = isWindows and "nul" or "/dev/null"
	local parts = {}
	if options.cwd then parts[#parts + 1] = (isWindows and "cd /d " or "cd ") .. quote(options.cwd) .. " && " end
	local env = {}
	for _, entry in ipairs(options.env or {}) do
		local name, value = entry:match("^([%w_]+)=(.*)$")
		assert(name ~= nil and value ~= nil, "an env entry is NAME=value: " .. entry)
		-- cmd.exe has no per-command assignment; `set` lasts for this one shell, which is the child's.
		if isWindows then
			parts[#parts + 1] = 'set "' .. name .. "=" .. value .. '" && '
		else
			env[#env + 1] = name .. "=" .. quote(value) .. " "
		end
	end
	if options.input then
		-- Plain LuaJIT (`lde --lua`), not `lde run`: the feeder needs no package, and a second
		-- `lde run` in the same directory syncs `target/` while the child is loading from it. On
		-- Windows that re-creates the package's own link, and the child fails to find its modules.
		parts[#parts + 1] = "lde --lua " .. quote(FEED) .. " " .. quote(options.input)
		if options.chunk then parts[#parts + 1] = " " .. options.chunk end
		parts[#parts + 1] = " 2>" .. discard .. " | "
	end
	parts[#parts + 1] = table.concat(env)
	if options.prefix then parts[#parts + 1] = options.prefix .. " " end
	-- Windows' `tmpname` names a file in the drive root, which a user cannot write; its temp dir
	-- is the place for it.
	local stdout = os.tmpname()
	if isWindows then stdout = assert(os.getenv("TEMP") or os.getenv("TMP")) .. "/" .. assert(stdout:match("[^\\/]+$")) end
	parts[#parts + 1] = "lde run " .. quote(options.script)
	if options.args then
		parts[#parts + 1] = " --"
		for _, argument in ipairs(options.args) do parts[#parts + 1] = " " .. quote(argument) end
	end
	if not options.input then parts[#parts + 1] = " <" .. discard end
	parts[#parts + 1] = " >" .. quote(stdout)
	parts[#parts + 1] = " 2>" .. (options.stderr and quote(options.stderr) or discard)
	-- cmd.exe expands `%errorlevel%` when it parses the line; `call` with an escaped name defers it.
	parts[#parts + 1] = isWindows and " & call echo EXIT:%^errorlevel%" or "; echo \"EXIT:$?\""
	local pipe = assert(io.popen(table.concat(parts)))
	local status = pipe:read("*a")
	pipe:close()
	local handle = assert(io.open(stdout, "rb"))
	local output = handle:read("*a")
	handle:close()
	os.remove(stdout)
	return output, tonumber(status:match("EXIT:(%d+)")) or 0
end
