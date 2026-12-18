local n = 1
local _ok = pcall(function()
	local nCheck = n --? nCheck: 1
	return nCheck > 0
end)
local m = 1
local _ok2 = pcall(function() return m > 0 end)
m = "s"
local v = 1
local function unionRead()
	local vCheck = v --? vCheck: number|string
	return vCheck
end
v = "s"
---@type string
local s = "x"
local function annotatedRead()
	local sCheck = s --? sCheck: string
	return sCheck:upper()
end
---@param pv string?
local function capturedParam(pv)
	if not pv then return end
	local function readParam()
		local pvCheck = pv --? pvCheck: string
		return pvCheck
	end
	return readParam
end
---@type string?
local up
---@return string
local function makeString() return "x" end
local function resetUp() up = nil end
local function goSetUp()
	if up == nil then up = makeString() end
	---@return string
	local function readUp()
		local upCheck = up --? upCheck: string?
		return upCheck or ""
	end
	return readUp, resetUp
end
---@type string?
local session = nil
local function castUpvalue()
	---@cast session -nil
	return session:upper()
end
local function castAfter()
	local function f() return nil end
	---@type table<string, boolean>?
	local flags = f()
	---@cast flags table<string, boolean>
	---@type number
	local n = flags.deprecated --! error[type]: boolean
	if n then print(n) end
	return n
end
local function castShadow()
	local value ---@type string?
	local function f()
		---@cast value -nil
		local result = value:upper()
		local value = 1
		return result, value
	end
	return f
end
---@param progress (fun(name: string)?)?
---@param reporter { onStart: (fun(name: string)?)? }
local function makeNarrowed(progress, reporter)
	local function run(name)
		if progress then progress(name) end
		if reporter and reporter.onStart then return reporter.onStart(name) end
	end
	return run
end
---@class CapProgress
---@field setCurrent fun(self: CapProgress, name: string)
---@class CapCtx
---@field progress CapProgress?
---@param ctx CapCtx
local function capturedFieldCall(ctx)
	local function queue()
		if ctx.progress then
			ctx.progress:setCurrent("x")
		end
	end
	return queue
end
---@param t { f: (fun(): number)? }
---@param change fun(t: any)
local function capturedFieldFact(t, change)
	local function queue()
		if t.f then
			change(t)
			return t.f()
		end
		return 0
	end
	return queue
end
---@param name string?
local function guardedChild(name)
	if not name then return nil end
	local function inner()
		return name:upper()
	end
	return inner
end
---@class CapS
---@field count integer
local capState = {} --[[@as CapS]]
local function readCastDeclaration()
	return capState.count
end
---@param src { sources: string|string[]?, defines: string|string[]? }
local function castAfterLoop(src)
	local sourceList = src.sources ---@cast sourceList string[]
	for _, source in ipairs(sourceList) do print(source) end
	local defines = src.defines or {}
	---@cast defines string[]
	for _, define in ipairs(defines) do print(define) end
end
---@param src2 { sources: string|string[]?, defines: string|string[]? }
local function castAfterStore(src2)
	const sourceList = src2.sources ---@cast sourceList string[]
	for _, source in ipairs(sourceList) do print(source) end
	const defines = src2.defines or {} ---@cast defines string[]
	for _, define in ipairs(defines) do print(define) end
end
local seen
local function runCallback(f) f() end
runCallback(function() seen = {} end)
print(seen.userCode)
---@class CapLog
---@field write fun(level: number, tag: string, text: string)
---@return CapLog?
local function loadLog() end
local liblog = loadLog()
local hasLog = liblog ~= nil and pcall(function()
	return liblog.write
end)
---@class CapBox
---@field value number
---@param x CapBox?
local function captureUnderGuard(x)
	if x then
		return function()
			return x.value
		end
	end
end
---@param x CapBox?
local function captureReassigned(x)
	if x then
		local get = function()
			return x.value --! error[nil-read]
		end
		x = nil
		return get
	end
end
local sizeReserve = 0
---@param n number
local function reserveSelf(n)
	if n <= sizeReserve then return end
	local nextSize = sizeReserve > 0 and sizeReserve or 256
	while nextSize < n do nextSize = nextSize * 2 end
	sizeReserve = nextSize
end
---@class CapC
---@field n number
local function makeCapC() return { n = 1 } end
if true then
	---@type CapC
	local y = makeCapC()
	local directY = y.n
	local function readsY() return y.n end
	local nestedY = readsY()
	print(directY, nestedY)
end
---@class CapMarker
---@field tag string
---@param cb fun(): unknown
local function invokeCapture(cb) return cb() end
local function castDeclNotClosure()
	local out = invokeCapture(function()
		local count = 1
		local function read() return count + 1 end
		return read
	end) --[[@as CapMarker]]
	return out
end
---@param points number[]
local function reassignedCapture(points)
	local inside = points
	local function count()
		return #inside
	end
	inside = { 1, 2 }
	return count() + inside[1]
end
---@class CapNode
---@field children CapNode[]
---@param root CapNode
local function nestedClosureAssign(root)
	local nav
	---@param node CapNode
	local function walk(node)
		if node.children[1] ~= nil then nav = node end
		for _, child in ipairs(node.children) do walk(child) end
	end
	walk(root)
	local held = nav --? held: CapNode
	return held
end
---@return number[]
local function mkPoints() return { 1 } end
---@param points number[]
local function reassignedFromCall(points)
	local inside = points
	local function count() return #inside end
	inside = mkPoints()
	return count()
end
---@class CapReg
---@field new fun(): CapReg
local CapR = {}
local function blockScopedCapture(flag)
	if flag then
		local Reg = CapR
		pcall(function() return Reg.new() end)
	end
end
---@param points number[]
---@return number
local function writesAfterClosure(points)
	local inside = points
	local function cut()
		return #inside
	end
	inside = { 1, 2 }
	return cut()
end
---@param callback fun(): string
local function runCallbackString(callback) return callback() end
local function grandparentLocal()
	local path = "x"
	local function drawn()
		local function view()
			return path
		end
		return runCallbackString(view)
	end
	return drawn()
end
---@generic M
---@param view fun(): M
---@param opts table
---@return M
local function newView(view, opts) return view() end
local function deferredView()
	local style = { width = 1, height = 2 }
	local screen = newView(function()
		return style.width + style.height
	end, {})
	return screen
end
---@param callback fun(): number
local function runCallbackNumber(callback) return callback() end
local function outerLocalInLiteral()
	local real = 42
	local function drawn()
		return runCallbackNumber(function()
			return real + 1
		end)
	end
	return drawn()
end
---@class CapWalkTree
---@field node fun(self: CapWalkTree, index: number): { x: number }
---@class CapWalkCtx
---@field tree CapWalkTree?
---@field root number?
---@param ctx CapWalkCtx
local function recursiveCapture(ctx)
	local rawTree, rawRoot = ctx.tree, ctx.root
	if rawTree == nil or rawRoot == nil then return false end
	local tree = rawTree
	local root = rawRoot
	local found = false
	local function walk(index)
		if found then return end
		local node = tree:node(index)
		if node.x > root then found = true; return end
		walk(index + 1)
	end
	walk(root)
	return found
end
---@class CapSpawnEntry
---@field path string
---@class CapSpawnJob
---@field root string
---@field known table<string, number>
---@field shards CapSpawnEntry[][]?
---@field shardCursor number
---@field workers { handle: unknown }[]
---@param entries CapSpawnEntry[]
---@param known table<string, number>
---@param root string
local function consumeEntries(entries, known, root)
	local total = #root
	for _, entry in ipairs(entries) do
		local record = known[entry.path]
		total += #entry.path + (record or 0)
	end
	return total
end
---@param self CapSpawnJob
local function startNextJob(self)
	local shards = self.shards
	if shards == nil then return end
	local root, known = self.root, self.known
	while self.shardCursor < #shards do
		self.shardCursor += 1
		local entries = shards[self.shardCursor]
		if entries == nil then return end
		if #entries > 0 then
			local shardKnown = {}
			for _, entry in ipairs(entries) do
				local record = known[entry.path]
				if record ~= nil then shardKnown[entry.path] = record end
			end
			local workerIndex = #self.workers + 1
			local ok = pcall(function()
				consumeEntries(entries, shardKnown, root .. tostring(workerIndex))
			end)
			if not ok then return end
		end
	end
end
return { unionRead, annotatedRead, capturedParam, goSetUp, castUpvalue, castAfter,
	castShadow, makeNarrowed, capturedFieldCall, capturedFieldFact, guardedChild,
	readCastDeclaration, castAfterLoop, castAfterStore, captureUnderGuard, captureReassigned,
	reserveSelf, castDeclNotClosure, reassignedCapture, nestedClosureAssign,
	reassignedFromCall, blockScopedCapture, writesAfterClosure, grandparentLocal,
	deferredView, outerLocalInLiteral, recursiveCapture, startNextJob }
