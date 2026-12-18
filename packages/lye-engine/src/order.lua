--[[
	Ordering helpers for the workspace's rows: source-position orders for variables, scopes and
	diagnostics, and the scratch sorts that build each body's FFI index columns.
]]

local ffi = require("ffi")

-- The kernel's explicit check option: a test or guard-page run turns it on; a bench never pays.
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"] --[[@as { checkIds: boolean? }?]]
local CHECK_STATE = TEST_SETUP ~= nil and TEST_SETUP.checkIds == true

---@class lye.engine.OrderOps
local orderOps = {}

---@param left lye.engine.Variable
---@param right lye.engine.Variable
---@return boolean
function orderOps.variableOrder(left, right)
	return left.start < right.start
end

---@param left lye.engine.Diagnostic
---@param right lye.engine.Diagnostic
---@return boolean
function orderOps.diagnosticOrder(left, right)
	if left.start ~= right.start then return left.start < right.start end
	if left.stop ~= right.stop then return left.stop < right.stop end
	local leftCode, rightCode = left.code or "", right.code or ""
	if leftCode ~= rightCode then return leftCode < rightCode end
	return (left.message or "") < (right.message or "")
end

---@param left lye.engine.Scope
---@param right lye.engine.Scope
---@return boolean
function orderOps.scopeOrder(left, right)
	if left.start ~= right.start then return left.start < right.start end
	return left.stop > right.stop
end

---@param left integer
---@param right integer
---@return boolean
function orderOps.numberOrder(left, right) return left < right end

---@type ffi.array<ffi.uint32_t>?
local sortStarts
---@param left integer
---@param right integer
---@return boolean
local function compareInstructionStart(left, right)
	local a, b = assert(assert(sortStarts)[left]), assert(assert(sortStarts)[right])
	if a ~= b then return a < b end
	return left < right
end

---@type ffi.array<lye_lower_binding>?
local sortBindingFirst
---@param left integer
---@param right integer
---@return boolean
local function compareBindingFirst(left, right)
	local a = assert(assert(sortBindingFirst)[left]).first --[[@as integer]]
	local b = assert(assert(sortBindingFirst)[right]).first --[[@as integer]]
	if a ~= b then return a < b end
	return left < right
end

---@param left { start: integer, instruction: integer }
---@param right { start: integer, instruction: integer }
---@return boolean
function orderOps.compareTouch(left, right)
	if left.start ~= right.start then return left.start < right.start end
	return left.instruction < right.instruction
end

---@type ffi.array<ffi.uint32_t>?, ffi.array<ffi.uint32_t>?
local sortKeysA, sortKeysB
---@param left integer
---@param right integer
---@return boolean
local function compareKeyOne(left, right)
	local a, b = assert(sortKeysA)[left], assert(sortKeysA)[right]
	if a ~= b then return a < b end
	return left < right
end
---@param left integer
---@param right integer
---@return boolean
local function compareKeyTwo(left, right)
	local a, b = assert(sortKeysA)[left], assert(sortKeysA)[right]
	if a ~= b then return a < b end
	local c, d = assert(sortKeysB)[left], assert(sortKeysB)[right]
	if c ~= d then return c < d end
	return left < right
end

-- Scratch reused by every index build: the index list is the only temporary, and it is copied
-- into an FFI order column before the next build reuses it. Its length is the count the build
-- wrote, never `#sortScratch` of a previous build.
local sortScratch = {}
local sortCount = 0
---@param keys ffi.array<ffi.uint32_t>
---@param secondary ffi.array<ffi.uint32_t>?
---@param count integer
---@return ffi.array<ffi.uint32_t> order
function orderOps.sortedOrder(keys, secondary, count)
	for index = 1, count do sortScratch[index] = index end
	for index = count + 1, sortCount do sortScratch[index] = nil end
	sortCount = count
	if CHECK_STATE then
		assert(#sortScratch == count, "lye-engine: sorted index kept " .. #sortScratch ..
			" rows for a build that wrote " .. count)
	end
	sortKeysA, sortKeysB = keys, secondary
	table.sort(sortScratch, secondary ~= nil and compareKeyTwo or compareKeyOne)
	local result = ffi.new("uint32_t[?]", count + 1)
	for index = 1, count do result[index] = sortScratch[index] end
	sortKeysA, sortKeysB = nil, nil
	return result
end

---@param list integer[]
---@param starts ffi.array<ffi.uint32_t>
---@return nil
function orderOps.sortInstructions(list, starts)
	sortStarts = starts
	table.sort(list, compareInstructionStart)
	sortStarts = nil
end

---@param list integer[]
---@param bindings ffi.array<lye_lower_binding>
---@return nil
function orderOps.sortBindings(list, bindings)
	sortBindingFirst = bindings
	table.sort(list, compareBindingFirst)
	sortBindingFirst = nil
end

return orderOps
