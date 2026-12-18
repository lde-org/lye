--[[
	The incremental oracle for the engine: a warm change must answer what a fresh analysis does.

	Each file is opened once, then edited a seeded number of times. After every edit the warm
	workspace's diagnostics and module type are compared with a new workspace opened on the same
	text. A mismatch writes both answers and the edit to `target/engine-incremental-failures/`.

		LDE_DIR=... lde run -C packages/lye-engine tools/incremental.lua
		FILES=4 STEPS=5 SEED=7 lde run -C packages/lye-engine tools/incremental.lua
]]
-- Rule 11: raise the trace and mcode limits before loading anything that compiles Lua.
require("lye-lexer.jit")

-- LYE_GUARD=1 probes every FFI array's page end (overruns fault in place). Test-only.
if os.getenv("LYE_GUARD") then
	package.loaded["lye-lexer.testing.setup"] = { checkIds = true, checkTrees = true }
	require("lye-lexer.testing.guard").install()
end


local bit = require("bit")
local fs = require("fs")
local engine = require("lye-engine")

local ROOT = os.getenv("LYE_ROOT") or "/home/once/Projects/Personal/lye"
local STEPS = tonumber(os.getenv("STEPS")) or 6
local FILES = tonumber(os.getenv("FILES")) or 0
local SEED = tonumber(os.getenv("SEED")) or 20261208
local OUT = os.getenv("LYE_INCREMENTAL_OUT") or "/tmp/lye-incremental-failures"

local state = SEED % 0xFFFFFFFF
if state == 0 then state = 1 end

---@return integer
local function next()
	state = bit.bxor(state, bit.lshift(state, 13))
	state = bit.bxor(state, bit.rshift(state, 17))
	state = bit.bxor(state, bit.lshift(state, 5))
	return state
end

---@param count integer
---@return integer
local function pick(count)
	if count <= 1 then return 1 end
	return next() % count + 1
end

---@param path string
---@return string
local function read(path)
	local handle = assert(io.open(path, "rb"), "cannot read " .. path)
	local text = handle:read("*a")
	handle:close()
	return text
end

---@param dir string
---@return string[]
local function sources(dir)
	local out = {}
	local listed = os.getenv("CORPUS_FILES")
	if listed ~= nil and listed ~= "" then
		for name in listed:gmatch("[^,]+") do
			out[#out + 1] = name:match("^/") and name or (ROOT .. "/" .. name)
		end
		return out
	end
	for path in fs.scan(dir, "**/*.lua", {
		absolute = true,
		followSymlinks = false,
		ignore = function(name) return name == "target" or name == ".git" or name == ".lye" end,
	}) do
		if path:find("/src/", 1, true) and not path:find("/tests/", 1, true) then
			out[#out + 1] = path
		end
	end
	table.sort(out)
	if FILES > 0 and #out > FILES then
		---@type string[]
		local kept = {}
		for index = 1, FILES do
			local path = out[index]
			if path ~= nil then kept[#kept + 1] = path end
		end
		return kept
	end
	return out
end

---@param list lye.engine.Diagnostic[]
---@return string
local function diagnosticKey(list)
	local parts = {}
	for index = 1, #list do
		local entry = list[index]
		parts[index] = table.concat({
			entry.code, tostring(entry.severity), tostring(entry.start), tostring(entry.stop),
			entry.message,
		}, "\1")
	end
	return table.concat(parts, "\2")
end

---@param text string
---@param at integer
---@param delete integer
---@param insert string
---@return string
local function replace(text, at, delete, insert)
	return text:sub(1, at - 1) .. insert .. text:sub(at + delete)
end

---@param result lye.engine.Result
---@return string?
local function moduleText(result)
	return engine.moduleOf(result)
end

--- The identifier at or before an offset, and its start.
---@param text string
---@param at integer
---@return string?
---@return integer
local function wordAt(text, at)
	local index = at
	while index > 1 and not text:sub(index, index):match("[%w_]") do index = index - 1 end
	local last = index
	while last < #text and text:sub(last + 1, last + 1):match("[%w_]") do last = last + 1 end
	if index == last and not text:sub(index, index):match("[%w_]") then return nil, at end
	return text:sub(index, last), index
end

--- The hover answer at each sampled offset: the declaration resolves and its type displays.
---@param result lye.engine.Result
---@param text string
---@param offsets integer[]
---@return string[]
local function hoverAnswers(result, text, offsets)
	local out = {}
	for index = 1, #offsets do
		local name, at = wordAt(text, offsets[index])
		if name == nil then
			out[index] = "?"
		else
			local variable = engine.lookupAt(result, name, at)
			if variable == nil then
				out[index] = "nil:" .. name
			else
				out[index] = engine.display(engine.typeAt(result, variable, at))
			end
		end
	end
	return out
end

---@param text string
---@param count integer
---@return integer[]
local function sampleOffsets(text, count)
	local out = {}
	for index = 1, count do out[index] = pick(#text) end
	return out
end

os.execute("mkdir -p " .. string.format("%q", OUT))

local mismatches = 0
local steps = 0
for _, path in ipairs(sources(ROOT .. "/packages")) do
	local text = read(path)
	local uri = "file://" .. path
	local ws = engine.workspace({ root = ROOT })
	ws:open(uri, text)
	local current = text
	local failed = false
	---@type string[]
	local snippets = {}
	local serial = 0
	for step = 1, STEPS do
		local at = pick(#current)
		local op = next() % 5
		local edit, expected
		if op == 3 then
			serial = serial + 1
			local kind = next() % 4
			local text
			if kind == 0 then
				text = string.format("\nlocal function __lye_probe_%d(value) return value end\n", serial)
			elseif kind == 1 then
				text = string.format("\n---@type number\nlocal __lye_probe_%d = 1\n", serial)
			elseif kind == 2 then
				text = string.format("\n---@class __LyeProbe%d\nlocal __lye_probe_%d = {}\n", serial, serial)
			else
				text = string.format("\nlocal __lye_probe_%d = require(\"lye-types\")\n", serial)
			end
			edit = { start = #current + 1, delete = 0, text = text }
			expected = current .. text
			snippets[#snippets + 1] = text
		elseif op == 4 and #snippets > 0 then
			local snippet = table.remove(snippets)
			if type(snippet) ~= "string" then error("incremental: snippet pool is empty") end
			local first = current:find(snippet, 1, true)
			if first ~= nil then
				edit = { start = first, delete = #snippet, text = "" }
				expected = current:sub(1, first - 1) .. current:sub(first + #snippet)
			else
				-- A later random edit disturbed the snippet; insert a character instead.
				local chars = " x,1\n-=\"\""
				local pickAt = (next() % #chars) + 1
				local char = chars:sub(pickAt, pickAt)
				edit = { start = at, delete = 0, text = char }
				expected = replace(current, at, 0, char)
			end
		elseif op == 0 and #current > 1 then
			edit = { start = at, delete = 1, text = "" }
			expected = replace(current, at, 1, "")
		elseif op == 1 then
			local chars = " x,1\n-=\"\""
			local pickAt = (next() % #chars) + 1
			local char = chars:sub(pickAt, pickAt)
			edit = { start = at, delete = 0, text = char }
			expected = replace(current, at, 0, char)
		else
			local char = " x1\n"
			local pickAt = (next() % #char) + 1
			local insert = char:sub(pickAt, pickAt)
			edit = { start = at, delete = 1, text = insert }
			expected = replace(current, at, 1, insert)
		end
		-- The oracle is computed and read before the warm edit: a warm change compacts and mutates
		-- the shared type store, and a cold answer read after it is no longer a clean analysis.
		local offsets = sampleOffsets(expected, 3)
		local cold = engine.analyze(expected, { root = ROOT, uri = uri })
		local coldKey = diagnosticKey(cold.diagnostics)
		local coldModule = moduleText(cold)
		local coldHovers = hoverAnswers(cold, expected, offsets)
		local coldWorkspace = cold.workspace
		if coldWorkspace ~= nil then coldWorkspace:drop() end
		local ok, changed = xpcall(function() return ws.change(ws, uri, edit) end, debug.traceback)
		if not ok then
			local name = path:gsub("[/\\]", "_")
			local handle = assert(io.open(OUT .. "/" .. name .. "-" .. step .. ".error.lua", "wb"))
			handle:write(expected)
			handle:close()
			print(string.format("ERROR %s step %d: %s", path, step, tostring(changed)))
			mismatches = mismatches + 1
			failed = true
			break
		end
		current = expected
		local applied = ws.files[uri]
		if applied == nil then error("incremental: edited file record is missing") end
		assert(applied.text == current, "the engine applied the edit to the same text")
		local warmKey = diagnosticKey(changed.diagnostics)
		local warmModule = moduleText(changed)
		local warmHovers = hoverAnswers(changed, current, offsets)
		local hoverDiff = nil
		for index = 1, #offsets do
			if warmHovers[index] ~= coldHovers[index] then
				hoverDiff = string.format("%d cold %s warm %s", offsets[index],
					tostring(coldHovers[index]), tostring(warmHovers[index]))
				break
			end
		end
		steps = steps + 1
		if warmKey ~= coldKey or warmModule ~= coldModule or hoverDiff ~= nil then
			mismatches = mismatches + 1
			local name = path:gsub("[/\\]", "_")
			local handle = assert(io.open(OUT .. "/" .. name .. "-" .. step .. ".lua", "wb"))
			handle:write(current)
			handle:close()
			print(string.format("MISMATCH %s step %d at %d op %d counts %d/%d module %s/%s",
				path, step, at, op, #changed.diagnostics, #cold.diagnostics,
				tostring(warmModule), tostring(coldModule)))
			if hoverDiff ~= nil then print("hover " .. hoverDiff) end
			local limit = math.min(#changed.diagnostics, #cold.diagnostics)
			for index = 1, limit do
				local left, right = changed.diagnostics[index], cold.diagnostics[index]
				if left ~= nil and right ~= nil and diagnosticKey({ left }) ~= diagnosticKey({ right }) then
					print(string.format("first diff %d warm %s@%d %s", index, left.code, left.start,
						left.message))
					print(string.format("              cold %s@%d %s", right.code, right.start,
						right.message))
					break
				end
			end
			local warmSeen = {}
			for _, entry in ipairs(changed.diagnostics) do
				warmSeen[diagnosticKey({ entry })] = true
			end
			for _, entry in ipairs(cold.diagnostics) do
				local key = diagnosticKey({ entry })
				if not warmSeen[key] then print(string.format("missing warm %s@%d %s", entry.code,
					entry.start, entry.message)) end
			end
			print("warm: " .. warmKey)
			print("cold: " .. coldKey)
			failed = true
			break
		end
	end
	ws:drop()
	collectgarbage()
	engine.compact()
	if failed then
		-- Keep the loop going: every file is its own witness, and the summary counts them all.
	end
end

print(string.format("steps %d  mismatches %d", steps, mismatches))
if mismatches ~= 0 then os.exit(1) end
