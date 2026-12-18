--[[
	Go to definition for the C a `ffi.cdef` block declares.

	A cdef is C text inside a Lua string literal. The C parser records where each declaration
	name and struct member sits in the decoded text; this module maps those offsets back through
	the Lua literal (long-bracket opener, ignored first newline, short-string escapes) to the
	exact byte span in the Lua source. It also answers the Lua-side spellings that name a C
	symbol: `ffi.C.fn`, a library from `ffi.load`, a type string handed to `ffi.new` and friends,
	and a field of a cdef struct.
]]

local ast = require("lye-parser.ast")
local cdef = require("lye-cdef")
local syntax = require("lye-lsp.language.semantic_map")
local analyzer = require("lye-engine")

local AST_KIND = ast.KIND

local ffiDefinition = {}

---@class lye.ffi.BlockDecl
---@field kind string "type"|"tag"|"function"|"constant"|"field"
---@field name string
---@field tag string? "struct"|"union"|"enum"
---@field owner string? the struct/union/typedef a field belongs to
---@field cStart integer 1-based start in the decoded cdef body
---@field cStop integer inclusive stop in the decoded cdef body
---@field complete boolean?
---@field type lye.cdef.Type?

---@class lye.ffi.Block
---@field uri string
---@field path string
---@field start integer start of the Lua string literal
---@field stop integer inclusive end of the Lua string literal
---@field raw string the literal as written in Lua
---@field body string the decoded C text
---@field rawStarts integer[]?
---@field rawStops integer[]?
---@field skip integer bytes from the literal's first byte to the body's first byte
---@field declarations lye.ffi.BlockDecl[]
---@field tokens lye.cdef.Token[]?

---@param merged lye.cdef.Namespace?
---@return table<string, lye.cdef.Type>
local function snapshotTypes(merged)
	local out = {}
	if merged ~= nil then
		for name, held in pairs(merged.types or {}) do out[name] = held end
	end
	return out
end

---@param merged lye.cdef.Namespace?
---@return table<string, lye.cdef.Type>
local function snapshotTags(merged)
	local out = {}
	if merged ~= nil then
		for name, held in pairs(merged.tags or {}) do out[name] = held end
	end
	return out
end

---@param merged lye.cdef.Namespace?
---@return table<string, { start: integer, stop: integer }>
local function snapshotSpans(merged)
	local out = {}
	if merged ~= nil then
		for name, held in pairs(merged.constantSpans or {}) do out[name] = held end
	end
	return out
end

--- Merge declarations from an independent parse into a seed namespace another parse can resolve
--- names against. A complete type beats an incomplete forward declaration.
---@param seed lye.cdef.Namespace
---@param parsed lye.cdef.Namespace
local function mergeSeed(seed, parsed)
	for name, held in pairs(parsed.types or {}) do
		local current = seed.types[name]
		if current == nil or (current.incomplete and not held.incomplete) then
			seed.types[name] = held
		end
	end
	for name, held in pairs(parsed.tags or {}) do
		local current = seed.tags[name]
		if current == nil or (current.incomplete and not held.incomplete) then
			seed.tags[name] = held
		end
	end
	for name, value in pairs(parsed.constants or {}) do
		if seed.constants[name] == nil then seed.constants[name] = value end
	end
	for _, name in ipairs(parsed.order or {}) do
		local listed = false
		for _, held in ipairs(seed.order) do if held == name then listed = true break end end
		if not listed and seed.types[name] ~= nil then seed.order[#seed.order + 1] = name end
	end
end

--- Collect the declarations a single block wrote by comparing the namespace before and after
--- parsing this block with all blocks' names seeded, so C types from another block still parse.
---@param block lye.ffi.Block
---@param namespace lye.cdef.Namespace
---@param declarations lye.ffi.BlockDecl[]
local function captureBlock(block, namespace, declarations)
	local seen = {}
	---@param declaration lye.ffi.BlockDecl
	local function add(declaration)
		local key = tostring(declaration.kind) .. "\0" .. tostring(declaration.name) .. "\0"
			.. tostring(declaration.owner) .. "\0" .. tostring(declaration.tag) .. "\0"
			.. tostring(declaration.cStart) .. "\0" .. tostring(declaration.cStop)
		if seen[key] then return end
		seen[key] = true
		declarations[#declarations + 1] = declaration
	end
	local beforeTypes = snapshotTypes(namespace)
	local beforeTags = snapshotTags(namespace)
	local beforeSpans = snapshotSpans(namespace)
	local beforeObjects = {}
	for _, held in pairs(beforeTypes) do beforeObjects[held] = true end
	for _, held in pairs(beforeTags) do beforeObjects[held] = true end
	---@param declaration lye.ffi.BlockDecl
	local function addFields(declaration)
		local type = declaration.type
		if type == nil then return end
		local fields = type.fields
		if fields == nil and type.kind == "typedef" and type.underlying ~= nil
			and not beforeObjects[type.underlying] then
			-- An anonymous struct/union has no name of its own to be declared under; its fields
			-- belong to the typedef this block wrote. A named type already in the seed keeps its
			-- members in the block that declared them.
			fields = type.underlying.fields
		end
		for _, field in ipairs(fields or {}) do
			if field.name and field.start then
				add({
					kind = "field", name = field.name, owner = declaration.name,
					cStart = field.start, cStop = field.stop or field.start,
				})
			end
		end
	end
	local updated = cdef.parse(block.body, namespace)
	for name, held in pairs(updated.types or {}) do
		if held ~= nil and beforeTypes[name] ~= held and held.start ~= nil then
			---@type lye.ffi.BlockDecl
			local declaration = {
				kind = held.kind == "function" and "function" or "type",
				name = name, tag = held.tag or held.kind,
				cStart = held.start, cStop = held.stop or held.start,
				complete = not held.incomplete,
				type = held,
			}
			add(declaration)
			addFields(declaration)
		end
	end
	for key, held in pairs(updated.tags or {}) do
		if beforeTags[key] ~= held and held.name ~= nil and held.start ~= nil then
			---@type lye.ffi.BlockDecl
			local declaration = {
				kind = "tag", name = held.name, tag = held.tag or held.kind,
				cStart = held.start, cStop = held.stop or held.start,
				complete = not held.incomplete,
				type = held,
			}
			add(declaration)
			addFields(declaration)
		end
	end
	for name, span in pairs(updated.constantSpans or {}) do
		if beforeSpans[name] ~= span and span ~= nil and span.start ~= nil then
			add({
				kind = "constant", name = name,
				cStart = span.start, cStop = span.stop or span.start,
			})
		end
	end
	namespace = updated
end

--- Parse every block of every file, keeping source-addressable declarations. A seed namespace of
--- all blocks' names lets a function in one block use a typedef another block wrote, even when
--- blocks live in different files.
---@param entries { uri: string, path: string, blocks: { start: integer, stop: integer, raw: string }[] }[]
---@return lye.ffi.Block[]
local function buildBlocks(entries)
	local signatureFfi = require("lye-signature.ffi")
	---@type lye.ffi.Block[]
	local blocks = {}
	for _, entry in ipairs(entries) do
		for _, rawBlock in ipairs(entry.blocks or {}) do
			local body, rawStarts, rawStops, skip = signatureFfi.blockText(rawBlock.raw)
			blocks[#blocks + 1] = {
				uri = entry.uri, path = entry.path,
				start = rawBlock.start, stop = rawBlock.stop, raw = rawBlock.raw,
				body = body, rawStarts = rawStarts, rawStops = rawStops, skip = skip,
				declarations = {},
			}
		end
	end
	-- First pass: collect every name so a later block resolves a type an earlier/later file wrote.
	local seed = { types = {}, tags = {}, constants = {}, constantSpans = {}, order = {},
		problems = {}, text = "" }
	for _, block in ipairs(blocks) do
		local ok, parsed = pcall(cdef.parse, block.body)
		if ok and parsed ~= nil then mergeSeed(seed, parsed) end
	end
	-- Second pass: parse each block against the seed, recording only what this block wrote.
	for _, block in ipairs(blocks) do
		local ok = pcall(captureBlock, block, seed, block.declarations)
		if not ok then block.declarations = {} end
	end
	return blocks
end

---@type table<string, { key: string, blocks: lye.ffi.Block[] }>
local parsedBlockCache = {}

---@param uri string
---@param discover boolean?
---@return lye.ffi.Block[]
local function blocksOf(uri, discover)
	local entries = analyzer.cdefBlocks(uri, discover)
	if not entries or #entries == 0 then return {} end
	local parts = {}
	for _, entry in ipairs(entries) do
		parts[#parts + 1] = entry.uri
		for _, block in ipairs(entry.blocks) do
			parts[#parts + 1] = tostring(block.start) .. ":" .. tostring(block.stop) .. ":" .. block.raw
		end
	end
	local key = table.concat(parts, "\0")
	local cached = parsedBlockCache[uri]
	if cached and cached.key == key then return cached.blocks end
	local blocks = buildBlocks(entries)
	parsedBlockCache[uri] = { key = key, blocks = blocks }
	return blocks
end

--- Map a 1-based offset in a block's decoded body back to a 1-based Lua source offset.
---@param block lye.ffi.Block
---@param cOffset integer
---@return integer?
local function sourceOffset(block, cOffset)
	if cOffset == nil or cOffset < 1 then return nil end
	if block.rawStarts ~= nil then
		local mapped = block.rawStarts[cOffset]
		if mapped == nil then return nil end
		return block.start + block.skip + mapped - 1
	end
	return block.start + block.skip + cOffset - 1
end

---@param block lye.ffi.Block
---@param cStart integer
---@param cStop integer
---@return lye.DefinitionLocation
local function sourceLocation(block, cStart, cStop)
	local start = sourceOffset(block, cStart)
	if start == nil then start = block.start end
	local stop
	if block.rawStops ~= nil then
		local mapped = block.rawStops[cStop] or block.rawStops[cStart] or cStop
		stop = block.start + block.skip + mapped - 1
	else
		stop = sourceOffset(block, cStop) or start
	end
	return { uri = block.uri, start = start, stop = stop }
end

--- Map a 1-based offset in a short string's raw bytes to a decoded body offset.
---@param block lye.ffi.Block
---@param rel integer raw offset relative to the literal's first byte, 1-based
---@return integer?
local function decodedOffset(block, rel)
	local rawStarts, rawStops = block.rawStarts, block.rawStops
	if rawStarts ~= nil and rawStops ~= nil then
		local content = rel - block.skip
		for index = 1, #rawStarts do
			if content >= rawStarts[index] and content <= rawStops[index] then
				return index
			end
		end
		return nil
	end
	local offset = rel - block.skip
	if offset < 1 or offset > #block.body then return nil end
	return offset
end

local TYPE_KEYWORDS = {
	struct = true, union = true, enum = true, const = true, volatile = true,
	unsigned = true, signed = true, long = true, short = true, int = true,
	char = true, float = true, double = true, void = true, bool = true, _Bool = true,
	restrict = true, register = true, static = true, extern = true, inline = true,
}

---@param blocks lye.ffi.Block[]
---@param offset integer
---@return lye.ffi.Block?
local function blockAt(blocks, offset)
	for _, block in ipairs(blocks) do
		if block.start <= offset and offset <= block.stop then return block end
	end
end

--- The name tokens a type string contains, in order, and the one the cursor sits on.
---@param body string
---@param cursor integer? 1-based offset into body
---@return lye.cdef.Token[] tokens
---@return integer? selected index
local function typeStringTokens(body, cursor)
	local tokens = {}
	for _, token in ipairs(cdef.tokenize(body)) do
		if token.kind == "name" then tokens[#tokens + 1] = token end
	end
	local selected
	if cursor ~= nil then
		for index, token in ipairs(tokens) do
			if token.start <= cursor and cursor <= token.stop then selected = index break end
		end
	end
	if selected == nil then
		-- A cursor on `struct` or on punctuation picks the first name that can be a type.
		selected = 1
		for index, token in ipairs(tokens) do
			if not TYPE_KEYWORDS[token.text] then selected = index break end
		end
	end
	return tokens, selected
end

--- A type string's type/tag name and whether `struct`, `union` or `enum` introduced it.
---@param body string
---@param cursor integer?
---@return string? name
---@return string? tag
local function typeQueryFromString(body, cursor)
	local tokens, selected = typeStringTokens(body, cursor)
	if selected == nil then return nil end
	local token = tokens[selected]
	if token == nil then return nil end
	if TYPE_KEYWORDS[token.text] then
		-- Prefer the next type word after the keyword.
		local nextToken = tokens[selected + 1]
		if not nextToken then return nil end
		token = nextToken
		selected = selected + 1
	end
	local previous = selected > 1 and tokens[selected - 1] or nil
	local tag = previous and (previous.text == "struct" or previous.text == "union" or previous.text == "enum")
		and previous.text or nil
	return token.text, tag
end

---@param blocks lye.ffi.Block[]
---@param name string
---@param tag string?
---@return lye.ffi.Block?
---@return lye.ffi.BlockDecl?
local function findType(blocks, name, tag)
	local bestBlock, bestDecl
	for _, block in ipairs(blocks) do
		for _, declaration in ipairs(block.declarations) do
			if declaration.name == name then
				local matches
				if tag ~= nil then
					matches = declaration.kind == "tag" and declaration.tag == tag
				else
					matches = declaration.kind == "type" or declaration.kind == "tag"
				end
				if matches then
					if declaration.complete ~= false then return block, declaration end
					if bestBlock == nil then bestBlock, bestDecl = block, declaration end
				end
			end
		end
	end
	if bestBlock ~= nil then return bestBlock, bestDecl end
end

---@param blocks lye.ffi.Block[]
---@param name string
---@param kinds string[]
---@return lye.ffi.Block?
---@return lye.ffi.BlockDecl?
local function findKind(blocks, name, kinds)
	local bestBlock, bestDecl
	for _, block in ipairs(blocks) do
		for _, declaration in ipairs(block.declarations) do
			if declaration.name == name then
				local wanted = false
				for _, kind in ipairs(kinds) do if declaration.kind == kind then wanted = true end end
				if wanted then
					if declaration.complete ~= false then return block, declaration end
					if bestBlock == nil then bestBlock, bestDecl = block, declaration end
				end
			end
		end
	end
	if bestBlock ~= nil then return bestBlock, bestDecl end
end

---@param owners table<string, boolean>
---@param value string?
local function addOwnerVariant(owners, value)
	if type(value) ~= "string" or value == "" then return end
	owners[value] = true
	owners[value:gsub("%*$", "")] = true
	local untagged = value:gsub("^struct%s+", ""):gsub("^union%s+", ""):gsub("^enum%s+", "")
	owners[untagged] = true
end

---@param blocks lye.ffi.Block[]
---@param field string
---@param ownerNames string[]?
---@return lye.ffi.Block?
---@return lye.ffi.BlockDecl?
local function findField(blocks, field, ownerNames)
	local owners = {}
	if ownerNames then
		for _, name in ipairs(ownerNames) do addOwnerVariant(owners, name) end
	end
	local anyBlock, anyDecl
	for _, block in ipairs(blocks) do
		for _, declaration in ipairs(block.declarations) do
			if declaration.kind == "field" and declaration.name == field then
				if next(owners) ~= nil and declaration.owner and owners[declaration.owner] then
					return block, declaration
				end
				if anyBlock == nil then anyBlock, anyDecl = block, declaration end
			end
		end
	end
	-- A receiver whose class name the check could not name still has one field of this name.
	if next(owners) == nil and anyBlock ~= nil then return anyBlock, anyDecl end
end

---@param block lye.ffi.Block
---@return lye.cdef.Token[]
local function tokensOf(block)
	if block.tokens == nil then block.tokens = cdef.tokenize(block.body) end
	local tokens = block.tokens
	if tokens == nil then return {} end
	return tokens
end

--- A cursor inside a cdef string: resolve the C identifier under it to the declaration in the
--- block(s). A cursor already on a declaration returns that declaration itself.
---@param blocks lye.ffi.Block[]
---@param offset integer
---@return lye.DefinitionLocation?
local function cdefStringTarget(blocks, offset)
	local block = blockAt(blocks, offset)
	if not block then return nil end
	local rel = offset - block.start + 1
	local cursor = decodedOffset(block, rel)
	if not cursor then return nil end
	local tokens = tokensOf(block)
	local selected, selectedIndex
	for index, token in ipairs(tokens) do
		if token.kind ~= "comment" and token.start <= cursor and cursor <= token.stop then
			selected, selectedIndex = token, index
			break
		end
	end
	if selected == nil or selectedIndex == nil then return nil end
	if selected.kind ~= "name" then return nil end
	local name = selected.text
	-- The cursor on the declaration name itself: return that declaration, not a reference list.
	for _, declaration in ipairs(block.declarations) do
		if declaration.name == name and declaration.cStart <= selected.start
			and selected.stop <= declaration.cStop then
			return sourceLocation(assert(block), declaration.cStart, declaration.cStop)
		end
	end
	-- A `struct`/`union`/`enum` keyword names the tag after it.
	if selected.text == "struct" or selected.text == "union" or selected.text == "enum" then
		local nextToken = tokens[selectedIndex + 1]
		if nextToken and nextToken.kind == "name" then
			local targetBlock, declaration = findType(blocks, nextToken.text, selected.text)
			if declaration then return sourceLocation(assert(targetBlock), declaration.cStart, declaration.cStop) end
		end
	end
	local previous
	for index = selectedIndex - 1, 1, -1 do
		local token = tokens[index]
		if token ~= nil and token.kind ~= "comment" then previous = token break end
	end
	local tag = previous and (previous.text == "struct" or previous.text == "union" or previous.text == "enum")
		and previous.text or nil
	local targetBlock, declaration = findType(blocks, name, tag)
	if declaration then return sourceLocation(assert(targetBlock), declaration.cStart, declaration.cStop) end
	targetBlock, declaration = findKind(blocks, name, { "constant" })
	if declaration then return sourceLocation(assert(targetBlock), declaration.cStart, declaration.cStop) end
	return nil
end

---@param tree lye.Tree
---@param source string
---@param node integer
---@return string?
local function callName(tree, source, node)
	if not node or tree:kind(node) ~= AST_KIND.call then return nil end
	return syntax.writtenName({ parser = tree }, node, source)
end

--- The string node at an offset, with literal nodes included.
---@param names lye.engine.Result
---@param offset integer
---@return integer?
---@return integer?
local function stringAt(names, offset)
	local tree = names.parser
	local node = syntax.nodeAt(names, offset, true)
	if node and tree:kind(node) == AST_KIND.string
		and tree:start(node) <= offset and offset <= tree:stop(node) then
		return node, tree:parent(node)
	end
	return nil, nil
end

--- The call whose first argument is this node.
---@param tree lye.Tree
---@param argument integer
---@return integer?
local function callWithArgument(tree, argument)
	for index = 1, tree:kindCount(AST_KIND.call) do
		local call = tree:kindAt(AST_KIND.call, index)
		if tree:argCount(call) >= 1 and tree:argAt(call, 1) == argument then return call end
	end
end

--- The value node initializing a base name before an offset.
---@param tree lye.Tree
---@param name string
---@param offset integer
---@return integer?
local function initializerBefore(tree, name, offset)
	local bestStart, value = -1, nil
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		if declaration:name() == name and declaration:start() < offset then
			local node = declaration:valueIndex()
			if node and declaration:start() > bestStart then bestStart, value = declaration:start(), node end
		end
	end
	for index = 1, tree:kindCount(AST_KIND.assignment) do
		local assignment = tree:kindAt(AST_KIND.assignment, index)
		local targetCount = tree:targetCount(assignment)
		for targetIndex = 1, targetCount do
			local target = tree:targetAt(assignment, targetIndex)
			if tree:kind(target) == AST_KIND.prefix and tree:callee(target) == name
				and tree:start(target) < offset and tree:start(target) > bestStart then
				bestStart, value = tree:start(target), tree:targetValueAt(assignment, targetIndex)
			end
		end
	end
	return value
end

--- The C type text a call names (`ffi.load` gives loaded symbols; `ffi.new`/`cast`/`typeof` name a type).
---@param tree lye.Tree
---@param source string
---@param node integer?
---@return string? callName
---@return string? typeText
local function callTypeText(tree, source, node)
	if not node or tree:kind(node) ~= AST_KIND.call then return nil end
	local name = callName(tree, source, node)
	if not name or tree:argCount(node) < 1 then return name end
	local argument = tree:argAt(node, 1)
	if tree:kind(argument) ~= AST_KIND.string then return name end
	local value = tree:value(argument)
	if type(value) ~= "string" then return name end
	return name, value
end

--- Whether a base name is `ffi.load(...)` in this document, directly or through a local.
---@param tree lye.Tree
---@param source string
---@param baseName string?
---@param offset integer
---@param target integer?
---@return boolean
local function isLoadedLibrary(tree, source, baseName, offset, target)
	local value = baseName and initializerBefore(tree, baseName, offset) or nil
	if target and tree:kind(target) == AST_KIND.call then value = target end
	if not value or tree:kind(value) ~= AST_KIND.call then return false end
	return (callTypeText(tree, source, value)) == "ffi.load"
end

--- Whether a receiver is `ffi.C`.
---@param tree lye.Tree
---@param target integer
---@param source string
---@return boolean
local function isFfiC(tree, target, source)
	if tree:kind(target) == AST_KIND.index then
		local field = tree:field(target)
		local base = tree:target(target)
		if field == "C" and base and tree:kind(base) == AST_KIND.prefix
			and tree:callee(base) == "ffi" then
			return true
		end
	end
	local held = syntax.writtenName({ parser = tree }, target, source)
	return held == "ffi.C"
end

--- The C struct/typedef type name a base expression holds, from its `ffi.new`/`ffi.typeof` initializer or
--- a `---@type` annotation the engine named.
---@param names lye.engine.Result
---@param text string
---@param tree lye.Tree
---@param target integer
---@param baseName string?
---@param offset integer
---@return string? owner
---@return string? fieldTypeText
local function receiverTypeName(names, text, tree, target, baseName, offset)
	local baseType = syntax.typeOfExpression(names, target, offset)
	local owner = baseType and analyzer.ownerOf(baseType) or nil
	if owner then return owner end
	local value = baseName and initializerBefore(tree, baseName, offset) or nil
	if value and tree:kind(value) == AST_KIND.call then
		local name, typeText = callTypeText(tree, text, value)
		if name and typeText and (name == "ffi.new" or name == "ffi.typeof" or name == "ffi.cast"
			or name == "ffi.metatype" or name == "ffi.sizeof") then
			local cname, tag = typeQueryFromString(typeText, nil)
			if cname then return tag and (tag .. " " .. cname) or cname end
		end
	end
	return nil
end

--- Resolve a type string inside a Lua call argument. The raw literal is decoded with the same
--- mapper a cdef block uses, and the C name under the cursor selects the declaration.
---@param blocks lye.ffi.Block[]
---@param source string
---@param argumentNode integer
---@param tree lye.Tree
---@param offset integer
---@return lye.DefinitionLocation?
local function typeArgumentTarget(blocks, source, argumentNode, tree, offset)
	local raw = source:sub(tree:start(argumentNode), tree:stop(argumentNode))
	local signatureFfi = require("lye-signature.ffi")
	local body, rawStarts, rawStops, skip = signatureFfi.blockText(raw)
	local rel = offset - tree:start(argumentNode) + 1
	local cursor
	if rawStarts ~= nil and rawStops ~= nil then
		local content = rel - skip
		for index = 1, #rawStarts do
			if content >= rawStarts[index] and content <= rawStops[index] then cursor = index break end
		end
	else
		cursor = rel - skip
	end
	local name, tag = typeQueryFromString(body, cursor)
	if not name then return nil end
	local block, declaration = findType(blocks, name, tag)
	if not declaration and not tag then
		block, declaration = findType(blocks, name, nil)
	end
	if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
	block, declaration = findKind(blocks, name, { "constant" })
	if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
	return nil
end

--- The C function/constant a `ffi.C` or `ffi.load` field reads.
---@param blocks lye.ffi.Block[]
---@param name string
---@return lye.DefinitionLocation?
local function cSymbolTarget(blocks, name)
	local block, declaration = findKind(blocks, name, { "function", "constant", "type", "tag" })
	if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
	return nil
end

--- Whether a string node at an offset is the argument of one of the FFI type-string calls.
---@param tree lye.Tree
---@param source string
---@param stringNode integer
---@return integer? call
local function ffiTypeStringCall(tree, source, stringNode)
	local parent = tree:parent(stringNode)
	local call = parent and tree:kind(parent) == AST_KIND.call and parent or nil
	if not call then call = callWithArgument(tree, stringNode) end
	if not call then return nil end
	local name = callName(tree, source, call)
	if name == "ffi.new" or name == "ffi.cast" or name == "ffi.typeof"
		or name == "ffi.metatype" or name == "ffi.sizeof" then
		return call
	end
	return nil
end

--- What a string literal at the cursor is: a cdef block, a C type string, or neither. This runs
--- before any cdef block is parsed so an ordinary definition in a file that merely imports ffi
--- never pays for the C header scan.
---@param tree lye.Tree
---@param source string
---@param stringNode integer
---@param parent integer?
---@return string?
local function ffiStringRole(tree, source, stringNode, parent)
	local call = parent and tree:kind(parent) == AST_KIND.call and parent or nil
	if not call then call = callWithArgument(tree, stringNode) end
	if not call then return nil end
	local name = callName(tree, source, call)
	if name == "ffi.new" or name == "ffi.cast" or name == "ffi.typeof"
		or name == "ffi.metatype" or name == "ffi.sizeof" then
		if tree:argCount(call) >= 1 and tree:argAt(call, 1) == stringNode then return "type" end
	elseif name == "ffi.cdef" then
		if tree:argCount(call) >= 1 and tree:argAt(call, 1) == stringNode then return "cdef" end
	elseif name == "pcall" or name == "xpcall" then
		local position = name == "pcall" and 2 or 3
		if tree:argCount(call) >= position and tree:argAt(call, position) == stringNode then
			local first = tree:argAt(call, 1)
			local written = first and syntax.writtenName({ parser = tree }, first, source)
			if written == "ffi.cdef" then return "cdef" end
		end
	end
	return nil
end

--- The definition of a Lua-side FFI symbol at an offset.
---@param server lye.Server
---@param uri string
---@param text string
---@param names lye.engine.Result
---@param offset integer
---@return lye.DefinitionLocation?
function ffiDefinition.definition(server, uri, text, names, offset)
	local tree = names.parser
	local stringNode, stringParent = stringAt(names, offset)
	local stringRole = stringNode and ffiStringRole(tree, text, stringNode, stringParent) or nil
	if stringNode and stringRole == nil then return nil end
	if stringRole == nil then
		local probe = syntax.nodeAt(names, offset)
		if not probe then return nil end
		local kind = tree:kind(probe)
		if kind ~= AST_KIND.index and kind ~= AST_KIND.call then return nil end
		local field = tree:field(probe)
		local target = tree:target(probe)
		if not field or not target then return nil end
		local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
		if not (isFfiC(tree, target, text) or isLoadedLibrary(tree, text, baseName, offset, target)) then
			return nil
		end
	end
	---@param blocks lye.ffi.Block[]
	---@return lye.DefinitionLocation?
	local function lookup(blocks)
		-- A cursor inside the C text itself.
		local inside = cdefStringTarget(blocks, offset)
		if inside then return inside end

		-- A C type string handed to ffi.new/cast/typeof/metatype/sizeof.
		local stringNode = stringAt(names, offset)
		if stringNode then
			local call = ffiTypeStringCall(tree, text, stringNode)
			if call then
				local argument = tree:argAt(call, 1)
				if argument == stringNode then
					local found = typeArgumentTarget(blocks, text, stringNode, tree, offset)
					if found then return found end
				end
			end
		end

		local node = syntax.nodeAt(names, offset)
		if not node then return nil end
		local kind = tree:kind(node)
		if kind ~= AST_KIND.index and kind ~= AST_KIND.call then return nil end
		local field = tree:field(node)
		if not field then return nil end
		local target = tree:target(node)
		if not target then return nil end
		local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
		-- `ffi.C.fn` and a field of a library from `ffi.load`.
		if isFfiC(tree, target, text) or isLoadedLibrary(tree, text, baseName, offset, target) then
			local found = cSymbolTarget(blocks, field)
			if found then return found end
		end
		-- A field of a cdef struct/union value.
		local owner, typeText = receiverTypeName(names, text, tree, target, baseName, offset)
		local ownerNames = {}
		if owner then ownerNames[#ownerNames + 1] = owner end
		if typeText then
			local name, tag = typeQueryFromString(typeText, nil)
			if name then ownerNames[#ownerNames + 1] = tag and (tag .. " " .. name) or name end
		end
		if #ownerNames == 0 and tree:kind(target) == AST_KIND.call then
			local _, written = callTypeText(tree, text, target)
			if written then
				local name, tag = typeQueryFromString(written, nil)
				if name then ownerNames[#ownerNames + 1] = tag and (tag .. " " .. name) or name end
			end
		end
		if #ownerNames > 0 then
			local block, declaration = findField(blocks, field, ownerNames)
			if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
		end
		return nil
	end

	local blocks = blocksOf(uri, false)
	if #blocks > 0 then
		local found = lookup(blocks)
		if found then return found end
	end
	-- A workspace may carry a cdef header no file requires yet. Only look for one when the
	-- document actually names an FFI construct, so an ordinary definition never pays for it.
	local mentions = text:find("cdef", 1, true) or text:find("ffi.load", 1, true)
		or text:find("ffi.new", 1, true) or text:find("ffi.cast", 1, true)
		or text:find("ffi.typeof", 1, true) or text:find("ffi.C", 1, true)
	if not mentions then return nil end
	local discovered = blocksOf(uri, true)
	if #discovered == 0 or #discovered == #blocks then return nil end
	return lookup(discovered)
end

--- The definition of a cdef class/alias/typedef/enum/tag a written type name stands for.
---@param server lye.Server
---@param uri string
---@param name string
---@param opts { discover: boolean? }?
---@return lye.DefinitionLocation?
function ffiDefinition.typeDefinition(server, uri, name, opts)
	if type(name) ~= "string" or name == "" then return nil end
	local blocks = blocksOf(uri, opts and opts.discover == true or false)
	if #blocks == 0 then return nil end
	local tag, bare = name:match("^(struct%s+)(.+)$")
	if not tag then tag, bare = name:match("^(union%s+)(.+)$") end
	if not tag then tag, bare = name:match("^(enum%s+)(.+)$") end
	local foundTag = tag and tag:match("^(%a+)") or nil
	if bare then
		local block, declaration = findType(blocks, bare, foundTag)
		if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
	end
	local block, declaration = findType(blocks, name, nil)
	if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
	-- A typedef or enum constant written in a type annotation.
	block, declaration = findKind(blocks, name, { "constant" })
	if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
	return nil
end

--- The definition of a cdef field on a named owner (used by hover and by class field jumps).
---@param server lye.Server
---@param uri string
---@param owner string
---@param field string
---@return lye.DefinitionLocation?
---@param opts { discover: boolean? }?
function ffiDefinition.fieldDefinition(server, uri, owner, field, opts)
	local blocks = blocksOf(uri, opts and opts.discover == true)
	if #blocks == 0 then return nil end
	local block, declaration = findField(blocks, field, { owner })
	if declaration then return sourceLocation(assert(block), declaration.cStart, declaration.cStop) end
	return nil
end

---@param uri string
---@return lye.ffi.Block[]
ffiDefinition.blocksOf = function(uri) return blocksOf(uri) end

return ffiDefinition
