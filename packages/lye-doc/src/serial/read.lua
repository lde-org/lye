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

--- A reader over the entry's bytes. The methods live on a shared table behind the cursor's
--- metatable, so the state is the three fields a read moves.
---@class lye.serial.Cursor
---@field bytes string
---@field at integer
---@field count integer
---@field byte fun(self: lye.serial.Cursor): integer
---@field varint fun(self: lye.serial.Cursor): integer
---@field take fun(self: lye.serial.Cursor, length: integer): string
---@field text fun(self: lye.serial.Cursor): string

---@param cursor lye.serial.Cursor
---@param strings string[]
local function readKey(cursor, strings)
	if cursor:byte() == format.BY_INDEX then return cursor:varint() end
	local key = strings[cursor:varint()]
	if key == nil then error("serial: a key to nothing", 0) end
	return key
end

--- A cursor over the bytes, which fails rather than reads past the end: an entry is a file
--- somebody else may have written, and a wrong one is an answer to ignore.
---@param bytes string
local function cursor(bytes)
	local state = { bytes = bytes, at = 1, count = #bytes }
	local methods = {}
	---@param self lye.serial.Cursor
	function methods.byte(self)
		if self.at > self.count then error("serial: ended early", 0) end
		local byte = string.byte(self.bytes, self.at)
		self.at = self.at + 1
		return byte
	end
	---@param self lye.serial.Cursor
	function methods.varint(self)
		local value, shift = 0, 1
		while true do
			local byte = self:byte()
			value = value + (byte % 128) * shift
			if byte < 128 then return value end
			shift = shift * 128
		end
	end
	---@param self lye.serial.Cursor
	---@param length integer
	function methods.take(self, length)
		if self.at + length - 1 > self.count then error("serial: ended early", 0) end
		local part = string.sub(self.bytes, self.at, self.at + length - 1)
		self.at = self.at + length
		return part
	end
	---@param self lye.serial.Cursor
	function methods.text(self)
		return self:take(self:varint())
	end
	return setmetatable(state, { __index = methods }) --[[@as lye.serial.Cursor]]
end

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
	local cursor = cursor(text)
	local called, value = pcall(function()
		cursor.at = #format.MAGIC + 1
		local count = cursor:varint()
		local strings = {}
		for position = 1, cursor:varint() do
			strings[position] = cursor:text()
		end

		local order, pending = {}, {}
		---@type { handle: lye.Type, snap: lye.doc.TypeSnapshot }[]
		local pendingTypes = {}
		for position = 1, count do
			local kind = cursor:byte()
			if kind == format.SINGLETON then
				local name = strings[cursor:varint()]
				local held = format.SINGLETONS[name]
				if held == nil then error("serial: unknown singleton " .. tostring(name), 0) end
				order[position] = held
			elseif kind == format.KNOWN then
				local name = strings[cursor:varint()]
				local held = tables[name]
				if held == nil then error("serial: unknown table " .. tostring(name), 0) end
				order[position] = held
			else
				---@type lye.doc.TypeSnapshot
				local held = {}
				for _ = 1, cursor:varint() do
					local key = readKey(cursor, strings)
					local field = cursor:byte()
					if field == format.FALSE then
						held[key] = false
					elseif field == format.TRUE then
						held[key] = true
					elseif field == format.INTEGER then
						held[key] = cursor:varint()
					elseif field == format.NUMBER then
						held[key] = tonumber(cursor:text())
					elseif field == format.TEXT then
						held[key] = strings[cursor:varint()]
					else
						error("serial: unknown field kind " .. tostring(field), 0)
					end
				end
				for _ = 1, cursor:varint() do
					pending[#pending + 1] = { held, readKey(cursor, strings), cursor:varint() }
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
