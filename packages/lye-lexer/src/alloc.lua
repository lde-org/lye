--[[
Explicit C-heap storage for long-lived FFI columns.

These arrays are outside LuaJIT's GC heap on purpose: the collector's estimate then
reflects Lua objects rather than the workspace's high-water column memory. Growth uses
`realloc`; callers refresh every cached typed pointer after growth and free columns from
their explicit owner.

`alloc.live` is every byte currently allocated here. `alloc.sinceCollect` is the net C
heap change since the last full collection; the batch governor counts part of it as GC
pressure for object-owned blocks whose finalizers cannot run until a collection.
]]

local ffi = require("ffi")

pcall(ffi.cdef, [[
	void *malloc(size_t size);
	void *realloc(void *pointer, size_t size);
	void free(void *pointer);
]])

local alloc = {
	live = 0,
	sinceCollect = 0,
}

---@param bytes integer
---@return ffi.ptr<unknown> raw
function alloc.malloc(bytes)
	if bytes <= 0 then bytes = 1 end
	local pointer = ffi.C.malloc(bytes)
	if pointer == nil then error("lye-lexer allocator: out of memory allocating " .. bytes .. " bytes", 2) end
	alloc.live = alloc.live + bytes
	alloc.sinceCollect = alloc.sinceCollect + bytes
	return pointer
end

---@param pointer ffi.ptr<unknown>?
---@param oldBytes integer
---@param bytes integer
---@return ffi.ptr<unknown> raw
function alloc.realloc(pointer, oldBytes, bytes)
	if oldBytes == nil or oldBytes < 0 then error("lye-lexer allocator: realloc needs the old byte size", 2) end
	if pointer == nil then
		if oldBytes ~= 0 then error("lye-lexer allocator: nil realloc with a non-zero old size", 2) end
		return alloc.malloc(bytes)
	end
	if bytes <= 0 then bytes = 1 end
	local grown = ffi.C.realloc(pointer, bytes)
	if grown == nil then error("lye-lexer allocator: out of memory growing to " .. bytes .. " bytes", 2) end
	local delta = bytes - oldBytes
	alloc.live = alloc.live + delta
	alloc.sinceCollect = alloc.sinceCollect + delta
	return grown
end

---@param pointer ffi.ptr<unknown>
---@param bytes integer
---@return nil
function alloc.free(pointer, bytes)
	if pointer == nil then return end
	if bytes == nil or bytes < 0 then error("lye-lexer allocator: free needs the allocated byte size", 2) end
	ffi.C.free(pointer)
	alloc.live = alloc.live - bytes
	alloc.sinceCollect = alloc.sinceCollect - bytes
end

---@param pointer ffi.ptr<unknown>
---@param offset integer
---@param bytes integer
---@return nil
function alloc.zero(pointer, offset, bytes)
	if bytes > 0 then ffi.fill(ffi.cast("uint8_t*", pointer) + offset, bytes) end
end



--- Free every pointer a box names and clear both its pointer and byte entries.
--- The box and the field list must be plain tables that never hold the sentinel or owner.
---@param box table<string, any>
---@param fields string[]
---@return nil
function alloc.releaseBox(box, fields)
	for _, name in ipairs(fields) do
		local pointer = box[name] --[[@as ffi.ptr<unknown>]]
		if pointer ~= nil then
			local bytes = box[name .. "Bytes"] --[[@as integer?]] or 0
			box[name] = nil
			box[name .. "Bytes"] = nil
			alloc.free(pointer, bytes)
		end
	end
end

--- A single GC owner for an arena family. The finalizer captures only the plain pointer
--- box and its fixed field list; it never captures the owner or the sentinel, so the
--- owner can hold the sentinel without making the pair unreachable.
---@param box table<string, any>
---@param fields string[]
---@return ffi.array<ffi.uint8_t> sentinel
function alloc.owner(box, fields)
	local sentinel = ffi.new("uint8_t[1]")
	ffi.gc(sentinel, function() alloc.releaseBox(box, fields) end)
	return sentinel
end

--- The governor calls this after a full collection: live arena bytes remain, but they no
--- longer count as unreachable object-owned garbage.
---@return nil
function alloc.afterCollect()
	alloc.sinceCollect = 0
end

return alloc
