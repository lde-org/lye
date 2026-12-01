--[[
	One file's occurrences, packed: every name the file writes, sorted by the name's hash, with the
	places it writes it. This is the `occurrences` section a frozen record holds; it is read only
	while a query runs, so a workspace of packed records costs the store rather than the heap.

	Layout, little-endian:

		u32 magic, u32 version, u32 nameCount, u32 occurrenceCount
		nameCount  × u64 hash                 sorted, the id of a name is its position here
		nameCount  × { u32 first, u32 count, u32 offset, u32 length }
		occurrenceCount × { u32 name, u32 start, u32 stop, u8 flags }
		the names' text, which an occurrence's `length` addresses

	An occurrence is 16 bytes where a table was about 400: the index of a real workspace was 58 MB
	of tables for 2.3 MB of packed bytes.
]]

local bit = require("bit")
local ffi = require("ffi")
local rapidhash = require("rapidhash")
local lexer = require("lye-lexer")
local doc = require("lye-doc")
local KIND = lexer.KIND

local occurrences = {}

-- "LOCC", little-endian.
occurrences.MAGIC = 0x43434F4C
occurrences.VERSION = 1

-- The bits one occurrence's flags carry.
local FLAG = {
	field = 1, -- written after `.` or `:`
	colon = 2, -- written after `:`
	annotation = 4, -- written inside an annotation
	typeText = 8, -- written in the type part of an annotation
	declaration = 16, -- declares the name rather than reads it
	fieldTag = 32, -- the name or type word of an annotation's `---@field`
}
occurrences.FLAG = FLAG

-- One name a file writes: where its occurrences start and where its text is kept.
---@class lye.ffi.occurrenceName: ffi.cdata*
---@field first number the first occurrence of this name
---@field count number how many occurrences the name has
---@field offset number where the name's text starts in the record's text
---@field length number how many bytes the name's text is

-- One place a name is written.
---@class lye.ffi.occurrence: ffi.cdata*
---@field name number the name's id — its position in the record's name table
---@field start number
---@field stop number
---@field flags number the `FLAG` bits

pcall(ffi.cdef, [[
	struct lye_occurrence_name {
		uint32_t first;
		uint32_t count;
		uint32_t offset;
		uint32_t length;
	};
	struct lye_occurrence {
		uint32_t name;
		uint32_t start;
		uint32_t stop;
		uint8_t flags;
	};
]])

local NAME_BYTES = ffi.sizeof("struct lye_occurrence_name")
local OCCURRENCE_BYTES = ffi.sizeof("struct lye_occurrence")
local HEADER_BYTES = 16

--- Pack one file's occurrences: the names it writes, sorted by hash, and each name's occurrences
--- in the order the old per-file name table appended them — tokens first, then annotations.
---@param tokens lye.lexer.Tokens
---@param annotations lye.doc.Annotation[]
---@return string bytes the packed section
---@return string hashes the sorted 64-bit name hashes, one per name, for a name → files filter
function occurrences.encode(tokens, annotations)
	---@class lye.OccurrenceName
	---@field name string
	---@field hash ffi.cdata*
	---@field count integer
	---@field starts number[]
	---@field stops number[]
	---@field flags number[]

	---@type table<string, lye.OccurrenceName>
	local at = {}
	---@type lye.OccurrenceName[]
	local names = {}

	---@param name string
	---@param start integer
	---@param stop integer
	---@param flags integer
	local function add(name, start, stop, flags)
		local held = at[name]
		if not held then
			held = { name = name, hash = rapidhash.hash(name), count = 0, starts = {}, stops = {}, flags = {} }
			at[name] = held
			names[#names + 1] = held
		end
		local index = held.count + 1
		held.count = index
		held.starts[index] = start
		held.stops[index] = stop
		held.flags[index] = flags
	end

	local arena, texts = tokens.arena, tokens.texts
	local previous
	for index = 1, tokens.count do
		local token = arena[index]
		if token.kind == KIND.name then
			local flags = 0
			if previous == "." or previous == ":" then flags = bit.bor(flags, FLAG.field) end
			if previous == ":" then flags = bit.bor(flags, FLAG.colon) end
			if previous == "local" or previous == "const" or previous == "for" then
				flags = bit.bor(flags, FLAG.declaration)
			end
			add(texts[index], token.start, token.stop, flags)
		end
		if token.kind ~= KIND.comment then previous = texts[index] end
	end

	for _, annotation in ipairs(annotations or {}) do
		if annotation.name and annotation.nameStart then
			local flags = FLAG.annotation
			if annotation.tag == "class" or annotation.tag == "alias"
			or annotation.tag == "enum" or annotation.tag == "field" or annotation.tag == "param" then
				flags = bit.bor(flags, FLAG.declaration)
			end
			if annotation.tag == "field" then flags = bit.bor(flags, FLAG.fieldTag) end
			add(annotation.name, annotation.nameStart, annotation.nameStop or annotation.nameStart, flags)
		end
		local written, from = annotation.typeText, annotation.typeStart
		if written and from then
			-- A type word inside `---@field` belongs to that field for the readers this format was
			-- written for: a field search takes it and a plain one does not.
			local typeFlags = bit.bor(FLAG.annotation, FLAG.typeText)
			if annotation.tag == "field" then typeFlags = bit.bor(typeFlags, FLAG.fieldTag) end
			local at_ = 1
			while true do
				local first, last, word = written:find("([%a_][%w_]*)", at_)
				if not first or not last then break end
				add(word, from + first - 1, from + last - 1, typeFlags)
				at_ = last + 1
			end
		end
	end

	-- Lookups are a binary search over the hashes, so the names are stored in that order. Two
	-- distinct names that hash alike sort by their text to keep the record stable.
	table.sort(names, function(left, right)
		if left.hash ~= right.hash then return left.hash < right.hash end
		return left.name < right.name
	end)

	local nameCount = #names
	local occurrenceCount = 0
	local textBytes = 0
	for _, held in ipairs(names) do
		occurrenceCount += held.count
		textBytes += #held.name
	end

	local hashesAt = HEADER_BYTES
	local nameAt = hashesAt + nameCount * 8
	local occurrenceAt = nameAt + nameCount * NAME_BYTES
	local textAt = occurrenceAt + occurrenceCount * OCCURRENCE_BYTES
	local total = textAt + textBytes

	local buffer = ffi.new("uint8_t[?]", math.max(total, 1))
	local header = ffi.cast("uint32_t*", buffer)
	header[0] = occurrences.MAGIC
	header[1] = occurrences.VERSION
	header[2] = nameCount
	header[3] = occurrenceCount
	local hashTable = ffi.cast("uint64_t*", buffer + hashesAt)
	local nameTable = ffi.cast("struct lye_occurrence_name*", buffer + nameAt)
	local occurrenceTable = ffi.cast("struct lye_occurrence*", buffer + occurrenceAt)
	local textOffset = 0
	local occurrenceIndex = 0
	for index, held in ipairs(names) do
		hashTable[index - 1] = held.hash
		local entry = nameTable[index - 1]
		entry.first = occurrenceIndex
		entry.count = held.count
		entry.offset = textOffset
		entry.length = #held.name
		ffi.copy(buffer + textAt + textOffset, held.name, #held.name)
		textOffset += #held.name
		for at_ = 1, held.count do
			local occurrence = occurrenceTable[occurrenceIndex]
			occurrence.name = index - 1
			occurrence.start = held.starts[at_]
			occurrence.stop = held.stops[at_]
			occurrence.flags = held.flags[at_]
			occurrenceIndex += 1
		end
	end
	return ffi.string(buffer, total), ffi.string(buffer + hashesAt, nameCount * 8)
end

--- The section for a file, from its text alone. The indexer has the text; this lexes and parses
--- it so the section it stores is the one the query readers were written for.
---@param source string
---@return string bytes
function occurrences.encodeSource(source)
	local tokens = lexer.tokenize(source)
	local file = doc.parse(source, tokens)
	return (occurrences.encode(tokens, file.annotations))
end

--- A packed section, kept for the duration of a query. The blob holds the arrays; a field of it is
--- read through a pointer rather than decoded into tables.
---@class lye.Occurrences
---@field bytes string the bytes the pointers address, kept so they cannot be collected
---@field nameCount integer
---@field count integer
---@field hashes ffi.cdata* the sorted 64-bit name hashes
---@field names_ lye.ffi.occurrenceName*
---@field occurrences_ lye.ffi.occurrence*
---@field text ffi.cdata* where the name texts start
local Occurrences = {}
Occurrences.__index = Occurrences

--- Read a packed section, or nil when the bytes are not one this version wrote.
---@param bytes string
---@return lye.Occurrences?
function occurrences.open(bytes)
	if type(bytes) ~= "string" or #bytes < HEADER_BYTES then return nil end
	local base = ffi.cast("const uint8_t*", bytes)
	local header = ffi.cast("const uint32_t*", base)
	if tonumber(header[0]) ~= occurrences.MAGIC or tonumber(header[1]) ~= occurrences.VERSION then
		return nil
	end
	local nameCount = tonumber(header[2])
	local count = tonumber(header[3])
	local hashesAt = HEADER_BYTES
	local namesAt = hashesAt + nameCount * 8
	local occurrencesAt = namesAt + nameCount * NAME_BYTES
	local textAt = occurrencesAt + count * OCCURRENCE_BYTES
	if textAt > #bytes then return nil end
	return setmetatable({
		bytes = bytes,
		nameCount = nameCount,
		count = count,
		hashes = ffi.cast("const uint64_t*", base + hashesAt),
		names_ = ffi.cast("const struct lye_occurrence_name*", base + namesAt),
		occurrences_ = ffi.cast("const struct lye_occurrence*", base + occurrencesAt),
		text = base + textAt,
	}, Occurrences)
end

--- The first name whose hash is not below `hash`.
---@param hash ffi.cdata*
---@return integer
function Occurrences:lowerBound(hash)
	local low, high = 0, self.nameCount
	while low < high do
		local middle = math.floor((low + high) / 2)
		if self.hashes[middle] < hash then low = middle + 1 else high = middle end
	end
	return low
end

--- The name id of `text`, or nil when the file does not write it.
---@param text string
---@return integer?
function Occurrences:nameId(text)
	local hash = rapidhash.hash(text)
	local index = self:lowerBound(hash)
	while index < self.nameCount and self.hashes[index] == hash do
		local entry = self.names_[index]
		if entry.length == #text and ffi.string(self.text + entry.offset, entry.length) == text then
			return index
		end
		index += 1
	end
	return nil
end

--- Whether the file writes `text`.
---@param text string
---@return boolean
function Occurrences:has(text)
	return self:nameId(text) ~= nil
end

--- Whether the file writes a name of this hash, without decoding its text. The caller that has a
--- resident name → files map can skip a record whose hash list does not hold the name.
---@param hash ffi.cdata*
---@return boolean
function Occurrences:hasHash(hash)
	local index = self:lowerBound(hash)
	return index < self.nameCount and self.hashes[index] == hash
end

--- The name id of every name, in id order.
---@return string[]
function Occurrences:names()
	local out = {}
	for index = 0, self.nameCount - 1 do
		local entry = self.names_[index]
		out[#out + 1] = ffi.string(self.text + entry.offset, entry.length)
	end
	return out
end

--- The sorted 64-bit hashes of the names, as bytes. Copying them out is what a name → files
--- filter keeps; the section itself stays where the caller put it.
---@return string
function Occurrences:nameHashes()
	local at = ffi.cast("const uint8_t*", self.bytes) + HEADER_BYTES
	return ffi.string(at, self.nameCount * 8)
end

--- Every occurrence of a name id, as plain tables for the caller that reads them. The tables live
--- for the query; the section they come from can be dropped after it.
---@param id integer
---@return lye.WorkspaceOccurrence[]
function Occurrences:find(id)
	local out = {}
	if id < 0 or id >= self.nameCount then return out end
	local entry = self.names_[id]
	local first, count = tonumber(entry.first), tonumber(entry.count)
	for at_ = first, first + count - 1 do
		local occurrence = self.occurrences_[at_]
		local flags = tonumber(occurrence.flags)
		out[#out + 1] = {
			start = tonumber(occurrence.start),
			stop = tonumber(occurrence.stop),
			field = bit.band(flags, FLAG.field) ~= 0,
			colon = bit.band(flags, FLAG.colon) ~= 0,
			annotation = bit.band(flags, FLAG.annotation) ~= 0,
			typeText = bit.band(flags, FLAG.typeText) ~= 0,
			declaration = bit.band(flags, FLAG.declaration) ~= 0,
			fieldTag = bit.band(flags, FLAG.fieldTag) ~= 0,
		}
	end
	return out
end

--- Every occurrence of `text`.
---@param text string
---@return lye.WorkspaceOccurrence[]
function Occurrences:findName(text)
	local id = self:nameId(text)
	if not id then return {} end
	return self:find(id)
end

--- Whether a sorted name-hash list holds a hash. The list is a section's `nameHashes` bytes.
---@param hashes string
---@param hash ffi.cdata*
---@return boolean
function occurrences.hasHash(hashes, hash)
	local count = math.floor(#hashes / 8)
	if count == 0 then return false end
	local at = ffi.cast("const uint64_t*", hashes)
	local low, high = 0, count
	while low < high do
		local middle = math.floor((low + high) / 2)
		if at[middle] < hash then low = middle + 1 else high = middle end
	end
	return low < count and at[low] == hash
end

return occurrences
