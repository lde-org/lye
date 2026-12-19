--[[
	Guard-page allocations for a package's tests.

	`install()` replaces `ffi.new` so that every array it creates ends exactly at a PROT_NONE page: the first write past the array faults where it happens instead of corrupting a
	neighbouring allocation and surfacing later, in the collector. The arrays are pointers into
	anonymous mappings and are never freed; this is a test tool, not a runtime option.

	    local guard = require("lye-lexer.testing.guard")
	    guard.install()   -- before requiring the pipeline modules
	    ...
	    guard.restore()   -- always, or the process keeps the guarded allocator

	Why it exists: `diag.push` wrote the row at index `capacity` of arrays that held `capacity`
	elements, one element past the end. The columns were preallocated at `instrCount + 8` rows, so
	no ordinary body reached the end; with the columns starting empty the ninth diagnostic landed
	on the heap and `gc_sweep` crashed in `lj_alloc_free`.
]]

local ffi = require("ffi")

local guard = {}

-- The protection unit; POSIX systems say theirs below (macOS on Apple silicon uses 16 KiB pages,
-- and `mprotect` refuses an address that is not on a page boundary).
local PAGE = 4096
-- A byte no valid array use writes, so a read past an array's used bytes is visible even when
-- the allocator's own memory happens to be zero.
local POISON = 0xA5
local PROT_READ_WRITE = 3
local PROT_NONE = 0
-- MAP_PRIVATE | MAP_ANONYMOUS: Linux numbers the anonymous flag 0x20, macOS and the BSDs 0x1000.
local MAP_PRIVATE_ANONYMOUS = ffi.os == "Linux" and 0x22 or 0x1002

-- Map a read-write region, turn one page of it into a no-access guard, give it back.
---@type fun(length: integer): ffi.ptr<unknown>
local mapRegion
---@type fun(at: ffi.ptr<unknown>): boolean
local protectNone
---@type fun(region: ffi.ptr<unknown>, length: integer): nil
local unmapRegion
if ffi.os == "Windows" then
	local declared = pcall(ffi.cdef, [[
	void *lye_guard_VirtualAlloc(void *addr, size_t size, unsigned long type, unsigned long protect)
		__asm__("VirtualAlloc");
	int lye_guard_VirtualProtect(void *addr, size_t size, unsigned long protect, unsigned long *old)
		__asm__("VirtualProtect");
	int lye_guard_VirtualFree(void *addr, size_t size, unsigned long type) __asm__("VirtualFree");
]])
	assert(declared, "guarded-ffi: VirtualAlloc/VirtualProtect are already declared with another signature")
	local MEM_COMMIT_RESERVE = 0x3000
	local MEM_RELEASE = 0x8000
	local PAGE_READWRITE = 0x04
	local PAGE_NOACCESS = 0x01
	local old = ffi.new("unsigned long[1]")
	mapRegion = function(length)
		local region = ffi.C.lye_guard_VirtualAlloc(nil, length, MEM_COMMIT_RESERVE, PAGE_READWRITE)
		if region == nil then error("guarded-ffi: VirtualAlloc failed") end
		return region
	end
	protectNone = function(at) return ffi.C.lye_guard_VirtualProtect(at, PAGE, PAGE_NOACCESS, old) ~= 0 end
	unmapRegion = function(region) ffi.C.lye_guard_VirtualFree(region, 0, MEM_RELEASE) end
else
	local declared = pcall(ffi.cdef, [[
	void *mmap(void *addr, size_t length, int prot, int flags, int fd, long offset);
	int mprotect(void *addr, size_t len, int prot);
	int munmap(void *addr, size_t length);
	int lye_guard_getpagesize(void) __asm__("getpagesize");
]])
	assert(declared, "guarded-ffi: mmap/mprotect are already declared with another signature")
	PAGE = tonumber(ffi.C.lye_guard_getpagesize()) or PAGE
	mapRegion = function(length)
		local region = ffi.C.mmap(nil, length, PROT_READ_WRITE, MAP_PRIVATE_ANONYMOUS, -1, 0)
		if region == ffi.cast("void*", -1) then error("guarded-ffi: mmap failed") end
		return region
	end
	protectNone = function(at) return ffi.C.mprotect(at, PAGE, PROT_NONE) == 0 end
	unmapRegion = function(region, length) ffi.C.munmap(region, length) end
end

local original = ffi.new
local installed = false
local allocated = 0
--- Every mapping the overrun guard made, so a suite can give the address space back and the
--- next test file in the same process does not inherit a large guarded heap.
---@type { region: ffi.ptr<unknown>, length: integer }[]
local regions = {}
-- A guarded run may record one line per allocation with the Lua call site, so a fault address
-- can be matched to the array whose end guard page it hit. `guard.install({ log = path })` asks
-- for it; the test names the file, nothing in this module reads the environment.
local logPath = nil
local logHandle = nil
---@param start unknown
---@param bytes integer
---@param typeName string
local function logAllocation(start, bytes, typeName)
	if logPath == nil then return end
	if logHandle == nil then logHandle = assert(io.open(logPath, "w")) end
	local info = debug.getinfo(4, "Sl")
	logHandle:write(string.format("%x %d %d %s %s:%d\n",
		tonumber(ffi.cast("uintptr_t", start)), bytes, 0, typeName,
		info and info.short_src or "?", info and info.currentline or 0))
	logHandle:flush()
end

--- One guarded array: its elements placed so their end is the guard page.
---@param typeName string the array type, `element[?]` or `element[n]`
---@param count number? the length of a `[?]` array, ignored for a fixed one
---@return ffi.dynamic*? pointer the allocation, or nil when the type is not an array
local function guarded(typeName, count)
	-- `T[?]` is the array a length argument sizes, and the common one: both spellings must reach
	-- the guard, or every arena the pipeline grows goes unprobed.
	local element, fixed = typeName:match("^(.-)%s*%[([%d?]*)%]%s*$")
	if not element then return nil end
	if fixed == "?" then fixed = "" end
	if fixed ~= "" then
		local parsed = tonumber(fixed)
		if parsed == nil then return nil end
		count = math.floor(parsed)
	end
	if count == nil then return nil end
	count = math.floor(count)
	local sized, elementSize = pcall(ffi.sizeof, element)
	if not sized or elementSize <= 0 then return nil end
	local bytes = count * elementSize
	local dataPages = math.ceil((bytes + 64) / PAGE)
	local region = mapRegion((dataPages + 1) * PAGE)
	regions[#regions + 1] = { region = region, length = (dataPages + 1) * PAGE }
	local guardAt = ffi.cast("uint8_t*", region) + dataPages * PAGE
	if not protectNone(guardAt) then error("guarded-ffi: mprotect failed") end
	local start = ffi.cast("uintptr_t", guardAt) - bytes
	start = start - (start % 16)
	-- The alignment gap between the array's end and its guard page is readable; poison it so an
	-- out-of-bounds read shows a stable byte instead of allocator zeros.
	local usedEnd = ffi.cast("uint8_t*", start) + bytes
	if usedEnd < guardAt then ffi.fill(usedEnd, guardAt - usedEnd, POISON) end
	allocated = allocated + 1
	logAllocation(start, bytes, typeName)
	return ffi.cast(element .. "*", ffi.cast("void*", start))
end

--- The array type an `ffi.new` argument names: the string itself, or the type a cached ctype
--- spells as `ctype<uint32_t [?]>`. A pipeline that keeps a `ffi.typeof` constructor for an
--- arena allocates with `ffi.new(ctor, n)`, so the guard sees those allocations too.
---@param ct ffi.ct* the type
---@return string?
local function arrayType(ct)
	if type(ct) == "string" then return ct end
	if type(ct) ~= "cdata" then return nil end
	return tostring(ct):match("^ctype<(.+)>$")
end

--- The replacement `ffi.new`: a variable array becomes a guarded pointer, everything else is the
--- library's own allocation.
---@param ct ffi.ct* the type
---@return unknown
local function newGuarded(ct, ...)
	if select("#", ...) <= 1 then
		local count = select("#", ...) == 0 and 0 or (select(1, ...))
		if type(count) == "number" then
			local typeName = arrayType(ct)
			if typeName ~= nil then
				local value = guarded(typeName, count)
				if value ~= nil then return value end
			end
		end
	end
	return original(ct, ...)
end

---@param opts { log: string }? a file to record each guarded allocation in
---@return nil
function guard.install(opts)
	if installed then return end
	logPath = opts and opts.log or nil
	installed = true
	ffi.new = newGuarded
end

---@return nil
function guard.restore()
	if not installed then return end
	installed = false
	ffi.new = original
end

--- Give the guarded mappings back. A test process runs more than one file, and the guarded
--- arrays are never freed by design; without this a suite under a fixed address-space limit
--- carries every earlier file's guard heap. Release only after the guarded values are dead.
---@return nil
function guard.release()
	for index = #regions, 1, -1 do
		local held = regions[index]
		unmapRegion(held.region, held.length)
		regions[index] = nil
	end
end

---@return integer how many arrays were allocated under the guard
function guard.count() return allocated end


return guard
