--[[
	Implementation and quick-fix code actions.
]]

local json = require("lye-json")
local doc = require("lye-doc")
local position = require("lye-framework.position")
local analyzer = require("lye-engine")
local plugin = require("lye-plugin")
local TYPE_KIND = require("lye-types").KIND
local syntax = require("lye-lsp.language.semantic_map")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local code_actions = {}

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.Location[]
function code_actions.onImplementation(server, params)
	local uri, text, index, names, offset = positions.resolvePosition(server, params)
	if not uri or not text or not index or not names or not offset then return json.array() end

	local variable = analyzer.lookupAt(names, syntax.nameAt(names.parser, offset) or "", offset)
	local held = variable and analyzer.typeAt(names, variable, offset)
	if not held or not analyzer.isKind(held, TYPE_KIND.class) then return json.array() end
	local heldName = analyzer.display(held):match("^([^<]+)") or analyzer.display(held)

	local out = json.array()
	if names.doc == nil then return out end
	local namespace = doc.classes.read(names.doc)
	local node = syntax.nodeAt(names, offset)
	local field = node and names.parser:field(node) or nil
	for className, class in pairs(namespace.classes) do
		local parent = class.parent and class.parent:match("^([%w_%.]+)") or nil
		-- A child class implements its parent, and a child's method implements the one it overrides.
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
					out[#out + 1] = {
						uri = uri,
						range = positions.toRange(server, text, index, declaration:start(), declaration:stop()),
					}
				end
			end
		end
	end
	return out
end

--- What an editor offers to do about a diagnostic: an unused local is renamed to `_name`, which is
--- how a writer says the name is deliberate.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function code_actions.onCodeAction(server, params)
	local uri = params.textDocument?.uri
	local actions = json.array()
	for _, diagnostic in ipairs(params.context?.diagnostics or {}) do
		-- The published diagnostic carries the local's name as structured data, which the client
		-- returns with the code-action request; the message wording is not a contract.
		local data = diagnostic.data
		local name = diagnostic.code == "unused-local" and type(data) == "table"
			and type(data.name) == "string" and data.name ~= "" and data.name or nil
		if name then
			actions[#actions + 1] = {
				title = string.format("Mark `%s` as deliberately unused", name),
				kind = "quickfix",
				diagnostics = json.array({ diagnostic }),
				edit = {
					changes = {
						[uri] = json.array({ { range = diagnostic.range, newText = "_" .. name } }),
					},
				},
				isPreferred = false,
			}
			local line = diagnostic.range and diagnostic.range.start and diagnostic.range.start.line
			if line then
				actions[#actions + 1] = {
					title = string.format("Remove unused local `%s`", name),
					kind = "quickfix",
					diagnostics = json.array({ diagnostic }),
					edit = {
						changes = {
							[uri] = json.array({ {
									range = {
										start = { line = line, character = 0 },
										["end"] = { line = line + 1, character = 0 },
									},
									newText = "",
								} }),
						},
					},
				}
			end
		end
		local code = diagnostic.code
		local line = diagnostic.range and diagnostic.range.start and diagnostic.range.start.line
		if code and line then
			actions[#actions + 1] = {
				title = string.format("Disable `%s` on this line", code),
				kind = "quickfix",
				diagnostics = json.array({ diagnostic }),
				edit = {
					changes = {
						[uri] = json.array({ {
								range = {
									start = { line = line, character = 0 },
									["end"] = { line = line, character = 0 },
								},
								newText = string.format("---@diagnostic disable-next-line: %s\n", code),
							} }),
					},
				},
			}
		end
	end

	-- A plugin that knows the dialect can offer a fix the analyzer has no construct for.
	local view = uri and packages.view(server, uri)
	local document = uri and server.server.documents:get(uri)
	local range = params.range and params.range.start
	if uri and view and document and range then
		local original = position.toOffset(document.text, document.lineIndex,
		range.line, range.character, server.server.encoding)
		local context = packages.navigationContext(server, uri, original, params.context?.diagnostics)
		if context then
			for _, action in ipairs(plugin.codeActions(view.specs, context)) do
				actions[#actions + 1] = action
			end
		end
	end
	return actions
end

--- How many places read each function, above its declaration: the count a reader would otherwise
--- have to ask for.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown

return code_actions
