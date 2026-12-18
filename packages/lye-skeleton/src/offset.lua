--[[
	Lazy offsets for one skeleton.

	A record stores the position it had when the log was last compacted. An edit appends one
	`(base position, delta)` entry; a read adds the deltas of entries at or before the stored
	position. `update` therefore never walks the file, and compaction pays the walk once every
	OFFSET_COMPACT edits instead of once per keystroke.
]]

local ast = require("lye-parser.ast")
local KIND, STR = ast.KIND, ast.STR
local COLUMN = ast.COLUMN
local C_KIND, C_A, C_B, C_D = COLUMN.kind, COLUMN.a, COLUMN.b, COLUMN.d

local offset = {}
local OFFSET_COMPACT = 32
local functionKeys = { "start", "stop", "bodyStart", "bodyStop" }
local singleKeys = { "start" }
local cdefKeys = { "start", "stop" }
local captureKeys = { "declStart" }

--- Whether a write's base expression names a value imported through `require`: a call to
--- `require("...")` with a string argument, or a chain of fields and locals that reaches one.
--- `importWrites` is keyed by the module that call names.
---@param state lye.skeleton.State
---@param node integer
---@return boolean
function offset.importWriteBase(state, node)
	local tree = state.tree
	local depth = 0
	while node ~= 0 and depth < 8 do
		local kind = tree:columnAt(node, C_KIND)
		if kind == KIND.call then
			if tree:columnAt(node, C_B) ~= STR.require then return false end
			local args = tree:columnAt(node, C_D)
			if args == 0 or state.sliceLengths[args] < 1 then return false end
			local argument = state.ids[state.sliceHeads[args]]
			return tree:columnAt(argument, C_KIND) == KIND.string
		elseif kind == KIND.index then
			node = tree:columnAt(node, C_A)
		elseif kind == KIND.prefix then
			local declaration = state.declOf[node]
			if declaration == 0 then return false end
			local row = state.declarations[declaration]
			if not row or row.value == 0 then return false end
			node = row.value
		else
			return false
		end
		depth = depth + 1
	end
	return false
end

---@param skeleton lye.skeleton.Skeleton
---@param base integer
---@return integer
function offset.of(skeleton, base)
	local log = skeleton.offsetLog
	local count = skeleton.offsetCount
	if not log or count == 0 then return base end
	local current = base
	for index = 1, count do
		local entry = log[index] --[[@as { position: integer, delta: integer }]]
		if entry.position > base then break end
		current = current + entry.delta
	end
	return current
end

---@param skeleton lye.skeleton.Skeleton
---@param current integer
---@return integer
function offset.toBase(skeleton, current)
	local log = skeleton.offsetLog
	local count = skeleton.offsetCount
	if not log or count == 0 then return current end
	local acc = 0
	for index = 1, count do
		local entry = log[index] --[[@as { position: integer, delta: integer }]]
		local threshold = current - acc
		if entry.position > threshold then break end
		-- The current text [position, position + delta) was inserted at base `position`; it has
		-- no base coordinate of its own. Answering `threshold - delta` moves the undo's deletion
		-- before a sibling record and shifts that record's span.
		if entry.delta > 0 and threshold < entry.position + entry.delta then
			return entry.position
		end
		acc = acc + entry.delta
	end
	return current - acc
end

---@param record table<string, unknown>
---@param key string
---@return integer?
local function offsetIndex(record, key)
	local base = rawget(record, key .. "Base") --[[@as integer? ]]
	if base == nil then return nil end
	return offset.of(record.skeleton --[[@as lye.skeleton.Skeleton]], base)
end

local recordMeta = { __index = offsetIndex }

---@param skeleton lye.skeleton.Skeleton
---@param record table<string, unknown>
---@param keys string[]
---@return nil
function offset.stamp(skeleton, record, keys)
	for index = 1, #keys do
		local key = keys[index]
		local value = record[key]
		if value ~= nil then
			record[key .. "Base"] = value
			record[key] = nil
		end
	end
	record.skeleton = skeleton
	setmetatable(record, recordMeta)
end

---@param skeleton lye.skeleton.Skeleton
---@param record table<string, unknown>
---@param keys string[]
---@return nil
function offset.stampCurrent(skeleton, record, keys)
	for index = 1, #keys do
		local key = keys[index]
		local value = record[key]
		if value ~= nil then
			record[key .. "Base"] = offset.baseOf(skeleton, value --[[@as integer ]])
			record[key] = nil
		end
	end
	record.skeleton = skeleton
	setmetatable(record, recordMeta)
end

---@param record table<string, unknown>
---@param current integer
---@param key string
---@return nil
function offset.set(record, key, current)
	record[key .. "Base"] = offset.baseOf(record.skeleton --[[@as lye.skeleton.Skeleton]], current)
end

---@param skeleton lye.skeleton.Skeleton
---@return nil
function offset.stampSkeleton(skeleton)
	for _, record in ipairs(skeleton.functions) do offset.stamp(skeleton, record, functionKeys) end
	for _, record in ipairs(skeleton.tables) do offset.stamp(skeleton, record, singleKeys) end
	for _, record in ipairs(skeleton.requires) do offset.stamp(skeleton, record, singleKeys) end
	for _, record in ipairs(skeleton.globals) do offset.stamp(skeleton, record, singleKeys) end
	for _, record in ipairs(skeleton.cdefs) do offset.stamp(skeleton, record, cdefKeys) end
	for _, record in ipairs(skeleton.aliases) do offset.stamp(skeleton, record, cdefKeys) end
	for _, record in ipairs(skeleton.captures) do offset.stamp(skeleton, record, captureKeys) end
end

---@param skeleton lye.skeleton.Skeleton
local function compact(skeleton)
	local log = skeleton.offsetLog
	if not log or skeleton.offsetCount == 0 then return end
	---@param record table<string, unknown>
	---@param keys string[]
	local function apply(record, keys)
		for index = 1, #keys do
			local key = keys[index]
			local base = rawget(record, key .. "Base") --[[@as integer? ]]
			if base ~= nil then record[key .. "Base"] = offset.of(skeleton, base) end
		end
	end
	for _, record in ipairs(skeleton.functions) do apply(record, functionKeys) end
	for _, record in ipairs(skeleton.tables) do apply(record, singleKeys) end
	for _, record in ipairs(skeleton.requires) do apply(record, singleKeys) end
	for _, record in ipairs(skeleton.globals) do apply(record, singleKeys) end
	for _, record in ipairs(skeleton.cdefs) do apply(record, cdefKeys) end
	for _, record in ipairs(skeleton.aliases) do apply(record, cdefKeys) end
	for _, record in ipairs(skeleton.captures) do apply(record, captureKeys) end
	-- The module locals are packed into FFI columns: rebasing their slice rewrites the
	-- stored starts in place, which keeps the lazy read at one log scan per access.
	local store = skeleton.columns
	if store ~= nil and store.fileLocalTotal > 0 then
		local starts = store.fileLocalStart
		for slot = 0, store.fileLocalTotal - 1 do starts[slot] = offset.of(skeleton, starts[slot]) end
	end
	skeleton.offsetCount = 0
	skeleton.editCount = 0
	for index = 1, #log do log[index] = nil end
end

--- The base coordinate for a current position. A position inside text an insertion added has no
--- exact base: compact the log first, so every current position is a coordinate again. This is
--- the only current-to-base conversion a record stamp may use; `toBase` is the read-only inverse
--- and answers the insertion point for a position with no base.
---@param skeleton lye.skeleton.Skeleton
---@param current integer
---@return integer
function offset.baseOf(skeleton, current)
	local log = skeleton.offsetLog
	local count = skeleton.offsetCount
	if not log or count == 0 then return current end
	local acc = 0
	for index = 1, count do
		local entry = log[index] --[[@as { position: integer, delta: integer }]]
		local threshold = current - acc
		if entry.position > threshold then break end
		if entry.delta > 0 and threshold < entry.position + entry.delta then
			compact(skeleton)
			return current
		end
		acc = acc + entry.delta
	end
	return current - acc
end

---@param skeleton lye.skeleton.Skeleton
---@param position integer base coordinate
---@param delta integer
---@return nil
function offset.add(skeleton, position, delta)
	if delta == 0 then return end
	local log = skeleton.offsetLog
	local count = skeleton.offsetCount
	local at = count + 1
	for index = 1, count do
		local entry = log[index] --[[@as { position: integer, delta: integer }]]
		if entry.position == position then
			entry.delta = entry.delta + delta
			skeleton.editCount = (skeleton.editCount or 0) + 1
			if skeleton.editCount >= OFFSET_COMPACT then
				skeleton.editCount = 0
				compact(skeleton)
			end
			return
		end
		if entry.position > position then at = index; break end
	end
	for index = count, at, -1 do log[index + 1] = log[index] end
	log[at] = { position = position, delta = delta }
	skeleton.offsetCount = count + 1
	skeleton.editCount = (skeleton.editCount or 0) + 1
	if skeleton.editCount >= OFFSET_COMPACT then
		skeleton.editCount = 0
		compact(skeleton)
	end
end

--- The packed annotation span columns are current positions, not lazy bases: the scalar offset
--- log cannot reach them, so a patch shifts them with the records they belong to.
---@param store lye.skeleton.Columns?
---@param editStop integer
---@param delta integer
---@return nil
function offset.shiftAnnotationSpans(store, editStop, delta)
	if store == nil or delta == 0 then return end
	for _, column in ipairs({ store.annParamTypeStart, store.annParamTypeStop,
		store.annReturnSpanStart, store.annReturnSpanStop,
		store.annOverloadSpanStart, store.annOverloadSpanStop }) do
		local spans = column --[[@as table<integer, integer?> ]]
		for key, value in pairs(spans) do
			local at = value --[[@as integer? ]]
			if at ~= nil and at > editStop then spans[key] = at + delta end
		end
	end
end

return offset

