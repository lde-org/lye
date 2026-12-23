--[[
	Completion, including fields, types, keywords and module names.
]]

local json = require("lye-json")
local position = require("lye-framework.position")
local doc = require("lye-doc")
local analyzer = require("lye-engine")
local Parser = require("lye-parser")
local AST_KIND = require("lye-parser.ast").KIND
local plugin = require("lye-plugin")
local types = require("lye-types")
local TYPE_KIND = types.KIND
local KIND = require("lye-lexer").KIND
local syntax = require("lye.language.semantic_map")
local sigText = require("lye.language.sig_text")
local completionFields = require("lye.language.completion_fields")
local completionLiterals = require("lye.language.completion_literals")
local views = require("lye.language.views")
local packages = require("lye.language.packages")
local positions = require("lye.language.positions")
local hover = require("lye.language.hover")


local completion = {}

local COMPLETION_KIND = {
	["function"] = 3, method = 2, field = 5, variable = 6, class = 7, module = 9, namespace = 9,
	parameter = 6, property = 10, keyword = 14, constant = 21,
}

local PRIMITIVE_TYPES = {
	"any", "boolean", "function", "integer", "never", "nil", "number", "string", "table", "unknown",
	"Partial", "Required", "Pick", "Omit",
}

--- The line a cursor is on, and the text before the cursor on it. The byte offsets are 1-based,
--- like every source offset the server's document API hands back.
---@param source string
---@param offset integer
---@return integer lineStart
---@return string line
---@return string before
local function lineAtCursor(source, offset)
	local prefix = source:sub(1, offset - 1)
	local newline = prefix:match(".*()\n")
	local start = newline and newline + 1 or 1
	local stop = source:find("\n", offset, true) or (#source + 1)
	local line = source:sub(start, stop - 1)
	return start, line, line:sub(1, offset - start)
end

---@param source string
---@param pos integer
---@return integer
local function skipSpace(source, pos)
	while source:sub(pos, pos):match("%s") do pos = pos + 1 end
	return pos
end

--- The type-name fragment that ends at `offset`, and where it starts. Dots, hyphens and the
--- marker star are part of a written name, so `hood.` and `hood-core.Enums` filter as written.
---@param source string
---@param offset integer
---@param typeStart integer
---@return integer from
---@return string prefix
local function typeFragment(source, offset, typeStart)
	local at = offset - 1
	while at >= typeStart do
		local char = source:sub(at, at)
		if not char:match("[%w_%.:%-%*]") then break end
		at = at - 1
	end
	return at + 1, source:sub(at + 1, offset - 1)
end

--- The type portion a cursor inside an annotation names. The tags with a type are read the way
--- their syntax separates the name (if any) from the type: `---@param x T`, `---@class X: T`,
--- `---@alias N T`, `---@cast x T`, and an inline `--[[@as T]]`. A cursor in the name half is not
--- a type position, so a field or parameter name is never completed as a type.
---@param source string
---@param offset integer
---@return { prefix: string, from: integer, to: integer }?
local function annotationTypeAt(source, offset)
	local lineStart, _, before = lineAtCursor(source, offset)
	local markerStart, markerEnd, tag = before:find("%-%-%-%s*@([%w_]+)")
	local inline = false
	if markerStart == nil then
		markerStart, markerEnd, tag = before:find("%-%-%[=*%[%s*@([%w_]+)")
		inline = markerStart ~= nil
	end
	if markerStart == nil or tag == nil then return nil end
	local typeStart
	local tagEnd = lineStart + markerEnd - 1
	local pos
	if tag == "param" or tag == "field" then
		pos = skipSpace(source, tagEnd + 1)
		local name
		if source:sub(pos, pos) == "[" then
			local close = source:find("]", pos, true)
			if close == nil then return nil end
			name = source:sub(pos, close)
		else
			name = source:sub(pos):match("^(%.%.%.)") or source:sub(pos):match("^[%w_%.%-]+")
		end
		if name == nil then return nil end
		pos = pos + #name
		if source:sub(pos, pos) == "?" then pos = pos + 1 end
		typeStart = skipSpace(source, pos)
	elseif tag == "class" or tag == "interface" then
		pos = skipSpace(source, tagEnd + 1)
		local name = source:sub(pos):match("^[%w_%.%-%*]+")
		if name == nil then return nil end
		pos = pos + #name
		if source:sub(pos, pos) == "<" then
			local depth = 0
			while pos <= #source do
				local char = source:sub(pos, pos)
				if char == "<" then depth = depth + 1 elseif char == ">" then
					depth = depth - 1
					if depth == 0 then pos = pos + 1; break end
				end
				pos = pos + 1
			end
		end
		pos = skipSpace(source, pos)
		if source:sub(pos, pos) ~= ":" then return nil end
		typeStart = skipSpace(source, pos + 1)
	elseif tag == "alias" or tag == "opaque" or tag == "cast" or tag == "generic" then
		pos = skipSpace(source, tagEnd + 1)
		local name = source:sub(pos):match("^[%w_%.%-%*]+")
		if name == nil then return nil end
		pos = skipSpace(source, pos + #name)
		if tag == "generic" then
			if source:sub(pos, pos) ~= ":" then return nil end
			pos = skipSpace(source, pos + 1)
		end
		typeStart = pos
	elseif tag == "type" or tag == "return" or tag == "as" then
		typeStart = skipSpace(source, tagEnd + 1)
	else
		return nil
	end
	if typeStart == nil or offset < typeStart then return nil end
	if inline then
		local close = source:find("]]", typeStart, true)
		if close ~= nil and close < offset then return nil end
	end
	local from, prefix = typeFragment(source, offset, typeStart)
	return { prefix = prefix, from = from, to = offset }
end

---@param server lye.Server
---@param uri string
---@param prefix string?
---@param from integer?
---@param to integer?
---@return unknown
function completion.completeTypes(server, uri, prefix, from, to)
	prefix = prefix or ""
	local items, seen = json.array(), {}
	local names = server.names[uri]
	if names == nil or names.doc == nil then
		return { isIncomplete = false, items = items }
	end
	local namespace = doc.classes.read(names.doc)
	local source = views.textOf(server, uri)
	local document = server.server.documents:get(uri)
	---@param name string
	---@return boolean
	local function matches(name)
		return prefix == "" or name:sub(1, #prefix) == prefix
	end
	---@param name string
	---@return lye.lsp.TextEdit?
	local function editFor(name)
		if source == nil or document == nil or from == nil or to == nil then return nil end
		return {
			range = positions.toRange(server, source, document.lineIndex, from, to - 1),
			newText = name,
		}
	end
	---@param kind string
	---@return integer
	local function kindOf(kind)
		if kind == "interface" then return 8 end
		if kind == "enum" then return 13 end
		return COMPLETION_KIND.class
	end
	---@param name string
	---@param detail string
	---@param kind integer
	---@param data lye.lsp.ItemData?
	local function offer(name, detail, kind, data)
		if not matches(name) or seen[name] then return end
		seen[name] = true
		items[#items + 1] = {
			label = name, kind = kind, detail = detail, textEdit = editFor(name), data = data,
		}
	end

	---@param classes table<string, lye.doc.Class>
	---@param aliases table<string, lye.doc.Alias>
	local function offerNamespace(classes, aliases)
		for name, class in pairs(classes) do
			---@cast name string
			local kind = class.interface and "interface" or "class"
			offer(name, class.parent and (kind .. ": " .. class.parent) or kind, kindOf(kind))
		end
		for name, alias in pairs(aliases) do
			---@cast name string
			if matches(name) then
				local info = analyzer.typeNameInfo(names, name)
				local kind = info and info.kind or "alias"
				offer(name, info and info.detail or ("alias of " .. alias.body), kindOf(kind),
					{ typeName = name, uri = uri })
			end
		end
	end

	for _, name in ipairs(PRIMITIVE_TYPES) do offer(name, "built-in type", COMPLETION_KIND.class) end
	-- This document's own names first, since they win over a dependency's declaration of the same
	-- spelling.
	offerNamespace(namespace.classes, namespace.aliases)
	-- Every declaration the workspace index discovered: this project, a linked dependency
	-- under `target/`, and the definitions. The index answers names without loading bodies;
	-- the kind and detail come from the declaring annotation on demand.
	for _, name in ipairs(analyzer.typeNames(names)) do
		if matches(name) and not seen[name] then
			local ok, info = pcall(analyzer.typeNameInfo, names, name)
			if not ok then info = nil end
			local kind = info and info.kind or "class"
			offer(name, info and info.detail or kind, kindOf(kind),
				{ typeName = name, uri = uri })
		end
	end
	return { isIncomplete = false, items = items }
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function completion.onCompletion(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	if not uri or not document then return { isIncomplete = false, items = json.array() } end
	-- Analysed on demand, the way hover does it: a document that was just opened has not been
	-- through the analyzer yet, and answering nothing for it is how completion stops working in a
	-- file nobody has typed in.
	---@type lye.engine.Result?
	local names = views.featureNames(server, uri)
	if not names then return { isIncomplete = false, items = json.array() } end
	---@cast names lye.engine.Result

	local where = params.position
	if not where then return { isIncomplete = false, items = json.array() } end
	local source = views.textOf(server, uri)
	local offset = positions.offsetAt(server, uri, where.line, where.character)
	if not source or not offset then return { isIncomplete = false, items = json.array() } end
	-- An offset stops at the last byte, so a cursor after it is told apart by its written position.
	local cursor = offset
	if offset == #source and position.toOffset(document.text, document.lineIndex, where.line,
		where.character, server.server.encoding) > #document.text then
		cursor = offset + 1
	end
	local literals, atArgument = completionLiterals.at(server, names, source, document.lineIndex, cursor)
	local trigger = params.context?.triggerCharacter
	if trigger == "(" or trigger == "," then
		-- These open an argument list, and also much else: only an argument with values to choose
		-- from is worth a list nobody asked for. The names join it on the next keystroke.
		return { isIncomplete = #literals > 0, items = literals }
	end
	if #literals > 0 and not atArgument then return { isIncomplete = false, items = literals } end

	-- Inside `require("...")` what is wanted is a module name, and the files of the workspace are
	-- the list of them. The item replaces the text inside the quotes.
	local inside = hover.requireStringAt(server, uri, source, offset)
	if inside then
		local items = json.array()
		local seen = {}
		-- A plugin may add modules the workspace index does not cover: the engine's own names, a
		-- `requirePaths` directory, or what lde linked into the package's target. The workspace's
		-- own list is added after it, so a file of this project is never hidden by a plugin.
		local asked = plugin.complete(packages.plugins(server, uri), {
			uri = uri, source = source, text = source, offset = offset,
			prefix = inside.typed, workspace = server.server.rootPath, packageRoot = packages.packageRoot(server, uri),
		})
		for _, found in ipairs(asked) do
			if not seen[found.name] and found.name:sub(1, #inside.typed) == inside.typed then
				seen[found.name] = true
				items[#items + 1] = {
					label = found.name,
					kind = 9,
					detail = found.detail or found.path,
					textEdit = {
						range = positions.toRange(server, source, document.lineIndex, inside.from, inside.to),
						newText = found.name,
					},
				}
			end
		end
		for _, found in ipairs(packages.moduleNames(server, inside.typed, uri)) do
			if not seen[found.name] then
				seen[found.name] = true
				-- A builtin module has no path in this workspace to show, and its own name is what
				-- it is called: the definitions are where it comes from.
				local detail = found.detail
				if not detail and found.path then
					local root = server.server.rootPath or ""
					detail = root ~= "" and found.path:sub(#root + 2) or found.path
				end
				items[#items + 1] = {
					label = found.name,
					kind = 9,
					detail = detail,
					textEdit = {
						range = positions.toRange(server, source, document.lineIndex, inside.from, inside.to),
						newText = found.name,
					},
				}
			end
		end
		return { isIncomplete = false, items = items }
	end

	-- Inside an annotation the writer is naming a type rather than a value. The type fragment is
	-- read for every tag with a type, including a `fun(a: T` parameter and an inline `--[[@as T]]`.
	local annotation = annotationTypeAt(source, offset)
	if annotation ~= nil then
		return completion.completeTypes(server, uri, annotation.prefix, annotation.from, annotation.to)
	end
	-- A line that has only reached its tag (`---@`) keeps the old type universe until the tag is
	-- written; the tag completion and type names share this list.
	local _, _, before = lineAtCursor(source, offset)
	if before:match("^%s*" .. doc.TAG_PATTERN) then
		return completion.completeTypes(server, uri, "", offset, offset)
	end

	-- At the end of a line the position names the gap after the last byte, so the field prefix
	-- includes it; in the middle it names the byte the cursor sits before, and the prefix stops
	-- there. `require("ffi").` has only that virtual byte to read.
	local lineStop = source:find("\n", offset, true) or (#source + 1)
	local accessOffset = offset
	if offset >= lineStop - 1 and (source:sub(offset, offset) ~= "\n") then
		accessOffset = offset + 1
	elseif source:sub(offset, offset):match("[%.%:]") then
		accessOffset = offset + 1
	end
	local target, prefix, isMethod, keyFrom, quote = completionFields.accessAt(names, source, accessOffset)
	-- Just after `t.f(` the access is finished: an argument starts there, not the rest of `f`.
	if target and not atArgument then
		local items = json.array()
		local base = syntax.typeOfExpression(names, target, accessOffset)
		if base then
			local signatures = names.signatures or {}
			for name, field in pairs(completionFields.fieldsOf(base, names, offset)) do
				if prefix and (prefix == "" or name:sub(1, #prefix) == prefix) then
					local kind = COMPLETION_KIND.field
					local item = { label = name, kind = kind, detail = analyzer.display(field) }
					if analyzer.isFn(field) then
						-- After a `:` the writer is calling a method; after a `.` it is reading a
						-- field, and a function stored in one is a function.
						kind = isMethod and COMPLETION_KIND.method or COMPLETION_KIND["function"]
						item.kind = kind
						-- The definitions keep the annotations a field was built from, and the
						-- document keeps its own declarations: either may carry documentation.
						---@type string?
						local owner = analyzer.ownerOf(base)
						local signature = analyzer.definitionSignature(field)
						if not signature and owner and analyzer.isKind(base, TYPE_KIND.class) then
							signature = signatures[owner .. "." .. name]
							or signatures[owner .. ":" .. name]
						end
						if signature then
							local tree = names.parser
							local baseName = target and tree:kind(target) == AST_KIND.prefix
								and tree:callee(target) or owner
							local key = baseName and (baseName .. (isMethod and ":" or ".") .. name) or nil
							local writtenNames = key and analyzer.paramNames and analyzer.paramNames(names, key) or nil
							if not writtenNames and owner and baseName ~= owner then
								local other = owner .. (isMethod and ":" or ".") .. name
								writtenNames = analyzer.paramNames and analyzer.paramNames(names, other) or nil
							end
							if writtenNames then
								for index, param in ipairs(signature.params) do
									if writtenNames[index] then param.name = writtenNames[index] end
								end
							end
							item.detail = sigText.signatureText(signature)
							item.documentation = sigText.documentationItem(signature)
						end
					end
					---@type string?
					local keyQuote = quote
					if keyQuote and keyFrom then
						-- Inside a bracket the field is a *string* key, so the item replaces the
						-- text written of it — a bare label would leave `t[alpha]`.
						item.textEdit = {
							range = positions.toRange(server, source, document.lineIndex, keyFrom, offset - 1),
							newText = keyQuote .. name .. keyQuote,
						}
					end
					items[#items + 1] = item
				end
			end
		end
		return { isIncomplete = false, items = items }
	end

	-- A name means nothing inside a string, and offering one there is how a completion writes
	-- `string.format` into the middle of a message. The module names above are the one thing a
	-- string may hold, and they were offered before this.
	local token = syntax.tokenAt(names.parser, offset)
	if token and token.kind == KIND.string then
		return { isIncomplete = false, items = json.array() }
	end

	local items, seen = literals, {}
	-- A deferred pass still owes this document body checks. While it does, a completion reads
	-- the declared type instead of forcing a body check per visible name; the idle tick finishes
	-- the checks, and typing a keystroke no longer waits for the whole file.
	local pendingChecks = server.deferredChecks ~= nil and server.deferredChecks[uri] == true
	for _, variable in ipairs(analyzer.visibleAt(names, offset)) do
		if not seen[variable.name] then
			seen[variable.name] = true
			local held = pendingChecks and (variable.declaredType or analyzer.unknownType())
				or analyzer.variableType(names, variable, offset)
			local shown = analyzer.display(held)
			-- The icon follows the type of the variable the completion is already offering:
			-- `math` is the namespace it holds, `join` the function it is, and a plain value is a
			-- variable. Looking the name up again (and typing it a second time) made this loop
			-- pay a fresh engine query per visible name.
			local as
			if held ~= nil and analyzer.isFn(held) then
				as = "function"
			elseif variable.qualifier == "global" then
				as = held ~= nil and analyzer.isKind(held, TYPE_KIND.class) and "namespace" or "variable"
			elseif held ~= nil and analyzer.isKind(held, TYPE_KIND.class) then
				as = "class"
			elseif variable.qualifier == "param" then
				as = "parameter"
			else
				as = "variable"
			end
			items[#items + 1] = {
				label = variable.name,
				kind = COMPLETION_KIND[as or "variable"],
				detail = shown,
				documentation = sigText.documentationItem(names.signatures and names.signatures[variable.name]),
			}
		end
	end

	-- The definitions declare functions rather than variables, so the standard library is offered from
	-- their signatures; a name the document declares was offered above, and a dotted name is reached
	-- through its table. `pairs` does not see through an `__index` metatable, so the names are walked.
	---@type table<string, lye.engine.Signature>
	local declaredSignatures = names.signatures or {}
	---@param name string
	local function offerGlobal(name)
		if seen[name] or name:find("[%.:]") then return end
		local signature = declaredSignatures[name]
		local held = not signature and analyzer.globalType and analyzer.globalType(names, name) or nil
		if held and analyzer.isFn(held) then signature = analyzer.definitionSignature(held) end
		seen[name] = true
		items[#items + 1] = {
			label = name,
			-- A name the definitions declare without a signature is a value, not a function:
			-- `arg` and `_VERSION` are written as plain assignments.
			kind = signature and COMPLETION_KIND["function"] or COMPLETION_KIND.variable,
			detail = sigText.signatureText(signature, name),
			documentation = sigText.documentationItem(signature),
		}
	end
	-- The engine's table builds a record on the name that asks for it, so a walk of its own keys
	-- would offer only what was already read; its name list is walked instead. The v2 analyzer's
	-- table is plain, and its keys are the document's declarations.
	local declaredNames = require("lye-engine").facade.signatureNames(declaredSignatures)
	for index = 1, #declaredNames do
		offerGlobal(declaredNames[index])
	end
	for _, name in ipairs(analyzer.globalNames(names)) do offerGlobal(name) end

	for _, keyword in ipairs(Parser.KEYWORD_LIST) do
		if not seen[keyword] then
			seen[keyword] = true
			items[#items + 1] = { label = keyword, kind = COMPLETION_KIND.keyword }
		end
	end

	return { isIncomplete = false, items = items }
end

--- A completion item is already complete except for an annotation type name's declaration detail,
--- which is read lazily from the file that declares it.
---@param server lye.Server
---@param params unknown
---@return unknown
function completion.onCompletionResolve(server, params)
	local item = params --[[@as lye.lsp.Item]]
	local data = item.data
	if data and data.typeName and data.uri and analyzer.typeNameInfo then
		local ok, info = pcall(analyzer.typeNameInfo, data.uri, data.typeName)
		if ok and info ~= nil then
			item.detail = info.detail
			if info.kind == "interface" then item.kind = 8
			elseif info.kind == "enum" then item.kind = 13
			else item.kind = COMPLETION_KIND.class end
		end
	end
	return params
end

return completion
