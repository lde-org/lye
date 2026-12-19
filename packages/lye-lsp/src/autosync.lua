--[[
	Bring a project's lde dependencies up to date before lye relies on their target/ links.

	`lde sync` is the writer of `target/`, its `.installed` receipt and the dependency links; lye
	only reads them. This module decides whether a project needs that writer, runs it once per
	manifest state, and calls back when a background run finishes. It never uses a project outside
	an `lde.json` and never prints while a language server is speaking on stdout.
]]

local fs = require("fs")
local json = require("lye-json")
local env = require("env")
local Uri = require("lye-resolve.uri")

local autosync = {}

--- Roots whose dependencies were checked this session, by the manifest signature they were
--- checked under. A manifest edit changes the signature and permits one more run.
---@type table<string, string>
local settled = {}
--- Background runs in flight. The handle is the thread's; the signature is the one it started
--- under, so a later manifest edit is a new question rather than a duplicate of this one.
---@class lye.lsp.SyncJob
---@field handle threading.Handle
---@field events threading.Channel<{ kind: string?, text: string? }>
---@field output string[]
---@field signature string
---@field manifest string
---@field root string
---@type table<string, lye.lsp.SyncJob>
local pending = {}
--- Projects whose lye.json opted out, so repeated observations do not reread the configuration.
---@type table<string, boolean>
local disabled = {}

---@param path string
---@return string
local function absolute(path)
	if Uri.isAbsolute(path) then return path end
	local cwd = env.cwd()
	return (cwd and Uri.toPath(cwd) .. "/" or "") .. path:gsub("^%./", "")
end

---@param path string
---@return string
local function directoryOf(path)
	local stat = fs.stat(path)
	if stat and stat.type == "dir" then return path end
	return path:match("^(.*)/[^/]+$") or "/"
end

--- The nearest directory at or above `path` that declares an lde package, or nil.
---@param path string
---@return string?
function autosync.projectOf(path)
	local at = directoryOf(absolute(path))
	while at and at ~= "" and at ~= "/" do
		if fs.exists(at .. "/lde.json") then return at end
		at = at:match("^(.*)/[^/]+$")
	end
	return nil
end

--- An opt-out in the project's own lye.json, or in a workspace lye.json above it.
---@param root string
---@return boolean
local function enabledByConfig(root)
	local held = disabled[root]
	if held ~= nil then return not held end
	local at = root
	while at and at ~= "" and at ~= "/" do
		local written = fs.read(at .. "/lye.json")
		if type(written) == "string" then
			local ok, config = pcall(json.decode, written)
			if ok and type(config) == "table" and config.autoSync == false then
				disabled[root] = true
				return false
			end
		end
		at = at:match("^(.*)/[^/]+$")
	end
	disabled[root] = false
	return true
end

---@return boolean
local forced = false

--- Explicitly enable or disable in a test state. An unforced test state never reaches out to
--- the developer's real lde installation; the CLI/LSP fixtures that exercise this run as a
--- separate process through the real command line.
---@param value boolean
---@return nil
function autosync.force(value)
	forced = value == true
end

---@return boolean
local function enabled()
	local value = os.getenv("LYE_AUTO_SYNC")
	if value == "0" or value == "off" or value == "false" then return false end
	if forced or value == "1" or value == "on" then return true end
	return package.loaded["lye-lexer.testing.setup"] == nil
end

local IS_WINDOWS = jit.os == "Windows"

--- The lde executable on PATH, or nil. A shell alias is not one: no process can inherit it.
--- Windows separates PATH entries with `;` and names the executable `lde.exe`.
---@return string?
local function findLde()
	local named = os.getenv("LYE_LDE")
	if type(named) == "string" and named ~= "" and fs.exists(named) then return named end
	local path = os.getenv("PATH") or ""
	local entry = IS_WINDOWS and "[^;]+" or "[^:]+"
	local name = IS_WINDOWS and "/lde.exe" or "/lde"
	for dir in path:gmatch(entry) do
		local candidate = dir .. name
		if fs.exists(candidate) then return candidate end
	end
	return nil
end

--- The manifest and lockfile identity, without the installed receipt a sync itself rewrites. It is
--- their content, not their timestamps: `lde sync` rewrites the lockfile on every run, even when
--- nothing in it changed, and a timestamp would make that rewrite a new question. A sync that
--- failed would then be asked again on its own write, and again, without end.
---@param root string
---@return string
local function manifestInputs(root)
	return (fs.read(root .. "/lde.json") or "") .. "\0" .. (fs.read(root .. "/lde.lock") or "")
end

---@param root string
---@return string
local function manifestSignature(root)
	local stat = fs.stat(root .. "/target/.installed")
	return manifestInputs(root) .. "\0" .. tostring(stat and stat.modifyTime or 0)
end

---@param root string
---@return string[] the dependency aliases a manifest declares
local function dependencyAliases(root)
	local written = fs.read(root .. "/lde.json")
	if type(written) ~= "string" then return {} end
	local ok, config = pcall(json.decode, written)
	if not ok or type(config) ~= "table" then return {} end
	local aliases = {}
	for _, field in ipairs({ "dependencies", "devDependencies" }) do
		local listed = config[field]
		if type(listed) == "table" then
			for alias in pairs(listed) do
				if type(alias) == "string" and alias ~= "" then aliases[#aliases + 1] = alias end
			end
		end
	end
	table.sort(aliases)
	return aliases
end

--- Whether this project needs lde to materialize target/ before a check or a request can see
--- its dependencies: no receipt, a manifest or lockfile newer than the receipt, or a declared
--- dependency whose link is missing/dangling.
---@param root string
---@return boolean
function autosync.needsSync(root)
	-- A project with no dependencies has nothing for sync to link and needs no target for lye.
	local aliases = dependencyAliases(root)
	if #aliases == 0 then return false end
	local installed = fs.stat(root .. "/target/.installed")
	if installed == nil then return true end
	local manifest = fs.stat(root .. "/lde.json")
	if manifest and manifest.modifyTime > installed.modifyTime then return true end
	local lockfile = fs.stat(root .. "/lde.lock")
	if lockfile and lockfile.modifyTime > installed.modifyTime then return true end
	for _, alias in ipairs(aliases) do
		local target = root .. "/target/" .. alias
		-- A linked package is a directory/symlink; a rock or flat module is `<alias>.lua`.
		if not fs.exists(target) and not fs.exists(target .. ".lua") then return true end
	end
	return false
end

local STATUS_LINE = "LYE_SYNC_STATUS:"

---@param value string
---@return string
local function shellQuote(value)
	-- cmd.exe takes a double-quoted path with its own separators; `sh` a single-quoted word.
	if IS_WINDOWS then return '"' .. value:gsub("/", "\\") .. '"' end
	return "'" .. value:gsub("'", "'\\''") .. "'"
end

--- The sync command plus a status line after it. LuaJIT's `popen:close` answers success for a
--- pipe regardless of the child's exit code, so the shell writes one sentinel line that cannot
--- be confused with package output.
---@param root string
---@param exe string
---@return string
local function syncCommand(root, exe)
	if IS_WINDOWS then
		-- cmd.exe expands `%errorlevel%` when it parses the line; `call` with an escaped name
		-- defers it to after the sync. `&&` binds tighter than `&`, so a failed `cd` is the status.
		return "cd /d " .. shellQuote(root) .. " && " .. shellQuote(exe) .. " sync 2>&1 & echo."
			.. " & call echo " .. STATUS_LINE .. "%^errorlevel%"
	end
	return "cd " .. shellQuote(root) .. " && " .. shellQuote(exe) .. " sync 2>&1; printf '\\n"
		.. STATUS_LINE .. "%d\\n' $?"
end

--- Run `lde sync` and capture everything it writes, so a server's stdout is never a progress
--- bar. The return is the process status and all of its output.
---@param root string
---@param exe string
---@return boolean ok
---@return string output
function autosync.run(root, exe)
	local handle = io.popen(syncCommand(root, exe), "r")
	if handle == nil then return false, "cannot start lde sync" end
	local output = handle:read("*a") or ""
	handle:close()
	local status = output:match(STATUS_LINE .. "(%d+)%s*$")
	output = output:gsub("\n" .. STATUS_LINE .. "%d+%s*$", "")
	return status == "0", output
end

--- Run `lde sync` in a worker thread while handing each output line to the main thread over a
--- channel. `run` is for the command line, where collecting the output at exit is enough; this
--- one is for the language server, where progress has to be reported as the lines appear.
---@param root string
---@param exe string
---@param events threading.Channel
---@return boolean ok
function autosync.runStreaming(root, exe, events)
	local handle = io.popen(syncCommand(root, exe), "r")
	if handle == nil then
		events:push({ kind = "line", text = "cannot start lde sync" })
		events:push({ kind = "done", ok = false })
		return false
	end
	-- Read one byte at a time: `read("*l")` waits for a newline, and lde's compact progress uses
	-- carriage returns for the line it is updating. A byte stream reports both as the command
	-- writes them, so progress moves while the install is still running.
	local line = {}
	local success = false
	---@param emit boolean
	local function flush(emit)
		if #line == 0 then return end
		local text = table.concat(line)
		line = {}
		local status = text:match("^" .. STATUS_LINE .. "(%d+)$")
		if status ~= nil then
			success = status == "0"
		elseif emit then
			events:push({ kind = "line", text = text })
		end
	end
	while true do
		local char = handle:read(1)
		if char == nil then break end
		if char == "\n" or char == "\r" then
			flush(true)
		else
			line[#line + 1] = char
		end
	end
	flush(true)
	handle:close()
	events:push({ kind = "done", ok = success })
	return success
end

--- Synchronously make one project ready, if it needs it and has not been checked under this
--- manifest state. Returns whether a sync ran. `note` receives one line for the command line.
---@param root string
---@param note fun(line: string)?
---@return boolean ran
function autosync.ensure(root, note)
	if not enabled() or not enabledByConfig(root) then return false end
	local signature = manifestSignature(root)
	if settled[root] == signature then return false end
	local exe = findLde()
	if exe == nil then return false end
	if not autosync.needsSync(root) then
		settled[root] = signature
		return false
	end
	if note then note("lye: dependencies for " .. root .. " are stale; running lde sync") end
	local manifest = manifestInputs(root)
	local ok, output = autosync.run(root, exe)
	-- A manifest edited while sync ran is a new question, not the one just answered.
	settled[root] = manifestInputs(root) == manifest and manifestSignature(root) or nil
	if not ok and note then
		note("lye: lde sync failed for " .. root .. ": " .. tostring(output):gsub("%s+$", ""))
	end
	return true
end

--- Make every explicitly named file or directory's project ready before a check. A directory
--- without its own lde.json is not a project; files inside nested packages are not guessed at
--- from the expanded check set, which would run lde for every package of a monorepo.
---@param paths string[]
---@param note fun(line: string)?
---@return nil
function autosync.syncForPaths(paths, note)
	local seen = {}
	for _, path in ipairs(paths) do
		local root = autosync.projectOf(path)
		if root ~= nil and not seen[root] then
			seen[root] = true
			autosync.ensure(root, note)
		end
	end
end

--- Start a background sync for an LSP project when its manifest state has not been settled.
---@param root string
---@return boolean started
function autosync.background(root)
	if not enabled() or not enabledByConfig(root) then return false end
	if pending[root] ~= nil then return false end
	local signature = manifestSignature(root)
	if settled[root] == signature then return false end
	local exe = findLde()
	if exe == nil or not autosync.needsSync(root) then
		settled[root] = signature
		return false
	end
	local events
	local ok, handle = pcall(function()
		local threading = require("threading")
		events = threading.channel() 
		local lde = exe
		return threading.spawn(function()
			return require("lye-lsp.autosync").runStreaming(root, lde, events)
		end)
	end)
	if not ok or handle == nil then
		if events ~= nil then pcall(events.close, events) end
		return false
	end
	pending[root] = {
		handle = handle , events = events , output = {},
		signature = signature, manifest = manifestInputs(root), root = root,
	}
	return true
end

--- Observe a file or directory for the language server: start its project's sync once.
---@param path string
---@return boolean started
---@return string? root
function autosync.observe(path)
	local root = autosync.projectOf(path)
	if root == nil then return false, nil end
	return autosync.background(root), root
end

--- Drain output lines a worker has already produced. `onOutput` sees each line as it arrives,
--- before the run finishes, so a client can report progress while the command still runs.
---@param root string
---@param held { events: threading.Channel<{ kind: string?, text: string? }>, output: string[] }
---@param onOutput (fun(root: string, line: string))?
local function drainOutput(root, held, onOutput)
	while true do
		local event = held.events:pop()
		if event == nil then break end
		if type(event) == "table" and event.kind == "line" then
			local line = type(event.text) == "string" and event.text or ""
			held.output[#held.output + 1] = line
			if onOutput ~= nil then onOutput(root, line) end
		end
	end
end

--- Drain running syncs and call back once per finished root with its status and full output.
--- Whether a background sync is still producing output. The server's idle loop asks this to keep
--- polling at a short interval instead of waiting for a long idle deadline.
---@return boolean
function autosync.active()
	return next(pending) ~= nil
end

---@param callback fun(root: string, ok: boolean, output: string)
---@param onOutput fun(root: string, line: string)?
---@return nil
function autosync.poll(callback, onOutput)
	for root, held in pairs(pending) do
		drainOutput(root, held, onOutput)
		local done = false
		local okJoin, finished = pcall(held.handle.done, held.handle)
		if okJoin then done = finished == true end
		if done then
			local okRun, success = pcall(held.handle.join, held.handle)
			-- The thread has stopped, so every line it pushed is queued now.
			drainOutput(root, held, onOutput)
			pending[root] = nil
			pcall(held.events.close, held.events)
			-- Settle only the manifest the run was started under. An edit made while it ran
			-- leaves the project undefined so the next observation asks again.
			settled[root] = manifestInputs(root) == held.manifest and manifestSignature(root) or nil
			if not okRun then success = false end
			callback(root, success == true, table.concat(held.output, "\n"))
		end
	end
end

--- Forget settled manifests and opt-outs. Running syncs are left in `pending`, so their output
--- and progress can still be delivered; a later poll finishes them normally.
---@return nil
function autosync.reset()
	settled, disabled = {}, {}
end

--- A watcher notification for what a sync changes: the manifest and lockfile, and every target
--- entry that now exists. The engine invalidates the paths it read; the client refreshes its
--- diagnostics after the callback.
---@param root string
---@return table<string, unknown>[]
function autosync.changes(root)
	local changes = {}
	for _, name in ipairs({ "lde.json", "lde.lock" }) do
		if fs.exists(root .. "/" .. name) then
			changes[#changes + 1] = { uri = Uri.fromPath(root .. "/" .. name), type = 2 }
		end
	end
	local target = root .. "/target"
	local entries = fs.isdir(target) and fs.readdir(target) or nil
	if entries then
		for entry in entries do
			if entry.name ~= ".installed" then
				changes[#changes + 1] = { uri = Uri.fromPath(target .. "/" .. entry.name), type = 2 }
			end
		end
	end
	return changes
end

return autosync
