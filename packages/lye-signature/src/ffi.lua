--[[
	The FFI dialect's signature contribution: CDEF declarations and the classes `ffi.*` builds.
	README.md "LuaJIT and FFI" describes the behaviour. This is deliberately small: it never touches
	the kernel or the checker.
]]

local cdef = require("lye-cdef")
local skeleton = require("lye-skeleton")
local columns = require("lye-skeleton.columns")
local skelHash = require("lye-skeleton.hash")
local lexer = require("lye-lexer")
local fs = require("fs")
local resolver = require("lye-resolve")
local Parser = require("lye-parser")
local types = require("lye-types")
local ast = require("lye-parser.ast")
local signatureState = require("lye-signature.state")

-- `fs` matches a glob against a path spelled with the platform's separator and leaves the
-- separator in the pattern as written, so `**/*.lua` matches nothing on Windows.
local LUA_GLOB = "**" .. string.sub(package.config, 1, 1) .. "*.lua"

---@class lye.sig.FfiApi
local ffi = {}

--- The `ffi.*` calls the dialect types, and the order the checker probes them in.
ffi.callOrder = { "new", "cast", "typeof", "metatype", "load" }
---@type table<string, boolean>
ffi.callNames = {}
for index = 1, #ffi.callOrder do ffi.callNames[ffi.callOrder[index]] = true end

--- The escapes a Lua short string carries. A cdef written as `"struct t {\n};"` is the two lines
--- the writer meant, not one line with a literal backslash and an `n`.
local SHORT_ESCAPES = {
	n = "\n", t = "\t", r = "\r", a = "\a", b = "\b", f = "\f", v = "\v",
	["\\"] = "\\", ['"'] = '"', ["'"] = "'",
}

--- Decode a Lua short string. Returns the decoded text plus, for each decoded byte, the raw
--- source range it came from: diagnostics are reported in the source, and an escape is longer
--- there than the byte it decodes to.
---@param text string
---@return string decoded
---@return integer[] rawStarts
---@return integer[] rawStops
local function unescapeShort(text)
	local out, starts, stops = {}, {}, {}
	local index, length, outIndex = 1, #text, 0
	while index <= length do
		local char = text:sub(index, index)
		if char ~= "\\" then
			outIndex += 1
			out[outIndex] = char
			starts[outIndex] = index
			stops[outIndex] = index
			index += 1
		else
			local digits = text:match("^(%d%d?%d?)", index + 1)
			local nextChar = text:sub(index + 1, index + 1)
			if digits then
				local value = tonumber(digits)
				local last = index + #digits
				if value ~= nil and value <= 255 then
					outIndex += 1
					out[outIndex] = string.char(value)
					starts[outIndex] = index
					stops[outIndex] = last
				else
					-- The old decoder dropped the backslash and kept the digits for an
					-- out-of-range escape; keep that, one mapped byte per digit.
					for digitIndex = 1, #digits do
						outIndex += 1
						out[outIndex] = digits:sub(digitIndex, digitIndex)
						starts[outIndex] = index + digitIndex
						stops[outIndex] = index + digitIndex
					end
				end
				index = last + 1
			elseif nextChar == "x" and text:sub(index + 2, index + 3):match("^%x%x$") then
				outIndex += 1
				out[outIndex] = string.char(tonumber(text:sub(index + 2, index + 3), 16))
				starts[outIndex] = index
				stops[outIndex] = index + 3
				index += 4
			elseif nextChar ~= "" then
				outIndex += 1
				out[outIndex] = SHORT_ESCAPES[nextChar] or nextChar
				starts[outIndex] = index
				stops[outIndex] = index + 1
				index += 2
			else
				outIndex += 1
				out[outIndex] = "\\"
				starts[outIndex] = index
				stops[outIndex] = index
				index += 1
			end
		end
	end
	return table.concat(out), starts, stops
end

--- The text a `ffi.cdef` literal carries, with the offsets that map the decoded text back to the
--- raw literal: a short string's escapes (per byte) and a long string's opener plus the leading
--- newline Lua ignores.
---@param text string
---@return string body
---@return integer[]? rawStarts
---@return integer[]? rawStops
---@return integer skip bytes from the literal's first byte to the body's first decoded byte
local function blockText(text)
	local opener, level, rest = text:match("^(%[(=*)%[)(.*)$")
	local close = opener ~= nil and level ~= nil and ("]" .. level .. "]") or nil
	local body
	if close ~= nil and rest ~= nil and rest:sub(-#close) == close then
		body = rest:sub(1, #rest - #close)
	end
	if body ~= nil and opener ~= nil then
		local skip = #opener
		-- Lua ignores one newline immediately after a long bracket's opener.
		if body:sub(1, 1) == "\n" or body:sub(1, 1) == "\r" then
			local first = body:sub(1, 1)
			local second = body:sub(2, 2)
			skip = skip + 1
			if (second == "\n" or second == "\r") and second ~= first then
				body = body:sub(3)
				skip = skip + 1
			else
				body = body:sub(2)
			end
		end
		return body, nil, nil, skip
	end
	local quoted = text:match('^"(.*)"$') or text:match("^'(.*)'$")
	if quoted then
		local decoded, starts, stops = unescapeShort(quoted)
		return decoded, starts, stops, 1
	end
	return text, nil, nil, 0
end

--- A type the strict parser can size, from the tolerant namespace another block built. The
--- strict parser only needs sizes and completeness; an unknown scalar is four bytes wide, which
--- can only hide a size error, never invent one.
---@param type lye.cdef.Type
---@return lye.sig.RelaxedType
local function relaxedType(type)
	local kind = type.kind
	if kind == "struct" or kind == "union" then
		return { kind = "struct", union = kind == "union", size = type.incomplete and nil or 1,
			align = 0, fields = {}, name = type.name }
	elseif kind == "enum" then
		return { kind = "enum", size = type.incomplete and nil or 4, align = 2, name = type.name }
	elseif kind == "pointer" then
		return { kind = "pointer", size = 8, align = 3, target = relaxedType(type.target or {}) }
	elseif kind == "array" then
		local elem = relaxedType(type.target or {})
		local length = type.length
		return { kind = "array", elem = elem, length = length, vla = length == nil,
			size = length ~= nil and elem.size and length * elem.size or nil, align = elem.align }
	elseif kind == "function" then
		return { kind = "function", size = nil, align = 0 }
	elseif kind == "void" then
		return { kind = "void", size = nil, align = 0 }
	end
	local name = type.name or ""
	local size = 4
	local sizes = {
		char = 1, ["signed char"] = 1, ["unsigned char"] = 1, short = 2, ["short int"] = 2,
		["unsigned short"] = 2, int = 4, ["unsigned int"] = 4, ["unsigned"] = 4,
		long = 8, ["long int"] = 8, ["unsigned long"] = 8, ["long long"] = 8,
		["unsigned long long"] = 8, float = 4, double = 8, ["long double"] = 16, bool = 1,
		_Bool = 1, size_t = 8, ssize_t = 8, ptrdiff_t = 8, intptr_t = 8, uintptr_t = 8,
		wchar_t = 4, int8_t = 1, int16_t = 2, int32_t = 4, int64_t = 8, int128_t = 16,
		uint8_t = 1, uint16_t = 2, uint32_t = 4, uint64_t = 8, uint128_t = 16,
	}
	size = sizes[name] or 4
	local align = 0
	local value = size
	while value > 1 do value = math.floor(value / 2); align = align + 1 end
	return { kind = "num", size = size, align = align, unsigned = name:match("^u") ~= nil }
end

--- One block's declarations, as the workspace cdef index stores them. `names` maps a typedef to
--- the relaxed type the strict reader sizes with; `constants` maps an enum/static constant to its
--- value; `tags` maps a tag name to its kind and completeness. This is the declared set the
--- invalidation compares.
---@class lye.sig.CdefSummary
---@field names table<string, lye.sig.RelaxedType>
---@field constants table<string, { value: integer, unsigned: boolean }>
---@field tags table<string, { kind: string, union: boolean, complete: boolean, size: integer?, align: integer, vla: boolean }>

---@param namespace lye.cdef.Namespace
---@return lye.sig.CdefSummary
local function summaryOfNamespace(namespace)
	local summary = { names = {}, constants = {}, tags = {} }
	for name, type in pairs(namespace.types or {}) do
		if type.kind == "typedef" then summary.names[name] = relaxedType(type) end
	end
	for name, value in pairs(namespace.constants or {}) do
		summary.constants[name] = { value = value % 0x100000000, unsigned = value >= 0x80000000 }
	end
	for _, tag in pairs(namespace.tags or {}) do
		local name = tag.name
		if name ~= nil then
			local complete = not tag.incomplete
			summary.tags[name] = {
				kind = tag.kind == "union" and "struct" or tag.kind,
				union = tag.kind == "union",
				complete = complete,
				size = complete and (tag.kind == "enum" and 4 or 1) or nil,
				align = tag.kind == "enum" and 2 or 0,
				vla = tag.vla or false,
			}
		end
	end
	return summary
end

---@type table<string, lye.sig.CdefSummary>
local summaryCache = {}

--- Generated `---@class`/`---@alias` sources for the same cdef namespace are the same skeleton
--- in every workspace, so the build is reused the way source skeletons are shared by persist.
---@type table<string, lye.skeleton.Skeleton>
local cdefSkeletonCache = {}

---@param literal string
---@return lye.sig.CdefSummary
local function summarizeLiteral(literal)
	local held = summaryCache[literal]
	if held ~= nil then return held end
	local text = blockText(literal)
	local ok, namespace = pcall(cdef.parse, text)
	if not ok or namespace == nil then
		held = { names = {}, constants = {}, tags = {} }
	else
		held = summaryOfNamespace(namespace)
	end
	summaryCache[literal] = held
	return held
end

--- The raw literal of every block a file carries, or nil when its text is not available (a packed
--- dependency). `skeleton.cdefs` holds the spans; a loaded file stores the literals themselves.
---@param record lye.sig.File?
---@return string[]?
local function blocksOf(record)
	if record == nil or record.skeleton == nil then return nil end
	local spans = record.skeleton.cdefs
	if spans == nil or #spans == 0 then return {} end
	local held = record.cdefBlocks
	if held ~= nil then return held end
	local text = record.text
	if text == nil then return nil end
	local blocks = {}
	for index = 1, #spans do blocks[index] = text:sub(spans[index].start, spans[index].stop) end
	return blocks
end

---@param blocks string[]
---@return lye.sig.CdefSummary[]
local function summarizeBlocks(blocks)
	local summaries = {}
	for index = 1, #blocks do summaries[index] = summarizeLiteral(blocks[index]) end
	return summaries
end

---@param a string[]?
---@param b string[]?
---@return boolean
local function sameBlocks(a, b)
	if a == nil or b == nil then return false end
	if #a ~= #b then return false end
	for index = 1, #a do
		if a[index] ~= b[index] then return false end
	end
	return true
end


-- ---------------------------------------------------------------------------
-- The workspace cdef-name index and its one discovery walk

---@param ws lye.sig.Workspace
---@return lye.sig.CdefIndex
local function indexOf(ws)
	local index = ws.cdefIndex
	if index == nil then
		index = { byPath = {}, aggregate = nil, dirty = false, scanned = false }
		ws.cdefIndex = index
	end
	return index
end

---@param type lye.sig.RelaxedType?
---@return string
local function encodeType(type)
	if type == nil then return "x" end
	local kind = type.kind
	if kind == "num" then
		return "n" .. tostring(type.size or "x") .. "," .. tostring(type.align or 0) .. ","
			.. (type.unsigned and "1" or "0") .. "," .. (type.fp and "1" or "0")
	elseif kind == "struct" then
		return "s" .. tostring(type.size or "x") .. "," .. (type.union and "1" or "0")
	elseif kind == "enum" then
		return "e" .. tostring(type.size or "x")
	elseif kind == "pointer" then
		return "p" .. (type.ref and "1" or "0") .. "(" .. encodeType(type.target) .. ")"
	elseif kind == "array" then
		return "a" .. tostring(type.length or "x") .. "," .. (type.vla and "1" or "0")
			.. "(" .. encodeType(type.elem or type.target) .. ")"
	elseif kind == "function" then
		return "f"
	elseif kind == "void" then
		return "v"
	end
	return "x"
end

---@param text string
---@return lye.sig.RelaxedType?
local function decodeType(text)
	if text == "x" or text == "" then return nil end
	local kind = text:sub(1, 1)
	local rest = text:sub(2)
	if kind == "n" then
		local size, align, unsigned, fp = rest:match("^([^,]+),([^,]+),([01]),([01])$")
		if size == nil then return nil end
		size = size == "x" and nil or tonumber(size)
		return { kind = "num", size = size, align = tonumber(align) or 0,
			unsigned = unsigned == "1", fp = fp == "1" }
	elseif kind == "s" then
		local size, union = rest:match("^([^,]+),([01])$")
		if size == nil then return nil end
		size = size == "x" and nil or tonumber(size)
		return { kind = "struct", size = size, align = 0, union = union == "1", fields = {} }
	elseif kind == "e" then
		local size = rest == "x" and nil or tonumber(rest)
		return { kind = "enum", size = size, align = 2 }
	elseif kind == "p" then
		local ref, target = rest:match("^([01])%((.*)%)$")
		if ref == nil then return nil end
		return { kind = "pointer", size = 8, align = 3, ref = ref == "1", target = decodeType(target) }
	elseif kind == "a" then
		local length, vla, target = rest:match("^([^,]+),([01])%((.*)%)$")
		if length == nil then return nil end
		length = length == "x" and nil or tonumber(length)
		local elem = decodeType(target)
		return { kind = "array", length = length, vla = vla == "1", elem = elem,
			target = elem, size = length ~= nil and elem and elem.size and length * elem.size or nil,
			align = elem and elem.align or 0 }
	elseif kind == "f" then
		return { kind = "function", size = nil, align = 0 }
	elseif kind == "v" then
		return { kind = "void", size = nil, align = 0 }
	end
	return nil
end

---@param summary lye.sig.CdefSummary
---@return string
local function encodeSummary(summary)
	local names = {}
	for name, type in pairs(summary.names) do names[#names + 1] = name .. "=" .. encodeType(type) end
	table.sort(names)
	local constants = {}
	for name, value in pairs(summary.constants) do
		constants[#constants + 1] = name .. "=" .. tostring(value.value)
			.. (value.unsigned and "u" or "i")
	end
	table.sort(constants)
	local tags = {}
	for name, tag in pairs(summary.tags) do
		tags[#tags + 1] = table.concat({ name, tag.kind, tag.union and "1" or "0",
			tag.complete and "1" or "0", tostring(tag.size or "x"), tostring(tag.align or 0),
			tag.vla and "1" or "0" }, "=")
	end
	table.sort(tags)
	return table.concat(names, "\3") .. "\2" .. table.concat(constants, "\3") .. "\2"
		.. table.concat(tags, "\3")
end

---@param text string
---@return lye.sig.CdefSummary
local function decodeSummary(text)
	local summary = { names = {}, constants = {}, tags = {} }
	local names, constants, tags = text:match("^(.-)\2(.-)\2(.*)$")
	---@param field string?
	---@param visit fun(entry: string)
	local function entries(field, visit)
		if field == nil or field == "" then return end
		local at = 1
		while at <= #field do
			local stop = field:find("\3", at, true)
			local entry = field:sub(at, stop and stop - 1 or #field)
			if entry ~= "" then visit(entry) end
			if not stop then break end
			at = stop + 1
		end
	end
	entries(names, function(entry)
		local name, type = entry:match("^([^=]+)=(.*)$")
		if name ~= nil then summary.names[name] = decodeType(type) end
	end)
	entries(constants, function(entry)
		local name, value = entry:match("^([^=]+)=([^ui]+)([ui])$")
		if name ~= nil then
			summary.constants[name] = { value = tonumber(value) or 0, unsigned = entry:sub(-1) == "u" }
		end
	end)
	entries(tags, function(entry)
		local fields = {}
		for field in entry:gmatch("[^=]+") do fields[#fields + 1] = field end
		if #fields >= 7 then
			summary.tags[fields[1]] = {
				kind = fields[2], union = fields[3] == "1", complete = fields[4] == "1",
				size = fields[5] == "x" and nil or tonumber(fields[5]), align = tonumber(fields[6]) or 0,
				vla = fields[7] == "1",
			}
		end
	end)
	return summary
end

---@param ws lye.sig.Workspace
---@return string?
local function cachePathFor(ws)
	local cacheDir = ws.cacheDir
	if cacheDir == nil or cacheDir == "" then return nil end
	local root = ws.config.root
	local hash = 2166136261
	for index = 1, #root do hash = (hash * 16777619 + root:byte(index)) % 4294967296 end
	return string.format("%s/cdefnames-%08x.cache", cacheDir, hash)
end

---@param path string
---@return table<string, { mtime: number, size: number, blocks: string }>
local function readCdefCache(path)
	local cache = {}
	local handle = io.open(path, "rb")
	if not handle then return cache end
	for line in handle:lines() do
		local mtime, size, file, blocks = line:match("^(%-?%d+)\t(%-?%d+)\t([^\t]+)\t(.*)$")
		if file ~= nil then
			cache[file] = { mtime = tonumber(mtime) or 0, size = tonumber(size) or 0, blocks = blocks }
		end
	end
	handle:close()
	return cache
end

---@param path string
---@param cache table<string, { mtime: number, size: number, blocks: string }>
local function writeCdefCache(path, cache)
	local temporary = os.tmpname()
	local handle = io.open(temporary, "wb")
	if not handle then return end
	local order = {}
	for file in pairs(cache) do order[#order + 1] = file end
	table.sort(order)
	for index = 1, #order do
		local file = order[index]
		local entry = cache[file]
		if entry ~= nil then
			handle:write(string.format("%d\t%d\t%s\t%s\n", entry.mtime, entry.size, file, entry.blocks))
		end
	end
	handle:close()
	os.rename(temporary, path)
end

local SKIP_DIRECTORY = { [".git"] = true, [".lye"] = true, target = true, [".scratch"] = true }
---@param name string
---@return boolean
local function skipDirectory(name) return SKIP_DIRECTORY[name] == true end

--- Per-file cdef summaries read by the discovery walk, validated by (mtime, size). A check runs
--- one discovery walk per chunk; the answer names no type id and is the same in every workspace,
--- so a chunk after the first reuses it instead of parsing the workspace's cdef files again.
---@type table<string, { mtime: number, size: number, blocks: string }>
local cdefTextCache = {}

---@param byte integer?
---@return boolean
local function isWordByte(byte)
	return byte ~= nil and ((byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90)
		or (byte >= 97 and byte <= 122) or byte == 95)
end

--- Skip whitespace and comments between two tokens of a written call.
---@param text string
---@param at integer
---@param length integer
---@return integer
local function skipTrivia(text, at, length)
	while at <= length do
		local byte = text:byte(at)
		if byte == 32 or byte == 9 or byte == 10 or byte == 13 or byte == 11 or byte == 12 then
			at = at + 1
		elseif byte == 45 and text:byte(at + 1) == 45 then
			local level = text:match("^%[(=*)%[", at + 2)
			if level then
				local close = "]" .. level .. "]"
				local stop = text:find(close, at + 4 + #level, true)
				if not stop then return length + 1 end
				at = stop + #close
			else
				local newline = text:find("\n", at + 2, true)
				if not newline then return length + 1 end
				at = newline + 1
			end
		else
			return at
		end
	end
	return length + 1
end

--- Whether the text can contain an `ffi.cdef` call. Both names are identifiers the skeleton
--- recognizes, so this skips the parser for the many files that merely mention `cdef` in a
--- string or comment.
---@param text string
---@return boolean
local function hasCdefCall(text)
	local at, length = 1, #text
	while true do
		local first = text:find("ffi", at, true)
		if not first then return false end
		if not isWordByte(text:byte(first - 1)) and not isWordByte(text:byte(first + 3)) then
			local dot = skipTrivia(text, first + 3, length)
			if text:byte(dot) == 46 then
				local field = skipTrivia(text, dot + 1, length)
				if text:sub(field, field + 3) == "cdef"
					and not isWordByte(text:byte(field + 4)) then
					return true
				end
			end
		end
		at = first + 1
	end
end

--- The token before `at`, skipping comments and the EOF token.
---@param tokens lye.lexer.Tokens
---@param at integer
---@return integer?
local function previousCodeToken(tokens, at)
	for index = at - 1, 1, -1 do
		local kind = tokens.kinds[index]
		if kind ~= lexer.KIND.comment and kind ~= lexer.KIND.eof then return index end
	end
	return nil
end

--- The token after `at`, skipping comments and the EOF token.
---@param tokens lye.lexer.Tokens
---@param at integer
---@return integer?
local function nextCodeToken(tokens, at)
	for index = at + 1, tokens.count do
		local kind = tokens.kinds[index]
		if kind ~= lexer.KIND.comment and kind ~= lexer.KIND.eof then return index end
	end
	return nil
end

--- The literal spans of direct `ffi.cdef` calls and `pcall(ffi.cdef, literal)` wrappers.
--- Returns nil when the tokens alone cannot tell, so the caller parses the file in full.
---@param text string
---@return { start: integer, stop: integer }[]?
local function fastCdefSpans(text)
	local tokens = lexer.tokenize(text)
	if #tokens.problems > 0 then return nil end
	local KIND = lexer.KIND
	local spans = {}
	for at = 1, tokens.count do
		local kind = tokens.kinds[at]
		if kind == KIND.name and tokens.texts[at] == "ffi" then
			local previous = previousCodeToken(tokens, at)
			local allowed = true
			if previous ~= nil then
				local previousText = tokens.texts[previous]
				if previousText == "." or previousText == ":" then allowed = false end
			end
			if allowed then
				local dot = nextCodeToken(tokens, at)
				if dot ~= nil and tokens.kinds[dot] == KIND.symbol and tokens.texts[dot] == "." then
					local cdef = nextCodeToken(tokens, dot)
					if cdef ~= nil and tokens.kinds[cdef] == KIND.name and tokens.texts[cdef] == "cdef" then
						local after = nextCodeToken(tokens, cdef)
						if after == nil then return nil end
						local argument
						if tokens.kinds[after] == KIND.string then
							argument = after
						elseif tokens.kinds[after] == KIND.symbol and tokens.texts[after] == "(" then
							local first = nextCodeToken(tokens, after)
							if first == nil then return nil end
							if tokens.kinds[first] == KIND.string then
								local following = nextCodeToken(tokens, first)
								if following == nil then return nil end
								local followText = tokens.texts[following]
								if tokens.kinds[following] == KIND.symbol
									and (followText == ")" or followText == ",") then
									argument = first
								else
									return nil
								end
							elseif tokens.kinds[first] == KIND.symbol and tokens.texts[first] == ")" then
								argument = nil
							else
								return nil
							end
						elseif tokens.kinds[after] == KIND.symbol and tokens.texts[after] == ","
							and previous ~= nil and tokens.texts[previous] == "(" then
							local pcallToken = previousCodeToken(tokens, previous)
							if pcallToken == nil or tokens.kinds[pcallToken] ~= KIND.name
								or tokens.texts[pcallToken] ~= "pcall" then
								return nil
							end
							local beforePcall = previousCodeToken(tokens, pcallToken)
							if beforePcall ~= nil and tokens.kinds[beforePcall] == KIND.symbol
								and (tokens.texts[beforePcall] == "." or tokens.texts[beforePcall] == ":") then
								return nil
							end
							local argumentToken = nextCodeToken(tokens, after)
							if argumentToken == nil then return nil end
							if tokens.kinds[argumentToken] ~= KIND.string then return nil end
							argument = argumentToken
						else
							return nil
						end
						if argument ~= nil then
							spans[#spans + 1] = {
								start = tokens.starts[argument],
								stop = tokens.stops[argument],
							}
						end
					end
				end
			end
		end
	end
	return spans
end

--- The summary of a file's cdef blocks read from its text, for the discovery walk.
---@param text string
---@return string encoded
local function encodedSummaryOfText(text)
	if not hasCdefCall(text) then return "" end
	local spans = fastCdefSpans(text)
	if spans == nil then
		local ok, built = pcall(function() return skeleton.build(text, Parser.new(text):parse()) end)
		if not ok or built == nil then return "" end
		spans = built.cdefs or {}
	end
	local blocks = {}
	for index = 1, #spans do
		local span = spans[index]
		blocks[index] = encodeSummary(summarizeLiteral(text:sub(span.start, span.stop)))
	end
	return table.concat(blocks, "\1")
end

--- The encoded blocks of one index entry, with their byte ranges.
---@param encoded string
---@return string[] blocks
---@return integer[] offsets
local function splitEncodedBlocks(encoded)
	local blocks, offsets = {}, {}
	local at = 1
	while at <= #encoded do
		local stop = encoded:find("\1", at, true)
		offsets[#offsets + 1] = at
		blocks[#blocks + 1] = encoded:sub(at, stop and stop - 1 or #encoded)
		if not stop then break end
		at = stop + 1
	end
	return blocks, offsets
end

---@param ws lye.sig.Workspace
---@param index lye.sig.CdefIndex
---@param path string
---@param summary string
---@param namesChanged boolean? does the declared set move, or only a type behind a name?
---@return nil
local function setIndexEntry(ws, index, path, summary, namesChanged)
	if summary == "" then
		if index.byPath[path] ~= nil then
			index.byPath[path] = nil
			index.dirty = true
		end
		return
	end
	local blocks, offsets = splitEncodedBlocks(summary)
	index.byPath[path] = { blocks = summary, list = blocks, offsets = offsets }
	index.dirty = true
	if namesChanged ~= false then index.namesDirty = true end
end

---@class lye.sig.CdefDiscoverState
---@field cache table<string, { mtime: number, size: number, blocks: string }>
---@field fresh table<string, { mtime: number, size: number, blocks: string }>
---@field seen table<string, boolean>

--- Read one file for the discovery walk, from the stat cache when it still matches.
---@param ws lye.sig.Workspace
---@param index lye.sig.CdefIndex
---@param state lye.sig.CdefDiscoverState
---@param rawPath string
---@return nil
local function processDiscoveredFile(ws, index, state, rawPath)
	-- The walk yields the platform's separator; every path lye keys a file by is written with `/`.
	local path = resolver.canonical((rawPath:gsub("\\", "/")), ws.config)
	local source = resolver.sourceOfCopy(ws.config, path)
	if source ~= nil then path = source end
	if state.seen[path] or ws.removedPaths[path] ~= nil or ws.fileByPath[path] ~= nil then return end
	state.seen[path] = true
	local stat = fs.stat(path)
	if not stat then return end
	local blocks
	local held = state.cache[path]
	if held ~= nil and held.mtime == stat.modifyTime and held.size == stat.size then
		blocks = held.blocks
	else
		local cached = cdefTextCache[path]
		if cached ~= nil and cached.mtime == stat.modifyTime and cached.size == stat.size then
			blocks = cached.blocks
		else
			local handle = io.open(path, "rb")
			if not handle then return end
			local text = handle:read("*a")
			handle:close()
			blocks = encodedSummaryOfText(text)
			cdefTextCache[path] = { mtime = stat.modifyTime, size = stat.size, blocks = blocks }
		end
	end
	state.fresh[path] = { mtime = stat.modifyTime, size = stat.size, blocks = blocks }
	if blocks ~= "" then setIndexEntry(ws, index, path, blocks) end
end

--- The one discovery walk behind the cdef-name index. Mirrors the type-name walk: every root, then
--- each root's linked `target/`, copies mapped back to their source, the project's cache keyed by
--- (path, mtime, size). Registered files are merged afterwards from their live skeletons.
---@param ws lye.sig.Workspace
---@return nil
function ffi.discover(ws)
	local index = indexOf(ws)
	if index.scanned or ws.private then return end
	index.scanned = true
	local cachePath = cachePathFor(ws)
	---@type table<string, { mtime: number, size: number, blocks: string }>
	local cache = cachePath and readCdefCache(cachePath) or {}
	---@type lye.sig.CdefDiscoverState
	local state = { cache = cache, fresh = {}, seen = {} }
	local root = ws.config.root
	if type(root) == "string" and root ~= "" and root ~= "/" then
		local roots = { root }
		for _, library in ipairs(ws.config.libraryRoots or {}) do roots[#roots + 1] = library end
		local seenRoot = {}
		for rootIndex = 1, #roots do
			local candidate = roots[rootIndex]
			if not seenRoot[candidate] and type(candidate) == "string" and candidate ~= "/"
				and candidate ~= "" and fs.isdir(candidate) then
				seenRoot[candidate] = true
				for path in fs.scan(candidate, LUA_GLOB, {
					absolute = true, followSymlinks = true, ignore = skipDirectory,
				}) do
					processDiscoveredFile(ws, index, state, path)
				end
				local target = candidate .. "/target"
				if fs.isdir(target) then
					for path in fs.scan(target, LUA_GLOB, {
						absolute = true, followSymlinks = true, ignore = skipDirectory,
					}) do
						processDiscoveredFile(ws, index, state, path)
					end
				end
			end
		end
	end
	-- A registered file is newer than any disk copy: its live blocks are the truth.
	for fileIndex = 1, ws.fileCount do
		local record = ws.files[fileIndex]
		if record ~= nil and not record.removed and record.skeleton ~= nil
			and #(record.skeleton.cdefs or {}) > 0 and index.byPath[record.path] == nil then
			-- `setFile` already indexed a live file's blocks; only one restored without an index
			-- entry (a warm skeleton) has to be summarized here.
			local blocks = blocksOf(record)
			if blocks ~= nil then
				local encoded = {}
				for blockIndex = 1, #blocks do
					encoded[blockIndex] = encodeSummary(summarizeLiteral(blocks[blockIndex]))
				end
				setIndexEntry(ws, index, record.path, table.concat(encoded, "\1"))
			end
		end
	end
	if cachePath ~= nil then
		pcall(fs.mkdirAll, cachePath:match("^(.*)/") or ".")
		pcall(writeCdefCache, cachePath, state.fresh)
	end
	if index.dirty then index.aggregate = nil end
end

--- Build the aggregate once per pass: per-name counts for names and constants, and every source
--- of a tag so a block can exclude its own tag without copying the map.
---@param ws lye.sig.Workspace
---@return lye.sig.CdefAggregate
function ffi.aggregate(ws)
	local index = indexOf(ws)
	if index.aggregate ~= nil then return index.aggregate end
	---@type string[]
	local paths = {}
	for path in pairs(index.byPath) do paths[#paths + 1] = path end
	table.sort(paths)
	---@type lye.sig.CdefAggregate
	local aggregate = { names = {}, constants = {}, tags = {} }
	for pathIndex = 1, #paths do
		local path = paths[pathIndex]
		local entry = index.byPath[path]
		if entry ~= nil then
			local list = entry.list or splitEncodedBlocks(entry.blocks)
			for blockIndex = 1, #list do
				local encoded = list[blockIndex]
				if encoded ~= nil and encoded ~= "" then
					local summary = decodeSummary(encoded)
					for name, type in pairs(summary.names) do
						local held = aggregate.names[name]
						if held ~= nil then held.count = held.count + 1
						else aggregate.names[name] = { count = 1, type = type } end
					end
					for name, value in pairs(summary.constants) do
						local held = aggregate.constants[name]
						if held ~= nil then held.count = held.count + 1
						else aggregate.constants[name] = { count = 1, value = value.value,
							unsigned = value.unsigned } end
					end
					for name, tag in pairs(summary.tags) do
						local held = aggregate.tags[name]
						if held == nil then held = { sources = {} }; aggregate.tags[name] = held end
						held.sources[#held.sources + 1] = { path = path, block = blockIndex, info = tag }
					end
				end
			end
		end
	end
	index.aggregate = aggregate
	if index.dirty then
		index.dirty = false
		if index.namesDirty then
			index.namesDirty = false
			local query = signatureState.get("query")
			query.setInput(ws, query.I_CDEFNAMES, 0, 0, ws.revision + 1)
		end
	end
	return aggregate
end

--- The external-name lookups one block sees: the aggregate minus what this block itself declares.
---@param ws lye.sig.Workspace
---@param path string
---@param blockIndex integer
---@return { name: fun(name: string): table<string, unknown>?, tag: fun(name: string): table<string, unknown>? }
function ffi.optionsFor(ws, path, blockIndex)
	local aggregate = ffi.aggregate(ws)
	local index = indexOf(ws)
	---@type lye.sig.CdefSummary
	local own = { names = {}, constants = {}, tags = {} }
	local entry = index.byPath[path]
	if entry ~= nil and entry.list ~= nil then
		local encoded = entry.list[blockIndex]
		if encoded ~= nil then own = decodeSummary(encoded) end
	end
	---@param name string
	---@return table<string, unknown>?
	local function externalName(name)
		local ownNames = own.names[name] ~= nil and 1 or 0
		local held = aggregate.names[name]
		if held ~= nil and held.count > ownNames then
			return { kind = "typedef", type = held.type }
		end
		local ownConstants = own.constants[name] ~= nil and 1 or 0
		local constant = aggregate.constants[name]
		if constant ~= nil and constant.count > ownConstants then
			return { kind = "constval", value = constant.value,
				id = constant.unsigned and "uint" or "int" }
		end
		return nil
	end
	---@param name string
	---@return table<string, unknown>?
	local function externalTag(name)
		local held = aggregate.tags[name]
		if held == nil then return nil end
		local complete, incomplete
		for sourceIndex = 1, #held.sources do
			local source = held.sources[sourceIndex]
			if source ~= nil and not (source.path == path and source.block == blockIndex) then
				local info = source.info
				if info.complete then
					if complete == nil then complete = info end
				elseif incomplete == nil then
					incomplete = info
				end
			end
		end
		local chosen = complete or incomplete
		if chosen == nil then return nil end
		return {
			kind = chosen.kind, name = name, union = chosen.union, size = chosen.size,
			align = chosen.align or 0, fields = {}, external = true, vla = chosen.vla or false,
		}
	end
	return { name = externalName, tag = externalTag }
end

---@param ws lye.sig.Workspace
---@return nil
local function clearCaches(ws)
	ws.ffiParsed = {}
	ws.ffiNamespaces = {}
	ws.ffiDeclared = {}
	ws.ffiReports = {}
	ws.ffiReported = {}
	ws.ffiLoaded = {}
	ws.ffiClosures = nil
	ws.ffiWorkspaceCdefs = nil
end

--- Drop one file's cached cdef parse and findings.
---@param ws lye.sig.Workspace
---@param file integer
---@return nil
function ffi.forgetFile(ws, file)
	if ws.ffiParsed ~= nil then ws.ffiParsed[file] = nil end
	if ws.ffiNamespaces ~= nil then ws.ffiNamespaces[file] = nil end
	if ws.ffiDeclared ~= nil then ws.ffiDeclared[file] = nil end
	if ws.ffiReports ~= nil then ws.ffiReports[file] = nil end
	if ws.ffiReported ~= nil then ws.ffiReported[file] = nil end
	-- `ffiFindingSet` is deliberately kept: the next parse compares against it and bumps this
	-- file's published set only when the findings really changed.
end

--- Bump only the cdef-bearing files' published diagnostics. Their findings may depend on a name
--- another block added or removed; a file without a cdef block cannot gain one.
---@param ws lye.sig.Workspace
---@return nil
local function bumpCdefFiles(ws)
	local byFile = ws.diagVersionByFile
	if byFile == nil then byFile = {}; ws.diagVersionByFile = byFile end
	for index = 1, ws.fileCount do
		local record = ws.files[index]
		if record ~= nil and not record.removed and record.skeleton ~= nil
			and #(record.skeleton.cdefs or {}) > 0 then
			byFile[index] = (byFile[index] or 0) + 1
		end
	end
end

--- The declared universe changed: every cdef parse is stale, and the files that publish cdef
--- findings must recompute them.
---@param ws lye.sig.Workspace
---@return nil
function ffi.namesChanged(ws)
	local index = indexOf(ws)
	index.aggregate = nil
	index.dirty = true
	index.namesDirty = true
	clearCaches(ws)
	ffi.aggregate(ws)
	bumpCdefFiles(ws)
end

--- Apply a file's current blocks to the index and report how its caches must move.
---@param ws lye.sig.Workspace
---@param old lye.sig.File?
---@param file lye.sig.File
---@return string "same", "file" or "names"
function ffi.cdefChange(ws, old, file)
	local oldBlocks = blocksOf(old)
	local newBlocks = blocksOf(file)
	local oldCount = old ~= nil and old.skeleton ~= nil and #(old.skeleton.cdefs or {}) or 0
	local newCount = file.skeleton ~= nil and #(file.skeleton.cdefs or {}) or 0
	if oldCount == 0 and newCount == 0 then return "same" end
	if oldBlocks == nil or newBlocks == nil then
		-- A packed dependency without literals cannot be compared; be conservative.
		if oldBlocks == newBlocks and oldCount == newCount then return "same" end
		return "names"
	end
	local index = indexOf(ws)
	if sameBlocks(oldBlocks, newBlocks) then
		-- The text is unchanged: spans may have moved, but no names did.
		if ws.ffiReported ~= nil then ws.ffiReported[file.index] = nil end
		return "same"
	end
	local oldEncoded = {}
	local held = index.byPath[file.path]
	if held ~= nil then oldEncoded = held.list or splitEncodedBlocks(held.blocks) end
	local newSummary = summarizeBlocks(newBlocks)
	local encoded = {}
	for blockIndex = 1, #newSummary do encoded[blockIndex] = encodeSummary(newSummary[blockIndex]) end
	setIndexEntry(ws, index, file.path, table.concat(encoded, "\1"), false)
	local same = #oldEncoded == #encoded
	if same then
		for blockIndex = 1, #encoded do
			if oldEncoded[blockIndex] ~= encoded[blockIndex] then same = false; break end
		end
	end
	if same then
		index.aggregate = nil
		ffi.forgetFile(ws, file.index)
		return "file"
	end
	ffi.namesChanged(ws)
	return "names"
end

--- The path left the workspace (or the watcher reported it): drop its names.
---@param ws lye.sig.Workspace
---@param path string
---@return boolean changed
function ffi.removePath(ws, path)
	local index = indexOf(ws)
	if index.byPath[path] == nil then return false end
	index.byPath[path] = nil
	ffi.namesChanged(ws)
	return true
end

--- Re-index a watcher batch. Open buffers are newer than the event and were handled by setFile;
--- only unopened paths are read here.
---@param ws lye.sig.Workspace
---@param paths string[]
---@return nil
function ffi.reindexPaths(ws, paths)
	local index = indexOf(ws)
	if not index.scanned then return end
	local changed = false
	for pathIndex = 1, #paths do
		local path = resolver.canonical(paths[pathIndex], ws.config)
		local source = resolver.sourceOfCopy(ws.config, path)
		if source ~= nil then path = source end
		if ws.fileByPath[path] == nil then
			local text
			if ws.removedPaths[path] == nil then
				local handle = io.open(path, "rb")
				if handle ~= nil then text = handle:read("*a"); handle:close() end
			end
			local encoded = text ~= nil and encodedSummaryOfText(text) or ""
			local held = index.byPath[path]
			local heldEncoded = held ~= nil and held.blocks or ""
			if encoded ~= heldEncoded then
				setIndexEntry(ws, index, path, encoded)
				changed = true
			end
		end
	end
	if changed then ffi.namesChanged(ws) end
end

---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.sig.File
---@param reports lye.sig.CdefReport[]
---@return nil
local function reportCached(ws, file, record, reports)
	local query = signatureState.get("query")
	query.clearFileCode(ws, file, "cdef")
	for index = 1, #reports do
		local held = reports[index]
		local span = record.skeleton.cdefs[held.block]
		if span ~= nil then
			local at = span.start + held.start
			query.report(ws, file, "cdef", at, at + (held.stop - held.start), held.message,
				query.Q_FILE_DIAGS, 0)
		end
	end
end

--- Retire and publish the file's cdef findings, and bump this file's published set only when the
--- findings themselves changed.
---@param ws lye.sig.Workspace
---@param file integer
---@param reports lye.sig.CdefReport[]
---@return nil
local function noteFindings(ws, file, reports)
	local keys = {}
	for index = 1, #reports do
		local held = reports[index]
		keys[index] = string.format("%d:%d:%d:%s", held.block, held.start, held.stop, held.message)
	end
	table.sort(keys)
	local old = ws.ffiFindingSet[file]
	local same = old ~= nil and #old == #keys
	if same then
		for index = 1, #keys do
			if old[index] ~= keys[index] then same = false; break end
		end
	end
	ws.ffiFindingSet[file] = keys
	if same then return end
	local byFile = ws.diagVersionByFile
	if byFile == nil then byFile = {}; ws.diagVersionByFile = byFile end
	byFile[file] = (byFile[file] or 0) + 1
end

---@class lye.sig.PreparedFfiVariant
---@field blocks string[]?
---@field lookups table<integer, { kind: string, name: string, sig: string }[]>
---@field errorCalls { at: integer, finish: integer, message: string }[]
---@field reports lye.sig.CdefReport[]
---@field namespaces lye.cdef.Namespace[]
---@field sourceText string?
---@field built lye.skeleton.Skeleton?

--- Preparation output is shared by every workspace that reads the same file content under the
--- same external cdef requirement set. The path is its canonical root; variants are checked
--- against the current external names before reuse.
---@type table<string, table<number, { blocks: string[]?, variants: lye.sig.PreparedFfiVariant[] }>>
local preparedCache = {}
---@type { name: fun(name: string): table<string, unknown>?, tag: fun(name: string): table<string, unknown>? }?
local trackedBaseExternal = nil
---@type { kind: string, name: string, sig: string }[]?
local trackedLookups = nil

---@param value unknown
---@return string
local function externalSignature(value)
	if type(value) ~= "table" then return "nil" end
	local rec = value --[[@as table<string, unknown>]]
	if rec.kind == "typedef" then
		return "t:" .. encodeType(rec.type --[[@as lye.sig.RelaxedType?]])
	elseif rec.kind == "constval" then
		return "c:" .. tostring(rec.value) .. ":" .. tostring(rec.id)
	end
	return "g:" .. tostring(rec.kind) .. ":" .. tostring(rec.union) .. ":" .. tostring(rec.size)
		.. ":" .. tostring(rec.align) .. ":" .. tostring(rec.vla)
end

---@param name string
---@return table<string, unknown>?
local function trackedExternalName(name)
	local base = trackedBaseExternal
	local value = base ~= nil and base.name(name) or nil
	local list = trackedLookups
	if list ~= nil then
		list[#list + 1] = { kind = "name", name = name, sig = externalSignature(value) }
	end
	return value
end

---@param name string
---@return table<string, unknown>?
local function trackedExternalTag(name)
	local base = trackedBaseExternal
	local value = base ~= nil and base.tag(name) or nil
	local list = trackedLookups
	if list ~= nil then
		list[#list + 1] = { kind = "tag", name = name, sig = externalSignature(value) }
	end
	return value
end

---@param ws lye.sig.Workspace
---@param path string
---@param variant lye.sig.PreparedFfiVariant
---@return boolean
local function externalLookupsMatch(ws, path, variant)
	local lookups = variant.lookups
	for spanIndex = 1, #lookups do
		local calls = lookups[spanIndex]
		if calls ~= nil and #calls > 0 then
			local external = ffi.optionsFor(ws, path, spanIndex)
			for callIndex = 1, #calls do
				local call = calls[callIndex]
				local value
				if call.kind == "name" then value = external.name(call.name)
				else value = external.tag(call.name) end
				if externalSignature(value) ~= call.sig then return false end
			end
		end
	end
	return true
end

---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.sig.File
---@param variant lye.sig.PreparedFfiVariant
---@return boolean
local function installPreparedFfi(ws, file, record, variant)
	local query = signatureState.get("query")
	query.clearFileCode(ws, file, "cdef")
	local errorCalls = variant.errorCalls
	for index = 1, #errorCalls do
		local call = errorCalls[index]
		query.report(ws, file, "cdef", call.at, call.finish, call.message,
			query.Q_FILE_DIAGS, 0)
	end
	local reports = variant.reports
	if ws.ffiReports == nil then ws.ffiReports = {} end
	ws.ffiReports[file] = reports
	if ws.ffiReported == nil then ws.ffiReported = {} end
	ws.ffiReported[file] = (record.cdefStamp or record.contentHash or 0)
	ws.ffiNamespaces[file] = variant.namespaces
	noteFindings(ws, file, reports)
	ws.ffiParsed[file] = true
	local sourceText = variant.sourceText
	if sourceText == nil then return false end
	local built = variant.built
	if built == nil then
		built = cdefSkeletonCache[sourceText]
		if built == nil then
			built = skeleton.build(sourceText)
			cdefSkeletonCache[sourceText] = built
		end
		variant.built = built
	end
	local cdefFile = signatureState.get("workspace").setFile(ws, record.path .. ".ffi-cdef", sourceText,
		built, "dependency")
	local fieldsModule = signatureState.get("fields")
	for classIndex = 1, #built.classes do
		fieldsModule.classFieldsFor(ws, cdefFile.index, classIndex)
	end
	ws.ffiParsed[file] = true
	return true
end

--- Clear the per-run cdef preparation cache.
---@return nil
function ffi.resetPreparation()
	preparedCache = {}
end

---@param item lye.sig.PreparedFfiVariant
---@param cacheable boolean
---@param path string?
---@param contentHash integer?
---@param rawBlocks string[]?
local function rememberPrepared(item, cacheable, path, contentHash, rawBlocks)
	if not cacheable or path == nil or contentHash == nil then return end
	local values = preparedCache[path]
	if values == nil then values = {}; preparedCache[path] = values end
	local held = values[contentHash]
	if held == nil then
		held = { blocks = rawBlocks, variants = {} }
		values[contentHash] = held
	elseif held.blocks == nil and rawBlocks ~= nil then
		held.blocks = rawBlocks
	end
	held.variants[#held.variants + 1] = item
end

--- Register the classes and aliases the file's `ffi.cdef` blocks declare.
---@param ws lye.sig.Workspace
---@param file integer
---@return boolean changed
function ffi.ensure(ws, file)
	if ws.ffiDisabled then return false end
	local record = ws.files[file]
	if not record or record.skeleton == nil or #(record.skeleton.cdefs or {}) == 0 then
		ws.ffiParsed[file] = false
		return false
	end
	if ws.ffiParsed[file] ~= nil then
		local reports = ws.ffiReports and ws.ffiReports[file] or nil
		if ws.ffiParsed[file] and reports ~= nil and #reports > 0
			and (ws.ffiReported == nil or ws.ffiReported[file] ~= (record.cdefStamp or record.contentHash or 0)) then
			-- The text moved (or the row was cleared) but the literals did not: put the same
			-- findings back at their new spans without parsing the header again.
			reportCached(ws, file, record, reports)
			if ws.ffiReported == nil then ws.ffiReported = {} end
			ws.ffiReported[file] = (record.cdefStamp or record.contentHash or 0)
		end
		return ws.ffiParsed[file]
	end
	local contentHash = record.contentHash
	if (contentHash == nil or contentHash == 0) and record.text ~= nil then
		contentHash = skelHash.hash52(record.text)
	end
	local cacheable = record.path ~= nil and contentHash ~= nil and contentHash ~= 0
	local pathCache = cacheable and preparedCache[record.path] or nil
	local bucket = pathCache ~= nil and pathCache[contentHash] or nil
	-- A cache-loaded record carries the skeleton but not the source text. Read the literals into
	-- the block column; assigning `record.text` would make a cached record look like a live one.
	if record.text == nil and record.cdefBlocks == nil and record.path ~= nil then
		if bucket ~= nil and bucket.blocks ~= nil then
			record.cdefBlocks = bucket.blocks
		else
			local ok, text = pcall(fs.read, record.path)
			if ok and type(text) == "string" then
				local spans = record.skeleton.cdefs or {}
				local blocks = {}
				for index = 1, #spans do
					blocks[index] = text:sub(spans[index].start, spans[index].stop)
				end
				record.cdefBlocks = blocks
			end
		end
	end
	local source = record.text
	local blocks = record.cdefBlocks
	if source == nil and blocks == nil then ws.ffiParsed[file] = false; return false end
	ffi.discover(ws)
	local index = indexOf(ws)
	if index.byPath[record.path] == nil then
		local raw = blocksOf(record)
		if raw ~= nil then
			local encoded = {}
			for blockIndex = 1, #raw do encoded[blockIndex] = encodeSummary(summarizeLiteral(raw[blockIndex])) end
			setIndexEntry(ws, index, record.path, table.concat(encoded, "\1"))
			index.aggregate = nil
		end
	end
	-- The finding may have been produced by another file's declarations; retire this file's old
	-- cdef findings before the fresh parse decides which ones exist now.
	if bucket ~= nil then
		for index = 1, #bucket.variants do
			local held = bucket.variants[index]
			if externalLookupsMatch(ws, record.path, held) then
				return installPreparedFfi(ws, file, record, held)
			end
		end
	end
	local query = signatureState.get("query")
	query.clearFileCode(ws, file, "cdef")
	local parts, namespaces, reports = {}, {}, {}
	---@type lye.cdef.Namespace?
	local merged
	local rawBlocks = blocksOf(record)
	---@type table<integer, { kind: string, name: string, sig: string }[]>
	local lookups = {}
	---@type { at: integer, finish: integer, message: string }[]
	local errorCalls = {}
	for spanIndex, span in ipairs(record.skeleton.cdefs) do
		local raw = rawBlocks ~= nil and rawBlocks[spanIndex] or assert(source):sub(span.start, span.stop)
		local text, rawStarts, rawStops, skip = blockText(raw)
		local calls = {}
		trackedBaseExternal = ffi.optionsFor(ws, record.path, spanIndex)
		trackedLookups = calls
		local strictOptions = {
			strict = true,
			external = { name = trackedExternalName, tag = trackedExternalTag },
		}
		local beforeCount = merged ~= nil and #merged.order or 0
		local beforeTypes = {}
		if merged ~= nil then
			for index = 1, beforeCount do
				local held = merged.order[index]
				beforeTypes[held] = merged.types[held]
			end
		end
		local ok, namespace = pcall(cdef.parse, text, merged, strictOptions)
		trackedBaseExternal = nil
		trackedLookups = nil
		lookups[spanIndex] = calls
		if ok and namespace then
			merged = namespace
			if namespace.error ~= nil then
				query.freshFileDiagnostics(ws, file)
				local open = raw:match("^(%[=*%[)") or raw:match("^(['\"])") or ""
				---@cast open string
				local start, stop = namespace.error.start, namespace.error.stop
				local at, finish
				if start > #text then
					-- An error at the end of the declaration text points at the closing delimiter
					-- of the literal, as the reader sees it.
					at = span.stop - (rawStarts and 1 or #open)
					finish = at
				elseif rawStarts ~= nil then
					-- The block was parsed after escapes were decoded: map the decoded offsets back
					-- through the raw string. The opening quote is one byte before the first byte.
					local mappedStart = rawStarts[start] or start
					local mappedStop = rawStops[stop] or rawStops[start] or stop
					at = span.start + #open + mappedStart - 1
					finish = span.start + #open + mappedStop - 1
				else
					at = span.start + skip + start - 1
					finish = span.start + skip + stop - 1
				end
				-- The finding belongs to the file that wrote the block, not to whichever query
				-- happened to trigger the parse.
				query.report(ws, file, "cdef", at, finish, namespace.error.message,
					query.Q_FILE_DIAGS, 0)
				errorCalls[#errorCalls + 1] = {
					at = at, finish = finish, message = namespace.error.message,
				}
				reports[#reports + 1] = {
					block = spanIndex, start = at - span.start, stop = finish - span.start,
					message = namespace.error.message,
				}
			end
			local declaredNames = {}
			for index = 1, #namespace.order do
				local held = namespace.order[index]
				if index > beforeCount or beforeTypes[held] ~= namespace.types[held] then
					declaredNames[#declaredNames + 1] = held
				end
			end
			local written = #declaredNames > 0
				and cdef.annotations(namespace, declaredNames) or ""
			if written and written ~= "" then parts[#parts + 1] = written end
		end
	end
	if merged ~= nil then namespaces[1] = merged end
	if ws.ffiReports == nil then ws.ffiReports = {} end
	ws.ffiReports[file] = reports
	if ws.ffiReported == nil then ws.ffiReported = {} end
	ws.ffiReported[file] = (record.cdefStamp or record.contentHash or 0)
	ws.ffiNamespaces[file] = namespaces
	noteFindings(ws, file, reports)
	-- The block was parsed even when it produced no annotation classes; a later body edit must
	-- find the cached findings and re-report them at their new spans.
	ws.ffiParsed[file] = true
	---@type lye.sig.PreparedFfiVariant
	local variant = {
		blocks = rawBlocks, lookups = lookups, errorCalls = errorCalls,
		reports = reports, namespaces = namespaces, sourceText = nil, built = nil,
	}
	if #parts == 0 then
		rememberPrepared(variant, cacheable, record.path, contentHash, rawBlocks)
		return false
	end
	local sourceText = table.concat(parts, "\n")
	local built = cdefSkeletonCache[sourceText]
	if built == nil then
		built = skeleton.build(sourceText)
		cdefSkeletonCache[sourceText] = built
	end
	variant.sourceText = sourceText
	variant.built = built
	rememberPrepared(variant, cacheable, record.path, contentHash, rawBlocks)
	local cdefFile = signatureState.get("workspace").setFile(ws, record.path .. ".ffi-cdef", sourceText,
		built, "dependency")
	local fieldsModule = signatureState.get("fields")
	for classIndex = 1, #built.classes do
		fieldsModule.classFieldsFor(ws, cdefFile.index, classIndex)
	end
	ws.ffiParsed[file] = true
	return true
end

---@type table<string, string>
local typeNameCache = {}

---@param text string
---@return string
local function typeName(text)
	local held = typeNameCache[text]
	if held ~= nil then return held end
	local name = text:gsub("^%s*const%s+", ""):gsub("^%s*struct%s+", ""):gsub("^%s*union%s+", "")
		:gsub("^%s*enum%s+", ""):gsub("%s+", "")
	name = name:gsub("%*+$", ""):gsub("%[.*%]$", "")
	typeNameCache[text] = name
	return name
end

--- The class table an `ffi.metatype` argument names, by its class name or the local a
--- `---@class` above that local gives it. 0 when the name is not a class table.
---@param ws lye.sig.Workspace
---@param file integer
---@param className string
---@return integer
local function metatypeClassOf(ws, file, className)
	local fieldsApi = signatureState.get("fields")
	local named = fieldsApi.classOf(ws, file, className)
	if named ~= 0 and ws.store:kindOf(named) == types.KIND.class then return named end
	local record = ws.files[file]
	if record == nil then return 0 end
	local localIndex
	local short = className:match("([%.%w_]+)$")
	for index = 1, columns.fileLocalCount(record.skeleton) do
		local localName = columns.fileLocalName(record.skeleton, index)
		if localName == className or localName == short then localIndex = index end
	end
	if localIndex == nil then return 0 end
	for index = 1, #record.skeleton.classes do
		local classRecord = record.skeleton.classes[index]
		if classRecord.annotatedLocal == localIndex then
			local id = fieldsApi.classOf(ws, file, classRecord.name)
			if id ~= 0 then return id end
		end
	end
	return 0
end

--- The type a written C type stands for once `ffi.metatype` gave its ctype a class: the class
--- itself, an `ffi.ptr<Class>` for each pointer, and an `ffi.array<Class>` for an array. The
--- metatype is keyed by the ctype name, so `ffi.new("wl_node[?]")` is `ffi.array<Node>` and a
--- `wl_node *` is `ffi.ptr<Node>`.
---@param ws lye.sig.Workspace
---@param file integer
---@param written string
---@return integer
local function metatypeType(ws, file, written)
	local metatypes = ws.ffiMetatype
	if metatypes == nil then return 0 end
	local name = typeName(written)
	if name == "" then return 0 end
	local metatype = metatypes[name]
	if metatype == nil or metatype == 0 then
		-- `ffi.typeof` may be read before the file's own `ffi.metatype` call in source order.
		-- The association is a property of the ctype, so the written call still answers it.
		local record = ws.files[file]
		if record == nil then return 0 end
		local text = record.text
		if text == nil then return 0 end
		if not text:find("ffi.metatype", 1, true) then return 0 end
		local quoted = name:gsub("%p", "%%%0")
		local className = text:match('ffi%.metatype%s*%(%s*["\']' .. quoted .. '["\']%s*,%s*([%w_%.:]+)')
		if type(className) ~= "string" then return 0 end
		local named = metatypeClassOf(ws, file, className)
		if named == 0 then return 0 end
		ws.ffiMetatype[name] = named
		metatype = named
	end
	local classText = ws.store:textOf(metatype)
	if classText == nil then return 0 end
	local cleaned = written:gsub("^%s*const%s+", ""):gsub("^%s*struct%s+", "")
		:gsub("^%s*union%s+", ""):gsub("^%s*enum%s+", "")
	local base, suffix = cleaned:match("^([%w_%.]+)(.*)$")
	if base == nil or base ~= name then return 0 end
	local text = classText
	local arrayOpen, arrayRest = suffix:match("^%s*(%[)(.*)$")
	if arrayOpen then
		local inner, after = arrayRest:match("^(.-)%](.*)$")
		if inner == nil then return 0 end
		inner = inner:gsub("%s+", "")
		text = "ffi.array<" .. classText .. (inner == "?" and "" or ", " .. inner) .. ">"
		if after:find("%[") then return 0 end
	else
		local stars = 0
		for _ in suffix:gmatch("%*") do stars = stars + 1 end
		for _ = 1, stars do text = "ffi.ptr<" .. text .. ">" end
	end
	local parsed = signatureState.get("context").parseFileText(ws, file, text)
	return parsed ~= nil and parsed or 0
end

---@type fun(ws: lye.sig.Workspace, file: integer): lye.cdef.Namespace[]
local workspaceNamespaces

--- The class a literal C type names, or 0.
---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@return integer
function ffi.classOf(ws, file, text)
	ffi.ensure(ws, file)
	local name = typeName(text)
	if name == "" then return 0 end
	-- A C scalar is the class the definitions give that cdata (`ffi.int64_t` for `int64_t`).
	-- Resolving the namespace first makes a typedef such as `typedef int64_t intptr_t` the same
	-- class as its scalar, so the numeric overloads see its `ffi.cnum*` parent; a struct or
	-- function typedef still goes through the class/alias declarations below.
	local namespaces = workspaceNamespaces(ws, file)
	for index = 1, #namespaces do
		local namespace = namespaces[index]
		local parsed = cdef.typeOf(namespace, text)
		if parsed ~= nil then
			local resolved = (parsed.name and cdef.resolve(namespace, parsed.name)) or parsed
			if resolved.kind == "int" then
				local notation = cdef.notation(namespace, resolved)
				if notation ~= nil and notation ~= "" and notation ~= "number" then
					local scalar = signatureState.get("fields").classOf(ws, file, notation)
					if scalar ~= 0 then return scalar end
				end
			end
		end
	end
	return signatureState.get("fields").classOf(ws, file, name)
end

--- A namespace with nothing in it, for reading a literal type that names only C builtins.
---@type lye.cdef.Namespace
local EMPTY_NAMESPACE = {
	types = {}, tags = {}, constants = {}, constantSpans = {}, order = {}, problems = {}, text = "",
}

--- The class a literal C type composed of the builtins names, or 0: `int[4]` is an
--- `ffi.array<ffi.int, 4>` and `float *` an `ffi.ptr<ffi.float>`, both declared in the
--- definitions. A scalar alone is not answered: `ffi.new("int")` is cdata the definitions type
--- through `ffi.cdata*`, and `cdef.notation` would call the value a Lua number.
---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@return integer
function ffi.builtinOf(ws, file, text)
	local context = signatureState.get("context")
	---@param namespace lye.cdef.Namespace
	---@return integer
	local function try(namespace)
		local parsed = cdef.typeOf(namespace, text)
		if not parsed then return 0 end
		if parsed.kind ~= "array" and parsed.kind ~= "pointer" then return 0 end
		local written = cdef.notation(namespace, parsed)
		if not written or written == "" then return 0 end
		return context.parseFileText(ws, file, written) or 0
	end
	-- A type string may name a typedef the file's own cdef does not declare: `ffi.new` in one
	-- module writes `"lye_token[?]"` for a struct another module declared. Try the file's blocks
	-- first, then the workspace's C namespace.
	local own = ws.ffiNamespaces[file]
	if own then
		for index = 1, #own do
			local found = try(own[index])
			if found ~= 0 then return found end
		end
	end
	local all = workspaceNamespaces(ws, file)
	for index = 1, #all do
		if not own or own[index] ~= all[index] then
			local found = try(all[index])
			if found ~= 0 then return found end
		end
	end
	-- A file with no cdef at all still writes the builtin C type names (`ffi.new("int[4]")`);
	-- those need only the builtins namespace.
	return try(EMPTY_NAMESPACE)
end

---@param tree lye.Tree
---@param node integer
---@return string?
local function stringAt(tree, node)
	if node == 0 then return nil end
	if tree:kind(node) == ast.KIND.string then
		local value = tree:value(node)
		if type(value) == "string" then return value end
	end
	return nil
end

---@param ws lye.sig.Workspace
---@param file integer
---@param tree lye.Tree
---@param node integer the `__index = X` value
---@return integer
local function classOfIndex(ws, file, tree, node)
	if node == 0 then return 0 end
	local kind = tree:kind(node)
	local name
	if kind == ast.KIND.prefix then
		name = tree:callee(node)
	end
	if name then
		local fieldsApi = signatureState.get("fields")
		local found = fieldsApi.classOf(ws, file, name)
		if found ~= 0 then return found end
		local record = ws.files[file]
		if record == nil or record.skeleton == nil then return 0 end
		for _, fn in ipairs(record.skeleton.functions) do
			if fn.className == name and columns.paramCount(fn) > 0
				and columns.paramName(fn, 1) == "self" then
				local paramText = columns.paramTypeText(fn, 1)
				if paramText ~= nil then
					local declared = fieldsApi.classOf(ws, file, typeName(paramText))
					if declared ~= 0 then return declared end
				end
			end
		end
	end
	return 0
end

--- A function pointer parameter accepts a Lua string as well as the pointer it names: a Lua
--- string is a byte pointer to the C function.
---@param namespace lye.cdef.Namespace
---@param param lye.cdef.Type
---@return boolean
local function acceptsLuaString(namespace, param)
	local resolved = cdef.resolve(namespace, param.name or "") or param
	if resolved.kind ~= "pointer" or resolved.target == nil then return false end
	local target = resolved.target
	if target.kind == "void" then
		-- Only a const void pointer takes a Lua string: `void *dst` is a buffer to write, not
		-- bytes to read.
		return resolved.isConst == true or target.isConst == true
	end
	if target.kind == "char" then return true end
	local name = target.name or ""
	if name == "uint8_t" or name == "int8_t" or name == "unsigned char"
		or name == "signed char" or name == "char" then return true end
	return false
end

--- The signature a parsed C function declaration has. This is the one place a cdef function is
--- turned into a callable: `ffi.C`, a function-pointer typedef and a cast function pointer all
--- read the same parameter and return notation.
---@param ws lye.sig.Workspace
---@param file integer
---@param namespace lye.cdef.Namespace
---@param declared lye.cdef.Type
---@param cast boolean? a cast function pointer, whose `void *` is an opaque Lua value
---@return integer
local function functionTypeOf(ws, file, namespace, declared, cast)
	if declared.kind ~= "function" then return 0 end
	local parts = {}
	local params = declared.params or {}
	for paramIndex = 1, #params do
		local param = assert(params[paramIndex])
		local written = cdef.notation(namespace, param, "parameter")
		-- LuaJIT converts a Lua number to a C integer parameter, including the 64-bit ones it
		-- hands back as cdata; the parameter position takes both.
		local resolved = assert(cdef.resolve(namespace, param.name or "") or param)
		if resolved.kind == "pointer" and resolved.target and resolved.target.kind == "void" then
			-- A cast function pointer's `void *` is an opaque Lua value: the annotations around
			-- the call may describe it as an object shape. A C function declaration keeps its
			-- pointer type, so a non-const pointer still refuses a Lua string.
			if cast then written = "unknown" end
		elseif resolved.kind == "int" and (resolved.name == "size_t" or resolved.name == "ssize_t"
			or resolved.name == "ptrdiff_t" or resolved.name == "intptr_t"
			or resolved.name == "uintptr_t" or resolved.name == "int64_t"
			or resolved.name == "uint64_t" or resolved.name == "long"
			or resolved.name == "long long" or resolved.name == "unsigned long"
			or resolved.name == "unsigned long long") then
			written = "number|" .. written
		end
		if acceptsLuaString(namespace, param) then written = "string|" .. written end
		parts[#parts + 1] = written
	end
	if declared.variadic then parts[#parts + 1] = "..." end
	local returned = declared.returns and cdef.notation(namespace, declared.returns)
	local text = "fun(" .. table.concat(parts, ", ") .. ")"
	if returned and returned ~= "nil" then text = text .. ": " .. returned end
	local parsed = signatureState.get("context").parseFileText(ws, file, text)
	return parsed ~= nil and parsed or 0
end

---@param ws lye.sig.Workspace
---@param path string
---@return integer?
local function cdefFileAt(ws, path)
	local held = ws.fileByPath[path]
	if held ~= nil then
		local record = ws.files[held]
		if record ~= nil and not record.removed then return held end
	end
	local loaded = signatureState.get("persist").ensureFile(ws, path)
	return loaded and loaded.index or nil
end

--- The workspace's own cdef files, in canonical path order. Root discovery is the workspace
--- namespace's stable source; a dependency outside those roots is visible only through the
--- reader's require closure.
---@param ws lye.sig.Workspace
---@param path string
---@return boolean
local function inWorkspaceRoot(ws, path)
	---@param root string?
	---@return boolean
	local function under(root)
		if type(root) ~= "string" or root == "" then return false end
		while #root > 1 and root:sub(-1) == "/" do root = root:sub(1, -2) end
		return path == root or path:sub(1, #root + 1) == root .. "/"
	end
	if under(ws.config.root) then return true end
	for _, library in ipairs(ws.config.libraryRoots or {}) do
		if under(library) then return true end
	end
	return false
end

---@param ws lye.sig.Workspace
---@return integer[]
local function workspaceCdefFiles(ws)
	local index = indexOf(ws)
	if not index.scanned and not ws.private then ffi.discover(ws) end
	local held = ws.ffiWorkspaceCdefs
	if held ~= nil and held.index == index and held.revision == ws.revision
		and held.fileCount == ws.fileCount then
		return held.list
	end
	local paths, seen = {}, {}
	for fileIndex = 1, ws.fileCount do
		local record = ws.files[fileIndex]
		if record ~= nil and not record.removed and record.skeleton ~= nil
			and #(record.skeleton.cdefs or {}) > 0 and record.path ~= nil
			and not seen[record.path] and inWorkspaceRoot(ws, record.path) then
			seen[record.path] = true
			paths[#paths + 1] = record.path
		end
	end
	table.sort(paths)
	local list = {}
	for pathIndex = 1, #paths do
		local file = cdefFileAt(ws, paths[pathIndex])
		if file ~= nil then list[#list + 1] = file end
	end
	ws.ffiWorkspaceCdefs = {
		index = index, revision = ws.revision, fileCount = ws.fileCount, list = list,
	}
	return list
end

---@param ws lye.sig.Workspace
---@param file integer
---@return integer[]
local function requireClosure(ws, file)
	local closures = ws.ffiClosures
	if closures == nil then closures = {}; ws.ffiClosures = closures end
	local held = closures[file]
	if held ~= nil and held.revision == ws.revision and held.fileCount == ws.fileCount then
		return held.list
	end
	local list = { file }
	local visited = { [file] = true }
	local module = signatureState.get("module")
	local at = 1
	while at <= #list do
		local record = ws.files[list[at]]
		at = at + 1
		if record ~= nil and not record.removed and record.skeleton ~= nil then
			local requires = record.skeleton.requires or {}
			for requireIndex = 1, #requires do
				local target = module.requiredFile(ws, record.index, requires[requireIndex].name)
				if target ~= nil and not visited[target.index] then
					visited[target.index] = true
					list[#list + 1] = target.index
				end
			end
		end
	end
	closures[file] = { revision = ws.revision, fileCount = ws.fileCount, list = list }
	return list
end

--- Load and ensure every cdef file this workspace defines or reaches, before any body runs.
--- Answers then do not depend on which file's body happened to parse a cdef first.
---@param ws lye.sig.Workspace
---@return nil
function ffi.prepare(ws)
	if ws.ffiDisabled then return end
	local count = ws.fileCount
	for index = 1, count do
		local record = ws.files[index]
		if record ~= nil and not record.removed and record.skeleton ~= nil
			and #(record.skeleton.cdefs or {}) > 0 and ws.ffiParsed[index] ~= true then
			ffi.ensure(ws, index)
		end
	end
end

--- Every cdef block in the workspace, in file order. A module's header is part of the
--- program's C namespace, so `ffi.C` reads the same symbols whichever file wrote it.
---@param ws lye.sig.Workspace
---@param file integer
---@return lye.cdef.Namespace[]
workspaceNamespaces = function(ws, file)
	local out = {}
	local seen = {}
	---@param index integer?
	local function add(index)
		if index == nil or seen[index] then return end
		seen[index] = true
		local record = ws.files[index]
		if record and not record.removed and record.skeleton
			and #(record.skeleton.cdefs or {}) > 0 then
			ffi.ensure(ws, index)
			local list = ws.ffiNamespaces[index]
			if list then for at = 1, #list do out[#out + 1] = list[at] end end
		end
	end
	add(file)
	local roots = workspaceCdefFiles(ws)
	for index = 1, #roots do add(roots[index]) end
	local closure = requireClosure(ws, file)
	for index = 1, #closure do add(closure[index]) end
	return out
end

--- Build the type `ffi.load` returns: the functions this file's CDEF blocks declared. The class
--- is per file and cached; its fields are parsed through the same context the annotations use,
--- so a `size_t` parameter keeps the name the header wrote.
---@param ws lye.sig.Workspace
---@param file integer
---@return integer
local function loadedSymbols(ws, file)
	local held = ws.ffiLoaded[file]
	if held ~= nil then return held end
	local namespaces = workspaceNamespaces(ws, file)
	if not namespaces or #namespaces == 0 then ws.ffiLoaded[file] = 0; return 0 end
	local context = signatureState.get("context")
	local fields = {}
	for _, namespace in ipairs(namespaces) do
		for _, name in ipairs(namespace.order) do
			local declared = namespace.types[name]
			if declared and declared.kind == "function" then
				local parts = {}
				local params = declared.params or {}
				for paramIndex = 1, #params do
					local param = assert(params[paramIndex])
					local written = cdef.notation(namespace, param, "parameter")
					if acceptsLuaString(namespace, param) then written = "string|" .. written end
					parts[#parts + 1] = written
				end
				if declared.variadic then parts[#parts + 1] = "..." end
				local returned = declared.returns and cdef.notation(namespace, declared.returns)
				local text = "fun(" .. table.concat(parts, ", ") .. ")"
				if returned and returned ~= "nil" then text = text .. ": " .. returned end
				local parsed = context.parseFileText(ws, file, text)
				if parsed ~= nil then fields[name] = parsed end
			end
		end
	end
	if next(fields) == nil then ws.ffiLoaded[file] = 0; return 0 end
	local record = ws.files[file]
	local source = record and record.path or ("ffi-load-" .. file)
	local class = ws.store:classType("ffi.namespace", {}, fields, {}, source)
	ws.ffiLoaded[file] = class
	return class
end

--- One symbol a cdef declared, as the kernel type `ffi.C` reads it: functions become their
--- signature, a class becomes the class it names. 0 when no block declares the name.
---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer
function ffi.namespaceField(ws, file, name)
	ffi.ensure(ws, file)
	local namespaces = workspaceNamespaces(ws, file)
	for index = 1, #namespaces do
		local namespace = namespaces[index]
		local declared = namespace.types[name]
		if declared then
			if declared.kind == "function" then
				local parsed = functionTypeOf(ws, file, namespace, declared)
				if parsed ~= 0 then return parsed end
			else
				local written = cdef.notation(namespace, declared)
				if written and written ~= "" then
					return signatureState.get("context").parseFileText(ws, file, written) or 0
				end
			end
		end
	end
	return 0
end

--- The class a written C type string names, wrapper notation first: `int[4]` is the array class,
--- `Vec *` the pointer class, and a bare scalar or struct the class it names.
---@param ws lye.sig.Workspace
---@param file integer
---@param written string
---@return integer
local function classForLiteral(ws, file, written)
	-- A written pointer or array is a wrapper around the struct, not the struct: `ffi.new("Vec *")`
	-- gives `ffi.ptr<Vec>`. Ask the cdef notation first when the spelling carries `*` or `[`.
	local class = 0
	if written:find("%*%s*$") or written:find("%[") then
		class = ffi.builtinOf(ws, file, written)
	end
	if class == 0 then class = ffi.classOf(ws, file, written) end
	if class == 0 then class = ffi.builtinOf(ws, file, written) end
	return class
end

--- The `ffi.ctype<T>` application for a class `inner`, or 0 when the class cannot be named.
---@param ws lye.sig.Workspace
---@param file integer
---@param inner integer
---@return integer
local function ctypeOf(ws, file, inner)
	if inner == 0 then return 0 end
	local written = ws.store:display(inner)
	if written == nil or written == "" then return 0 end
	local context = signatureState.get("context")
	local ctype = context.parseFileText(ws, file, "ffi.ctype<" .. written .. ">")
	if ctype ~= nil and ctype ~= 0 then return ctype end
	return context.parseFileText(ws, file, "ffi.ctype<ffi.dynamic*>") or 0
end

--- The callable an inline C function-pointer type names (`int32_t(*)(void *, void **)`), or 0.
--- The parsed type goes through the same `functionTypeOf` path a cdef function does, so a cast
--- function pointer has typed parameters and the C return type.
---@param ws lye.sig.Workspace
---@param file integer
---@param written string
---@return integer
function ffi.functionPointerOf(ws, file, written)
	if ws.ffiDisabled then return 0 end
	ffi.ensure(ws, file)
	local namespaces = workspaceNamespaces(ws, file)
	if #namespaces == 0 then namespaces = { EMPTY_NAMESPACE } end
	for index = 1, #namespaces do
		local namespace = namespaces[index]
		local parsed = cdef.typeOf(namespace, written)
		if parsed ~= nil then
			local resolved = parsed.name and cdef.resolve(namespace, parsed.name) or parsed
			local target = resolved
			while target and target.kind == "pointer" do target = target.target end
			if target and target.kind == "function" then
				return functionTypeOf(ws, file, namespace, target, true)
			end
		end
	end
	return 0
end

--- The class an inline function-pointer cast yields: a callback cdata inheriting `ffi.cb*`
--- (`:free` and `:set`) with its own `__call` carrying the C signature. A named typedef already
--- has such a class from `cdef.annotations`; this builds the same shape for `int (*)(int)`, whose
--- written spelling is not a name any annotation can refer to.
---@param ws lye.sig.Workspace
---@param file integer
---@param written string
---@param callable integer
---@return integer
local function anonymousCallbackClass(ws, file, written, callable)
	local store = ws.store
	local parent = classForLiteral(ws, file, "ffi.cb*")
	if parent == 0 then return callable end
	local stem = written:gsub("%s+", ""):gsub("[^%w_]", "_")
	local name = "ffi.cb_" .. tostring(#written) .. "_" .. stem
	local class = store:classType(name, nil, nil, nil, "ffi.callback")
	if store:classDef(class) == nil then
		local params = { class }
		local paramCount = store:vecCount(1, callable)
		for index = 1, paramCount do params[#params + 1] = store:vecAt(1, callable, index) end
		local returns = {}
		local returnCount = store:vecCount(2, callable)
		for index = 1, returnCount do returns[index] = store:vecAt(2, callable, index) end
		local variadic = store:hasFlag(callable, types.FLAG.VARIADIC)
		local call = store:fn(params, returns, {
			method = true,
			isVariadic = variadic,
			variadic = variadic and store:wordAt(callable, 3) or nil,
		})
		store:defineClass(class, { __call = call }, { parent }, nil, nil, nil)
	end
	return class
end

--- The result of an `ffi.*` call whose first argument is the written C type `written`. This is the
--- one rule both the checker and soft evaluation type the dialect with; a call without a literal
--- is not its input (the caller falls back to the definitions).
---@param ws lye.sig.Workspace
---@param file integer
---@param callee string
---@param written string
---@return integer
function ffi.callOfLiteral(ws, file, callee, written)
	if ws.ffiDisabled then return 0 end
	ffi.ensure(ws, file)
	if callee == "ffi.load" then return loadedSymbols(ws, file) end
	if callee == "ffi.cast" and written ~= "" then
		local callable = ffi.functionPointerOf(ws, file, written)
		if callable ~= 0 then
			-- A written function pointer is a callback value in LuaJIT, and the class holds its
			-- `:free`/`:set` and its `__call`. A named typedef carries the cdef's typed
			-- `__call`; an inline pointer has only the generic `ffi.cb` row, so it keeps the C
			-- signature (the callable a caller uses, with the header's parameters).
			local callback = classForLiteral(ws, file, written)
			if callback == 0 then return callable end
			local name = ws.store:textOf(callback)
			if name == "ffi.cb" or name == "ffi.cb*" then
				return anonymousCallbackClass(ws, file, written, callable)
			end
			return callback
		end
	end
	local metatype = metatypeType(ws, file, written)
	if metatype ~= 0 then
		if callee == "ffi.typeof" then return ctypeOf(ws, file, metatype) end
		return metatype
	end
	local class = classForLiteral(ws, file, written)
	if class == 0 then
		-- A name no header declared is unknown, not the generic cdata the definitions give
		-- every `ffi.new`: the string said which type was wanted and there is none.
		if callee == "ffi.new" then return ws.store:unknownType() end
		return 0
	end
	if callee == "ffi.typeof" then
		return ctypeOf(ws, file, class)
	end
	return class
end

--- The callable C calls a callback through: a cdef's function-pointer typedef
--- (`typedef int (*cb)(char *, size_t)`) or a pointer written in place (`int (*)(char *)`), built
--- through the same notation the other cdef functions use. 0 when the text names neither.
---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer
function ffi.callbackOf(ws, file, name)
	ffi.ensure(ws, file)
	local namespaces = workspaceNamespaces(ws, file)
	if #namespaces == 0 then namespaces = { EMPTY_NAMESPACE } end
	for index = 1, #namespaces do
		local namespace = namespaces[index]
		local declared = namespace.types[name]
		local resolved = declared
		if declared then
			if declared.kind == "typedef" and declared.name then
				resolved = cdef.resolve(namespace, declared.name) or declared
			end
		else
			-- A pointer written in place (`int (*)(char *)`) rather than a typedef's name.
			local parsed = cdef.typeOf(namespace, name)
			resolved = parsed and parsed.name and cdef.resolve(namespace, parsed.name) or parsed
		end
		if resolved then
			local target = resolved
			while target and target.kind == "pointer" do target = target.target end
			if target and target.kind == "function" then
				-- A C callback's parameters arrive from C, not from Lua, so they keep the exact
				-- written notation: a `char *` is a pointer and a `size_t` is its cdata type.
				local parts = {}
				local params = target.params or {}
				for paramIndex = 1, #params do
					parts[#parts + 1] = cdef.notation(namespace, params[paramIndex], "parameter")
				end
				if target.variadic then parts[#parts + 1] = "..." end
				local returned = target.returns and cdef.notation(namespace, target.returns)
				local text = "fun(" .. table.concat(parts, ", ") .. ")"
				if returned and returned ~= "nil" then text = text .. ": " .. returned end
				local parsed = signatureState.get("context").parseFileText(ws, file, text)
				if parsed ~= nil and parsed ~= 0 then return parsed end
			end
		end
	end
	return 0
end

--- The result of an `ffi.*` call written in a parser tree, or 0 when this is not one the plugin
--- types.
---@param ws lye.sig.Workspace
---@param file integer
---@param callee string
---@param tree lye.Tree
---@param node integer
---@return integer
function ffi.callOf(ws, file, callee, tree, node)
	if ws.ffiDisabled then return 0 end
	local name = callee:match("^ffi%.([%a_][%w_]*)$")
	if not name or not ffi.callNames[name] then return 0 end
	ffi.ensure(ws, file)
	if callee == "ffi.load" then return ffi.callOfLiteral(ws, file, callee, "") end
	local first = stringAt(tree, tree:argAt(node, 1))
	if not first and callee == "ffi.metatype" then
		-- `ffi.metatype(ffi.typeof("T"), mt)`: take the nested typeof's literal.
		local argument = tree:argAt(node, 1)
		if tree:kind(argument) == ast.KIND.call then
			first = stringAt(tree, tree:argAt(argument, 1))
		end
	end
	if not first and callee ~= "ffi.metatype" then return 0 end
	if callee ~= "ffi.metatype" and first ~= nil then return ffi.callOfLiteral(ws, file, callee, first) end
	do
		local metatable = tree:argAt(node, 2)
		local chosen = first and classForLiteral(ws, file, first) or 0
		if metatable ~= 0 then
			local kind = tree:kind(metatable)
			if kind == ast.KIND.prefix then
				local className = tree:callee(metatable)
				local named = className and metatypeClassOf(ws, file, className) or 0
				if named ~= 0 then chosen = named end
			end
			if tree:kind(metatable) == ast.KIND.table then
				for index = 1, tree:fieldCount(metatable) do
					local field = tree:fieldName(metatable, index)
					local value = tree:fieldValue(metatable, index) or 0
					if field == "__index" then
						local indexed = classOfIndex(ws, file, tree, value)
						if indexed ~= 0 then chosen = indexed end
					end
				end
			end
		end
		-- The metatype class is the `__index` table's class plus the methods that table declares.
		local indexName
		if metatable ~= 0 then
			if tree:kind(metatable) == ast.KIND.table then
				for index = 1, tree:fieldCount(metatable) do
					if tree:fieldName(metatable, index) == "__index" then
						local value = tree:fieldValue(metatable, index) or 0
						if value ~= 0 then
							local kind = tree:kind(value)
							if kind == ast.KIND.prefix then indexName = tree:callee(value) end
						end
					end
				end
			end
		end
		if indexName then
			local fieldsApi = signatureState.get("fields")
			local record = ws.files[file]
			if record == nil or record.skeleton == nil then return chosen end
			-- A `---@class` above the methods table names that table's type. The metatype's value
			-- is that class, not the C struct it is stored in: `held:kind()` is `lye.Type`'s
			-- method, and the cdata row is only its layout.
			local skeletonTable = record.skeleton
			local localIndex
			for index = 1, columns.fileLocalCount(skeletonTable) do
				if columns.fileLocalName(skeletonTable, index) == indexName then localIndex = index end
			end
			if localIndex then
				for index = 1, #record.skeleton.classes do
					local classRecord = record.skeleton.classes[index]
					if classRecord.annotatedLocal == localIndex then
						local id = fieldsApi.classOf(ws, file, classRecord.name)
						if id ~= 0 then chosen = id end
					end
				end
			end
			-- Methods come from the `__index` table through the skeleton's `methodTable`, so a
			-- field query resolves them whether or not this call was checked first. Only the
			-- metamethod fields the operator path reads are recorded here, and only once the
			-- answer is not a unit round's provisional one: defining them then would freeze a
			-- value derived from a cycle seed onto the class.
			local query = signatureState.get("query")
			local sig = signatureState.get("init")
			if not query.provisional(ws) then
				local extra = ws.classExtraFields[chosen]
				if not extra then extra = {}; ws.classExtraFields[chosen] = extra end
				if metatable ~= 0 and tree:kind(metatable) == ast.KIND.table then
					for index = 1, tree:fieldCount(metatable) do
						local name = tree:fieldName(metatable, index)
						local value = tree:fieldValue(metatable, index) or 0
						if (name == "__add" or name == "__eq") and value ~= 0
							and tree:kind(value) == ast.KIND["function"] then
							for fnIndex = 1, #record.skeleton.functions do
								if record.skeleton.functions[fnIndex].start == tree:start(value) then
									extra[name] = sig.signatureOf(ws, file, fnIndex)
									break
								end
							end
						end
					end
				end
				if next(extra) ~= nil then
					local kernelFields = sig.classFieldsOf(ws, file, chosen)
					for name, id in pairs(extra) do kernelFields[name] = id end
					ws.store:defineClass(chosen, kernelFields, nil, nil, nil)
				end
			end
		end
		if chosen == 0 then return 0 end
		if first then ws.ffiMetatype[typeName(first)] = chosen end
		return ctypeOf(ws, file, chosen)
	end
end

--- The decoded body of a cdef literal and the mapping from its bytes back to the raw literal.
--- Exposed for definition queries that place a C declaration span in the Lua source.
ffi.blockText = blockText

return ffi
