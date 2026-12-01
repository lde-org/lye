--[[
	Completion, including fields, types, keywords and module names.
]]

local json = require("lye-json")
local doc = require("lye-doc")
local analyzer = require("lye-analyzer")
local Parser = require("lye-parser")
local plugin = require("lye-plugin")
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local KIND = require("lye-lexer").KIND
local preludeModule = require("lye-lsp.language.prelude")
local PRELUDE = preludeModule.PRELUDE
local syntax = require("lye-lsp.language.names")
local expressions = require("lye-lsp.language.expressions")
local sigText = require("lye-lsp.language.sig_text")
local completionFields = require("lye-lsp.language.completion_fields")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")
local hover = require("lye-lsp.language.hover")


local completion = {}

local COMPLETION_KIND = {
	["function"] = 3, method = 2, field = 5, variable = 6, class = 7, module = 9, namespace = 9,
	parameter = 6, property = 10, keyword = 14, constant = 21,
}

local PRIMITIVE_TYPES = {
	"any", "boolean", "function", "integer", "never", "nil", "number", "string", "table", "unknown",
}

---@param server lye.Server
---@param uri string
---@return unknown
function completion.completeTypes(server, uri)
	local items, seen = json.array(), {}
	local namespace = doc.classes.read(server.names[uri].doc)
	---@param name string
	---@param detail string
	---@param kind integer
	local function offer(name, detail, kind)
		if seen[name] then return end
		seen[name] = true
		items[#items + 1] = { label = name, kind = kind, detail = detail }
	end

	---@param classes table<string, lye.doc.Class>
	---@param aliases table<string, lye.doc.Alias>
	local function offerNamespace(classes, aliases)
		for name, class in pairs(classes) do
			---@cast name string
			offer(name, class.parent and ("class: " .. class.parent) or "class", COMPLETION_KIND.class)
		end
		for name, alias in pairs(aliases) do
			---@cast name string
			offer(name, "alias of " .. alias.body, COMPLETION_KIND.class)
		end
	end

	for _, name in ipairs(PRIMITIVE_TYPES) do offer(name, "built-in type", COMPLETION_KIND.class) end
	-- This document's own come first, since they win over the definitions where they disagree.
	offerNamespace(namespace.classes, namespace.aliases)
	offerNamespace(PRELUDE.classes,
	PRELUDE.aliases --[[@as table<string, lye.doc.Alias>]])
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
	---@type lye.analyzer.Result?
	local names = server.names[uri]
	if not names then
		views.analyze(server, uri)
		names = server.names[uri]
	end
	if not names then return { isIncomplete = false, items = json.array() } end
	---@cast names lye.analyzer.Result

	local where = params.position
	if not where then return { isIncomplete = false, items = json.array() } end
	local source = views.textOf(server, uri)
	local offset = positions.offsetAt(server, uri, where.line, where.character)
	if not source or not offset then return { isIncomplete = false, items = json.array() } end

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

	-- Inside a `---@` comment the writer is naming a type rather than a value.
	local lineStart = source:sub(1, offset - 1):match(".*()\n") or 1
	local before = source:sub(lineStart, offset - 1)
	-- The pattern the doc reader uses, so `--- @param` offers types exactly where `---@param` does.
	if before:match("^%s*" .. doc.TAG_PATTERN) then return completion.completeTypes(server, uri) end

	local target, prefix, isMethod, keyFrom, quote = completionFields.accessAt(names, source, offset)
	if target then
		local items = json.array()
		local base = expressions.typeOfExpression(names, target, offset)
		if base then
			local signatures = names.signatures or {}
			for name, field in pairs(completionFields.fieldsOf(base, names, offset)) do
				---@cast name string
				if prefix and (prefix == "" or name:sub(1, #prefix) == prefix) then
					local kind = COMPLETION_KIND.field
					local item = { label = name, kind = kind, detail = types.display(field) }
					if types.isFn(field) then
						-- After a `:` the writer is calling a method; after a `.` it is reading a
						-- field, and a function stored in one is a function.
						kind = isMethod and COMPLETION_KIND.method or COMPLETION_KIND["function"]
						item.kind = kind
						-- The definitions keep the annotations a field was built from, and the
						-- document keeps its own declarations: either may carry documentation.
						---@type string?
						local owner = types.ownerOf(base)
						local signature = PRELUDE.fields[field]
						if not signature and owner and base:is(TYPE_KIND.class) then
							signature = signatures[owner .. "." .. name]
							or signatures[owner .. ":" .. name]
						end
						if signature then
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

	local items, seen = json.array(), {}
	for _, variable in ipairs(analyzer.visibleAt(names, offset)) do
		if not seen[variable.name] then
			seen[variable.name] = true
			local shown = types.display(analyzer.typeAt(names, variable, offset))
			-- The icon follows the type: `math` is the namespace it holds, `join` the function it
			-- is, and a plain value is a variable.
			local as = syntax.readAsName(names, variable.name, offset)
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
	---@type table<string, lye.analyzer.Signature>
	local declaredSignatures = names.signatures or {}
	---@param name string
	local function offerGlobal(name)
		if seen[name] or name:find("[%.:]") then return end
		local signature = declaredSignatures[name]
		seen[name] = true
		items[#items + 1] = {
			label = name,
			-- A name the definitions declare without a signature is a value, not a function:
			-- `arg` and `_VERSION` are written as plain assignments.
			kind = signature and COMPLETION_KIND["function"] or COMPLETION_KIND.variable,
			detail = sigText.signatureText(signature),
			documentation = sigText.documentationItem(signature),
		}
	end
	for name in pairs(declaredSignatures) do
		---@cast name string
		offerGlobal(name)
	end
	for name in pairs(PRELUDE.globalNames or {}) do
		---@cast name string
		offerGlobal(name)
	end

	for _, keyword in ipairs(Parser.KEYWORD_LIST) do
		if not seen[keyword] then
			seen[keyword] = true
			items[#items + 1] = { label = keyword, kind = COMPLETION_KIND.keyword }
		end
	end

	return { isIncomplete = false, items = items }
end

--- A completion item is already complete: resolving it changes nothing.
---@param server lye.Server
---@param params unknown
---@return unknown
function completion.onCompletionResolve(server, params) return params end

return completion
