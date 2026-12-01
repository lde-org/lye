--[[
	Go to definition, declaration and type definition.
]]

local position = require("lye-framework.position")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local analyzer = require("lye-analyzer")
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local definitionsIndex = require("lye-lsp.definitions")
local fs = require("fs")
local plugin = require("lye-plugin")
local syntax = require("lye-lsp.language.names")
local expressions = require("lye-lsp.language.expressions")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local definition = {}

---@param server lye.Server
function definition.definitionIndex(server)
	packages.useWorkspaceCache(server)
	---@type lye.Definitions?
	local built = server.definitions
	if not built then
		built = definitionsIndex.prepare(require("lye-defs"))
	end
	---@cast built lye.Definitions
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
	local document = server.server.documents:get(target.uri)
	---@type string?
	local text = document and document.text
	---@type lye.framework.LineIndex?
	local lineIndex = document and document.lineIndex
	if not text then text, lineIndex = definitionsIndex.sourceOf(definition.definitionIndex(server), target.uri) end
	if not text then
		text = fs.read(target.uri:gsub("^file://", ""))
		if text then lineIndex = position.buildLineIndex(text) end
	end
	if not text or not lineIndex then
		return { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }
	end
	---@cast text string
	---@cast lineIndex lye.framework.LineIndex
	local line, character = position.toPosition(text, lineIndex, target.start, server.server.encoding)
	local stopLine, stopCharacter = position.toPosition(text, lineIndex, target.stop + 1, server.server.encoding)
	return {
		start = { line = line, character = character },
		["end"] = { line = stopLine, character = stopCharacter },
	}
end

--- The class or alias a name stands for, with the lines that declare it.
---@param server lye.Server
---@param name string
---@param uri string? the document the question came from, which is read first
---@return { location: lye.DefinitionLocation, lines: string }?
function definition.typeDeclaration(server, name, uri)
	local declarations = server.declarations
	if not declarations then return nil end
	return declarations:typeLocation(name, uri)
end

--- The class or alias a name declares: in this document, in another the server has analysed, or in
--- the definitions — which is where the builtin types live.
---@param server lye.Server
---@param name string
---@param uri string
---@return lye.DefinitionLocation?
function definition.targetOfType(server, name, uri)
	local declarations = server.declarations
	if not declarations then return nil end
	return declarations:targetOfType(name, uri)
end

--- Where a name resolves: the declaration the parser recorded, or the definitions the server wrote
--- out, which is the only place a builtin can be found.
---@param server lye.Server
---@param uri string
---@param text string
---@param names lye.analyzer.Result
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
	local tree = names.parser
	local required = syntax.nodeAt(names, offset)
	if required and tree:kind(required) == AST_KIND.call
		and tree:calleeId(required) == AST_STR.require and tree:argCount(required) >= 1 then
		local argument = tree:argAt(required, 1)
		if tree:kind(argument) == AST_KIND.string
			and offset >= tree:start(argument) and offset <= tree:stop(argument) then
			local name = tree:value(argument)
			local path = type(name) == "string" and packages.moduleFile(server, name)
			if path then return { uri = "file://" .. path, start = 1, stop = 1 } end
		end
	end

	local declaration = syntax.declarationFor(names, offset)
	if declaration then
		return { uri = uri, start = declaration:start(), stop = declaration:stop() }
	end

	-- `math.floor` is declared by name in the definitions and `Point.x` by the class it belongs to. Both
	-- readers below go through the analysis result, whose `parser` field is the tree.
	local node = syntax.nodeAt(names, offset)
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
			local owner = types.ownerOf(expressions.typeOfExpression(names, tree:target(node), offset))
			if owner then
				local bare = (owner:gsub("%*$", ""))
				local dotted, colon = owner .. "." .. field, owner .. ":" .. field
				local bareDotted, bareColon = bare .. "." .. field, bare .. ":" .. field
				local candidates = { dotted, colon, bareDotted, bareColon }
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
			and expressions.typeOfExpression(names, node, offset)
		if held and held:is(TYPE_KIND.class) then
			local found = definition.targetOfType(server, held:name(), uri)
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

	local target = definition.targetAt(server, uri, text, names, offset)
	if not target then return nil end
	if target.uri == uri then
		return { uri = uri, range = positions.toRange(server, text, index, target.start, target.stop) }
	end
	return { uri = target.uri, range = definition.rangeIn(server, target) }
end

--- Where the type of the name under the cursor is declared: an annotation's class or alias, or the
--- declaration of the type the value holds.
---@param server lye.Server
---@param params lye.lsp.Params
function definition.onTypeDefinition(server, params)
	local uri, text, index, names, offset = positions.resolvePosition(server, params)
	local result = names and names.parser
	-- The text is there whenever an analysis is: the one is read from the other. Saying so keeps
	-- the position resolvers below from taking a nil source.
	if not uri or not names or not result or not text or not index or not offset then return nil end

	-- A type named in an annotation is already a type; what it needs is where it is declared, in
	-- this document or another. Asking only about the other one left a jump into a class written
	-- in the same file with no answer at all.
	local target = definition.targetAt(server, uri, text, names, offset)
	if target then
		if target.uri == uri then
			return { uri = uri, range = positions.toRange(server, text, index, target.start, target.stop) }
		end
		return { uri = target.uri, range = definition.rangeIn(server, target) }
	end

	local variable = analyzer.lookupAt(names, syntax.nameAt(result, offset) or "", offset)
	local held = variable and analyzer.typeAt(names, variable, offset)
	if not held then return nil end
	local wanted = held:is(TYPE_KIND.class) and held:name() or nil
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
function definition.onDeclaration(server, params)
	return definition.onDefinition(server, params)
end

--- Where a name resolves, read from an analysis with the services a record writer can supply.
---@param env lye.ExtractEnv
---@param uri string
---@param text string
---@param names lye.analyzer.Result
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
			if path then return { uri = "file://" .. path, start = 1, stop = 1 } end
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
			local owner = types.ownerOf(expressions.typeOfExpression(names, tree:target(node), offset))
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
			and expressions.typeOfExpression(names, node, offset)
		if held and held:is(TYPE_KIND.class) and env.typeTarget then
			local found = env.typeTarget(held:name(), uri)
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

--- Where the type of the name at an offset is declared, read from an analysis.
---@param env lye.ExtractEnv
---@param offset integer
---@return lye.DefinitionLocation?
function definition.computeType(env, offset)
	local names, text, uri = env.names, env.text, env.uri
	local result = names and names.parser
	if not names or not result or not text or not uri or not offset then return nil end
	local target = targetAtEnv(env, uri, text, names, offset)
	if target then return target end

	local variable = analyzer.lookupAt(names, syntax.nameAt(result, offset) or "", offset)
	local held = variable and analyzer.typeAt(names, variable, offset)
	if not held then return nil end
	local wanted = held:is(TYPE_KIND.class) and held:name() or nil
	if not wanted then return nil end
	for at = 1, result:declarationCount() do
		local declaration = result:declarationAt(at)
		if declaration:name() == wanted then
			return { uri = uri, start = declaration:start(), stop = declaration:stop() }
		end
	end
	return nil
end

--- Classes in this document that implement the class the cursor names, read from an analysis.
---@param env lye.ExtractEnv
---@param offset integer
---@return lye.DefinitionLocation[]
function definition.computeImplementation(env, offset)
	local names, text, uri = env.names, env.text, env.uri
	if not names or not text or not uri or not offset then return {} end
	local held = analyzer.lookupAt(names, syntax.nameAt(names.parser, offset) or "", offset)
	local heldType = held and analyzer.typeAt(names, held, offset)
	if not heldType or not heldType:is(TYPE_KIND.class) then return {} end
	local heldName = heldType:name()

	local out = {}
	local namespace = require("lye-doc").classes.read(names.doc)
	local node = syntax.nodeAt(names, offset)
	local field = node and names.parser:field(node) or nil
	for className, class in pairs(namespace.classes) do
		---@cast className string
		---@cast class lye.doc.Class
		local parent = class.parent and class.parent:match("^([%w_%.]+)") or nil
		local matches = parent == heldName
		if not matches and field then
			for _, one in ipairs(class.fields) do
				if one.name == field and class.parent then matches = true end
			end
		end
		if matches then
			---@type string?
			local fieldName = field
			local tree = names.parser
			for at = 1, tree:declarationCount() do
				local declaration = tree:declarationAt(at)
				local name = declaration:name()
				local wanted = fieldName and (className .. ":" .. fieldName) or className
				if name == className or name == wanted
				or name == (className .. "." .. (fieldName or "")) then
					out[#out + 1] = { uri = uri, start = declaration:start(), stop = declaration:stop() }
				end
			end
		end
	end
	return out
end

return definition
