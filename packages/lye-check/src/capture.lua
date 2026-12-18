--[[
	The narrowed type a nested body's upvalue holds at the closure that creates it.

	The enclosing body is checked first and records the type of every slot a nested function
	captures at each CLOSURE instruction (`Result.captureRow`/`captureValues`). This module reads
	that snapshot; there is no re-execution fallback. A body checked before snapshots existed, or
	a CLOSURE the parent never executed (dead code), has no row and contributes no captured type.
	A write that can reach the closure (including a later write in a loop) means the snapshot
	cannot hold, and so does a write from another closure. The editor workspace applies the same
	rule when it checks a body on demand.
]]

local ops = require("lye-lower.ops")
local run = require("lye-check.run")

local capture = {}

--- The block each instruction belongs to.
---@param ir lye.lower.Body
---@return table<integer, integer>
local function instructionBlocks(ir)
	local map = {}
	for block = 1, ir.blockCount do
		local held = ir.blocks[block]
		-- An empty block has `first == 0` and owns no instruction.
		if held.first ~= 0 then
			for at = held.first, held.last do map[at] = block end
		end
	end
	return map
end

--- The slots written by instructions that can reach the closure at `instruction`.
---@param ir lye.lower.Body
---@param instruction integer
---@param map table<integer, integer>
---@param localWrites integer[]? cached SETLOCAL instructions, scanned when omitted
---@return table<integer, boolean>
function capture.closureWrites(ir, instruction, map, localWrites)
	local blocks = ir.blocks
	local block = map[instruction]
	if block == nil then
		-- An instruction outside every block has no writes to walk.
		return {}
	end
	-- Blocks a path from the closure can reach: a write there runs after the closure exists
	-- (including a loop back edge into the closure's own block).
	local reverse, stack, top = {}, { block }, 1
	local forwardSelf = false
	while top > 0 do
		local current = stack[top]
		top = top - 1
		local row = blocks[current]
		for index = 0, (row.succLen or 0) - 1 do
			local nextBlock = ir.edges[ir.blockSucc[row.succStart + index]].to
			if nextBlock == block then forwardSelf = true end
			if not reverse[nextBlock] then
				reverse[nextBlock] = true
				top = top + 1
				stack[top] = nextBlock
			end
		end
	end
	if forwardSelf then reverse[block] = true end
	local writes = {}
	if localWrites == nil then
		for at = 1, ir.instrCount do
			if ir.op[at] == ops.OP_SETLOCAL then
				local atBlock = map[at]
				if (atBlock == block and (at > instruction or forwardSelf)) or (atBlock ~= block and reverse[atBlock]) then
					writes[ir.a[at]] = true
				end
			end
		end
		return writes
	end
	for index = 1, #localWrites do
		local at = localWrites[index]
		local atBlock = map[at]
		if (atBlock == block and (at > instruction or forwardSelf)) or (atBlock ~= block and reverse[atBlock]) then
			writes[ir.a[at]] = true
		end
	end
	return writes
end

--- The slot each declaration owns in this body.
---@param ir lye.lower.Body
---@return table<integer, integer>
local function declarationSlots(ir)
	local map = {}
	for slot = 1, ir.slotCount do
		local declaration = ir.slots[slot].decl
		if declaration ~= 0 and not map[declaration] then map[declaration] = slot end
	end
	return map
end

--- The CLOSURE instruction that creates the function starting at `start`.
---@param ir lye.lower.Body
---@param start integer
---@return integer
local function closureInstruction(ir, start)
	for at = 1, ir.instrCount do
		if ir.op[at] == ops.OP_CLOSURE and ir.closureStart[at] == start then return at end
	end
	return 0
end

--- Declarations another closure writes: their narrowing cannot be snapshotted.
---@param captures lye.skeleton.Capture[]
---@param parentFn integer
---@return table<integer, boolean>
local function capturesElsewhere(captures, parentFn)
	local map = {}
	for index = 1, #captures do
		local held = captures[index]
		for writeIndex = 1, #held.owners do
			if held.owners[writeIndex] ~= parentFn then
				map[held.declStart] = true
				break
			end
		end
	end
	return map
end

--- The narrowed upvalue types for a child body, or nil when no snapshot may be taken.
---@param parentRes lye.check.Result
---@param parentIr lye.lower.Body
---@param childIr lye.lower.Body
---@param parentFn integer
---@param childStart integer
---@param captures lye.skeleton.Capture[]
---@return integer[]?
function capture.upvalueTypes(parentRes, parentIr, childIr, parentFn, childStart, captures)
	if os.getenv("LYE_NO_CAPTURE") == "1" then return nil end
	if childIr.upvalueCount == 0 then return nil end
	local instruction = closureInstruction(parentIr, childStart)
	if instruction == 0 then return nil end
	local map = instructionBlocks(parentIr)
	-- A noescape callback runs before the creating callee returns. Its snapshot is the flow
	-- at the call instruction: a write after the closure, or a write from another closure, may
	-- run before or after that call, and only the call-point row is the flow the callback sees.
	-- Argument evaluation between the closure and the call is part of that row as well.
	local noescape = parentRes.noescapeClosures ~= nil
		and parentRes.noescapeClosures[instruction] == true
	-- Only a noescape callback at the call that creates a top-level child reads the chunk's flow;
	-- other children keep the signature's answer.
	if parentFn == 0 and not noescape then return nil end
	local at = instruction
	if noescape and parentRes.captureCall ~= nil then
		at = parentRes.captureCall[instruction] or instruction
	end
		local invalid = noescape and nil or capture.closureWrites(parentIr, instruction, map)
	local slots = declarationSlots(parentIr)
	local elsewhere = noescape and nil or capturesElsewhere(captures or {}, parentFn)
	local types = {}
	local found = false
	for up = 1, childIr.upvalueCount do
		local declaration = childIr.upvalues[up].decl
		local slot = slots[declaration] or 0
		if slot ~= 0 and (noescape or (not invalid[slot]
			and not elsewhere[childIr.upvalues[up].declStart])) then
			-- The parent's own check recorded the closure-point (or call-point) types; there is
			-- no fallback. A missing row means the parent never executed this instruction (dead
			-- code), where `slotTypeAt` also answered 0.
			local id, recorded = run.captureAt(parentRes, slot, at)
			if not recorded then id = 0 end
			if id ~= 0 then
				types[up] = id
				found = true
			end
		elseif noescape then
			-- The callback captures one of the parent body's own upvalues. Its guarded type is
			-- on the parent's upvalue column, recorded at the call row by declaration identity.
			local held = parentRes.captureUpvalues ~= nil and parentRes.captureUpvalues[at] or nil
			if held ~= nil then
				local declared = childIr.upvalues[up].decl
				local declStart = childIr.upvalues[up].declStart
				for index = 1, #held do
					local one = held[index]
					if one.decl == declared
						or (declStart ~= 0 and one.declStart == declStart) then
						if one.type ~= 0 then
							types[up] = one.type
							found = true
						end
						break
					end
				end
			end
		end
	end
	if not found then return nil end
	return types
end

--- The positive-length paths the parent recorded at a closure point, translated from the
--- parent's slot/upvalue roots to this child's upvalue-rooted path keys. A top-level chunk has
--- no capture types, but its flow facts still cross into a callback through this map.
---@param parentRes lye.check.Result
---@param parentIr lye.lower.Body
---@param childIr lye.lower.Body
---@param parentFn integer
---@param childStart integer
---@return table<integer, boolean>?
function capture.positivePaths(parentRes, parentIr, childIr, parentFn, childStart)
	if childIr.upvalueCount == 0 then return nil end
	local recorded = parentRes.positivePaths
	if recorded == nil then return nil end
	local instruction = closureInstruction(parentIr, childStart)
	if instruction == 0 then return nil end
	local list = recorded[instruction]
	if list == nil and parentRes.captureCall ~= nil then
		local call = parentRes.captureCall[instruction]
		if call ~= nil then list = recorded[call] end
	end
	if list == nil or #list == 0 then return nil end
	---@param decl integer
	---@param declStart integer
	---@return integer
	local function upvalueFor(decl, declStart)
		for up = 1, childIr.upvalueCount do
			local record = childIr.upvalues[up]
			if decl ~= 0 and record.decl == decl then return up end
			if declStart ~= 0 and record.declStart == declStart then return up end
		end
		return 0
	end
	local result
	for index = 1, #list do
		local path = list[index]
		local up = 0
		if path.rootUp then
			local record = path.root >= 1 and parentIr.upvalues[path.root] or nil
			if record ~= nil then up = upvalueFor(record.decl, record.declStart) end
		else
			local record = parentIr.slots[path.root]
			if record ~= nil then up = upvalueFor(record.decl, 0) end
		end
		if up ~= 0 then
			local key = 0x40000000 + up
			local fields = path.fields
			for field = 1, #fields do
				key = 0x80000000 + ((key * 31 + fields[field]) % 0x10000000)
			end
			if result == nil then result = {} end
			result[key] = true
		end
	end
	return result
end

return capture
