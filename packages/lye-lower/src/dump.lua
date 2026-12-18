--[[
	A readable rendering of one lowered body: slots, bindings, upvalues, aliases, children, the
	flat instruction stream, blocks in RPO, every edge with its facts, and loops.

	This is output only. Numbers are formatted for a reader, never parsed back.
]]

local buffer = require("string.buffer")
local ops = require("lye-lower.ops")

local dump = {}

---@param body lye.lower.Body
---@param value integer
---@return string
local function nameOf(body, value)
	if value == 0 then return "" end
	return body.text[value] or ("#" .. value)
end

---@param body lye.lower.Body
---@param slot integer
---@return string
local function slotText(body, slot)
	if slot == 0 then return "-" end
	local held = body.slots[slot]
	local name = held and held.name or 0
	if name ~= 0 then return "s" .. slot .. "(" .. nameOf(body, name) .. ")" end
	return "s" .. slot
end

---@param body lye.lower.Body
---@param slot integer
---@param field integer
---@return string
local function refText(body, slot, field)
	if field == 0 then return slotText(body, slot) end
	return slotText(body, slot) .. "." .. nameOf(body, field)
end

---@param body lye.lower.Body
---@param index integer
---@return string
local function constantText(body, index)
	if index == 0 then return "k0" end
	local kind = body.constKind[index]
	local name = ops.CONSTANT_NAMES[kind] or "?"
	if kind == ops.K_NUMBER then
		return string.format("k%d(%s %s)", index, name, string.format("%.14g", body.constNumber[index]))
	end
	if kind == ops.K_STRING then
		return string.format("k%d(%s %q)", index, name, nameOf(body, body.constString[index]))
	end
	if kind == ops.K_RAW then
		return string.format("k%d(%s %s)", index, name, nameOf(body, body.constText[index]))
	end
	return string.format("k%d(%s)", index, name)
end

---@param body lye.lower.Body
---@param word integer
---@return integer
---@return integer
local function listRange(body, word)
	if word & ops.LIST_OVERFLOW ~= 0 then
		local index = word & 0x7FFFFFFF
		return body.overflowStart[index], body.overflowLen[index]
	end
	return math.floor(word / 256), word % 256
end

---@param body lye.lower.Body
---@param word integer
---@return string
local function operandText(body, word)
	if word == 0 then return "[]" end
	local start, length = listRange(body, word)
	local parts = {}
	for offset = 0, length - 1 do
		local entry = body.operands[start + offset]
		if entry == ops.ENTRY_VARARG then
			parts[#parts + 1] = "..."
		elseif entry >= ops.ENTRY_MULTI then
			parts[#parts + 1] = slotText(body, entry - ops.ENTRY_MULTI) .. ".."
		else
			parts[#parts + 1] = slotText(body, entry)
		end
	end
	return "[" .. table.concat(parts, ",") .. "]"
end

---@param body lye.lower.Body
---@param word integer
---@return string
local function argMapText(body, word)
	if word == 0 then return "" end
	local start, length = listRange(body, word)
	local parts = {}
	for offset = 0, length - 2, 2 do
		parts[#parts + 1] = string.format("n%d:%d", body.operands[start + offset],
			body.operands[start + offset + 1])
	end
	return " args=[" .. table.concat(parts, ",") .. "]"
end

---@param body lye.lower.Body
---@param index integer
---@return string
local function factText(body, index)
	local fact = body.facts[index]
	local kind = ops.FACT_NAMES[fact.kind] or "?"
	local slot = fact.slot
	local field = fact.field
	local value = fact.value
	if kind == "typeeq" or kind == "typene" then
		return string.format("%s %s=%q", kind, refText(body, slot, field), nameOf(body, value))
	end
	if kind == "literal" or kind == "neliteral" then
		return string.format("%s %s=%s", kind, refText(body, slot, field), constantText(body, value))
	end
	if kind == "fieldeq" or kind == "fieldne" then
		return string.format("%s %s.%s=%s", kind, slotText(body, slot), nameOf(body, field),
			constantText(body, value))
	end
	if kind == "pred" then
		return string.format("pred %s i%d arg=%d", slotText(body, slot), fact.aux, value)
	end
	if kind == "platform" then
		local op = fact.aux == 1 and "~=" or "=="
		return string.format("platform %s%s%q", nameOf(body, field), op, nameOf(body, value))
	end
	return string.format("%s %s", kind, refText(body, slot, field))
end

---@param body lye.lower.Body
---@param start integer
---@param length integer
---@return string
local function factsText(body, start, length)
	if length == 0 then return "" end
	local parts = {}
	for index = 0, length - 1 do parts[#parts + 1] = factText(body, start + index) end
	return table.concat(parts, ", ")
end

---@param body lye.lower.Body
---@param index integer
---@return string
local function instructionText(body, index)
	local op = body.op[index]
	local name = ops.OP_NAMES[op] or "?"
	local dst = body.dst[index]
	local a = body.a[index]
	local b = body.b[index]
	local c = body.c[index]
	local held = body.decl[index]
	local instrFlags = body.instrFlags[index]
	local text
	if op == ops.OP_CONST then
		text = string.format("%s <- %s", slotText(body, dst), constantText(body, a))
	elseif op == ops.OP_MOVE then
		text = string.format("%s <- %s", slotText(body, dst), slotText(body, a))
	elseif op == ops.OP_GETLOCAL then
		text = string.format("%s <- %s", slotText(body, dst), slotText(body, a))
	elseif op == ops.OP_SETLOCAL then
		text = string.format("%s <- %s", slotText(body, a), slotText(body, b))
	elseif op == ops.OP_GETUPVALUE then
		text = string.format("%s <- u%d d%d", slotText(body, dst), a, held)
	elseif op == ops.OP_SETUPVALUE then
		text = string.format("u%d d%d <- %s", a, held, slotText(body, b))
	elseif op == ops.OP_GETGLOBAL then
		text = string.format("%s <- global %s", slotText(body, dst), nameOf(body, a))
	elseif op == ops.OP_SETGLOBAL then
		text = string.format("global %s <- %s", nameOf(body, a), slotText(body, b))
	elseif op == ops.OP_GETFIELD then
		text = string.format("%s <- %s.%s", slotText(body, dst), slotText(body, a), nameOf(body, b))
		if c ~= 0 then text = text .. string.format(" pseudo=s%d", c) end
		if instrFlags & ops.INSTR_SAFE ~= 0 then text = text .. " safe" end
	elseif op == ops.OP_SETFIELD then
		text = string.format("%s.%s <- %s", slotText(body, a), nameOf(body, b), slotText(body, c))
	elseif op == ops.OP_GETINDEX then
		text = string.format("%s <- %s[%s]", slotText(body, dst), slotText(body, a), slotText(body, b))
		if instrFlags & ops.INSTR_SAFE ~= 0 then text = text .. " safe" end
	elseif op == ops.OP_SETINDEX then
		text = string.format("%s[%s] <- %s", slotText(body, a), slotText(body, b), slotText(body, c))
	elseif op == ops.OP_SELF then
		text = string.format("%s,%s <- %s:%s", slotText(body, dst), slotText(body, c),
			slotText(body, a), nameOf(body, b))
	elseif op == ops.OP_CALL or op == ops.OP_CALLM then
		local count = math.floor(c / 4)
		local callFlags = ""
		if c & ops.CALL_METHOD ~= 0 then callFlags = callFlags .. " method" end
		if c & ops.CALL_STATEMENT ~= 0 then callFlags = callFlags .. " stmt" end
		if instrFlags & ops.INSTR_SAFE ~= 0 then callFlags = callFlags .. " safe" end
		text = string.format("%s <- %s%s result=%d%s%s", slotText(body, dst), slotText(body, a),
			operandText(body, b), count, callFlags, argMapText(body, body.argMap[index]))
	elseif op == ops.OP_VARARG then
		text = string.format("%s.. count=%d", slotText(body, dst), c)
	elseif op == ops.OP_RETURN then
		text = operandText(body, a)
		if c ~= 0 then text = text .. " multi" end
	elseif op == ops.OP_NEWTABLE then
		text = string.format("%s array=%d hash=%d", slotText(body, dst), a, b)
		if c & ops.TABLE_METATABLE ~= 0 then text = text .. " metatable" end
	elseif op == ops.OP_TABLEELEM then
		if c >= ops.ENTRY_MULTI then
			text = string.format("%s[multi] <- %s..", slotText(body, a), slotText(body, c - ops.ENTRY_MULTI))
		else
			text = string.format("%s[%d] <- %s", slotText(body, a), c, slotText(body, b))
		end
	elseif op == ops.OP_TABLENAME then
		text = string.format("%s.%s <- %s", slotText(body, a), nameOf(body, b), slotText(body, c))
	elseif op == ops.OP_TABLEKEY then
		text = string.format("%s[%s] <- %s", slotText(body, a), slotText(body, b), slotText(body, c))
	elseif op == ops.OP_CLOSURE then
		text = string.format("%s <- closure fn=%d flags=%d call=i%d", slotText(body, dst), c, b,
			body.callOf[index])
	elseif op == ops.OP_ARITH or op == ops.OP_COMPARE then
		text = string.format("%s <- %s %s %s", slotText(body, dst), slotText(body, b),
			nameOf(body, a), slotText(body, c))
	elseif op == ops.OP_UNARY then
		local operator = nameOf(body, a)
		local separator = operator:match("^%a") and " " or ""
		text = string.format("%s <- %s%s%s", slotText(body, dst), operator, separator,
			slotText(body, b))
	elseif op == ops.OP_BRANCH then
		text = "if " .. slotText(body, a)
	elseif op == ops.OP_JUMP then
		text = "to b" .. a
	elseif op == ops.OP_FORINIT then
		text = string.format("%s <- %s,%s,%s", slotText(body, dst), slotText(body, a),
			slotText(body, b), slotText(body, c))
	elseif op == ops.OP_FORSTEP then
		text = string.format("%s += %s (%s)", slotText(body, a), slotText(body, c), slotText(body, b))
	elseif op == ops.OP_GITER then
		text = "iterate " .. slotText(body, a)
	elseif op == ops.OP_INVALIDATE then
		text = "invalidate " .. operandText(body, b)
	else
		text = string.format("d=%d a=%d b=%d c=%d", dst, a, b, c)
	end
	return string.format("%5d %-9s %-52s [n%d]", index, name, text, body.node[index])
end

---@param body lye.lower.Body
---@param buffer lye.lower.DumpBuffer
---@return nil
local function dumpSlots(body, buffer)
	buffer:putf("slots: localHigh=%d count=%d\n", body.localHigh, body.slotCount)
	for index = 1, body.slotCount do
		local held = body.slots[index]
		local flags = held.flags
		local mark = ""
		if flags & ops.SLOT_TEMP ~= 0 then mark = mark .. " temp" end
		if flags & ops.SLOT_JOINTEMP ~= 0 then mark = mark .. " jointemp" end
		if flags & ops.SLOT_PARAM ~= 0 then mark = mark .. " param" end
		if flags & ops.SLOT_CONST ~= 0 then mark = mark .. " const" end
		if flags & ops.SLOT_LOOP ~= 0 then mark = mark .. " loop" end
		if flags & ops.SLOT_CAPTURED ~= 0 then mark = mark .. " captured" end
		if flags & ops.SLOT_FIELDREF ~= 0 then
			mark = mark .. string.format(" fieldref(base=%d,name=%s)", held.fieldBase,
				nameOf(body, held.fieldName))
		end
		buffer:putf("  s%d %q%s [%d,%d] node=%d decl=%d", index, nameOf(body, held.name), mark,
			held.start, held.stop, held.node, held.decl)
		if held.annot ~= 0 then buffer:putf(" ann=%q", nameOf(body, held.annot)) end
		buffer:put("\n")
	end
	buffer:put("bindings:\n")
	for index = 1, body.bindingCount do
		local held = body.bindings[index]
		buffer:putf("  b%d %q slot=%d [%d,%d] node=%d decl=%d flags=%d\n", index,
			nameOf(body, held.name), held.slot, held.first, held.last, held.node, held.decl,
			held.flags)
	end
end

---@param body lye.lower.Body
---@param buffer lye.lower.DumpBuffer
---@return nil
local function dumpUpvalues(body, buffer)
	buffer:put("upvalues:\n")
	for index = 1, body.upvalueCount do
		local held = body.upvalues[index]
		local mode = ""
		if held.flags & ops.UP_READ ~= 0 then mode = mode .. "r" end
		if held.flags & ops.UP_WRITE ~= 0 then mode = mode .. "w" end
		buffer:putf("  u%d decl=%d start=%d depth=%d %s\n", index, held.decl, held.declStart,
			held.depth, mode)
	end
end

---@param body lye.lower.Body
---@param buffer lye.lower.DumpBuffer
---@return nil
local function dumpAliases(body, buffer)
	buffer:put("aliases:\n")
	for index = 1, body.aliasCount do
		local held = body.aliases[index]
		buffer:putf("  a%d slot=%d instr=%d true=[%s] false=[%s]\n", index, held.slot,
			held.instr, factsText(body, held.trueStart, held.trueLen),
			factsText(body, held.falseStart, held.falseLen))
	end
end

---@param body lye.lower.Body
---@param buffer lye.lower.DumpBuffer
---@return nil
local function dumpChildren(body, buffer)
	buffer:put("children:\n")
	for index = 1, body.childCount do
		local held = body.children[index]
		buffer:putf("  fn=%d span=%d..%d closure=i%d\n", held.node, held.start, held.stop,
			held.instr)
	end
end

---@class lye.lower.DumpBuffer
---@field put fun(self: lye.lower.DumpBuffer, text: string): lye.lower.DumpBuffer
---@field putf fun(self: lye.lower.DumpBuffer, format: string, ...: integer|string): lye.lower.DumpBuffer
---@field tostring fun(self: lye.lower.DumpBuffer): string

---@param body lye.lower.Body
---@return string
function dump.body(body)
	---@type lye.lower.DumpBuffer
	local out = buffer.new()
	out:putf("body %d %s node=%d span=%d..%d localHigh=%d instructions=%d blocks=%d\n",
		body.index or 0, body.kind, body.fnNode, body.spanStart, body.spanStop, body.localHigh,
		body.instrCount, body.blockCount)
	dumpSlots(body, out)
	dumpUpvalues(body, out)
	dumpAliases(body, out)
	dumpChildren(body, out)
	out:put("instructions:\n")
	for index = 1, body.instrCount do
		out:put(instructionText(body, index))
		out:put("\n")
	end
	out:put("blocks:\n")
	for index = 1, body.blockCount do
		local held = body.blocks[index]
		local flags = ""
		if held.flags & ops.BLOCK_ENV ~= 0 then flags = flags .. " env" end
		if held.flags & ops.BLOCK_LOOP_HEADER ~= 0 then flags = flags .. " loop" end
		if held.flags & ops.BLOCK_JOIN ~= 0 then flags = flags .. " join" end
		if held.flags & ops.BLOCK_UNREACHABLE_BY_CONST ~= 0 then flags = flags .. " dead" end
		out:putf("  b%d [%d,%d] liveTop=%d loopEnd=%d%s succs:", index, held.first, held.last,
			held.liveTop, held.loopEnd, flags)
		for at = 0, held.succLen - 1 do
			local edge = body.edges[body.blockSucc[held.succStart + at]]
			out:putf(" b%d/%s", edge.to, ops.EDGE_NAMES[edge.kind])
		end
		out:put(" preds:")
		for at = 0, held.predLen - 1 do
			local edge = body.edges[body.blockPred[held.predStart + at]]
			out:putf(" b%d", edge.from)
		end
		if held.first == 0 then out:put(" unreachable") end
		out:put("\n")
	end
	out:put("edges:\n")
	for index = 1, body.edgeCount do
		local edge = body.edges[index]
		out:putf("  b%d -> b%d %s i%d", edge.from, edge.to, ops.EDGE_NAMES[edge.kind], edge.instr)
		local facts = factsText(body, edge.factStart, edge.factLen)
		if facts ~= "" then out:putf(" facts: %s", facts) end
		out:put("\n")
	end
	out:put("loops:\n")
	for index = 1, body.loopCount do
		local held = body.loops[index]
		out:putf("  l%d kind=%d node=%d header=b%d exit=b%d end=b%d latches:", index, held.kind,
			held.node, held.header, held.exit, body.blocks[held.header].loopEnd)
		for at = 0, held.latchLen - 1 do
			out:putf(" b%d", body.latches[held.latchStart + at])
		end
		out:put("\n")
	end
	return out:tostring()
end

return dump
