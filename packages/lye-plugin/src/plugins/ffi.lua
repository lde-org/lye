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
local doc = require("lye-doc")
local types = require("lye-doc.type")
local ast = require("lye-parser.ast")
local rapidhash = require("rapidhash")
local TYPE_KIND = types.KIND
local KIND, FLAG = ast.KIND, ast.FLAG

--- The C types a Lua string converts to by itself: a `const` pointer to an 8-bit character type,
--- and `const void *`. The engine hands the string's bytes over as `const char *`, so only these
--- pointer parameters accept one; a non-const pointer takes no string.
local STRING_POINTEE = {
	["char"] = true, ["signed char"] = true, ["unsigned char"] = true,
	int8_t = true, uint8_t = true,
}

--- Whether a C parameter accepts a Lua string by the engine's implicit conversion.
---@param namespace lye.cdef.Namespace
---@param held lye.cdef.Type
---@return boolean
local function acceptsLuaString(namespace, held)
	if held.kind ~= "pointer" and held.kind ~= "array" then return false end
	local target = held.target
	if not target or target.isConst ~= true then return false end
	local pointed = target.kind == "typedef"
		and cdef.resolve(namespace, target.name or "") or target
	if not pointed then return false end
	if pointed.kind == "void" then return true end
	return pointed.kind == "int" and pointed.name ~= nil and STRING_POINTEE[pointed.name] == true
end

--- Entries each cache keeps. A session edits a file once per keystroke, so the text that was
--- analysed a moment ago is never analysed again; only the handful of documents a session still
--- has open are worth holding. The cap is what keeps the memory of a long session flat.
local KEEP_BLOCKS = 8
local KEEP_SOURCES = 8
local KEEP_BUILTINS = 64

--- A cache keyed by the digest of a text, holding the text beside the answer so that a collision
--- is a miss rather than another document's answer. The digest is short and the text it names is
--- dropped with the entry, so a document a keystroke replaced does not stay alive in the key.
--- Each cache's answer has its own type, so the entries carry it rather than `unknown`.
---@class lye.plugin.ffi.BlockCache
---@field entries table<string, { text: string, value: lye.plugin.ffi.Block, at: integer }>
---@field count integer the entries held, never more than `keep`
---@field keep integer
---@field clock integer

---@class lye.plugin.ffi.BuiltinCache
---@field entries table<string, { text: string, value: { type: lye.cdef.Type, declared: lye.cdef.Namespace }|false, at: integer }>
---@field count integer the entries held, never more than `keep`
---@field keep integer
---@field clock integer

--- What the cdef blocks of one text declare.
---@class lye.plugin.ffi.SourceEntry
---@field cdefs lye.cdef.Namespace[]
---@field files lye.doc.File[]
---@field diagnostics { message: string, severity: integer, start: integer, stop: integer }[]

---@class lye.plugin.ffi.SourceCache
---@field entries table<string, { text: string, value: lye.plugin.ffi.SourceEntry, at: integer }>
---@field count integer the entries held, never more than `keep`
---@field keep integer
---@field clock integer

---@param keep integer
---@return lye.plugin.ffi.BlockCache
local function blockCache(keep)
	return { entries = {}, count = 0, keep = keep, clock = 0 }
end

---@param keep integer
---@return lye.plugin.ffi.BuiltinCache
local function builtinCache(keep)
	return { entries = {}, count = 0, keep = keep, clock = 0 }
end

---@param keep integer
---@return lye.plugin.ffi.SourceCache
local function sourceCache(keep)
	return { entries = {}, count = 0, keep = keep, clock = 0 }
end

--- The entry recorded for exactly this text, or nil. The digest names the entry; the text proves it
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
---@field annotations lye.doc.File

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
		annotations = doc.parse(cdef.annotations(declared)),
	}
	keep(parsed, text, block)
	return block
end

--- A C type written as a string without a cdef: `ffi.new("uint8_t[?]", n)` and
--- `ffi.cast("float*", value)` name types the engine has always had. The declaration is built as
--- a typedef the C parser can read, with a variable-length array written as the incomplete one the
--- notation already knows. A name the parser cannot resolve, such as a struct another file
--- declared, is left to the definitions rather than guessed. Keyed by the written text: a session
--- typing new type strings would otherwise grow this for as long as it ran.
local builtins = builtinCache(KEEP_BUILTINS)

---@param written string
---@return lye.cdef.Type?
---@return lye.cdef.Namespace?
local function builtinType(written)
	local entry = entryOf(builtins, written)
	if entry then
		local held = entry.value
		if held then return held.type, held.declared end
		return nil
	end
	local base, dimensions = written:match("^(.-)%s*(%[.*%])$")
	local declaration
	if base and base ~= "" then
		declaration = "typedef " .. base .. " __lyeType" .. dimensions:gsub("%[%?%]", "[]") .. ";"
	else
		declaration = "typedef " .. written .. " __lyeType;"
	end
	---@type lye.cdef.Namespace
	local declared = cdef.parse(declaration)
	---@type lye.cdef.Type?
	local found = declared.types.__lyeType
	if not found or #declared.problems > 0 then
		keep(builtins, written, false)
		return nil
	end
	-- The synthetic typedef is only a way to let the C parser read the text; the type it names
	-- is what a reader gets, not the name `__lyeType`.
	found = cdef.resolve(declared, "__lyeType") or found
	keep(builtins, written, { type = found, declared = declared })
	return found, declared
end

--- Where the text inside a cdef string begins: past the quote, or past the brackets and whatever
--- `=` signs a long one was written with. The parser reports offsets into the text it was handed,
--- and a reader has to be told where in their file that is. A quoted string with escapes in it
--- would drift — a cdef is written as a long string in practice.
---@param tree lye.Tree
---@param written string the document
---@param argument integer the string node the cdef was written as
---@param offset integer 1-based, into the text the parser read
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

--- The declaration of the local name in scope at an offset: the last one written before it. A
--- cdef written as a table of strings is a name the block's own analysis can follow back.
---@param tree lye.Tree
---@param name string
---@param before integer
local function localDeclarationOf(tree, name, before)
	local found
	for at = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(at)
		if declaration:name() == name and declaration:start() < before then
			if not found or declaration:start() > found:start() then found = declaration end
		end
	end
	return found
end

--- The C text an expression spells when it is built only from string literals, in order: a quoted
--- or long string, a `..` of pieces, a name bound to a table of them, `table.concat(list)`, or a
--- loop over `ipairs({ … })` naming the piece it binds. A cdef written this way declares exactly
--- what the same text written in one string does.
---@param tree lye.Tree
---@param node integer
---@param seen table<string, boolean>
---@return string?
local function literalCdefText(tree, node, seen)
	local kind = tree:kind(node)
	if kind == KIND.string then
		local value = tree:value(node)
		return type(value) == "string" and value or nil
	end
	if kind == KIND.binary and tree:op(node) == ".." then
		local left = tree:left(node)
		local right = tree:right(node)
		local first = left and literalCdefText(tree, left, seen) or nil
		local second = first ~= nil and right and literalCdefText(tree, right, seen) or nil
		if first == nil or second == nil then return nil end
		return first .. second
	end
	if kind == KIND.table then
		local parts = {}
		for at = 1, tree:fieldCount(node) do
			if tree:fieldKind(node, at) ~= "key" then
				local value = tree:fieldValue(node, at)
				local piece = value and literalCdefText(tree, value, seen) or nil
				if piece == nil then return nil end
				parts[#parts + 1] = piece
			end
		end
		return #parts > 0 and table.concat(parts) or nil
	end
	if kind == KIND.call then
		local called = tree:callee(node)
		local target = tree:target(node)
		if (called == "ipairs" or called == "pairs") and tree:argCount(node) >= 1 then
			return literalCdefText(tree, tree:argAt(node, 1), seen)
		end
		if tree:field(node) == "concat" and target and tree:kind(target) == KIND.prefix
			and tree:callee(target) == "table" and tree:argCount(node) >= 1 then
			return literalCdefText(tree, tree:argAt(node, 1), seen)
		end
		return nil
	end
	if kind ~= KIND.prefix then return nil end
	local name = tree:callee(node)
	if not name or seen[name] then return nil end
	seen[name] = true
	local declaration = localDeclarationOf(tree, name, tree:start(node))
	local value = declaration and declaration:valueIndex()
	if value then
		local held = literalCdefText(tree, value, seen)
		seen[name] = nil
		return held
	end
	-- A loop variable may stand for the piece a literal list binds: `for _, text in ipairs({ … })`.
	-- The body is a block of its own rather than a child of the `for`, so the loop is found by the
	-- span that holds the name rather than by walking parents.
	local position = tree:start(node)
	local best, bestStart
	for at = 1, tree:kindCount(KIND.forLoop) do
		local loop = tree:kindAt(KIND.forLoop, at)
		local loopStart, loopStop = tree:start(loop), tree:stop(loop)
		if loopStart <= position and position <= loopStop then
			local nearer = bestStart
			if best == nil or nearer == nil or loopStart > nearer then
				best, bestStart = loop, loopStart
			end
		end
	end
	seen[name] = nil
	local declared = best and tree:iteratorAt(best, 1) or nil
	return declared and literalCdefText(tree, declared, seen) or nil
end

--- The dotted name a call is written with, as the analyzer names it. `context.callName` is the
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
			---@cast from integer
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

--- What a call that names a C type is worth: `ffi.new("Vec")` and `ffi.cast("Vec", v)` hand back
--- a Vec, `ffi.typeof("Vec")` hands back the ctype, and `ffi.load("curl")` hands back the functions
--- the file's blocks declared. Only names the blocks introduced resolve; `ffi.new("int")` is a
--- number, which the definitions already say.
--- The side name a module's interface carries what its blocks reach under. LuaJIT has one C
--- namespace for the whole process, so a file that requires a module may call what that module's
--- `ffi.cdef` declared; the module publishes its symbols here and its dependents read them back.
local CDEF_SYMBOLS = "cdefSymbols"

--- The modules a document requires: the name each `require` passes and the offset it is written
--- at, which is what the caller's resolver is asked with.
---@param tree lye.Tree
---@return { name: string, at: integer }[]
local function requiredModulesOf(tree)
	local found = {}
	for at = 1, tree:kindCount(KIND.call) do
		local node = tree:kindAt(KIND.call, at)
		if tree:callee(node) == "require" and tree:argCount(node) >= 1 then
			local argument = tree:argAt(node, 1)
			if tree:kind(argument) == KIND.string then
				local name = tree:value(argument)
				if type(name) == "string" then
					found[#found + 1] = { name = name, at = tree:start(node) }
				end
			end
		end
	end
	return found
end

---@param cdefs lye.cdef.Namespace[]
---@param resolve fun(name: string): lye.Type?
---@param tree lye.Tree
---@param callName fun(node: lye.Node): string?
---@param annotations lye.doc.File? the document's annotations, for the class a metatype index table declares
---@param moduleOf fun(name: string, at: integer?): lye.Type? the type a `require` gives, when the caller resolves modules
local function providersOf(cdefs, resolve, tree, callName, annotations, moduleOf)
	---@param written string
	---@return lye.cdef.Type?
	---@return lye.cdef.Namespace?
	local function cTypeNamed(written)
		for _, declared in ipairs(cdefs) do
			local found = cdef.typeOf(declared, written)
			if found then return found, declared end
		end
	end

	--- What a Lua function handed to `ffi.cast` has to be. The value really is a C function
	--- pointer at runtime, so the callback's parameters are the C ones and its result is converted
	--- back into the C type — which is what makes `buf:putcdata(ptr, len)` inside one the right
	--- thing to do and `size * nmemb` a number.
	---@param written string the type the cast names
	---@return lye.cdef.Type?
	---@return lye.cdef.Namespace?
	local function cTypeOfCallback(written)
		local found, declared = cTypeNamed(written)
		if not found or not declared then return nil end
		if found.kind == "function" then return found, declared end
		if found.kind == "pointer" and found.target and found.target.kind == "function" then
			return found.target, declared
		end
		-- A typedef of a callback: `curl_write_callback` is one.
		local resolved = cdef.resolve(declared, found.name or written)
		if resolved and resolved.kind == "pointer" and resolved.target
			and resolved.target.kind == "function" then
			return resolved.target, declared
		end
		if resolved and resolved.kind == "function" then return resolved, declared end
	end

	--- The C signature of each function literal written as a callback, by the declaration id of
	--- the function's parameter, and the type each of them was declared as. An anonymous function
	--- has no declaration of its own to hang them on, so the parameter's id is the key.
	---@type table<integer, lye.Type>
	local callbackParams = {}
	---@type table<integer, lye.Type>
	local callbackReturns = {}
	for at = 1, tree:kindCount(KIND.call) do
		local node = tree:kindAt(KIND.call, at)
		if tree:argCount(node) >= 2 then
			local called = callName and callName(tree:node(node))
			if called == "ffi.cast" or called == "ffi.new" then
				local written = tree:argAt(node, 1)
				local body = tree:argAt(node, 2)
				if tree:kind(written) == KIND.string and type(tree:value(written)) == "string"
					and tree:kind(body) == KIND["function"] then
					local writtenText = tree:value(written)
					---@cast writtenText string
					local signature, declared = cTypeOfCallback(writtenText)
					if signature and declared then
						local count = tree:parameterCount(body)
						for index = 1, count do
							local wanted = signature.params and signature.params[index]
							if wanted then
								local held = types.parse(
									cdef.notation(declared, wanted, "parameter"), resolve)
								if held ~= nil then
									---@cast held lye.Type
									callbackParams[tree:parameterIdAt(body, index)] = held
								end
							end
						end
						-- The engine converts what the callback returns into the C result type, so
						-- the C says what the body has to give — a promise like a `@return`.
						local returned = signature.returns
						if returned then
							local held = types.parse(
								cdef.notation(declared, returned), resolve)
							if held ~= nil then
								---@cast held lye.Type
								callbackReturns[body] = held
							end
						end
					end
				end
			end
		end
	end

	--- The signatures this file's `ffi.cdef`s declared, and what the modules it requires reached,
	--- as the fields a `ffi.C` read gives back. LuaJIT keeps one C namespace: a function another
	--- module cdef'd is callable here through `ffi.C` once this file requires that module, so the
	--- C its interface carries joins ours.
	---@type lye.Type|false|nil
	local loaded
	local function loadedSymbols()
		if loaded ~= nil then return loaded or nil end
		---@type table<string, lye.Type>
		local fields = {}
		for _, declared in ipairs(cdefs) do
			for _, name in ipairs(declared.order) do
				local type = declared.types[name]
				if type and type.kind == "function" then
					local parts = {}
					for _, param in ipairs(type.params or {}) do
						local written = cdef.notation(declared, param, "parameter")
						-- A Lua string is a byte pointer to a C function, so the parameter accepts
						-- one beside the pointer it names; a cast is not needed and is not offered.
						if acceptsLuaString(declared, param) then written = "string|" .. written end
						parts[#parts + 1] = written
					end
					if type.variadic then parts[#parts + 1] = "..." end
					local returned = type.returns and cdef.notation(declared, type.returns)
					local written = "fun(" .. table.concat(parts, ", ") .. ")"
					if returned and returned ~= "nil" then written = written .. ": " .. returned end
					local held = types.parse(written, resolve)
					if held then fields[name] = held end
				end
			end
		end
		if moduleOf then
			for _, required in ipairs(requiredModulesOf(tree)) do
				-- A module the caller cannot answer for contributes nothing. Merging is an extra:
				-- the file's own declarations and the C namespace the definitions describe stand
				-- whether or not a required module's interface could be read.
				local ok, held = pcall(moduleOf, required.name, required.at)
				if ok and types.isType(held) then
					local symbols = held:side(CDEF_SYMBOLS)
					if types.isType(symbols) then
						for index = 1, symbols:fieldCount() do
							local name, heldType = symbols:fieldAt(index)
							if fields[name] == nil then fields[name] = heldType end
						end
					end
				end
			end
		end
		-- A symbol no reachable cdef declared is not a promise that nothing has one: a library may
		-- cdef it on the way in, through a module this analysis cannot see. The C namespace is never
		-- unknown — the definitions describe every name in it as a function — so an undeclared one
		-- reads as `function` and a call through it is the call the writer meant.
		loaded = next(fields)
			and types.object(fields, { key = "string", type = types.FUNCTION }) or false
		return loaded or nil
	end

	-- A ctype cached at module scope is called and cast with all the time: `local byteArray =
	-- ffi.typeof("uint8_t[?]")` then `byteArray(n)` and `ffi.cast(bytePointer, value)`. The name
	-- stands for the C type its initializer named, so a call through it is read as that type.
	---@type table<string, string>
	local ctypeOfName = {}
	local declarationCount = tree:declarationCount()
	for at = 1, declarationCount do
		local declaration = tree:declarationAt(at)
		local value = declaration:valueIndex()
		if value and tree:kind(value) == KIND.call then
			local argument = tree:argCount(value) >= 1 and tree:argAt(value, 1) or nil
			if argument and tree:kind(argument) == KIND.string
				and type(tree:value(argument)) == "string"
				and callName and callName(tree:node(value)) == "ffi.typeof" then
				ctypeOfName[declaration:name() --[[@as string]]] = tree:value(argument)
			end
		end
	end

	--- The plain name of a call: `Vec()` has no field for `callName` to read, but a cached
	--- constructor is called by exactly that name.
	---@param id integer
	local function plainNameOf(id)
		local target = tree:target(id)
		return (target and tree:callee(target)) or tree:callee(id)
	end

	--- The C type an expression names: a string written there, a `ffi.typeof(...)` call, or a
	--- local that holds either constructor. `ffi.new("Vec")`, `ffi.new(Vec)` and
	--- `ffi.metatype(ffi.typeof("Vec"), ...)` all name the same C type this way.
	---@param argument integer?
	local function typeTextOf(argument)
		if not argument then return nil end
		local kind = tree:kind(argument)
		if kind == KIND.string then
			local value = tree:value(argument)
			if type(value) == "string" then return value end
			return nil
		end
		if kind == KIND.call then
			local called = (callName and callName(tree:node(argument))) or plainNameOf(argument)
			if called == "ffi.typeof" then
				return typeTextOf(tree:argCount(argument) >= 1 and tree:argAt(argument, 1) or nil)
			end
			return nil
		end
		if kind == KIND.prefix then
			local name = tree:callee(argument)
			return name and ctypeOfName[name]
		end
	end

	--- What a C type is worth when it is made, before a metatype is consulted: a struct is its
	--- class, an array its `ffi.array`, and a scalar the class the definitions give it.
	---@param written string
	local function rawValueOf(written)
		local found, declared = cTypeNamed(written)
		if not found or not declared then found, declared = builtinType(written) end
		if not found or not declared then
			-- The name may be one another file's cdef declared: the workspace's types are the
			-- same types here, so `ffi.new("VkCommandBuffer[1]")` in a module with no cdef of its
			-- own reads what the package's header declared.
			-- A cdef may be written with its tag: `ffi.new("struct kevent[16]")` names the
			-- same class an annotation calls `kevent`.
			local function untagged(name)
				return (name:gsub("^struct%s+", ""):gsub("^union%s+", ""):gsub("^enum%s+", ""))
			end
			local global = resolve(written) or resolve(untagged(written))
			if global then return global end
			local pointer = written:match("^(.-)%s*%*$")
			if pointer and pointer ~= "" then
				pointer = untagged(pointer)
				if resolve(pointer) then
					return types.parse("ffi.ptr<" .. pointer .. ">", resolve)
				end
			end
			local base, dimensions = written:match("^(.-)%s*(%[[^%]]*%])$")
			if base and base ~= "" then
				base = untagged(base)
				if resolve(base) then
					local length = dimensions:match("^%[(%d+)%]$")
					local text = "ffi.array<" .. base .. (length and (", " .. length) or "") .. ">"
					return types.parse(text, resolve)
				end
			end
			return nil
		end
		-- A local cdef may only have seen a tag's forward declaration while another file has its
		-- body. An array or pointer of that tag is the workspace's complete class, not the local
		-- incomplete one.
		if found.kind == "array" then
			local target = found.target
			local targetName = target and cdef.className(target)
			local namedTarget = targetName and resolve(targetName)
			if namedTarget and target and (target.kind == "struct" or target.kind == "union" or target.kind == "enum") then
				return types.array(namedTarget)
			end
		end
		-- A struct, a union, an enum or a typedef of one is a class this file declares, and looking the
		-- name up lets the document's own class win over the generated one. Everything else is mapped.
		local className = cdef.className(found)
		---@cast className string?
		---@type lye.Type?
		local named
		if className then named = resolve(className) end
		if named and (found.kind == "struct" or found.kind == "union" or found.kind == "enum"
			or (found.kind == "typedef" and cdef.resolve(declared, found.name or "") ~= nil)) then
			return named
		end
		---@type lye.Type?
		local held = types.parse(cdef.notation(declared, found), resolve)
		return held
	end

	--- The annotations written immediately above an offset: a declaration, a table field, or a
	--- statement. A blank line or a line of code between two annotations ends the block, the same
	--- way the analyzer reads a signature.
	---@param offset integer
	---@return lye.doc.Annotation[]
	local function annotationsBefore(offset)
		local list = annotations and annotations.annotations
		if not list then return {} end
		local source = tree.source
		local found = {} ---@type lye.doc.Annotation[]
		local boundary = offset
		for index = #list, 1, -1 do
			local annotation = list[index]
			if annotation.stop < boundary then
				local between = source:sub(annotation.stop + 1, boundary - 1)
				if between:gsub("%s", "") ~= "" then break end
				if select(2, between:gsub("\n", "")) > 1 then break end
				table.insert(found, 1, annotation)
				boundary = annotation.start
			end
		end
		return found
	end

	--- The type text an annotation carries, by tag and, for a parameter, by name.
	---@param block lye.doc.Annotation[]
	---@param tag string
	---@param name string?
	local function annotationTypeOf(block, tag, name)
		for _, annotation in ipairs(block) do
			if annotation.tag == tag and (name == nil or annotation.name == name) then
				return annotation.type
			end
		end
	end

---@type fun(id: integer, offset: integer, selfType: lye.Type?): lye.Type
local functionTypeOf
---@type fun(id: integer, declaration: lye.Declaration?, selfType: lye.Type?, seen: table<string, boolean>): lye.Type
local tableTypeOfNode
---@type fun(name: string, before: integer, selfType: lye.Type?, seen: table<string, boolean>): lye.Type?
local tableTypeOfName
---@type fun(id: integer, offset: integer, selfType: lye.Type?, seen: table<string, boolean>): lye.Type?
local valueTypeOf

	--- The callable a function literal is, from the types written on its parameters and its
	--- `---@return`. An untyped parameter is `any`: the plugin has no body inference, and a
	--- method with no annotation must still be callable rather than being reported as unknown.
	---@param id integer a function node
	---@param offset integer the declaration or table field the annotation block is read from
	---@param selfType lye.Type? what a method's implicit `self` is
	---@return lye.Type
	functionTypeOf = function(id, offset, selfType)
		local block = annotationsBefore(offset)
		local params = {} ---@type lye.Type[]
		local count = tree:parameterCount(id)
		if count < 0 then count = 0 end
		for index = 1, count do
			local parameter = tree:declaration(tree:parameterIdAt(id, index))
			local text = parameter:inlineType()
			if not text and not parameter:isImplicit() then
				text = annotationTypeOf(block, "param", parameter:name())
			end
			local held = text and types.parse(text, resolve) or nil
			if not held and parameter:isImplicit() and selfType then held = selfType end
			params[#params + 1] = held or types.ANY_TYPE
		end
		local returned = tree:inlineReturns(id) or annotationTypeOf(block, "return")
		local returns = returned and types.parse(returned, resolve) or types.ANY_TYPE
		return types.fn(params, returns, tree:is(id, FLAG.VARIADIC))
	end

	--- The byte a declaration's statement starts at, which is where its annotation block ends:
	--- the `local` or `function` keyword, not the name the declaration carries.
	---@param declaration lye.Declaration
	local function declarationStartOf(declaration)
		local anchor = declaration:anchorIndex()
		local token = anchor and tree.tokens.arena[anchor]
		return token and token.start or declaration:start()
	end

	--- The class annotation a declaration carries, if one is written above it.
	---@param declaration lye.Declaration
	---@return lye.Type?
	---@return string?
	local function classOfDeclaration(declaration)
		for _, annotation in ipairs(annotationsBefore(declarationStartOf(declaration))) do
			if annotation.tag == "class" then
				local name = annotation.name or (annotation.text or ""):match("^([%w_%.]+)")
				local held = name and resolve(name)
				if held and held:is(TYPE_KIND.class) then return held, name end
			end
		end
	end

	--- The declaration of a local name in scope at an offset: the last one written before it.
	---@param name string
	---@param before integer
	local function declarationOf(name, before)
		local found
		for at = 1, tree:declarationCount() do
			local declaration = tree:declarationAt(at)
			if declaration:name() == name and declaration:start() < before then
				if not found or declaration:start() > found:start() then found = declaration end
			end
		end
		return found
	end

	--- The callable a name stands for, when the name is a local function.
	---@param name string
	---@param before integer
	---@param selfType lye.Type?
	local function functionOfName(name, before, selfType)
		local declaration = declarationOf(name, before)
		local value = declaration and declaration:valueIndex()
		if declaration and value and tree:kind(value) == KIND["function"] then
			return functionTypeOf(value, declarationStartOf(declaration), selfType)
		end
	end

	--- The field name an assignment target writes on a table, when it writes on this one.
	---@param targetIdx integer
	---@param tableName string
	local function assignedFieldName(targetIdx, tableName)
		if tree:kind(targetIdx) ~= KIND.index then return nil end
		local base = tree:target(targetIdx)
		local baseName = base and tree:callee(base)
		if baseName ~= tableName then return nil end
		local field = tree:field(targetIdx)
		if field then return field end
		if tree:is(targetIdx, FLAG.DYNAMIC) then
			local key = tree:key(targetIdx)
			if key and tree:kind(key) == KIND.string then
				local value = tree:value(key)
				if type(value) == "string" then return value end
			end
		end
	end

	--- The fields of a table a program builds: the literal's own members, plus the functions
	--- written on it afterwards (`function methods:kind()` and `methods.kind = function`). The
	--- table is reached by reference, so both forms are part of what a metatype's `__index` reads.
	---@param tableName string
	---@param selfType lye.Type?
	---@param fields table<string, lye.Type>
	---@param seen table<string, boolean>
	local function addTableWrites(tableName, selfType, fields, seen)
		local dot, colon = tableName .. ".", tableName .. ":"
		-- A write may name the table itself: a metatype's `methods.__index = methods` is the
		-- usual one. The write's value is read with `seen`, which already holds this table
		-- while it is being read, so it reads as `any` rather than as this table again.
		for at = 1, tree:declarationCount() do
			local declaration = tree:declarationAt(at)
			local name = declaration:name()
			if name then
				local field
				if #name > #dot and name:sub(1, #dot) == dot then
					field = name:sub(#dot + 1)
				elseif #name > #colon and name:sub(1, #colon) == colon then
					field = name:sub(#colon + 1)
				end
				if field and not field:find("[%.:]") and fields[field] == nil then
					local value = declaration:valueIndex()
					if value and tree:kind(value) == KIND["function"] then
						fields[field] = functionTypeOf(value, declarationStartOf(declaration), selfType)
					end
				end
			end
		end
		for at = 1, tree:kindCount(KIND.assignment) do
			local node = tree:kindAt(KIND.assignment, at)
			local target = tree:targetCount(node) >= 1 and tree:targetAt(node, 1) or nil
			local field = target and assignedFieldName(target, tableName)
			local value = field and tree:targetValueCount(node) >= 1
				and tree:targetValueAt(node, 1) or nil
			if field and value then
				if fields[field] == nil then
					fields[field] = valueTypeOf(value, tree:start(node), selfType, seen)
				end
			end
		end
	end

	--- Whether the document writes `name.__index = name`: a metatype table that is its own
	--- method table, which is how `wonderland/element.lua` reaches its element methods.
	---@param name string
	---@return boolean
	local function indexesItself(name)
		for at = 1, tree:kindCount(KIND.assignment) do
			local node = tree:kindAt(KIND.assignment, at)
			local target = tree:targetCount(node) >= 1 and tree:targetAt(node, 1) or nil
			if target and assignedFieldName(target, name) == "__index" then
				local value = tree:targetValueCount(node) >= 1 and tree:targetValueAt(node, 1) or nil
				if value and tree:kind(value) == KIND.prefix and tree:callee(value) == name then
					return true
				end
			end
		end
		return false
	end

	--- The type of a table literal. A `---@class` above the local that holds it is the class:
	--- its fields are the answer, and the members this literal and its later writes add are
	--- overlaid on the class copied for this value alone.
	---@param id integer a table node
	---@param declaration lye.Declaration?
	---@param selfType lye.Type?
	---@param seen table<string, boolean>
	---@return lye.Type
	tableTypeOfNode = function(id, declaration, selfType, seen)
		local classType = declaration and classOfDeclaration(declaration) or nil
		local target = selfType or classType
		---@type table<string, lye.Type>
		local fields = {}
		if classType and classType:fields() then
			for name, held in pairs(classType:fields()) do fields[name] = held end
		end
		local fieldCount = tree:fieldCount(id)
		for index = 1, fieldCount do
			local name, at = tree:fieldName(id, index), tree:fieldNameStart(id, index)
			local kind = tree:fieldKind(id, index)
			if kind == "key" then
				local key = tree:fieldKey(id, index)
				if key and tree:kind(key) == KIND.string and type(tree:value(key)) == "string" then
					name, at = tree:value(key), tree:start(key)
				end
			elseif kind ~= "name" then
				name = nil
			end
			if name and fields[name] == nil then
				local held = valueTypeOf(assert(tree:fieldValue(id, index)), at or tree:start(id), target, seen)
				if held then fields[name] = held end
			end
		end
		if declaration then
			local name = declaration:name()
			if name and not name:find("[%.:]") then
				addTableWrites(name, target, fields, seen)
			end
		end
		if classType then
			local held = types.copy(classType)
			if held then
				held:setFields(fields)
				return held
			end
		end
		return types.object(fields)
	end

	--- The type of a local table, by the name it was declared under.
	---@param name string
	---@param before integer
	---@param selfType lye.Type?
	---@param seen table<string, boolean>
	---@return lye.Type?
	tableTypeOfName = function(name, before, selfType, seen)
		local declaration = declarationOf(name, before)
		if declaration then
			local value = declaration:valueIndex()
			if value and tree:kind(value) == KIND.table then
				if seen[name] then return types.ANY_TYPE end
				seen[name] = true
				local held = tableTypeOfNode(value, declaration, selfType, seen)
				seen[name] = nil
				return held
			end
			local classType = classOfDeclaration(declaration)
			if classType then return classType end
		end
		local named = resolve(name)
		if named and named:is(TYPE_KIND.class) then return named end
	end

	--- What a value expression is worth. The plugin reads only what is written: a function
	--- literal or a local function's annotations, a table, a literal, a class name. Anything else
	--- is `any`, which is the honest answer for a value the plugin cannot see the type of.
	---@param id integer
	---@param offset integer
	---@param selfType lye.Type?
	---@param seen table<string, boolean>
	---@return lye.Type?
	valueTypeOf = function(id, offset, selfType, seen)
		local kind = tree:kind(id)
		if kind == KIND["function"] then return functionTypeOf(id, offset, selfType) end
		if kind == KIND.string then
			local value = tree:value(id)
			if type(value) == "string" then return types.stringValue(value) end
			return types.STRING
		end
		if kind == KIND.number then
			local value = tree:value(id)
			if type(value) == "number" then return types.numberValue(value, tree:text(id)) end
			return types.NUMBER
		end
		if kind == KIND.literal then
			local text = tree:text(id)
			if text == "true" then return types.booleanValue(true) end
			if text == "false" then return types.booleanValue(false) end
			if text == "nil" then return types.NIL_TYPE end
			return types.ANY_TYPE
		end
		if kind == KIND.table then return tableTypeOfNode(id, nil, selfType, seen) end
		if kind == KIND.prefix then
			local name = tree:callee(id)
			if name then
				local fn = functionOfName(name, offset, selfType)
				if fn then return fn end
				local tableType = tableTypeOfName(name, offset, selfType, seen)
				if tableType then return tableType end
				local named = resolve(name)
				if named then return named end
			end
		end
		return types.ANY_TYPE
	end

	--- What a C type is written as, reduced to the name a metatype is registered under:
	--- `struct lye_type_ref` and `lye_type_ref` are the same type, and a pointer names the type
	--- it points at.
	---@param written string
	---@param allowPointer boolean?
	local function metatypeKeyOf(written, allowPointer)
		local text = written:gsub("^%s+", ""):gsub("%s+$", "")
		local pointer = text:match("^(.-)%s*%*%s*$")
		if pointer and pointer ~= "" then
			if not allowPointer then return nil end
			text = pointer
		end
		text = text:gsub("^const%s+", ""):gsub("^struct%s+", ""):gsub("^union%s+", "")
			:gsub("^enum%s+", "")
		return (text:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
	end

	--- The metatypes registered in this document, by the C type they apply to. LuaJIT keeps one
	--- metatype per C type, and applying it is what makes every later instance of the type carry
	--- its `__index` and operators.
	---@class lye.plugin.ffi.Metatype
	---@field written string the C type as the call first named it
	---@field keys table<string, boolean> every spelling of the C type
	---@field instance lye.Type
	---@field constructor lye.Type
	---@type table<string, lye.plugin.ffi.Metatype>
	local metatypes = {}
	---@type table<integer, lye.plugin.ffi.Metatype>
	local metatypeOfCall = {}
	---@type table<string, lye.plugin.ffi.Metatype>
	local metatypeOfName = {}

	--- The type a metatype instance has: the C struct's fields, the class the `__index` table
	--- declares when there is one, and the metatable itself. The class wins the displayed name,
	--- because that is the name the annotations beside the code spell.
	---@param base lye.Type? the plain C type
	---@param identity lye.Type? a class the instance is
	---@param indexType lye.Type? what `__index` says
	---@param metatable lye.Type
	---@param written string
	local function instanceOf(base, identity, indexType, metatable, written)
		---@type table<string, lye.Type>
		local fields = {}
		---@type lye.Type?
		local sourceClass = identity and identity:is(TYPE_KIND.class) and identity
			or (base and base:is(TYPE_KIND.class) and base) or nil
		if base and base:is(TYPE_KIND.class) and base:fields() then
			for name, held in pairs(base:fields()) do fields[name] = held end
		end
		if identity and identity:fields() then
			for name, held in pairs(identity:fields()) do fields[name] = held end
		end
		if indexType and (indexType:is(TYPE_KIND.object) or indexType:is(TYPE_KIND.class))
			and indexType:fields() then
			for name, held in pairs(indexType:fields()) do fields[name] = held end
		end
		local key = metatypeKeyOf(written) or written
		---@type lye.Type?
		local instance
		if sourceClass then
			instance = types.copy(sourceClass)
			if instance then instance:setFields(fields) end
		end
		if not instance then
			instance = types.classType(key, {}, fields, {})
		end
		-- The C definitions make a struct an `ffi.cdata*`; a class annotation need not say so,
		-- but a method written against the C type has to accept the instance.
		---@type lye.Type[]
		local parents = {}
		---@type table<string, boolean>
		local names = {}
		for _, parent in ipairs((sourceClass and sourceClass:parents()) or {}) do
			---@type lye.Type
			local held = parent
			parents[#parents + 1] = held
			names[held:name() or types.display(held)] = true
		end
		if base and base:is(TYPE_KIND.class) and base ~= sourceClass then
			for _, parent in ipairs(base:parents() or {}) do
				---@type lye.Type
				local held = parent
				local name = held:name() or types.display(held)
				if not names[name] then
					parents[#parents + 1] = held
					names[name] = true
				end
			end
		end
		---@type lye.Type?
		local cdata = resolve("ffi.cdata*")
		if cdata and cdata:is(TYPE_KIND.class) and not names["ffi.cdata*"] then
			parents[#parents + 1] = cdata
		end
		if #parents ~= instance:parentCount() then instance:setParents(parents) end
		return types.withMetatable(instance, metatable)
	end

	--- The type `ffi.typeof` hands back: a constructor that already knows what it makes. The
	--- engine interns it, so calling the cached constructor is faster than `ffi.new("T", ...)`,
	--- which parses the type string on every call. It is a value in its own right — the ctype —
	--- and calling it is what makes a value of the C type, which is what the metatable says.
	---@param held lye.Type
	local function constructorOf(held)
		local ctype = resolve("ffi.ctype")
		local metatable = types.object({ __call = types.fn({}, held, true) })
		if ctype and ctype:is(TYPE_KIND.class) then return types.withMetatable(ctype, metatable) end
		-- Without the definitions the ctype still has to be callable, so it gets a metatable of
		-- its own rather than being the metatable itself.
		return types.withMetatable(types.object({}), metatable)
	end

	--- Read one `ffi.metatype(ct, mt)` call. The second argument is kept as a metatable whose
	--- `__index` says where a field read goes and whose other fields are the operators.
	---@param node integer
	local function registerMetatype(node)
		if tree:argCount(node) < 2 then return end
		local written = typeTextOf(tree:argAt(node, 1))
		local mtNode = tree:argAt(node, 2)
		if not written or not mtNode then return end
		---@type lye.Type
		local metatable
		local kind = tree:kind(mtNode)
		if kind == KIND.table then
			metatable = tableTypeOfNode(mtNode, nil, nil, {})
		elseif kind == KIND.prefix then
			local name = tree:callee(mtNode)
			metatable = name and tableTypeOfName(name, tree:start(mtNode), nil, {}) or types.object({})
		else
			metatable = types.object({})
		end
		local indexType = metatable:field("__index")
		-- `methods.__index = methods` makes the table its own method table. Reading that write
		-- while the table is read answers `any`; the table's own fields are still what a field
		-- read falls through to, so the instance takes them from the metatable itself.
		if (not indexType or indexType:is(TYPE_KIND.any)) and tree:kind(mtNode) == KIND.prefix then
			local mtName = tree:callee(mtNode)
			if mtName and indexesItself(mtName) then indexType = metatable end
		end
		local base = rawValueOf(written)
		local identity = indexType and indexType:is(TYPE_KIND.class) and indexType or nil
		if not identity and metatable:is(TYPE_KIND.class) then identity = metatable end
		local instance = instanceOf(base, identity, indexType, metatable, written)
		---@type lye.plugin.ffi.Metatype
		local held = {
			written = written,
			keys = {},
			instance = instance,
			constructor = constructorOf(instance),
		}
		---@param text string?
		local function key(text)
			if not text then return end
			local name = metatypeKeyOf(text)
			if name and name ~= "" and not metatypes[name] then held.keys[name] = true end
		end
		key(written)
		local found, declared = cTypeNamed(written)
		if found then
			key(found.name)
			key(cdef.className(found))
			if declared then key(cdef.notation(declared, found)) end
		end
		if base and base:is(TYPE_KIND.class) then key(base:name()) end
		for name in pairs(held.keys) do
			if not metatypes[name] then metatypes[name] = held end
		end
		metatypeOfCall[node] = held
	end

	for at = 1, tree:kindCount(KIND.call) do
		local node = tree:kindAt(KIND.call, at)
		if ((callName and callName(tree:node(node))) or plainNameOf(node)) == "ffi.metatype" then
			registerMetatype(node)
		end
	end
	for at = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(at)
		local value = declaration:valueIndex()
		if value and tree:kind(value) == KIND.call and metatypeOfCall[value] then
			metatypeOfName[declaration:name() --[[@as string]]] = metatypeOfCall[value]
		end
	end

	--- A C type a metatype applies to, by one of its spellings. A cast to a pointer to it is
	--- the same value: the pointer LuaJIT hands back for a registered struct carries the
	--- metatype's `__index` through the field read.
	---@param written string
	---@param allowPointer boolean?
	local function metatypeOf(written, allowPointer)
		local name = metatypeKeyOf(written, allowPointer)
		return name and metatypes[name] or nil
	end

	--- The metatype a call argument names, when it names one directly rather than by C type text.
	---@param argument integer?
	---@param allowPointer boolean?
	local function metatypeArgumentOf(argument, allowPointer)
		if not argument then return nil end
		if tree:kind(argument) == KIND.prefix then
			local name = tree:callee(argument)
			local held = name and metatypeOfName[name]
			if held then return held end
		end
		local written = typeTextOf(argument)
		return written and metatypeOf(written, allowPointer) or nil
	end

	--- What a C type is worth when it is made, after the document's metatypes are read.
	---@param written string
	---@param allowPointer boolean?
	local function valueOf(written, allowPointer)
		local metatype = metatypeOf(written, allowPointer)
		if metatype then return metatype.instance end
		return rawValueOf(written)
	end

	---@param node integer
	local function cTypeOf(node)
		local called = (callName and callName(tree:node(node))) or plainNameOf(node)
		if not called then return nil end
		if called == "ffi.load" then return loadedSymbols() end
		if called == "ffi.metatype" then
			local held = metatypeOfCall[node]
			return held and held.constructor or nil
		end
		-- `ffi.typeof("T")` gives the constructor itself, not an instance: a callable whose
		-- `__call` is what `ffi.new("T", ...)` would do, but without a type string to parse again.
		if called == "ffi.typeof" then
			local argument = tree:argCount(node) >= 1 and tree:argAt(node, 1) or nil
			local written = typeTextOf(argument)
			local held = written and valueOf(written)
			return held and constructorOf(held) or nil
		end
		---@type string?
		local written
		if called == "ffi.new" or called == "ffi.cast" then
			local argument = tree:argCount(node) >= 1 and tree:argAt(node, 1) or nil
			local metatype = metatypeArgumentOf(argument, called == "ffi.cast")
			if metatype then return metatype.instance end
			written = typeTextOf(argument)
		else
			local metatype = metatypeOfName[called]
			if metatype then return metatype.instance end
			written = ctypeOfName[called]
		end
		if not written then return nil end
		return valueOf(written, called == "ffi.cast")
	end

	local answer = {}
	---@param node lye.Node
	answer.call = function(node) return cTypeOf(node:index()) end
	-- `ffi.C` reaches the functions the file's own blocks declared, and the name is what says so:
	-- the far side is read the way `ffi.cdef`, `ffi.new` and `ffi.load` are, since a file that
	-- requires `ffi` has that name for it whether or not the definitions reach the table.
	---@param _ lye.Type
	---@param baseName string?
	---@param field string
	function answer.field(_, baseName, field)
		if field == "C" and baseName == "ffi" then return loadedSymbols() end
	end
	---@param declaration lye.Declaration
	---@return lye.Type?
	function answer.parameter(declaration) return callbackParams[declaration:index()] end
	answer.callbackReturns = callbackReturns
	-- A module's interface carries the C functions it reaches, so a file that requires it can call
	-- them through `ffi.C`: the interface is final by the time this runs.
	---@param moduleType lye.Type
	function answer.publishModule(moduleType)
		local symbols = loadedSymbols()
		if symbols ~= nil then moduleType:setSide(CDEF_SYMBOLS, symbols) end
	end
	return answer
end

--- A quoted Lua string as the engine reads it. The parser keeps the text as written, so a cdef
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
	local written = tree:value(argument) --[[@as string]]
	local first = source:sub(tree:start(argument), tree:start(argument))
	if first == '"' or first == "'" then return decodeString(written) end
	return written
end

--- The C every `ffi.cdef` block in a file declares: the parsed namespaces, the annotations they
--- write for the analyzer, and the problems that could not be read. A file that mentions neither
--- `ffi` nor `cdef` pays for no walk.
---@param source string
---@param tree lye.Tree
---@param callName fun(node: lye.Node): string?
---@return lye.cdef.Namespace[]
---@return lye.doc.File[]
---@return { message: string, severity: integer, start: integer, stop: integer }[]
local function collect(source, tree, callName)
	local cdefs = {} ---@type lye.cdef.Namespace[]
	local files = {} ---@type lye.doc.File[]
	local diagnostics = {} ---@type { message: string, severity: integer, start: integer, stop: integer }[]
	-- Every `ffi.cdef` call adds to the engine's one namespace. Parse each block for its own
	-- annotations and problems, then again into an accumulating namespace so a later block can
	-- name a typedef, struct or function the first one declared.
	---@type lye.cdef.Namespace?
	local merged
	for at = 1, tree:kindCount(KIND.call) do
		local node = tree:kindAt(KIND.call, at)
		local argument = cdefArgument(tree, node, callName)
		local expression = argument or cdefPosition(tree, node, callName)
		-- `argument` is a string node; anything else is an expression read for the literal pieces
		-- it is built from — a table of declarations, a `..` of them, a loop over one.
		local written = argument and cdefText(tree, source, argument)
			or (expression and literalCdefText(tree, tree:argAt(node, expression), {}))
		if written then
			local held = blockOf(written)
			merged = cdef.parse(written, merged)
			files[#files + 1] = held.annotations
			-- A declaration that could not be read is reported inside the string, so the offsets
			-- the parser gives have to be mapped before they mean anything. What *was* readable
			-- is still used. A text assembled from pieces has no single place to point at, so a
			-- problem is reported where the expression is written.
			for _, problem in ipairs(held.declared.problems) do
				local start = argument and cdefTextStart(tree, source, argument, problem.start)
					or (expression and tree:start(tree:argAt(node, expression))) or 1
				diagnostics[#diagnostics + 1] = {
					message = "cdef: " .. problem.message,
					severity = 1,
					start = start,
					stop = start + math.max(problem.stop - problem.start, 0),
				}
			end
		end
	end
	if merged then
		---@type lye.cdef.Namespace
		local namespace = merged
		cdefs[1] = namespace
	end
	return cdefs, files, diagnostics
end

--- What a text's `ffi.cdef` blocks declare, by a digest of the text: the pre-pass reads a
--- workspace file's declarations once and the analysis of the same file asks again for the
--- providers its body is typed with, and a cdef block is not cheap to parse. The entry holds
--- namespaces that are only ever read. A batch has one per file that writes a cdef, and an editor
--- has one per keystroke: the text itself is held only to prove the digest is its, so keeping the
--- last few is enough for the passes of one keystroke and leaves the document it replaced free.
local collected = sourceCache(KEEP_SOURCES)

---@param source string
---@param tree lye.Tree
---@param callName fun(node: lye.Node): string?
---@return lye.cdef.Namespace[]
---@return lye.doc.File[]
---@return { message: string, severity: integer, start: integer, stop: integer }[]
local function declOf(source, tree, callName)
	local entry = entryOf(collected, source)
	if entry then
		local held = entry.value
		if held then return held.cdefs, held.files, held.diagnostics end
	end
	local cdefs, files, diagnostics = collect(source, tree, callName)
	keep(collected, source, { cdefs = cdefs, files = files, diagnostics = diagnostics })
	return cdefs, files, diagnostics
end

--- How many entries each parse cache holds, for a test that a session of edits cannot grow them.
---@return { collected: integer, parsed: integer, builtins: integer }
function ffiPlugin.cacheSizes()
	return { collected = collected.count, parsed = parsed.count, builtins = builtins.count }
end

--- Whether the tokens can hold an `ffi.cdef` call: a `cdef` name followed by what a call or its
--- argument starts with. A comment is one token and a string is one token, so a file that only
--- writes about `ffi.cdef` in either declares nothing — and the tree a declaration walk would
--- build for it is most of what the pre-pass spends on a file.
---@param tokens lye.lexer.Tokens
---@return boolean
local function mentionsCdef(tokens)
	local lexer = require("lye-lexer")
	local lexerKind = lexer.KIND
	local arena, texts, count = tokens.arena, tokens.texts, tokens.count
	for index = 1, count - 1 do
		if arena[index].kind == lexerKind.name and texts[index] == "cdef" then
			local at = index + 1
			while at <= count and arena[at].kind == lexerKind.comment do at += 1 end
			if at <= count then
				local kind = arena[at].kind
				local text = texts[at]
				-- `ffi.cdef[[...]]`: a string; `ffi.cdef(...)`: a call; `pcall(ffi.cdef, ...)`: the
				-- function passed as a value, then its separator.
				if kind == lexerKind.string
					or (kind == lexerKind.symbol and (text == "(" or text == "," or text == ")")) then
					return true
				end
			end
		end
	end
	return false
end

--- The classes and aliases a file's `ffi.cdef` blocks declare, for a caller that reads the whole
--- workspace rather than one document. A cdef type is a type of the workspace: `VkBuffer` written
--- in one file means the `VkBuffer` another file's header declared.
--- Only a file that writes a cdef declares anything, so a file without one is answered from its
--- text, before the tree a caller may build only when it is read.
---@param context lye.plugin.TypeContext
---@return lye.doc.File[]
function ffiPlugin.declarations(context)
	-- A token stream says the same thing more exactly when the caller has one: a `cdef` in a
	-- comment or a string is not a name token at all.
	local tokens = context.tokens
	if tokens then
		if not mentionsCdef(tokens) then return {} end
	else
		local source = context.source
		-- `ffi.cdef[[...]]`, `ffi.cdef("...")` and `pcall(ffi.cdef, ...)`: the name followed by what
		-- a call or a passed reference is followed by. A file that only names `cdef` otherwise — a
		-- module called that, a comment about it — declares nothing.
		if not source:find("ffi", 1, true) or not source:find("cdef%s*[%[%(\"'%),]") then return {} end
	end
	local _, files = declOf(context.source, context.parsed, context.callName)
	return files
end

---@param context lye.plugin.TypeContext
---@return lye.plugin.Types?
function ffiPlugin.types(context)
	local source = context.source
	-- A file that writes a cdef declares C; one that only calls `ffi.new("uint8_t[?]")` names a
	-- builtin type. Both are the plugin's, and a file that mentions neither pays for no scan — nor
	-- for its tree, which a caller may build only when it is read.
	if not source:find("ffi", 1, true) then return nil end
	local tree, callName = context.parsed, context.callName
	local cdefs, files, diagnostics = declOf(source, tree, callName)
	-- A cdef call adds to the engine's one type namespace: a later block may name a type an
	-- earlier one declared. Each block is parsed on its own for its colours and annotations, so
	-- that reference reads as unknown inside the block; it is not a problem if some block here
	-- declares the name.
	local declaredNames = {}
	for _, declared in ipairs(cdefs) do
		for name in pairs(declared.types) do declaredNames[name] = true end
	end
	local kept = {}
	for _, entry in ipairs(diagnostics) do
		local missing = entry.message:match("^cdef: unknown type `([^`]+)`$")
		if not (missing and declaredNames[missing]) then kept[#kept + 1] = entry end
	end
	diagnostics = kept
	---@param resolve fun(text: string): lye.Type?
	---@return lye.plugin.TypeProviders?
	local function attach(resolve)
		return providersOf(cdefs, resolve, tree, callName, context.annotations, context.moduleOf)
	end
	return {
		annotations = files,
		diagnostics = diagnostics,
		attach = attach,
	}
end

return ffiPlugin
