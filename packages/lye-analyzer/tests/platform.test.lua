--[[
	Platform gating: a `jit.os`/`ffi.os`/`jit.arch`/`ffi.arch` comparison is read against the
	target, and a branch it proves cannot run is left out of the analysis the way Rust's `cfg` is.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class jitlib",
		"---@field os 'Windows'|'Linux'|'OSX'|'BSD'|'POSIX'|'Other'",
		"---@field arch string",
		"jit = {}",
		"---@class ffilib",
		"---@field os 'Windows'|'Linux'|'OSX'|'BSD'|'POSIX'|'Other'|string",
		"---@field arch string",
		"ffi = {}",
		"---@param name string",
		"---@return unknown",
		"function require(name: string) end",
		"---@param f function",
		"---@return boolean, unknown",
		"function pcall(f: function, ...: any) end",
		"---@param f function",
		"---@param msgh function",
		"---@return boolean, unknown",
		"function xpcall(f: function, msgh: function, ...: any) end",
		"function print(...: any) end",
		"function error(message: any) end",
	}, "\n"),
})

local URI = "file:///tmp/platform.lua"

---@param result lye.analyzer.Result
---@return string
local function messages(result)
	local out = {}
	for _, entry in ipairs(result.diagnostics) do out[#out + 1] = entry.message end
	return table.concat(out, "\n")
end

--- Analyze with the target and the module callback a test needs. The findings this file is not
--- about — unused locals and names that only the real definitions declare — are dropped, the way
--- the other analyzer tests drop them.
---@param source string
---@param target lye.Target?
---@param modules (fun(name: string): lye.Type?)?
---@return lye.analyzer.Result
local function analyze(source, target, modules)
	local result = lye.analyze(source, PRELUDE, nil, modules, nil, nil, nil, nil, nil, nil,
		{ uri = URI, target = target })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if not entry.message:match("^unused local") and not entry.message:match("^undefined global") then
			kept[#kept + 1] = entry
		end
	end
	result.diagnostics = kept
	return result
end

test.it("leaves out the branch the target cannot run", function()
	local asked = {}
	local source = table.concat({
		'if jit.os == "Windows" then\n',
		'\trequire("windows.only")\n',
		"else\n",
		'\trequire("linux.only")\n',
		"end\n",
	}, "")
	local result = analyze(source, { os = "Windows" }, function(name)
		asked[name] = true
	end)
	test.equal(#result.diagnostics, 0, messages(result))
	test.truthy(asked["windows.only"], "the active branch is read")
	test.equal(asked["linux.only"], nil, "the inactive branch is not read")
end)

test.it("reports nothing inside an inactive branch", function()
	local source = table.concat({
		'if jit.os == "Windows" then\n',
		"\tlocal ok = 1\n",
		"else\n",
		'\tlocal broken = "text" + 1\n',
		"\tbroken:nope()\n",
		"end\n",
	}, "")
	local result = analyze(source, { os = "Windows" })
	test.equal(#result.diagnostics, 0, messages(result))
end)

--- The type a name has at the end of the source, as text.
---@param result lye.analyzer.Result
---@param name string
---@param source string
---@return string?
local function typeOfName(result, name, source)
	for _, variable in ipairs(result.variables) do
		if variable.name == name then return types.display(lye.typeAt(result, variable, #source)) end
	end
end

test.it("leaves out the arm of a platform ternary the target cannot run", function()
	local asked = {}
	local source = table.concat({
		'local raw = jit.os == "Windows"\n',
		'\t? require("windows.only")\n',
		'\t: require("linux.only")\n',
		"return raw\n",
	}, "")
	local result = analyze(source, { os = "Linux" }, function(name)
		asked[name] = true
		return types.STRING
	end)
	test.equal(asked["windows.only"], nil, "the arm the target cannot pick is not read")
	test.truthy(asked["linux.only"], "the arm it picks is")
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOfName(result, "raw", source), "string", "the expression is the active arm's value")
end)

test.it("leaves out the arm of a platform and/or the target cannot run", function()
	local asked = {}
	local source = 'local raw = jit.os == "Windows" and require("windows.only")'
		.. ' or require("linux.only")\nreturn raw\n'
	local result = analyze(source, { os = "Linux" }, function(name)
		asked[name] = true
		return types.STRING
	end)
	test.equal(asked["windows.only"], nil, "the arm the target cannot pick is not read")
	test.truthy(asked["linux.only"], "the arm it picks is")
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOfName(result, "raw", source), "string", "the expression is the active arm's value")
end)

test.it("reports nothing from a fault in an inactive expression arm", function()
	local ternary = table.concat({
		'local held = jit.os == "Windows" ? 1 : ("a" + 1)\n',
		"return held\n",
	}, "")
	test.equal(#analyze(ternary, { os = "Windows" }).diagnostics, 0,
		"the arm the target cannot pick is not typed")

	local conjunction = 'local held = jit.os == "Windows" and ("a" + 1) or 5\nreturn held\n'
	test.equal(#analyze(conjunction, { os = "Linux" }).diagnostics, 0,
		"the unreached operand of a platform `and` is not typed")
end)

test.it("does not call a comparison against another platform's spelling a mistake", function()
	-- The target narrowed the value to this platform's spelling. A comparison against another
	-- spelling guards the targets this analysis is not reading, so it is not the type mistake that
	-- comparing a value with a literal outside its type usually is.
	local folded = 'local platform = jit.os == "Linux" and "linux" or "windows"\n'
		.. 'if platform == "windows" then return 1 end\nreturn 2\n'
	local result = analyze(folded, { os = "Linux" })
	test.equal(#result.diagnostics, 0, messages(result))

	-- A value the target did not decide is still checked.
	local plain = '---@type "linux"\nlocal mode = "linux"\n'
		.. 'if mode == "windows" then return 1 end\nreturn 2\n'
	local reported = analyze(plain)
	test.truthy(messages(reported):match("not one of the values this comparison allows"),
		messages(reported))
end)

test.it("does not report an inactive branch as unreachable code", function()
	local source = table.concat({
		'if jit.os == "Linux" then\n',
		'\terror("not this target")\n',
		"\tprint(1)\n",
		"end\n",
	}, "")
	local result = analyze(source, { os = "Windows" })
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a write in an inactive branch out of the flow", function()
	local source = table.concat({
		"local value = 1\n",
		'if jit.os == "Linux" then\n',
		'\tvalue = "text"\n',
		"end\n",
		"print(value + 1)\n",
	}, "")
	local result = analyze(source, { os = "Windows" })
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a comparison through a local alias and a const", function()
	local asked = {}
	local source = table.concat({
		'local isWindows = jit.os == "Windows"\n',
		'const isLinux = jit.os ~= "Linux"\n',
		"if isWindows then\n",
		'\trequire("windows.only")\n',
		"elseif isLinux then\n",
		'\trequire("linux.only")\n',
		"else\n",
		'\trequire("other.only")\n',
		"end\n",
	}, "")
	local result = analyze(source, { os = "Windows" }, function(name)
		asked[name] = true
	end)
	test.equal(#result.diagnostics, 0, messages(result))
	test.truthy(asked["windows.only"], "the alias gate is active")
	test.equal(asked["linux.only"], nil, "the const gate is inactive")
	test.equal(asked["other.only"], nil, "the branch after it cannot run")
end)

test.it("evaluates comparisons inside and, or and not", function()
	local asked = {}
	local source = table.concat({
		'if not (jit.os ~= "Windows") and (jit.os == "Windows" or jit.os == "OSX") then\n',
		'\trequire("windows.only")\n',
		"else\n",
		'\trequire("other.only")\n',
		"end\n",
	}, "")
	local result = analyze(source, { os = "Windows" }, function(name)
		asked[name] = true
	end)
	test.equal(#result.diagnostics, 0, messages(result))
	test.truthy(asked["windows.only"], "the conjunction is true")
	test.equal(asked["other.only"], nil, "the other branch is inactive")
end)

test.it("compares ffi.os and the arch the same way", function()
	local asked = {}
	local source = table.concat({
		'if ffi.os == "Linux" and jit.arch == "arm64" then\n',
		'\trequire("linux.arm64")\n',
		"else\n",
		'\trequire("other.only")\n',
		"end\n",
	}, "")
	local result = analyze(source, { os = "Linux", arch = "arm64" }, function(name)
		asked[name] = true
	end)
	test.equal(#result.diagnostics, 0, messages(result))
	test.truthy(asked["linux.arm64"], "ffi.os and jit.arch name the target")
	test.equal(asked["other.only"], nil)
end)

test.it("gives a missing module under pcall the unknown type", function()
	local source = table.concat({
		'local ok, mod = pcall(require, "no.such.module")\n',
		"mod.run()\n",
	}, "")
	local result = analyze(source, nil, function() return nil end)
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(messages(result):match("unknown"), messages(result))
end)

test.it("gives a missing module required inside a pcall closure the unknown type", function()
	local source = table.concat({
		'local ok, mod = pcall(function() return require("no.such.module") end)\n',
		"mod.run()\n",
	}, "")
	local result = analyze(source, nil, function() return nil end)
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(messages(result):match("unknown"), messages(result))
end)
