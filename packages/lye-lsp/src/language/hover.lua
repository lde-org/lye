--[[
	Hover: the type at a position and the documentation behind it.
]]

local doc = require("lye-doc")
local classes = require("lye-doc.class")
local position = require("lye-framework.position")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local analyzer = require("lye-analyzer")
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local plugin = require("lye-plugin")
local syntax = require("lye-lsp.language.names")
local expressions = require("lye-lsp.language.expressions")
local sigText = require("lye-lsp.language.sig_text")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")
local definition = require("lye-lsp.language.definition")


local hover = {}

---@param server lye.Server
---@param uri string
---@param source string
---@param offset integer
function hover.requireStringAt(server, uri, source, offset)
	local held = server.names
	---@type lye.analyzer.Result?
	local names = held and held[uri]
	if not names then
		views.analyze(server, uri)
		local refreshed = server.names
		names = refreshed and refreshed[uri]
	end
	if not names then return nil end
	---@cast names lye.analyzer.Result
	local node = syntax.nodeAt(names, offset)
	if not node then return nil end
	local tree = names.parser
	if tree:kind(node) ~= AST_KIND.call or tree:calleeId(node) ~= AST_STR.require then return nil end
	if tree:argCount(node) < 1 then return nil end
	local argument = tree:argAt(node, 1)
	if tree:kind(argument) ~= AST_KIND.string then return nil end
	local start, stop = tree:start(argument), tree:stop(argument)
	if offset < start or offset > stop + 1 then return nil end
	-- The quotes are not part of the name, and the cursor may sit just past the last character.
	local contentFrom = start + 1
	local contentTo = stop - 1
	local typed = source:sub(contentFrom, math.min(offset, contentTo))
	return { from = contentFrom, to = contentTo, typed = typed }
end

--- The span of the word an offset sits on, which is what a hover is about.
---@param source string
---@param offset integer
---@return integer? start
---@return integer? stop

local function shownType(lines)
	local documentation = {}
	---@cast documentation string[]
	for line in lines:gmatch("[^\n]+") do
		if line:match("^%s*%-%-%-@") then break end
		local prose = line:match("^%s*%-%-%-?%s?(.*)$")
		if prose and prose ~= "" then documentation[#documentation + 1] = prose end
	end
	local file = doc.parse(lines)
	---@cast file lye.doc.File
	local namespace = classes.read(file)
	for _, annotation in ipairs(file.annotations or {}) do
		if annotation.tag == "class" then
			---@type lye.doc.Class?
			local class
			for _, candidate in pairs(namespace.classes) do class = candidate; break end
			if class then
				local params = #class.params > 0 and ("<" .. table.concat(class.params, ", ") .. ">") or ""
				local parent = class.parent and (": " .. class.parent) or ""
				local out = { "class " .. class.name .. params .. parent .. " {" }
				for _, field in ipairs(class.fields) do
					---@cast field lye.doc.Field
					local name = field.name
					if field.optional then name = name .. "?" end
					local prefix = field.visibility and field.visibility ~= "public"
					and (field.visibility .. " ") or ""
					local comment = field.comment and (" -- " .. field.comment) or ""
					out[#out + 1] = string.format("    %s%s: %s,%s", prefix, name, field.type, comment)
				end
				out[#out + 1] = "}"
				return table.concat(out, "\n"), #documentation > 0 and table.concat(documentation, "\n") or nil
			end
		elseif annotation.tag == "alias" then
			---@type lye.doc.Alias?
			local alias
			for _, candidate in pairs(namespace.aliases) do alias = candidate; break end
			if alias then
				local name = annotation.name or "Alias"
				if #alias.params > 0 then
					name = name .. "<" .. table.concat(alias.params, ", ") .. ">"
				end
				local body = alias.body:gsub("%s*|%s*", " | ")
				local kind = body:find("|", 1, true) and "union" or "alias"
				return kind .. " " .. name .. " = " .. body,
				#documentation > 0 and table.concat(documentation, "\n") or nil
			end
		end
	end
end

---@param server lye.Server
---@param params lye.lsp.Params
function hover.onHover(server, params)
	local uri, text, index, result, offset = positions.resolvePosition(server, params)
	if not uri or not text or not index or not result or not offset then return nil end

	-- A dialect plugin knows the construct under the cursor; the analyzer can only fall back to
	-- the lowered text, which is not what the reader is looking at.
	local view = packages.view(server, uri)
	local document = server.server.documents:get(uri)
	if view and document and params.position then
		local original = position.toOffset(document.text, document.lineIndex,
			params.position.line, params.position.character, server.server.encoding)
		local context = packages.navigationContext(server, uri, original)
		if context then
			local answer = plugin.hover(view.specs, context)
			local contents = type(answer) == "string" and answer or (type(answer) == "table" and answer.contents)
			if contents then
				local from, to = original, original
				if type(answer) == "table" and answer.from then from, to = answer.from, answer.to end
				return {
					contents = { kind = "markdown", value = contents },
					range = positions.toRange(server, view.source, view.sourceIndex, from, to),
				}
			end
		end
	end

	-- A key of a table literal is asking about the field the table's expected type declares:
	-- `type = "open"` under a `beat.Message` is the `type` of the kind the discriminant picks, and
	-- the answer points at the annotation that promises it.
	local tableIdx, fieldName, keyFrom, keyTo = expressions.tableKeyAt(result, offset)
	if tableIdx and fieldName and keyFrom and keyTo then
		local expected = expressions.narrowByDiscriminant(expressions.expectedTypeOf(result, tableIdx, offset), result, tableIdx, offset)
		local fieldType = expected and types.fieldOf(expected, fieldName)
		if fieldType then
			local owner = expected:is(TYPE_KIND.class) and expected:name() or nil
			local label = owner and (owner .. "." .. fieldName) or fieldName
			local blocks = { string.format("```lua\n%s: %s\n```", label, types.display(fieldType)) }
			if owner then
				local declarations = server.declarations
				local location = declarations and declarations:fieldLocation(owner, fieldName, uri)
				if location then
					local line = syntax.lineOfLocation(location, uri, text)
					local target = location.uri .. (line and ("#L" .. line) or "")
					blocks[#blocks + 1] = string.format("[declared here](%s)", target)
				end
			end
			return {
				contents = { kind = "markdown", value = table.concat(blocks, "\n\n") },
				range = positions.toRange(server, text, index, keyFrom, keyTo),
			}
		end
	end

	local declaration = syntax.declarationFor(result, offset)
	if declaration then
		local qualifier = declaration:qualifier() == "param" and "parameter" or declaration:qualifier()
		local variable = result.byStart[declaration:start()]
		local held = variable and analyzer.typeAt(result, variable, offset)
		-- A name without an annotation is not one value: it may be written again below, so a hover
		-- says the family it holds — `local s = "x"` reads `string`, which is what a reader expects
		-- of a mutable local, while the solver keeps the literal to check the code against.
		if held and variable and not variable.declared then held = types.widenLiteral(held) end
		local shown = held and types.display(held) or "unknown"
		local origin = variable and variable.declared and "declared" or "inferred"
		local name = declaration:name()
		local blocks = {
			string.format("```lua\n%s: %s\n-- %s, %s\n```", name, shown, qualifier, origin),
		}
		local nameTable = server.names
		local held = nameTable and nameTable[uri]
		local signature = held and held.signatures and held.signatures[name]
		if signature and signature.doc then blocks[#blocks + 1] = signature.doc end

		return {
			contents = { kind = "markdown", value = table.concat(blocks, "\n\n") },
			-- A range written over the whole access would highlight the base as well as the field,
			-- and the one the cursor is on is the answer.
			range = (function()
				local token = syntax.tokenAt(result.parser, offset)
				if token and syntax.isValueToken(token) then
					return positions.toRange(server, text, index, token.start, token.stop)
				end
				local from, to = syntax.wordSpan(text, offset)
				return positions.toRange(server, text, index, from or declaration:start(),
					to or declaration:stop())
			end)(),
		}
	end

	-- A type named in an annotation is not a name the parser sees: the whole annotation is one
	-- comment token. What it stands for is the class or alias it names, and the answer is where
	-- that is written.
	local written = syntax.nameInAnnotation(result, text, offset)
	local declared = written and definition.typeDeclaration(server, written, uri)
	if declared then
		local from, to = syntax.wordSpan(text, offset)
		local shape, documentation = shownType(declared.lines)
		local code = "```lua\n" .. (shape or declared.lines) .. "\n```"
		return {
			contents = {
				kind = "markdown",
				value = documentation and (documentation .. "\n\n" .. code) or code,
			},
			range = positions.toRange(server, text, index, from or offset, to or offset),
		}
	end

	-- Nothing is declared here, so the answer is what the expression holds: `math.floor` is a function of
	-- the standard library. A function is shown by the signature it was declared with.
	local node = syntax.nodeAt(result, offset, true)
	if not node then return nil end
	-- The word the cursor is written on decides both answers. A reader moving from `t` to `t.field`
	-- is asking about two different things, and a range over the whole access tells a client they
	-- are the same one, so the answer points at the word itself.
	local token = syntax.tokenAt(result.parser, offset)
	if not token or not syntax.isValueToken(token) then return nil end
	local nameTable = server.names
	local analysis = nameTable and nameTable[uri]
	if not analysis then return nil end
	---@type lye.analyzer.Signature?
	local signature = sigText.signatureFor(analysis, node, offset)
	local held = expressions.typeOfExpression(result, node, offset)
	if not signature then
		local method = expressions.fieldTypeOf(result, node, offset)
		if method and types.isFn(method) then held = method end
	end
	if not signature and not held then return nil end

	local label
	if signature then
		---@cast signature lye.analyzer.Signature
		label = sigText.signatureText(signature, syntax.writtenName(result, node, text),
		result.parser:kind(node) == AST_KIND.call and held or nil)
		-- The other shapes a call may take are part of the answer: `pcall`'s generic success
		-- shape is where its result type comes from, and showing only the primary `any` hid it.
		if label and signature.overloads and #signature.overloads > 0 then
			label ..= "\n" .. table.concat(signature.overloads, "\n")
		end
	end
	local described = label
	if described == nil then
		---@cast held lye.Type
		described = types.display(held)
	end
	local blocks = {
		string.format("```lua\n%s\n```", described),
	}
	if signature then
		---@type string?
		local doc = signature.doc
		if doc then blocks[#blocks + 1] = doc end
	end
	return {
		contents = { kind = "markdown", value = table.concat(blocks, "\n\n") },
		range = positions.toRange(server, text, index, token.start, token.stop),
	}
end

--- The markdown a hover answers with, read from an analysis. This is the path a record writer
--- runs for every span of a file; a live handler reaches it through the state it already holds.
---@param env lye.ExtractEnv
---@param offset integer
---@return lye.lsp.Hover?
function hover.compute(env, offset)
	local names, text, uri = env.names, env.text, env.uri
	if not names or not text or not uri or not offset then return nil end

	if env.pluginHover then
		local answer = env.pluginHover(offset)
		if answer then
			local contents = type(answer) == "string" and answer or answer.contents
			if contents then
				return { contents = { kind = "markdown", value = contents } }
			end
		end
	end

	local result = names
	local tableIdx, fieldName, keyFrom, keyTo = expressions.tableKeyAt(result, offset)
	if tableIdx and fieldName and keyFrom and keyTo then
		local expected = expressions.narrowByDiscriminant(
			expressions.expectedTypeOf(result, tableIdx, offset), result, tableIdx, offset)
		local fieldType = expected and types.fieldOf(expected, fieldName)
		if fieldType then
			local owner = expected:is(TYPE_KIND.class) and expected:name() or nil
			local label = owner and (owner .. "." .. fieldName) or fieldName
			local blocks = { string.format("```lua\n%s: %s\n```", label, types.display(fieldType)) }
			if owner and env.fieldLocation then
				local location = env.fieldLocation(owner, fieldName)
				if location then
					local line = syntax.lineOfLocation(location, uri, text)
					local target = location.uri .. (line and ("#L" .. line) or "")
					blocks[#blocks + 1] = string.format("[declared here](%s)", target)
				end
			end
			return { contents = { kind = "markdown", value = table.concat(blocks, "\n\n") } }
		end
	end

	local declaration = syntax.declarationFor(result, offset)
	if declaration then
		local qualifier = declaration:qualifier() == "param" and "parameter" or declaration:qualifier()
		local variable = result.byStart[declaration:start()]
		local held = variable and analyzer.typeAt(result, variable, offset)
		if held and variable and not variable.declared then held = types.widenLiteral(held) end
		local shown = held and types.display(held) or "unknown"
		local origin = variable and variable.declared and "declared" or "inferred"
		local name = declaration:name()
		local blocks = {
			string.format("```lua\n%s: %s\n-- %s, %s\n```", name, shown, qualifier, origin),
		}
		local signature = names.signatures and names.signatures[name]
		if signature and signature.doc then blocks[#blocks + 1] = signature.doc end
		return { contents = { kind = "markdown", value = table.concat(blocks, "\n\n") } }
	end

	local written = syntax.nameInAnnotation(result, text, offset)
	local declared = written and env.typeLocation and env.typeLocation(written, uri) or nil
	if declared then
		local shape, documentation = shownType(declared.lines)
		local code = "```lua\n" .. (shape or declared.lines) .. "\n```"
		return {
			contents = { kind = "markdown",
				value = documentation and (documentation .. "\n\n" .. code) or code },
		}
	end

	local node = syntax.nodeAt(result, offset, true)
	if not node then return nil end
	local token = syntax.tokenAt(result.parser, offset)
	if not token or not syntax.isValueToken(token) then return nil end
	---@type lye.analyzer.Signature?
	local signature = sigText.signatureFor(names, node, offset)
	local held = expressions.typeOfExpression(result, node, offset)
	if not signature then
		local method = expressions.fieldTypeOf(result, node, offset)
		if method and types.isFn(method) then held = method end
	end
	if not signature and not held then return nil end

	local label
	if signature then
		---@cast signature lye.analyzer.Signature
		label = sigText.signatureText(signature, syntax.writtenName(result, node, text),
			result.parser:kind(node) == AST_KIND.call and held or nil)
		if label and signature.overloads and #signature.overloads > 0 then
			label ..= "\n" .. table.concat(signature.overloads, "\n")
		end
	end
	local described = label
	if described == nil then
		---@cast held lye.Type
		described = types.display(held)
	end
	local blocks = { string.format("```lua\n%s\n```", described) }
	if signature then
		---@type string?
		local doc = signature.doc
		if doc then blocks[#blocks + 1] = doc end
	end
	return { contents = { kind = "markdown", value = table.concat(blocks, "\n\n") } }
end

return hover
