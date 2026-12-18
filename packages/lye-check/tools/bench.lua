--[[
	Check throughput over a directory of Lua files: lex, parse, skeleton, lower and check every
	body. Prints µs per line, diagnostic counts and trace aborts/flushes.
]]

require("lye-lexer.jit")
local jit = require("jit")

local parser = require("lye-parser")
local lower = require("lye-lower")
local skeleton = require("lye-skeleton")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local resolve = require("lye-resolve")
local preludeBytes = require("lye-prelude")
local checkRun = require("lye-check.run")

---@param root string
---@param list string[]
local function collect(root, list)
	local pipe = assert(io.popen("find " .. root .. " -name '*.lua' -type f | sort", "r"))
	for path in pipe:lines() do list[#list + 1] = path end
	pipe:close()
end

---@param path string
---@return string
local function readFile(path)
	local handle = assert(io.open(path, "rb"), "open " .. path)
	local text = handle:read("*a")
	handle:close()
	return text
end

local options = {
	strict = false,
	severities = {},
	platform = { os = 0, arch = 0 },
}

local root = arg[1] or "src"
if root:sub(1, 1) ~= "/" then
	local pipe = assert(io.popen("pwd", "r"))
	local cwd = pipe:read("*l")
	pipe:close()
	if cwd == nil then error("bench: cannot read the working directory") end
	root = cwd .. "/" .. root
end
---@type string[]
local paths = {}
collect(root, paths)
local ws = sigWorkspace.new(resolve.config("/tmp"), preludeBytes)
ws.private = true
local aborts, flushes = 0, 0
---@param _ unknown
---@param what unknown
local function traceEvent(_, what)
	if what == "abort" then aborts = aborts + 1 end
end
jit.attach(traceEvent, "trace")
jit.attach(function() flushes = flushes + 1 end, "flush")

local lines, bodies, diagnostics = 0, 0, 0
local phase = { parse = 0, skeleton = 0, setFile = 0, lower = 0, check = 0 }
local started = os.clock()
for index = 1, #paths do
	local path = paths[index]
	if path ~= nil then
		local text = readFile(path)
		lines = lines + select(2, text:gsub("\n", "\n"))
		local before = os.clock()
		local tree = parser.new(text):parse()
		phase.parse = phase.parse + (os.clock() - before)
		before = os.clock()
		local built = skeleton.build(text, tree)
		phase.skeleton = phase.skeleton + (os.clock() - before)
		before = os.clock()
		local file = sigWorkspace.setFile(ws, path, text, built, "owned")
		phase.setFile = phase.setFile + (os.clock() - before)
		before = os.clock()
		local lowered = lower.file(tree)
		phase.lower = phase.lower + (os.clock() - before)
		for body = 1, lowered.bodyCount do
			bodies = bodies + 1
			local record = lowered.bodies[body]
			if record ~= nil then
				local fn = 0
				if record.fnNode ~= 0 then
					for at = 1, #built.functions do
						if built.functions[at].start == tree:start(record.fnNode) then fn = at; break end
					end
				end
				local beforeCheck = os.clock()
				local res = checkRun.body({
					ws = ws, file = file.index, fn = fn, ir = record,
					store = file.store or ws.store, options = options, tree = tree,
				})
				phase.check = phase.check + (os.clock() - beforeCheck)
				diagnostics = diagnostics + res.diagCount
			end
		end
	end
end
local elapsed = os.clock() - started

print(string.format("files=%d lines=%d bodies=%d diagnostics=%d aborts=%d flushes=%d",
	#paths, lines, bodies, diagnostics, aborts, flushes))
print(string.format("cold %.1f us/line, %.1f ms total", elapsed * 1e6 / math.max(lines, 1),
	elapsed * 1000))
print(string.format("parse %.1f  skeleton %.1f  setFile %.1f  lower %.1f  check %.1f us/line",
	phase.parse * 1e6 / math.max(lines, 1), phase.skeleton * 1e6 / math.max(lines, 1),
	phase.setFile * 1e6 / math.max(lines, 1), phase.lower * 1e6 / math.max(lines, 1),
	phase.check * 1e6 / math.max(lines, 1)))
