--[[
	`ffi.cdef`, read and coloured by the plugin that owns the ffi dialect.

	The C a `ffi.cdef` call writes is not Lua, so the plugin parses it twice for two different
	readers: `tokens` colours it, and `types` turns what it declared into the classes and aliases
	the rest of the analysis resolves `---@type Vec` and `ffi.new("Vec")` against. Nothing in the
	analyzer knows what a cdef is any more; a workspace that turns this plugin off reads the same
	file with `ffi.new` typed as the plain `ffi.cdata` its definitions say.

	`ffi.C`, `ffi.load` and the callback types follow from the same declarations. They are attached
	after the document's own namespace exists, so a class the writer declared wins over the one a
	block generated, and a type the plugin contributes resolves against both.
]]

local cdef = require("lye-cdef")
local ast = require("lye-parser.ast")
local rapidhash = require("rapidhash")
local KIND = ast.KIND

--- Entries each cache keeps. A session edits a file once per keystroke, so the text that was
--- analysed a moment ago is never analysed again; only the handful of documents a session still
--- has open are worth holding. The cap is what keeps the memory of a long session flat.
local KEEP_BLOCKS = 8

--- A cache keyed by the digest of a text, holding the text beside the answer so that a collision
--- is a miss rather than another document's answer. The digest is short and the text it names is
--- dropped with the entry, so a document a keystroke replaced does not stay alive in the key.
--- Each cache's answer has its own type, so the entries carry it rather than `unknown`.
---@class lye.plugin.ffi.BlockCache
---@field entries table<string, { text: string, value: lye.plugin.ffi.Block, at: integer }>
---@field count integer the entries held, never more than `keep`
---@field keep integer
---@field clock integer

---@param keep integer
---@return lye.plugin.ffi.BlockCache
local function blockCache(keep)
	return { entries = {}, count = 0, keep = keep, clock = 0 }
end

--- is the one, which is what makes a collision harmless.
---@generic T
---@param held { entries: table<string, { text: string, value: T, at: integer }>, count: integer, keep: integer, clock: integer }
---@param text string
---@return { text: string, value: T, at: integer }?
local function entryOf(held, text)
	local entry = held.entries[rapidhash.hex(text)]
	if entry and entry.text == text then return entry end
end

--- Keep a value under the digest of its text, dropping the oldest entry once the cap is met.
---@generic T
---@param held { entries: table<string, { text: string, value: T, at: integer }>, count: integer, keep: integer, clock: integer }
---@param text string
---@param value T
local function keep(held, text, value)
	local key = rapidhash.hex(text)
	local entry = held.entries[key]
	if entry and entry.text == text then
		entry.value = value
		return
	end
	if not entry then held.count += 1 end
	held.clock += 1
	held.entries[key] = { text = text, value = value, at = held.clock }
	while held.count > held.keep do
		local oldestKey, oldestAt
		for entryKey, candidate in pairs(held.entries) do
			if not oldestAt or candidate.at < oldestAt then
				oldestKey, oldestAt = entryKey, candidate.at
			end
		end
		if not oldestKey then break end
		held.entries[oldestKey] = nil
		held.count -= 1
	end
end

-- Declared here because the colour pass reads a cdef before the type pass is written below.
---@type fun(tree: lye.Tree, source: string, argument: integer): string
local cdefText

local ffiPlugin = {}

--- What a name of a declaration is, in the vocabulary the server advertises.
---@type table<string, string>
local DECLARED = {
	keyword = "keyword", type = "type", class = "class", member = "property",
	constant = "property", ["function"] = "function", number = "number", variable = "variable",
	comment = "comment",
}

--- A block already parsed: the C namespace, the token spans and the annotations built from them.
---@class lye.plugin.ffi.Block
---@field declared lye.cdef.Namespace
---@field spans { start: integer, stop: integer, kind: string }[]

--- The blocks already parsed, by a digest of their own text: a cdef is read on every keystroke, and
--- the colour pass and the type pass ask for the same block. A handful is all a file has; the entry
--- holds the C namespace, the token spans and the annotations built from them, so the table is
--- kept small and the oldest block is dropped when it is full rather than grown forever.
local parsed = blockCache(KEEP_BLOCKS)

---@param text string the block
local function blockOf(text)
	local entry = entryOf(parsed, text)
	if entry then
		local held = entry.value
		if held then return held end
	end
	---@type lye.cdef.Namespace
	local declared = cdef.parse(text)
	---@type lye.plugin.ffi.Block
	local block = {
		declared = declared,
		spans = cdef.spans(declared),
	}
	keep(parsed, text, block)
	return block
end

--- `=` signs a long one was written with. The parser reports offsets into the text it was handed,
--- and a reader has to be told where in their file that is. A quoted string with escapes in it
--- would drift — a cdef is written as a long string in practice.
---@param tree lye.Tree
---@param written string the document
---@param argument integer the string node the cdef was written as
---@param offset integer 1-based, into the text the parser read
---@return integer
local function cdefTextStart(tree, written, argument, offset)
	local source = written:sub(tree:start(argument), tree:stop(argument))
	local level = source:match("^%[(=*)%[")
	local opened = 1
	if level then opened = 2 + #level end
	return tree:start(argument) + opened + offset - 1
end

--- Where a call hands text to `ffi.cdef`: the first argument of `ffi.cdef`, the second of
--- `pcall(ffi.cdef, …)` (the third for `xpcall`, after the message handler). Nil for any other call.
---@param tree lye.Tree
---@param node integer the call node
---@param callName fun(node: lye.Node): string?
---@return integer? position
local function cdefPosition(tree, node, callName)
	-- A bare call carries its name on the call itself; a dotted one on the field the analyzer's
	-- `callName` names, or on the prefix it targets when no analyzer reader was handed over.
	local called = tree:callee(node)
	if not called and callName then called = callName(tree:node(node)) end
	if not called then
		local target = tree:target(node)
		if target and tree:kind(target) == KIND.prefix then called = tree:callee(target) end
	end
	local position
	if called == "ffi.cdef" then
		position = 1
	elseif called == "pcall" then
		position = 2
	elseif called == "xpcall" then
		position = 3
	else
		return nil
	end
	if position > 1 then
		local first = position <= tree:argCount(node) and tree:argAt(node, 1) or nil
		if not first or tree:kind(first) ~= KIND.index or tree:field(first) ~= "cdef" then
			return nil
		end
		local target = tree:target(first)
		if not target or tree:kind(target) ~= KIND.prefix or tree:callee(target) ~= "ffi" then
			return nil
		end
	end
	if position > tree:argCount(node) then return nil end
	return position
end

--- The string a call hands to `ffi.cdef` when it writes one in place. A text built from pieces is
--- read by `literalCdefText` instead.
---@param tree lye.Tree
---@param node integer the call node
---@param callName fun(node: lye.Node): string?
local function cdefArgument(tree, node, callName)
	local position = cdefPosition(tree, node, callName)
	if not position then return nil end
	local argument = tree:argAt(node, position)
	if tree:kind(argument) == KIND.string and type(tree:value(argument)) == "string" then
		return argument
	end
end

--- analyzer's own reader; the fallback keeps the colour hook usable when a caller hands it only a
--- parse tree.
---@param context lye.plugin.TokenContext
---@param node integer
local function callNameOf(context, node)
	if context.callName then return context.callName(context.parsed:node(node)) end
	local tree = context.parsed
	local target = tree:target(node)
	local field = tree:field(node) or (target and tree:field(target))
	if not field then return nil end
	local base = target and tree:target(target)
	local owner = base and tree:callee(base)
	return owner and (owner .. "." .. field) or field
end

---@param context lye.plugin.TokenContext
---@return lye.plugin.Span[]
function ffiPlugin.tokens(context)
	local tree, text, map = context.parsed, context.text, context.map
	local spans = {}
	-- The calls of the document, from the index the parser keeps: a plugin is asked about
	-- the same document on every keystroke, and walking every node to find a call is the walk
	-- this one is over.
	---@param node lye.Node
	local function nameOf(node) return callNameOf(context, node:index()) end
	for at = 1, tree:kindCount(KIND.call) do
		local node = tree:kindAt(KIND.call, at)
		local argument = cdefArgument(tree, node, nameOf)
		if argument then
			local written = cdefText(tree, text, argument)
			local from = cdefTextStart(tree, text, argument, 1)
			for _, span in ipairs(blockOf(written).spans) do
				local kind = DECLARED[span.kind]
				local first, last = from + span.start - 1, from + span.stop - 1
				-- What lye read out of text a lowering plugin wrote has no place in the
				-- document, and a block the plugin wrote is one lye should not colour.
				if kind and not map:rangeIsWritten(first, last) then
					local firstByte, stop = map:toOriginalRange(first, last)
					spans[#spans + 1] = { from = firstByte, to = stop, type = kind }
				end
			end
		end
	end
	return spans
end

--- written as `"typedef int A;\ntypedef int B;"` would hand the C parser a backslash instead of
--- the newline between the declarations. Long-bracket strings are already exactly what they say.
---@param text string
local function decodeString(text)
	if not text:find("\\", 1, true) then return text end
	local out = {} ---@type string[]
	---@param piece string
	local function add(piece) out[#out + 1] = piece end
	local at = 1
	while at <= #text do
		local char = text:sub(at, at)
		if char ~= "\\" then
			add(char)
			at += 1
		else
			local following = text:sub(at + 1, at + 1)
			---@type table<string, string>
			local escapes = {
				n = "\n", t = "\t", r = "\r", a = "\a", b = "\b", f = "\f", v = "\v",
				["\\"] = "\\", ['"'] = '"', ["'"] = "'", ["\n"] = "\n",
			}
			local simple = escapes[following]
			if simple then
				add(simple)
				at += 2
			elseif following:match("%d") then
				local digits = assert(text:sub(at + 1, at + 3):match("^%d%d?%d?"), "a decimal escape has digits")
				add(string.char(assert(tonumber(digits))))
				at += 1 + #digits
			elseif following == "x" then
				local hex = text:sub(at + 2, at + 3)
				local byte = tonumber(hex, 16)
				if byte then add(string.char(byte)) end
				at += 4
			elseif following == "z" then
				at += 2
				while text:sub(at, at):match("%s") do at += 1 end
			else
				add(following)
				at += 2
			end
		end
	end
	return table.concat(out)
end

--- The text a `ffi.cdef` call hands the C parser: a long string as it stands, a quoted Lua string
--- with its escapes read.
---@param tree lye.Tree
---@param source string
---@param argument integer the string node
---@return string
function cdefText(tree, source, argument)
	local written = tree:value(argument)
	if type(written) ~= "string" then return "" end
	local first = source:sub(tree:start(argument), tree:start(argument))
	if first == '"' or first == "'" then return decodeString(written) end
	return written
end

return ffiPlugin
