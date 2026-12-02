--[[
	Reading a type graph written by `serial.write`.

	A type entry allocates its arena row first and fills it after every entry exists, so a class
	holding itself and a shared child come back as one row. Nothing read from a file is ever loaded
	as code: the bytes are read by this module alone, so an entry somebody else wrote can be a
	wrong answer but not a running one.
]]

local arena = require("lye-doc.arena")
local format = require("lye-doc.serial.format")

local read = {}

--- The bytes a read moves over. The cursor is three locals in `read.read` rather than a table with
--- methods: a method call per byte made decoding a 1 MB declaration block most of a worker's setup,
--- and these are plain local calls the compiler can inline.

--- Read a graph written by `serial.write`, with the caller's own tables for the names it was given.
---@param text string
---@param known { tables: table<string, unknown> }?
---@return unknown? value
---@return string? err
function read.read(text, known)
	if type(text) ~= "string" or string.sub(text, 1, #format.MAGIC) ~= format.MAGIC then
		return nil, "serial: not an entry this reads"
	end
	local tables = (known and known.tables) or {}
	local count = #text
	local at = #format.MAGIC + 1
	local byteAt, sub = string.byte, string.sub

	---@return integer
	local function nextByte()
		if at > count then error("serial: ended early", 0) end
		local byte = byteAt(text, at)
		at = at + 1
		return byte
	end
	---@return integer
	local function varint()
		local value, shift = 0, 1
		while true do
			local byte = nextByte()
			value = value + (byte % 128) * shift
			if byte < 128 then return value end
			shift = shift * 128
		end
	end
	---@return string
	local function takeText()
		local length = varint()
		if at + length - 1 > count then error("serial: ended early", 0) end
		local part = sub(text, at, at + length - 1)
		at = at + length
		return part
	end
	---@param strings string[]
	---@return string|integer
	local function readKey(strings)
		if nextByte() == format.BY_INDEX then return varint() end
		local key = strings[varint()]
		if key == nil then error("serial: a key to nothing", 0) end
		return key
	end

	local called, value = pcall(function()
		local entryCount = varint()
		local strings = {}
		for position = 1, varint() do
			strings[position] = takeText()
		end

		local order, pending = {}, {}
		---@type { handle: lye.Type, snap: lye.doc.TypeSnapshot }[]
		local pendingTypes = {}
		for position = 1, entryCount do
			local kind = nextByte()
			if kind == format.SINGLETON then
				local name = strings[varint()]
				local held = format.SINGLETONS[name]
				if held == nil then error("serial: unknown singleton " .. tostring(name), 0) end
				order[position] = held
			elseif kind == format.KNOWN then
				local name = strings[varint()]
				local held = tables[name]
				if held == nil then error("serial: unknown table " .. tostring(name), 0) end
				order[position] = held
			else
				---@type lye.doc.TypeSnapshot
				local held = {}
				for _ = 1, varint() do
					local key = readKey(strings)
					local field = nextByte()
					if field == format.FALSE then
						held[key] = false
					elseif field == format.TRUE then
						held[key] = true
					elseif field == format.INTEGER then
						held[key] = varint()
					elseif field == format.NUMBER then
						held[key] = tonumber(takeText())
					elseif field == format.TEXT then
						held[key] = strings[varint()]
					else
						error("serial: unknown field kind " .. tostring(field), 0)
					end
				end
				for _ = 1, varint() do
					pending[#pending + 1] = { held, readKey(strings), varint() }
				end
				if kind == format.TYPE then
					-- The row exists before any reference to it is filled, so a type that holds
					-- itself resolves to its own handle.
					local row = held.kind
					if _G.type(row) ~= "number" or row == 0 then
						error("serial: unknown type kind " .. tostring(row), 0)
					end
					local handle = arena.global():newType(row)
					order[position] = handle
					pendingTypes[#pendingTypes + 1] = { handle = handle, snap = held }
				else
					order[position] = held
				end
			end
		end

		-- Every entry is there now, so a field can point at one that was written after it.
		for _, field in ipairs(pending) do
			local target = order[field[3]]
			if target == nil then error("serial: a reference to nothing", 0) end
			field[1][field[2]] = target
		end
		for _, pendingType in ipairs(pendingTypes) do
			arena.global():fill(pendingType.handle.id, pendingType.snap)
		end
		return order[1]
	end)
	if not called then return nil, value end
	return value
end

return read
