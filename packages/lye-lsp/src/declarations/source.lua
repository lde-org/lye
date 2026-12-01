--[[
	Where a type is declared and what module name a path has under a root: source lines and
the layers a declaration view is built from.
]]

local sourceLines = {}

--- The starts of the lines a type is declared on, read out of the definitions. Kept here because
--- a builtin is not part of any index.
---@param source string
---@param offset integer
function sourceLines.lineStart(source, offset)
	local at = offset - 1
	while at >= 1 do
		if source:byte(at) == 10 then return at + 1 end
		at -= 1
	end
	return 1
end

--- The line at a start offset, without its indentation.
---@param source string
---@param at integer
function sourceLines.lineAt(source, at)
	local to = source:find("\n", at, true) or (#source + 1)
	return (source:sub(at, to - 1):gsub("^%s+", ""))
end

--- The lines that declare a class or an alias: the comment above it, which is its documentation,
--- its own line, and the fields written under it. The annotation above the comment is another
--- type's business, so the walk stops there.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param at integer the index of the class or alias annotation
function sourceLines.declarationLines(source, annotations, at)
	local annotation = annotations[at]
	local declaration = sourceLines.lineStart(source, annotation.start)
	local lines = {}
	local above = declaration
	while #lines < 8 and above > 1 do
		local previous = sourceLines.lineStart(source, above - 1)
		local text = sourceLines.lineAt(source, previous)
		if not text:match("^%-%-") or text:match("^%-%-%-@") then break end
		table.insert(lines, 1, text)
		above = previous
	end
	lines[#lines + 1] = sourceLines.lineAt(source, declaration)
	for following = at + 1, #annotations do
		local next_ = annotations[following]
		if next_.tag ~= "field" or not next_.name then break end
		lines[#lines + 1] = sourceLines.lineAt(source, sourceLines.lineStart(source, next_.start))
	end
	return table.concat(lines, "\n")
end

--- The module name of a path, in the layout lde builds from: `packages/lye-doc/src/type.lua` is
--- `lye-doc.type`, a leading `src.` is dropped, an `init` file is its directory, and separators
--- become dots. The same transform the workspace walk always applied, so completions do not move.
--- The folder a document belongs to. A session uses `Server:rootFor`; a test may hand a smaller
--- table with one `rootPath`, and that root is the answer.
---@param server lye.framework.Server
---@param uri string?
---@return string?
function sourceLines.rootFor(server, uri)
	if server.rootFor then return server:rootFor(uri) end
	return server.rootPath
end

---@param root string
---@param path string
function sourceLines.moduleName(root, path)
	local base = root:gsub("[/\\]+$", "")
	if path:sub(1, #base + 1) ~= base .. "/" then return nil end
	local relative = path:sub(#base + 2)
	if relative == "" then return nil end
	local name = (relative:gsub("%.lua$", ""):gsub("/init$", ""):gsub("[/\\]", "."))
	local pkg, rest = name:match("^packages%.([%w_%-]+)%.src%.(.+)$")
	if pkg then
		name = pkg .. "." .. rest
	elseif name:match("^src%.") then
		name = name:sub(5)
	end
	return name
end

--- A declared name with nowhere to put its metatable, so a layered view can fall through to the
--- next layer without copying the maps it reads.
---@param held table<string, boolean|lye.Type>
---@param below table<string, boolean|lye.Type>
---@return table<string, boolean|lye.Type>
function sourceLines.layer(held, below)
	---@param _ table<unknown, unknown>
	---@param name string
	---@return boolean|lye.Type?
	local function layerIndex(_, name)
		local value = held[name]
		if value ~= nil then return value end
		return below[name]
	end
	return setmetatable({}, { __index = layerIndex })
end


return sourceLines
