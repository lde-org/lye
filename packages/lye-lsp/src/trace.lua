--[[
	One trace facility for the language server and batch checks: named marks, counters and
	memory samples behind `LYE_TRACE=<topics>`. Startup and workspace marks are always written
	as `lye timing: label=12.3ms note` on stderr; topics add optional detail:
	  timing   per-document detail marks and memory marks
	  jit      JIT trace start/stop/abort report at exit
	  memory   per-state memory samples (memory=path writes to a file)
	  scan     trace-held parse trees in memory samples
	  gc       GC governor debug lines
	  quiet    turn off always-on marks
]]

local ffi = require("ffi")

local trace = {}

---@class lye.timespec
---@field tv_sec number
---@field tv_nsec number

---@type fun(): number
local now
do
	local isOk = pcall(ffi.cdef, [[
		typedef struct { long tv_sec; long tv_nsec; } lye_timespec;
		int clock_gettime(int clk_id, lye_timespec *tp);
	]])
	local clock = isOk and ffi.os ~= "Windows" and pcall(function() return ffi.C.clock_gettime end)
	if clock then
		local CLOCK_MONOTONIC = 1
		local held = ffi.new("lye_timespec")
		function now()
			if ffi.C.clock_gettime(CLOCK_MONOTONIC, held) ~= 0 then return os.clock() * 1000 end
			return tonumber(held.tv_sec) * 1000 + tonumber(held.tv_nsec) / 1e6
		end
	else
		function now() return os.clock() * 1000 end
	end
end

local origin = now()

local SPEC = os.getenv("LYE_TRACE") or ""
local topics = {}
local samplePath = nil
local coveragePath = nil
for word in SPEC:gmatch("[^,%s]+") do
	local name, value = word:match("^([%w_]+)=?(.*)$")
	if name then
		topics[name] = true
		if name == "memory" and value ~= "" then samplePath = value end
		if name == "coverage" and value ~= "" then coveragePath = value end
	end
end
local detailed = topics.timing or topics.all
local quiet = topics.quiet
local jitEnabled = topics.jit or topics.all
if topics.memory or topics.all then
	if samplePath == nil or samplePath == "" then samplePath = "-" end
end
local scanEnabled = topics.scan or topics.all
trace.jit = jitEnabled
trace.gc = topics.gc or topics.all
trace.samplePath = samplePath
trace.scan = scanEnabled

local pid
if ffi.os ~= "Windows" and pcall(ffi.cdef, "int getpid(void);") then
	pid = ffi.C.getpid()
end

local memoryInfo = false
if ffi.os == "Windows" and pcall(ffi.cdef, [[
	typedef struct {
		unsigned long cb;
		unsigned long PageFaultCount;
		size_t PeakWorkingSetSize;
		size_t WorkingSetSize;
		size_t QuotaPeakPagedPoolUsage;
		size_t QuotaPagedPoolUsage;
		size_t QuotaPeakNonPagedPoolUsage;
		size_t QuotaNonPagedPoolUsage;
		size_t PagefileUsage;
		size_t PeakPagefileUsage;
	} lye_trace_PROCESS_MEMORY_COUNTERS;
	void *lye_trace_GetCurrentProcess(void) __asm__("GetCurrentProcess");
	int lye_trace_K32GetProcessMemoryInfo(void *process, lye_trace_PROCESS_MEMORY_COUNTERS *counters,
		unsigned long cb) __asm__("K32GetProcessMemoryInfo");
]]) then
	memoryInfo = true
end

---@return integer? KiB resident
function trace.rss()
	if memoryInfo then
		local counters = ffi.new("lye_trace_PROCESS_MEMORY_COUNTERS")
		local size = ffi.sizeof(counters)
		counters.cb = size
		if ffi.C.lye_trace_K32GetProcessMemoryInfo(ffi.C.lye_trace_GetCurrentProcess(), counters, size) == 0 then
			return nil
		end
		local bytes = tonumber(counters.WorkingSetSize) or 0 ---@type number
		return math.floor(bytes / 1024)
	end
	local handle = io.open("/proc/self/status", "rb")
	if handle then
		local value = nil ---@type number?
		for line in handle:lines() do
			local at = tostring(line):match("^VmRSS:%s*(%d+)%s*kB")
			if at then value = tonumber(at); break end
		end
		handle:close()
		if value then return value end
	end
	if not pid then return nil end
	local opened, rawPipe = pcall(io.popen, "ps -o rss= -p " .. tostring(pid) .. " 2>/dev/null")
	if not opened or rawPipe == nil then return nil end
	local pipe = rawPipe --[[@as file*]]
	local written = tostring(pipe:read("*a") or "")
	pipe:close()
	return tonumber(written:match("^%s*(%d+)"))
end

---@return number KiB
function trace.heap()
	return collectgarbage("count")
end

---@return number
function trace.now()
	return now()
end

---@return boolean
function trace.detailed()
	return detailed and not quiet
end

---@param label string
---@param started number
---@param note string?
---@return nil
function trace.mark(label, started, note)
	if quiet then return end
	io.stderr:write(string.format("lye timing: %s=%.1fms%s\n", label, now() - started,
		note and (" " .. note) or ""))
	io.stderr:flush()
end

---@param label string
---@param note string?
---@return nil
function trace.fromStart(label, note)
	trace.mark(label, origin, note)
end

---@param label string
---@param started number
---@param fmt string?
---@return nil
function trace.detail(label, started, fmt, ...)
	if not detailed or quiet then return end
	trace.mark(label, started, fmt and string.format(fmt, ...) or nil)
end

---@param started number
---@param collected boolean
---@return nil
function trace.memory(started, collected)
	if not detailed or quiet then return end
	trace.mark("memory", started, string.format("rss=%d heap=%d collected=%d",
		trace.rss() or 0, math.floor(trace.heap()), collected and 1 or 0))
end

-- ---- JIT trace report ----------------------------------------------------------------

---@type table<integer, string>
local TRACE_ERRORS = {
	[0] = "error thrown or hook called during recording", [1] = "trace too short",
	[2] = "trace too long", [3] = "trace too deep", [4] = "too many snapshots",
	[5] = "blacklisted", [6] = "retry recording", [7] = "NYI: bytecode %s",
	[8] = "leaving loop in root trace", [9] = "inner loop in root trace",
	[10] = "loop unroll limit reached", [11] = "bad argument type",
	[12] = "JIT compilation disabled for function", [13] = "call unroll limit reached",
	[14] = "down-recursion, restarting", [15] = "NYI: unsupported variant of FastFunc %s",
	[16] = "NYI: return to lower frame", [17] = "store with nil or NaN key",
	[18] = "missing metamethod", [19] = "looping index lookup",
	[20] = "NYI: mixed sparse/dense table", [21] = "symbol not in cache",
	[22] = "NYI: unsupported C type conversion", [23] = "NYI: unsupported C function type",
	[24] = "guard would always fail", [25] = "too many PHIs",
	[26] = "persistent type instability", [27] = "failed to allocate mcode memory",
	[28] = "machine code too long", [29] = "hit mcode limit (retrying)",
	[30] = "too many spill slots", [31] = "inconsistent register allocation",
	[32] = "NYI: cannot assemble IR instruction %d", [33] = "NYI: PHI shuffling too complex",
	[34] = "NYI: register coalescing too complex",
}

---@type string[]
local BC_NAMES = {
	"ISLT", "ISGE", "ISLE", "ISGT", "ISEQV", "ISNEV", "ISEQS", "ISNES", "ISEQN", "ISNEN",
	"ISEQP", "ISNEP", "ISTC", "ISFC", "IST", "ISF", "ISTYPE", "ISNUM", "MOV", "NOT", "UNM",
	"LEN", "ADDVN", "SUBVN", "MULVN", "DIVVN", "MODVN", "ADDNV", "SUBNV", "MULNV", "DIVNV",
	"MODNV", "ADDVV", "SUBVV", "MULVV", "DIVVV", "MODVV", "POW", "CAT", "KSTR", "KCDATA",
	"KSHORT", "KNUM", "KPRI", "KNIL", "UGET", "USETV", "USETS", "USETN", "USETP", "UCLO",
	"FNEW", "TNEW", "TDUP", "GGET", "GSET", "TGETV", "TGETS", "TGETB", "TGETR", "TSETV",
	"TSETS", "TSETB", "TSETM", "TSETR", "CALLM", "CALL", "CALLMT", "CALLT", "ITERC", "ITERN",
	"VARG", "ISNEXT", "RETM", "RET", "FORI", "JFORI", "FORL", "IFORL", "JFORL", "ITERL",
	"IITERL", "JITERL", "LOOP", "ILOOP", "JLOOP", "JMP", "BNOT", "BAND", "BOR", "BXOR", "BSHL",
	"BSHR", "BSAR", "FUNCF", "IFUNCF", "JFUNCF", "FUNCV", "IFUNCV", "JFUNCV", "FUNCC", "FUNCCW",
}

---@param code integer
---@param errinfo string?
---@return string
local function reasonText(code, errinfo)
	local template = TRACE_ERRORS[code]
	if template == nil then return "unknown trace error " .. tostring(code) end
	if code == 7 then
		local op = tonumber(errinfo or "")
		return (op and BC_NAMES[op + 1] or errinfo or "?") .. " is NYI"
	end
	if template:find("%%") then return string.format(template, errinfo or "?") end
	return template
end

---@class lye.trace.JitSite
---@field file string
---@field line integer
---@field reason string?
---@field count integer

---@class lye.trace.JitParent
---@field count integer
---@field file string
---@field line integer

---@class lye.trace.JitState
---@field compiled integer
---@field aborted integer
---@field flushed integer
---@field sites table<string, lye.trace.JitSite>
---@field starts table<string, lye.trace.JitSite>
---@field started integer
---@field sides integer
---@field sideParents table<integer, integer>
---@field traceKey table<integer, { file: string, line: integer }>

---@type lye.trace.JitState
local jitState = { compiled = 0, aborted = 0, flushed = 0, sites = {}, starts = {},
	started = 0, sides = 0, sideParents = {}, traceKey = {} }
local jitInstalled = false

---@param func function
---@param pc integer
---@return string file
---@return integer line
local function location(func, pc)
	local ok, info = pcall(require("jit.util").funcinfo, func, pc)
	if not ok or type(info) ~= "table" then return "?", -1 end
	local line = -1
	local loc = info.loc
	if type(loc) == "string" then
		local _, locLine = loc:match("^(.-):(%d+)$")
		line = tonumber(locLine) or -1
	end
	local debugged = debug.getinfo(func, "S")
	local source = debugged and debugged.source or info.source or "?"
	-- A chunk's source is the OS's spelling of its path; lye's own writes `/`.
	return (tostring(source):gsub("^@", ""):gsub("\\", "/")), line
end

---@return nil
function trace.installJit()
	if not jitEnabled or jitInstalled then return end
	jitInstalled = true
	local util = require("jit.util")
	---@param event string
	---@param id integer
	---@param func function
	---@param pos integer
	---@param reason string?
	---@param errinfo unknown?
	local function onEvent(event, id, func, pos, reason, errinfo)
		if event == "stop" then
			jitState.compiled = jitState.compiled + 1
			local stopped, rawInfo = pcall(util.traceinfo, id)
			local info = stopped and rawInfo or nil --[[@as { link: integer? }?]]
			local link = info and info.link or nil
			if link ~= nil and link ~= 0 then
				jitState.sides = jitState.sides + 1
				jitState.sideParents[link] = (jitState.sideParents[link] or 0) + 1
			end
			return
		end
		if event == "start" then
			jitState.started = jitState.started + 1
			local file, line = location(func, pos)
			local key = file .. ":" .. tostring(line)
			local site = jitState.starts[key]
			if site == nil then site = { file = file, line = line, count = 0 }; jitState.starts[key] = site end
			site.count = site.count + 1
			jitState.traceKey[id] = { file = file, line = line }
			return
		end
		if event ~= "abort" then return end
		jitState.aborted = jitState.aborted + 1
		local file, line = location(func, pos)
		local text = reasonText(tonumber(reason) or -1, errinfo ~= nil and tostring(errinfo) or nil)
		local key = file .. ":" .. tostring(line) .. " " .. text
		local site = jitState.sites[key]
		if site == nil then
			site = { file = file, line = line, reason = text, count = 0 }
			jitState.sites[key] = site
		end
		site.count = site.count + 1
	end
	local jit = require("jit")
	if jit.attach then
		jit.attach(onEvent, "trace")
		jit.attach(function() jitState.flushed = jitState.flushed + 1 end, "flush")
	end
end

---@param limit integer?
---@return nil
function trace.printJit(limit)
	if not jitEnabled then return end
	---@param map table<string, lye.trace.JitSite>
	---@return lye.trace.JitSite[]
	local function collect(map)
		---@type lye.trace.JitSite[]
		local list = {}
		for _, site in pairs(map) do list[#list + 1] = site end
		table.sort(list, function(left, right)
			if left.count ~= right.count then return left.count > right.count end
			if left.file ~= right.file then return left.file < right.file end
			if left.line ~= right.line then return left.line < right.line end
			return (left.reason or "") < (right.reason or "")
		end)
		return list
	end
	local list = collect(jitState.sites)
	print(string.format("jit: %d traces compiled, %d aborted, %d flushes, %d abort sites",
		jitState.compiled, jitState.aborted, jitState.flushed, #list))
	for index = 1, math.min(limit or 20, #list) do
		local site = assert(list[index])
		print(string.format("  %5d  %s:%d  %s", site.count, site.file, site.line, site.reason))
	end
	local startList = collect(jitState.starts)
	print(string.format("jit: %d traces started (%d roots, %d sides), %d start sites",
		jitState.started, jitState.started - jitState.sides, jitState.sides, #startList))
	for index = 1, math.min(limit or 20, #startList) do
		local site = assert(startList[index])
		print(string.format("  %5d  %s:%d  start", site.count, site.file, site.line))
	end
	---@type lye.trace.JitParent[]
	local parents = {}
	for parent, count in pairs(jitState.sideParents) do
		local where = jitState.traceKey[parent]
		parents[#parents + 1] = { count = count, file = where and where.file or "?",
			line = where and where.line or -1 }
	end
	table.sort(parents, function(left, right)
		if left.count ~= right.count then return left.count > right.count end
		if left.file ~= right.file then return left.file < right.file end
		return left.line < right.line
	end)
	print(string.format("jit: %d side-trace parents", #parents))
	for index = 1, math.min(10, #parents) do
		local parent = assert(parents[index])
		print(string.format("  %5d  %s:%d  parent", parent.count, parent.file, parent.line))
	end
end

-- ---- per-state memory samples --------------------------------------------------------

---@param text string
local function sampleWrite(text)
	if samplePath == nil or samplePath == "" then return end
	if samplePath == "-" then
		io.stderr:write(text)
		return
	end
	local handle = io.open(samplePath, "a")
	if not handle then return end
	handle:write(text)
	handle:close()
end

---@return boolean
function trace.sampleEnabled()
	return samplePath ~= nil and samplePath ~= ""
end

---@param value unknown
---@param seen table<unknown, boolean>
---@param stack unknown[]
---@param top integer
---@return integer top
---@return integer bytes
local function walk(value, seen, stack, top)
	local kind = type(value)
	if kind == "table" then
		if not seen[value] then
			seen[value] = true
			for _, child in pairs(value) do top = top + 1; stack[top] = child end
		end
	elseif kind == "cdata" then
		if not seen[value] then
			seen[value] = true
			if tostring(ffi.typeof(value)):sub(-1) ~= "*" then return top, ffi.sizeof(value) end
		end
	end
	return top, 0
end

---@param roots table<unknown, unknown>
---@return integer
local function ffiBytes(roots)
	local seen = {}
	local stack, top = {}, 0
	for _, value in pairs(roots) do top = top + 1; stack[top] = value end
	local bytes = 0
	while top > 0 do
		local value = stack[top]
		top = top - 1
		local added
		top, added = walk(value, seen, stack, top)
		bytes = bytes + added
	end
	return bytes
end

---@return integer
local function mcodeBytes()
	local ok, rawUtil = pcall(require, "jit.util")
	if not ok or type(rawUtil) ~= "table" or rawUtil.tracemc == nil then return 0 end
	local util = rawUtil --[[@as { traceinfo: fun(trace: integer): { nins: integer? }?, tracemc: fun(trace: integer, kind: string): string? }]]
	local bytes = 0
	for id = 1, 65535 do
		local info = util.traceinfo(id)
		if info ~= nil then
			local okCode, code = pcall(util.tracemc, id, "mcode")
			if okCode and type(code) == "string" then bytes = bytes + #code end
		end
	end
	return bytes
end

---@param value unknown
---@return boolean
local function isTree(value)
	return type(value) == "table" and type(value.count) == "number"
		and value.columns ~= nil and value.declarations ~= nil and value.strings ~= nil
end

---@param value table<unknown, unknown>
---@return boolean
local function weakTable(value)
	local metatable = getmetatable(value)
	local mode = type(metatable) == "table" and rawget(metatable, "__mode") or ""
	return type(mode) == "string" and (mode:find("k", 1, true) ~= nil or mode:find("v", 1, true) ~= nil)
end

---@param roots table<unknown, unknown>
---@return string[]
local function traceSites(roots)
	local ok, rawUtil = pcall(require, "jit.util")
	if not ok or rawUtil == nil or type(rawUtil) ~= "table" then return {} end
	local util = rawUtil --[[@as { traceinfo: fun(trace: integer): { nk: integer? }?, tracek: fun(trace: integer, index: integer): unknown, funcinfo: fun(func: function): { source: string?, linedefined: integer? } }]]
	local current = {}
	local root = roots[1] --[[@as lye.Server?]]
	local okSelect, select = pcall(require, "lye-engine")
	if okSelect and root ~= nil and root.server ~= nil and root.server.documents ~= nil then
		local documents = root.server.documents --[[@as table<string, unknown>]]
		for uri in pairs(documents) do
			local okFile, file = pcall(select.fileOf, uri)
			if okFile and file ~= nil then
				if file.tree ~= nil then current[file.tree] = true end
				if file.resumeTree ~= nil then current[file.resumeTree] = true end
			end
		end
	end
	---@type table<string, integer>
	local sites = {}
	---@type table<unknown, boolean>
	local staleSet = {}
	---@param site string
	local function add(site) sites[site] = (sites[site] or 0) + 1 end
	---@param value unknown
	local function stale(value) staleSet[value] = true end
	for id = 1, 65535 do
		local info = util.traceinfo(id)
		if info == nil then
			if id > 8192 then break end
		else
			for index = -(info.nk or 0), -1 do
				local okk, constant = pcall(util.tracek, id, index)
				if okk then
					if isTree(constant) and not current[constant] then add("constant tree"); stale(constant) end
					if type(constant) == "function" then
						local finfo = util.funcinfo(constant)
						local source = finfo.source or "?"
						local where = (source:match("[^/]*/[^/]*$") or tostring(source))
							.. ":" .. tostring(finfo.linedefined)
						for up = 1, 60 do
							local name, value = debug.getupvalue(constant, up)
							if not name then break end
							if isTree(value) and not current[value] then add(where .. " upvalue " .. name); stale(value) end
							if type(value) == "table" and not isTree(value) and not weakTable(value) then
								for key, child in pairs(value) do
									if isTree(child) and not current[child] then
										add(where .. " upvalue " .. name .. "." .. tostring(key)); stale(child)
									end
								end
							end
						end
					end
				end
			end
		end
	end
	local list = {}
	for site, count in pairs(sites) do list[#list + 1] = string.format("%s x%d", site, count) end
	table.sort(list)
	local staleCount = 0
	for _ in pairs(staleSet) do staleCount = staleCount + 1 end
	list[#list + 1] = "STALETREES " .. staleCount
	return list
end

---@param label string
---@param roots table<unknown, unknown>
---@param note string?
---@return nil
function trace.sample(label, roots, note)
	if not trace.sampleEnabled() then return end
	local heap = collectgarbage("count")
	collectgarbage("collect")
	local live = collectgarbage("count")
	local text = string.format("%s heap=%.0f live=%.0f ffi=%d mcode=%d%s\n", label, heap, live,
		ffiBytes(roots), mcodeBytes(), note and (" " .. note) or "")
	if scanEnabled and label == "engine" then
		for _, site in ipairs(traceSites(roots)) do text = text .. "  TRACE " .. site .. "\n" end
	end
	sampleWrite(text)
end


local coverageInstalled = false
--- Install the optional line hook for `LYE_TRACE=coverage=<path>` in the current Lua thread.
---@return nil
function trace.installCoverage()
	if coverageInstalled or coveragePath == nil or coveragePath == "" then return end
	local expectedPid = os.getenv("LYE_COVERAGE_PID")
	if expectedPid ~= nil and expectedPid ~= "" and pid ~= nil and tostring(pid) ~= expectedPid then return end
	if debug.gethook() ~= nil then return end
	coverageInstalled = true
	local seen = {}
	---@param event string
	---@param line integer?
	local function hook(event, line)
		if event ~= "line" then return end
		local info = debug.getinfo(2, "S")
		local src = info and info.source
		if not src or src:sub(1, 1) ~= "@" then return end
		-- A chunk's source is the OS's spelling of its path; the keys below are written with `/`.
		local path = src:sub(2):gsub("\\", "/")
		local rel = path:match("/lye%-lsp/src/(.+)$") or path:match("/target/lye%-lsp/(.+)$")
		if not rel then return end
		local key = rel .. ":" .. tostring(line or 0)
		local testName = os.getenv("LYE_COVERAGE_TEST") or ""
		local seenKey = testName ~= "" and (testName .. "\0" .. key) or key
		if seen[seenKey] then return end
		seen[seenKey] = true
		local handle = io.open(coveragePath, "a")
		if handle then
			if testName ~= "" then handle:write(testName, "\t", key, "\n")
			else handle:write(key, "\n") end
			handle:close()
		end
	end
	debug.sethook(hook, "l")
end
if coveragePath ~= nil and coveragePath ~= "" then trace.installCoverage() end

return trace
