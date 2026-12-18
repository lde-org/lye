--[[
	Go to definition, declaration and type definition.
]]

local position = require("lye-framework.position")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local analyzer = require("lye-engine")
local types = require("lye-types")
local engineTypes = analyzer
local TYPE_KIND = types.KIND
local definitionsIndex = require("lye-lsp.definitions")
local fs = require("fs")
local Uri = require("lye-resolve.uri")
local plugin = require("lye-plugin")
local syntax = require("lye-lsp.language.semantic_map")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")
local ffiDefinition = require("lye-lsp.language.ffi_definition")


local definition = {}

---@param server lye.Server
---@return lye.Definitions
function definition.definitionIndex(server)
	packages.useWorkspaceCache(server)
	---@type lye.Definitions?
	local built = server.definitions
	if not built then
		built = definitionsIndex.prepare(require("lye-defs"))
	end
	server.definitions = built
	return built
end

--- A range in another file, resolved against that file's own text. A definition the server wrote
--- out is not an open document, so its line index is built when it is first needed.
---@param server lye.Server
---@param target lye.DefinitionLocation
---@return lye.lsp.Range
function definition.rangeIn(server, target)
	---@type lye.framework.Document?
	local document = server.server.documents:get(server.server.documents:uriFor(target.uri))
	---@type string?
	local text = document and document.text
	---@type lye.framework.LineIndex?
	local lineIndex = document and document.lineIndex
	if not text then text, lineIndex = definitionsIndex.sourceOf(definition.definitionIndex(server), target.uri) end
	if not text then
		text = fs.read(Uri.toPath(target.uri))
		if text then lineIndex = position.buildLineIndex(text) end
	end
	if text == nil or lineIndex == nil then
		return { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }
	end
	local line, character = position.toPosition(text, lineIndex, target.start, server.server.encoding)
	local stopLine, stopCharacter = position.toPosition(text, lineIndex, target.stop + 1, server.server.encoding)
	return {
		start = { line = line, character = character },
		["end"] = { line = stopLine, character = stopCharacter },
	}
end

--- A location the client can open. A host-only module whose callback returned text but no file
--- keeps the virtual `.lye-module/` path; sending it names a file that does not exist, so it is
--- dropped instead.
---@param location lye.DefinitionLocation?
---@return lye.DefinitionLocation?
function definition.usableLocation(location)
	if location == nil then return nil end
	local path = Uri.toPath(location.uri)
	if path:find("/.lye-module/", 1, true) then return nil end
	return location
end

--- The class or alias a name stands for, with the lines that declare it.
---@param server lye.Server
---@param name string
---@param uri string? the document the question came from, which is read first
---@return { location: lye.DefinitionLocation, lines: string }?
function definition.typeDeclaration(server, name, uri)
	if uri == nil then return nil end
	local block = analyzer.classBlock(uri, name)
	if block == nil then return nil end
	return { location = { uri = block.uri, start = block.start, stop = block.stop },
		lines = block.lines }
end

--- The class or alias a name declares: in this document, in another the server has analysed, or in
--- the definitions — which is where the builtin types live.
---@param server lye.Server
---@param name string
---@param uri string
---@return lye.DefinitionLocation?
function definition.targetOfType(server, name, uri)
	-- A type declared by an annotation answers from the engine directly. A cdef class has a
	-- synthetic `.ffi-cdef` declaration file, and a type the engine could not resolve at all may
	-- be a cdef declared in another workspace file.
	local raw = analyzer.classLocation(uri, name)
	local synthetic = raw ~= nil and type(raw.uri) == "string" and raw.uri:match("%.ffi%-cdef$") ~= nil
	if raw ~= nil and not synthetic then
		local located = definition.usableLocation(raw)
		if located ~= nil then return located end
	end
	local ffiHeld = ffiDefinition.typeDefinition(server, uri, name, { discover = raw == nil })
	if ffiHeld ~= nil then
		local located = definition.usableLocation(ffiHeld)
		if located ~= nil then return located end
	end
	if raw ~= nil then
		local located = definition.usableLocation(raw)
		if located ~= nil then return located end
	end
	-- A builtin type lives in the definitions the server wrote, not in the workspace.
	return definitionsIndex.find(assert(server:definitionIndex()), name)
end

---@class lye.lsp.DefinitionQuery
---@field field string
---@field owners table<string, boolean>?
---@field typeOwners string[]?
---@field binding integer?
---@field workspace boolean?
---@field offset integer?
---@field baseName string?
---@field allowAnyOwner boolean?

---@param scan lye.language.FileDeclarations
---@param query lye.lsp.DefinitionQuery
---@param uri string
---@return lye.DefinitionLocation?
local function locationInScan(scan, query, uri)
	local symbol, annotation = syntax.findField(scan, query)
	if annotation then
		return { uri = uri, start = annotation.start, stop = annotation.stop }
	end
	if symbol then
		return { uri = uri, start = symbol.start, stop = symbol.stop }
	end
	return nil
end

--- Cross-file definition of a field/method: the declaring class's file, a required module, then
--- the files the workspace already holds. Owner names and an exact local binding decide the
--- match; a module file searched without an owner answers a unique field of that name.
---@param server lye.Server
---@param uri string
---@param names lye.engine.Result
---@param query lye.lsp.DefinitionQuery
---@param modulePath string?
---@param baseName string?
---@return lye.DefinitionLocation?
local function crossFileField(server, uri, names, query, modulePath, baseName)
	local seen = { [uri] = true }
	---@param path string?
	---@param allowAnyOwner boolean?
	local function probe(path, allowAnyOwner)
		if not path then return nil end
		local canonical = syntax.canonicalPath(path)
		if not canonical then return nil end
		local targetUri = Uri.fromPath(canonical)
		local key = targetUri .. (allowAnyOwner and "\0any" or "")
		if seen[key] then return nil end
		seen[key] = true
		local text = syntax.textOfUri(server, targetUri)
		if not text or not text:find(query.field, 1, true) then return nil end
		local scan = syntax.scanOf(server, targetUri, text)
		if not scan then return nil end
		local queryCopy = {
			field = query.field,
			owners = query.owners,
			allowAnyOwner = query.allowAnyOwner or allowAnyOwner,
		}
		return locationInScan(scan, queryCopy, targetUri)
	end

	-- The owner class's declared file(s). `engine.typeFiles` loads the declaring file through the
	-- workspace name index when the annotation has not been read yet.
	if query.typeOwners then
		for _, owner in ipairs(query.typeOwners) do
			local files = analyzer.typeFiles(uri, owner)
			for _, file in ipairs(files) do
				local found = probe(file.path, false)
				if found then return found end
			end
		end
	end
	if modulePath then
		local found = probe(modulePath, false) or probe(modulePath, true)
		if found then return found end
	end
	-- Definitions the server wrote: a method of a builtin class (`file:read`, `string.sub`).
	local index = definition.definitionIndex(server)
	if query.owners then
		local owners = query.owners
		for owner in pairs(owners) do
			local bare = owner:gsub("%*$", "")
			for _, candidate in ipairs({ owner .. "." .. query.field, owner .. ":" .. query.field,
				bare .. "." .. query.field, bare .. ":" .. query.field }) do
				local found = definitionsIndex.find(index, candidate)
				if found then return found end
			end
		end
	end
	-- A global table's field may be written in a workspace file whose owner name was synthesised.
	-- A local receiver was already resolved by its binding, so hunting the workspace for it only
	-- reads every file on every miss.
	if query.workspace then
		for _, file in ipairs(analyzer.workspaceFiles(uri)) do
			local found = probe(file.path, query.allowAnyOwner == true)
			if found then return found end
		end
	end
	return nil
end

--- Where an owner class's field is declared: its declaring file(s), then the builtins.
---@param server lye.Server
---@param uri string
---@param owner string
---@param fieldName string
---@return lye.DefinitionLocation?
function definition.fieldTarget(server, uri, owner, fieldName)
	local query = { field = fieldName, owners = { [owner] = true }, allowAnyOwner = true }
	local seen = {}
	---@param targetUri string
	local function probe(targetUri)
		if seen[targetUri] then return nil end
		seen[targetUri] = true
		local text = syntax.textOfUri(server, targetUri)
		if not text or not text:find(fieldName, 1, true) then return nil end
		local scan = syntax.scanOf(server, targetUri, text)
		if not scan then return nil end
		return locationInScan(scan, query, targetUri)
	end
	local found = probe(uri)
	if found then return found end
	for _, file in ipairs(analyzer.typeFiles(uri, owner)) do
		local canonical = syntax.canonicalPath(file.path)
		if canonical then
			found = probe(Uri.fromPath(canonical))
			if found then return found end
		end
	end
	local index = definition.definitionIndex(server)
	return definitionsIndex.find(index, owner .. "." .. fieldName)
end

--- Where a field or method of a receiver resolves. The receiver's type names its class; a local
--- table without a class is matched by the local binding that wrote the base.
---@param server lye.Server
---@param uri string
---@param text string
---@param names lye.engine.Result
---@param offset integer
---@param node integer
---@return lye.DefinitionLocation?
local function fieldTarget(server, uri, text, names, offset, node)
	local tree = names.parser
	local field = tree:field(node)
	if not field then return nil end
	local nodeKind = tree:kind(node)
	if nodeKind ~= AST_KIND.index and nodeKind ~= AST_KIND.call then return nil end
	local target = tree:target(node)
	if not target then return nil end
	local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
	local binding = tree:bindingOf(target)
	local baseType = syntax.typeOfExpression(names, target, offset)
	local owner = baseType and analyzer.ownerOf(baseType) or nil
	if not owner then owner = syntax.annotatedBaseType(names, text, tree, baseName, offset) end
	if not owner and baseName == "self" then
		owner = syntax.enclosingMethodOwner(tree, node)
		local scan = syntax.scanOf(server, uri, text)
		if owner and scan and scan.classes[owner] then owner = scan.classes[owner] end
	end
	local owners = syntax.ownerNames(owner, baseName)
	local typeOwners = owner and { owner } or nil
	local query = {
		field = field,
		owners = next(owners) and owners or nil,
		typeOwners = typeOwners,
		binding = binding ~= 0 and binding or nil,
		workspace = binding == 0,
		offset = offset,
		baseName = baseName,
	}
	-- The current document first: an unsaved annotation, method or field write is already here.
	local scan = syntax.scanOf(server, uri, text)
	if scan then
		local found = locationInScan(scan, query, uri)
		if found then return found end
	end
	-- A dotted name the builtin definitions declare (`math.floor`) is answered before any
	-- workspace scan; a receiver class declared by the workspace is answered below.
	local dotted = syntax.writtenName(names, node, text)
	if dotted then
		local found = definitionsIndex.find(definition.definitionIndex(server), dotted)
		if found then return found end
	end
	local modulePath = syntax.requiredPathForBase(server, uri, names, baseName, offset)
	if not modulePath and tree:kind(target) == AST_KIND.call then
		local requireName = nil
		if tree:calleeId(target) == AST_STR.require and tree:argCount(target) >= 1 then
			local argument = tree:argAt(target, 1)
			if tree:kind(argument) == AST_KIND.string then requireName = tree:value(argument) end
		end
		if type(requireName) == "string" then
			modulePath = syntax.canonicalPath(analyzer.modulePath(uri, requireName))
		end
	end
	local cross = crossFileField(server, uri, names, query, modulePath, baseName)
	if cross then return cross end
	-- A field of a struct/union declared by an `ffi.cdef`, even when this document only names
	-- the type in an annotation and never writes the word `ffi`.
	if owner then
		local ffiHeld = ffiDefinition.fieldDefinition(server, uri, owner, field)
		if ffiHeld then return ffiHeld end
		-- An owner the engine does not know anywhere in the workspace may be a cdef class whose
		-- header is not loaded yet. Look for cdef files only in that case.
		if analyzer.classByName(uri, owner) == 0 then
			ffiHeld = ffiDefinition.fieldDefinition(server, uri, owner, field, { discover = true })
			if ffiHeld then return ffiHeld end
		end
	end
	return nil
end

--- A global assigned or assigned a function in this or another workspace file.
---@param server lye.Server
---@param uri string
---@param text string
---@param names lye.engine.Result
---@param offset integer
---@return lye.DefinitionLocation?
local function globalTarget(server, uri, text, names, offset)
	local name = syntax.nameAt(names.parser, offset)
	if not name then return nil end
	local scan = syntax.scanOf(server, uri, text)
	if scan then
		local found = syntax.findGlobal(scan, name, offset)
		if found then return { uri = uri, start = found.start, stop = found.stop } end
	end
	local seen = { [uri] = true }
	for _, file in ipairs(analyzer.workspaceFiles(uri)) do
		local targetUri = Uri.fromPath(syntax.canonicalPath(file.path) or file.path)
		if not seen[targetUri] then
			seen[targetUri] = true
			local otherText = syntax.textOfUri(server, targetUri)
			if otherText and otherText:find(name, 1, true) then
				local other = syntax.scanOf(server, targetUri, otherText)
				if other then
					local found = syntax.findGlobal(other, name, offset)
					if found then return { uri = targetUri, start = found.start, stop = found.stop } end
				end
			end
		end
	end
	return nil
end

--- Where a name resolves: the declaration the parser recorded, or the definitions the server wrote
--- out, which is the only place a builtin can be found.
---@param server lye.Server
---@param uri string
---@param text string
---@param names lye.engine.Result
---@param offset integer
---@return lye.DefinitionLocation?
function definition.targetAt(server, uri, text, names, offset)
	local written, declared = syntax.nameInAnnotation(names, text, offset)
	if written and declared then
		return {
			uri = uri,
			start = declared.nameStart or declared.start,
			stop = declared.nameStop or declared.stop,
		}
	end
	if written then
		local found = definition.targetOfType(server, written, uri)
		if found then return found end
	end

	-- `require("a.b")` names a file: the string is a path, and the jump goes to the module.
	local required = syntax.requiredModuleAt(server, uri, text, names, offset)
	if required then
		return { uri = Uri.fromPath(required), start = 1, stop = 1 }
	end

	-- FFI: a C declaration inside an `ffi.cdef` string, a C type string, `ffi.C.fn`, a library
	-- from `ffi.load`, or a field of a cdef struct.
	if text:find("ffi", 1, true) or text:find("cdef", 1, true) then
		local ffiHeld = ffiDefinition.definition(server, uri, text, names, offset)
		if ffiHeld then return ffiHeld end
	end

	-- A parser declaration already under the cursor: a local, parameter, function or method name.
	local exact = syntax.treeDeclarationAt(names, offset)
	if exact then
		return { uri = uri, start = exact.start, stop = exact.stop }
	end

	local tree = names.parser
	local scan = syntax.scanOf(server, uri, text)
	-- A table literal's own key: the declaration is the key itself.
	if scan then
		for _, symbol in ipairs(scan.symbols) do
			if symbol.kind == "literal" and symbol.start <= offset and offset <= symbol.stop then
				return { uri = uri, start = symbol.start, stop = symbol.stop }
			end
		end
	end

	local node = syntax.nodeAt(names, offset)
	if node then
		local fieldTargetResult = fieldTarget(server, uri, text, names, offset, node)
		if fieldTargetResult then return fieldTargetResult end
	end

	-- A lexical name the scope chain binds. A field name is never resolved this way: the parser's
	-- dotted-declaration fallback matches by suffix, which can pick another class's method.
	local tokenName, token = syntax.nameAt(tree, offset)
	local fieldUse = token ~= nil and tokenName ~= nil
		and syntax.fieldUseAt(tree, token, tokenName)
	if not fieldUse then
		local declaration = syntax.declarationFor(names, offset)
		if declaration then
			return { uri = uri, start = declaration:start(), stop = declaration:stop() }
		end
	end

	-- A builtin global (`require`, `print`, ...) has its declaration in the definitions; asking
	-- them before walking workspace files avoids parsing every project file for a builtin name.
	if node then
		local writtenName = syntax.writtenName(names, node, text)
		if writtenName then
			local builtin = definitionsIndex.find(definition.definitionIndex(server), writtenName)
			if builtin then return builtin end
		end
	end

	-- Globals the parser did not record as declarations: `M = {}` and fields written in modules.
	local global = globalTarget(server, uri, text, names, offset)
	if global then return global end

	-- `math.floor` is declared by name in the definitions and `Point.x` by the class it belongs to. Both
	-- readers below go through the analysis result, whose `parser` field is the tree.
	if node then
		local dotted = syntax.writtenName(names, node, text)
		local found = definitionsIndex.find(definition.definitionIndex(server), dotted)
		if found then return found end
		local field = tree:field(node)
		local nodeKind = tree:kind(node)
		if field and (nodeKind == AST_KIND.index or nodeKind == AST_KIND.call) then
			-- Who declares the field: the class the receiver's type names, or `string` for a
			-- string, because a string reads that table's fields — which is what Lua's own string
			-- metatable arranges, and what makes `s:sub(2)` jump to `string.sub`. A class written
			-- with a marker (`file*`) and its method declared without one (`function file:read`)
			-- are the same class, so both spellings and both separators are tried.
			local baseType = syntax.typeOfExpression(names, tree:target(node), offset)
			local owner = baseType and engineTypes.ownerOf(baseType) or nil
			if owner then
				local bare = (owner:gsub("%*$", ""))
				local dottedName, colon = owner .. "." .. field, owner .. ":" .. field
				local bareDotted, bareColon = bare .. "." .. field, bare .. ":" .. field
				local candidates = { dottedName, colon, bareDotted, bareColon }
				-- A method this document declares is found where it is written before the
				-- definitions are asked: a definition only answers the builtin libraries.
				for _, candidate in ipairs(candidates) do
					for index = 1, tree:declarationCount() do
						local declared = tree:declarationAt(index)
						if declared:name() == candidate
							and (declared:qualifier() == "field" or declared:qualifier() == "global") then
							return { uri = uri, start = declared:start(), stop = declared:stop() }
						end
					end
				end
				for index = 1, #candidates do
					local method = definitionsIndex.find(definition.definitionIndex(server), candidates[index])
					if method then return method end
				end
			end
		end
		-- A name that is not declared here may still be a value of a type that is: `math` is the
		-- table `mathlib` describes, and the class is where a reader wants to land.
		local held = nodeKind == AST_KIND.prefix and tree:callee(node)
			and syntax.typeOfExpression(names, node, offset)
		if held and engineTypes.isKind(held, TYPE_KIND.class) then
			local ownerName = engineTypes.ownerOf(held)
			local found = ownerName and definition.targetOfType(server, ownerName, uri) or nil
			if found and found.uri ~= uri then return found end
		end
	end
	return nil
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.Location?
function definition.onDefinition(server, params)
	local uri, text, index, names, offset = positions.resolvePosition(server, params)
	-- A document the server has not read has no text and no analysis, and there is nothing to
	-- define in it.
	if not uri or not text or not index or not names or not offset then return nil end

	-- A plugin that knows the dialect can point at its own declaration before the Lua fallback.
	local view = packages.view(server, uri)
	local document = server.server.documents:get(uri)
	if view and document and params.position then
		local original = position.toOffset(document.text, document.lineIndex,
			params.position.line, params.position.character, server.server.encoding)
		local context = packages.navigationContext(server, uri, original)
		local answer = context and plugin.definition(view.specs, context)
		if answer and answer.from then
			local targetUri = answer.uri or uri
			if targetUri ~= uri and targetUri:find("/.lye-module/", 1, true) ~= nil then
				return nil
			end
			if targetUri == uri then
				return { uri = uri, range = positions.toRange(server, view.source, view.sourceIndex, answer.from, answer.to) }
			end
			return {
				uri = targetUri,
				range = definition.rangeIn(server, {
					uri = targetUri, start = answer.from, stop = answer.to,
				} --[[@as lye.DefinitionLocation]]),
			}
		end
	end

	local target = definition.usableLocation(definition.targetAt(server, uri, text, names, offset))
	if not target then return nil end
	-- The client opened a document under its own spelling of the URI; a jump into it names that one.
	local published = server.server.documents:uriFor(target.uri)
	if published == uri then
		return { uri = uri, range = positions.toRange(server, text, index, target.start, target.stop) }
	end
	return { uri = published, range = definition.rangeIn(server, target) }
end

--- Where the type of the name under the cursor is declared: an annotation's class or alias, or the
--- declaration of the type the value holds.
---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.Location?
function definition.onTypeDefinition(server, params)
	local uri, text, index, names, offset = positions.resolvePosition(server, params)
	local result = names and names.parser
	-- The text is there whenever an analysis is: the one is read from the other. Saying so keeps
	-- the position resolvers below from taking a nil source.
	if not uri or not names or not result or not text or not index or not offset then return nil end

	-- A type named in an annotation is already a type; what it needs is where it is declared, in
	-- this document or another. Asking only about the other one left a jump into a class written
	-- in the same file with no answer at all.
	local target = definition.usableLocation(definition.targetAt(server, uri, text, names, offset))
	if target then
		local published = server.server.documents:uriFor(target.uri)
		if published == uri then
			return { uri = uri, range = positions.toRange(server, text, index, target.start, target.stop) }
		end
		return { uri = published, range = definition.rangeIn(server, target) }
	end

	local variable = analyzer.lookupAt(names, syntax.nameAt(result, offset) or "", offset)
	local held = variable and analyzer.typeAt(names, variable, offset)
	if not held then return nil end
	if not analyzer.isKind(held, TYPE_KIND.class) then return nil end
	-- The rendered name of a generic application is `Box<…>`; its declaration is named `Box`.
	local wanted = engineTypes.display(held):match("^([^<]+)")
	if not wanted then return nil end

	for at = 1, result:declarationCount() do
		local declaration = result:declarationAt(at)
		if declaration:name() == wanted then
			return {
				uri = uri,
				range = positions.toRange(server, text, index, declaration:start(), declaration:stop()),
			}
		end
	end
end

--- Go-to-declaration is go-to-definition for a declaration the parser recorded.
---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.Location?
function definition.onDeclaration(server, params)
	return definition.onDefinition(server, params)
end

--- Where a name resolves, read from an analysis with the services a record writer can supply.
---@param env lye.ExtractEnv
---@param uri string
---@param text string
---@param names lye.engine.Result
---@param offset integer
---@return lye.DefinitionLocation?
local function targetAtEnv(env, uri, text, names, offset)
	local written, declared = syntax.nameInAnnotation(names, text, offset)
	if written and declared then
		return {
			uri = uri,
			start = declared.nameStart or declared.start,
			stop = declared.nameStop or declared.stop,
		}
	end
	if written and env.typeTarget then
		local found = env.typeTarget(written, uri)
		if found then return found end
	end

	local tree = names.parser
	local required = syntax.nodeAt(names, offset)
	if required and tree:kind(required) == AST_KIND.call
		and tree:calleeId(required) == AST_STR.require and tree:argCount(required) >= 1 then
		local argument = tree:argAt(required, 1)
		if tree:kind(argument) == AST_KIND.string
			and offset >= tree:start(argument) and offset <= tree:stop(argument) then
			local name = tree:value(argument)
			local path = type(name) == "string" and env.moduleFile and env.moduleFile(name, uri) or nil
			if path then return { uri = Uri.fromPath(path), start = 1, stop = 1 } end
		end
	end

	local declaration = syntax.declarationFor(names, offset)
	if declaration then
		return { uri = uri, start = declaration:start(), stop = declaration:stop() }
	end

	local node = syntax.nodeAt(names, offset)
	if node then
		local dotted = syntax.writtenName(names, node, text)
		local index = env.definitionIndex
		local found = index and definitionsIndex.find(index, dotted) or nil
		if found then return found end
		local field = tree:field(node)
		local nodeKind = tree:kind(node)
		if field and (nodeKind == AST_KIND.index or nodeKind == AST_KIND.call) then
			local baseType = syntax.typeOfExpression(names, tree:target(node), offset)
			local owner = baseType and engineTypes.ownerOf(baseType) or nil
			if owner then
				local bare = (owner:gsub("%*$", ""))
				local dottedName, colon = owner .. "." .. field, owner .. ":" .. field
				local bareDotted, bareColon = bare .. "." .. field, bare .. ":" .. field
				local candidates = { dottedName, colon, bareDotted, bareColon }
				for _, candidate in ipairs(candidates) do
					for at = 1, tree:declarationCount() do
						local held = tree:declarationAt(at)
						if held:name() == candidate
							and (held:qualifier() == "field" or held:qualifier() == "global") then
							return { uri = uri, start = held:start(), stop = held:stop() }
						end
					end
				end
				if index then
					for at = 1, #candidates do
						local method = definitionsIndex.find(index, candidates[at])
						if method then return method end
					end
				end
			end
		end
		local held = nodeKind == AST_KIND.prefix and tree:callee(node)
			and syntax.typeOfExpression(names, node, offset)
		if held and engineTypes.isKind(held, TYPE_KIND.class) and env.typeTarget then
			local ownerName = engineTypes.ownerOf(held) or engineTypes.display(held):match("^([^<]+)")
			local found = ownerName and env.typeTarget(ownerName, uri) or nil
			if found and found.uri ~= uri then return found end
		end
	end
	return nil
end

--- What the name at an offset defines, read from an analysis.
---@param env lye.ExtractEnv
---@param offset integer
---@return lye.DefinitionLocation?
function definition.compute(env, offset)
	local names, text, uri = env.names, env.text, env.uri
	if not names or not text or not uri or not offset then return nil end
	local written, declared = syntax.nameInAnnotation(names, text, offset)
	if written and declared then
		return {
			uri = uri,
			start = declared.nameStart or declared.start,
			stop = declared.nameStop or declared.stop,
		}
	end
	return targetAtEnv(env, uri, text, names, offset)
end




return definition
