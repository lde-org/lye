--[[
	Streaming content hashes for the skeleton.

	rapidhash is called through a small FFI shim so a hash never passes through a boxed 64-bit
	value, a hex string or `tonumber(uint64)`. A body hash is accumulated as 32-bit words in an
	FFI array and hashed once; token text is hashed once per distinct string and remembered in a
	plain table. Every hash is truncated to the low 52 bits and stays a non-negative Lua number,
	so a persisted hash round-trips through `string.buffer` exactly.
]]

local ffi = require("ffi")
local bit = require("bit")
local jit = require("jit")
local buffer = require("string.buffer")
local lexer = require("lye-lexer")

ffi.cdef[[
	uint64_t rapidhash_core_hash(const void *key, size_t len, uint64_t seed);
]]

local librarySuffix = jit.os == "Windows" and ".dll" or (jit.os == "OSX" and ".dylib" or ".so")
local modulePath = package.searchpath and package.searchpath("rapidhash", package.path)
local core
if modulePath then
	local moduleDir = assert(modulePath:match("^(.*)[/\\][^/\\]+$"))
	core = ffi.load(moduleDir .. "/rapidhash_core" .. librarySuffix)
else
	-- A compiled program keeps the Lua module in its preload table, not on package.path. Its
	-- native library is static-linked into the image or extracted beside the bundle, and lde's
	-- ffi.load remap resolves the leaf name to it.
	assert(require("rapidhash"))
	core = ffi.load("rapidhash_core" .. librarySuffix)
end

local hash = {}

-- One result cell, viewed as its two halves. A hash call stores into it, so only the C
-- function's return value is boxed and only for the duration of the call.
local result = ffi.new("uint64_t[1]")
local halves = ffi.cast("uint32_t*", result)

--- The 52-bit truncation. `hi` carries 32 fresh bits and `lo` 20 more, which is under 2^53 and
--- therefore exact as a double.
---@return integer
local function resultValue()
	return bit.band(halves[0], 0xFFFFF) * 4294967296 + halves[1]
end

local textHashes = {}

--- The low 32 bits of a string's hash, computed once per distinct string.
---@param text string
---@return integer
function hash.textHash(text)
	local cached = textHashes[text]
	if cached then return cached end
	result[0] = core.rapidhash_core_hash(text, #text, 0)
	local value = bit.tobit(halves[0])
	textHashes[text] = value
	return value
end


---@param value integer
---@param accumulator integer
---@return integer
function hash.mixLow(value, accumulator)
	return bit.bxor(bit.rol(accumulator, 5), bit.tobit(value + 0x9E3779B9))
end

---@param value integer
---@param accumulator integer
---@return integer
function hash.mixHigh(value, accumulator)
	return bit.bxor(bit.rol(accumulator, 7), bit.tobit(value * 3 + 0x85EBCA6B))
end

---@param lo integer
---@param hi integer
---@return integer
function hash.fold(lo, hi)
	return bit.band(lo % 4294967296, 0xFFFFF) * 4294967296 + hi % 4294967296
end

---@param lo integer
---@param hi integer
---@param text string?
---@return integer lo
---@return integer hi
function hash.mixText(lo, hi, text)
	if not text then return lo, hi end
	local value = hash.textHash(text)
	return hash.mixLow(value, lo), hash.mixHigh(value, hi)
end

---@param value string.buffer
---@return integer
function hash.buffer(value)
	local pointer, length = value:ref()
	result[0] = core.rapidhash_core_hash(pointer, length, 0)
	return resultValue()
end

--- The public 52-bit hashes Phase 3 imports for content and structural keys.
---@param text string
---@return integer
function hash.hash52(text)
	result[0] = core.rapidhash_core_hash(text, #text, 0)
	return resultValue()
end

--- The buffer's byte length, so a slice can be hashed in place.
---@return integer
function hash.length()
	return #hash.signatureBuffer
end

--- Hash one byte range of the shared buffer without copying it out.
---@param offset integer
---@param length integer
---@return integer
function hash.slice(offset, length)
	local pointer = hash.signatureBuffer:ref()
	result[0] = core.rapidhash_core_hash(ffi.cast("const char*", pointer + offset), length, 0)
	return resultValue()
end

--- The buffer signature and module hashes stream into. It is module-level and always reset by
--- its caller, so a build makes no buffer of its own.
---@return string.buffer
function hash.scratch()
	return hash.signatureBuffer
end

hash.signatureBuffer = buffer.new()

--- Streaming word buffer for a body hash.
local words = ffi.new("uint32_t[?]", 512)
local wordCapacity = 512

---@param needed integer
local function reserveWords(needed)
	if needed <= wordCapacity then return end
	local grown = ffi.new("uint32_t[?]", needed * 2)
	ffi.copy(grown, words, wordCapacity * 4)
	words = grown
	wordCapacity = needed * 2
end

local CHILD_MARK = 0x9E3779B9
local TOKEN_WORDS = 2
local CHILD_WORDS = 3

---@param tokens lye.lexer.Tokens
---@param offset integer
---@return integer
local function tokenAtOrAfter(tokens, offset)
	local starts, low, high = tokens.starts, 1, tokens.count
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if starts[mid] < offset then low = mid + 1 else high = mid - 1 end
	end
	return low
end
hash.tokenAtOrAfter = tokenAtOrAfter

--- The function's own tokens as one 52-bit hash, order-sensitive and position-aware: each token
--- contributes `(kind, textHash)` and each direct child contributes `(CHILD_MARK, sigLow, sigHigh)`
--- at the point in the stream where its body sits. Comments are not part of it.
---@param kind integer
---@param text string?
---@return boolean
local function isAnnotationComment(kind, text)
	return kind == lexer.KIND.comment and text ~= nil
		and (text:match("^%-%-%-@") ~= nil or text:match("^%-%-%[=*%[%s*@") ~= nil)
end

---@param tokens lye.lexer.Tokens
---@param from integer
---@param to integer
---@param children lye.skeleton.ChildSpan[]
---@param childCount integer
---@return integer
function hash.tokenDigest(tokens, from, to, children, childCount)
	local starts, kinds, texts = tokens.starts, tokens.kinds, tokens.texts
	local count = tokens.count
	local wordsWritten = 0
	local childIndex = 1
	local index = tokenAtOrAfter(tokens, from)
	while index <= count and starts[index] <= to do
		local tokenStart = starts[index]
		-- Any number of child bodies can close before this token, each writing its own three
		-- words. Reserving once for one child plus the token under-counted the writes and ran
		-- past the streaming buffer, so every write group reserves its own room.
		while childIndex <= childCount and tokenStart > (children[childIndex] --[[@as lye.skeleton.ChildSpan]]).bodyStop do
			reserveWords(wordsWritten + CHILD_WORDS)
			local child = children[childIndex] --[[@as lye.skeleton.ChildSpan]]
			local low = child.sigHash % 4294967296
			words[wordsWritten] = bit.tobit(CHILD_MARK)
			words[wordsWritten + 1] = bit.tobit(low)
			words[wordsWritten + 2] = (child.sigHash - low) / 4294967296
			wordsWritten = wordsWritten + CHILD_WORDS
			childIndex = childIndex + 1
		end
		local child = childIndex <= childCount and children[childIndex] or nil
		if child and tokenStart >= child.bodyStart then
			reserveWords(wordsWritten + CHILD_WORDS)
			local low = child.sigHash % 4294967296
			words[wordsWritten] = bit.tobit(CHILD_MARK)
			words[wordsWritten + 1] = bit.tobit(low)
			words[wordsWritten + 2] = (child.sigHash - low) / 4294967296
			wordsWritten = wordsWritten + CHILD_WORDS
			childIndex = childIndex + 1
			local childStop = child.bodyStop
			while index <= count and starts[index] <= childStop do index = index + 1 end
		else
			local kind = kinds[index]
			local text = texts[index]
			-- A plain comment is not part of a body's identity, but an annotation is: `---@type`,
			-- `---@cast` and `--[[@as T]]` change what the body means. Fold those comment tokens in
			-- so an annotation edit rechecks the body instead of keeping its old findings.
			local annotation = isAnnotationComment(kind, text)
			if kind ~= lexer.KIND.comment or annotation then
				reserveWords(wordsWritten + TOKEN_WORDS)
				words[wordsWritten] = kind
				words[wordsWritten + 1] = bit.tobit(hash.textHash(text or ""))
				wordsWritten = wordsWritten + TOKEN_WORDS
			end
			index = index + 1
		end
	end
	if childIndex <= childCount then
		while childIndex <= childCount do
			reserveWords(wordsWritten + CHILD_WORDS)
			local child = children[childIndex] --[[@as lye.skeleton.ChildSpan]]
			local low = child.sigHash % 4294967296
			words[wordsWritten] = bit.tobit(CHILD_MARK)
			words[wordsWritten + 1] = bit.tobit(low)
			words[wordsWritten + 2] = (child.sigHash - low) / 4294967296
			wordsWritten = wordsWritten + CHILD_WORDS
			childIndex = childIndex + 1
		end
	end
	result[0] = core.rapidhash_core_hash(words, wordsWritten * 4, 0)
	return resultValue()
end

--- A digest of only the annotation comments in a body, skipping nested function bodies. It is
--- the part of `bodyHash` a signature item depends on: a plain body edit leaves it unchanged, so
--- a function's signature query stays verified, while an in-body `---@type`/`---@cast`/`--[[@as]]`
--- edit changes it and invalidates that item.
---@param tokens lye.lexer.Tokens
---@param from integer
---@param to integer
---@param children { bodyStart: integer, bodyStop: integer }[]
---@param childCount integer
---@return number
function hash.annotationDigest(tokens, from, to, children, childCount)
	local starts, kinds, texts = tokens.starts, tokens.kinds, tokens.texts
	local count = tokens.count
	local wordsWritten = 0
	local childIndex = 1
	local index = tokenAtOrAfter(tokens, from)
	while index <= count and starts[index] <= to do
		local tokenStart = starts[index]
		while childIndex <= childCount and tokenStart > (children[childIndex] --[[@as lye.skeleton.ChildSpan]]).bodyStop do
			childIndex = childIndex + 1
		end
		local child = childIndex <= childCount and children[childIndex] or nil
		if child and tokenStart >= child.bodyStart then
			local childStop = child.bodyStop
			while index <= count and starts[index] <= childStop do index = index + 1 end
		else
			if isAnnotationComment(kinds[index], texts[index]) then
				reserveWords(wordsWritten + 1)
				words[wordsWritten] = bit.tobit(hash.textHash(texts[index] or ""))
				wordsWritten = wordsWritten + 1
			end
			index = index + 1
		end
	end
	if wordsWritten == 0 then return 0 end
	result[0] = core.rapidhash_core_hash(words, wordsWritten * 4, 0)
	return resultValue()
end

---@param buffer string.buffer
---@param param lye.skeleton.Param
local function putParam(buffer, param)
	buffer:put(param.name, "\0", param.typeText or "", "\0")
end

---@param buffer string.buffer
---@param generic lye.skeleton.Generic
local function putGeneric(buffer, generic)
	buffer:put(generic.name, generic.pack and "...\0" or "\0", generic.constraintText or "", "\0",
		generic.defaultText or "", "\0")
end

---@param buffer string.buffer
---@param list lye.skeleton.Param[]
---@param from integer
local function putParamsFrom(buffer, list, from)
	for index = from, #list do putParam(buffer, list[index]) end
end

---@param buffer string.buffer
---@param list lye.skeleton.Generic[]
---@param from integer
local function putGenericsFrom(buffer, list, from)
	for index = from, #list do putGeneric(buffer, list[index]) end
end

---@param buffer string.buffer
---@param list string[]
---@param from integer
local function putTextsFrom(buffer, list, from)
	for index = from, #list do buffer:put(list[index], "\0") end
end

---@param buffer string.buffer
---@param record lye.skeleton.FunctionBuild
function hash.putSignature(buffer, record)
	buffer:put(record.id, "\0", record.name or "", "\0")
	buffer:put(record.isMethod and "method\0" or "function\0")
	local params = record.params
	local count = #params
	if count > 0 then putParam(buffer, params[1]) end
	if count > 1 then putParam(buffer, params[2]) end
	if count > 2 then putParam(buffer, params[3]) end
	if count > 3 then putParam(buffer, params[4]) end
	if count > 4 then putParamsFrom(buffer, params, 5) end
	local returns = record.annotations.returns
	count = #returns
	if count > 0 then buffer:put(returns[1], "\0") end
	if count > 1 then buffer:put(returns[2], "\0") end
	if count > 2 then buffer:put(returns[3], "\0") end
	if count > 3 then buffer:put(returns[4], "\0") end
	if count > 4 then putTextsFrom(buffer, returns, 5) end
	local generics = record.annotations.generics
	count = #generics
	if count > 0 then putGeneric(buffer, generics[1]) end
	if count > 1 then putGeneric(buffer, generics[2]) end
	if count > 2 then putGeneric(buffer, generics[3]) end
	if count > 3 then putGeneric(buffer, generics[4]) end
	if count > 4 then putGenericsFrom(buffer, generics, 5) end
	local overloads = record.annotations.overloads
	count = #overloads
	if count > 0 then buffer:put(overloads[1], "\0") end
	if count > 1 then buffer:put(overloads[2], "\0") end
	if count > 2 then buffer:put(overloads[3], "\0") end
	if count > 3 then buffer:put(overloads[4], "\0") end
	if count > 4 then putTextsFrom(buffer, overloads, 5) end
	local guardParam, guardTruth = record.annotations.guardParam, record.annotations.guardTruth
	if guardParam then
		buffer:put("guard\0", guardParam, "\0", guardTruth and "1" or "0", "\0")
	end
	if record.annotations.forward then buffer:put("forward\0", record.annotations.forward, "\0") end
	if record.annotations.moduleLoad then buffer:put("module-load\0", record.annotations.moduleLoad, "\0") end
	if record.annotations.nonnil then buffer:put("nonnil\0", record.annotations.nonnil, "\0") end
	buffer:put("\1")
end

---@param record lye.skeleton.FunctionBuild
---@return lye.skeleton.Function
function hash.stableFunction(record)
	return {
		name = record.name, start = record.start, stop = record.stop,
		isMethod = record.isMethod, isVararg = record.isVararg,
		id = record.id, parent = record.parent,
		bodyStart = record.bodyStart, bodyStop = record.bodyStop,
		bodyHash = record.bodyHash, annotationHash = record.annotationHash,
		sigHash = record.sigHash, returnsHash = record.returnsHash,
		fallsOffEnd = record.fallsOffEnd, hasReturn = record.hasReturn,
		className = record.className,
		ownerExecution = record.ownerExecution, ownerLocal = record.ownerLocal,
		ownerGlobal = record.ownerGlobal,
	} --[[@as lye.skeleton.Function]]
end

--- The self-written fields of one class: names its methods write through `self` or the class
--- table. No annotation promises them, so they are not declarations: a body edit that adds or
--- renames one changes only what the class learns, and the answers built from that set are
--- invalidated on their own.
---@param class lye.skeleton.Class
---@return number
function hash.learnedHashOfClass(class)
	local lo, hi = 0, 0
	lo, hi = hash.mixText(lo, hi, class.name)
	for index = 1, #class.selfWrites do
		lo, hi = hash.mixText(lo, hi, class.selfWrites[index].field)
	end
	return hash.fold(lo, hi)
end

---@param classes lye.skeleton.Class[]
---@return number
function hash.learnedHashOfClasses(classes)
	local lo, hi = 0, 0
	for index = 1, #classes do
		local class = classes[index]
		local value = class.learnedHash or hash.learnedHashOfClass(class)
		lo = bit.bxor(bit.rol(lo, 5), bit.tobit(value % 4294967296))
		hi = bit.bxor(bit.rol(hi, 7), bit.tobit(math.floor(value / 4294967296)))
	end
	return hash.fold(lo, hi)
end

return hash
