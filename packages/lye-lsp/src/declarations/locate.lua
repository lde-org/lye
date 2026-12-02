--[[
	Where a type name, a field of a class, or the class a name stands for is written, across
the open document, the workspace and the definitions.
]]

local definitionsIndex = require("lye-lsp.definitions")
local sourceHelpers = require("lye-lsp.declarations.source")

local locate = {}

--- The class or alias a name stands for, with the lines that declare it: the comment above it,
--- its own line, and the fields written under it. The workspace is read for these when it is read
--- for anything else, so a type written in one file is answerable from another even when that
--- file's own analysis is not held. A builtin is read out of the definitions the same way.
---@param name string
---@param uri string? the document the question came from, which is read first
---@return { location: lye.DefinitionLocation, lines: string }?
---@param self lye.Declarations
function locate.typeLocation(self, name, uri)
	local lye = self.lye
	-- The document the cursor is in comes first: a class written in a buffer that was never saved
	-- is as real as one on disk, and the workspace scan has only read the disk.
	local names = uri and lye.names[uri]
	local annotations = names and names.doc and names.doc.annotations
	local text = uri and lye:textOf(uri)
	if annotations and text then
		for at, annotation in ipairs(annotations) do
			local isType = annotation.tag == "class" or annotation.tag == "alias"
			if isType and annotation.name == name then
				return {
					location = {
						uri = uri,
						start = annotation.nameStart or annotation.start,
						stop = annotation.nameStop or annotation.stop,
					},
					lines = sourceHelpers.declarationLines(text, annotations, at),
				}
			end
		end
	end

	-- The index is only read when the workspace has been asked for something; a lookup that the
	-- open document answered must not pay for the scan.
	local held = lye.typeLocations and lye.typeLocations[name]
	if held then return held end

	local index = assert(lye:definitionIndex())
	local found = definitionsIndex.find(index, name)
	if not found then return nil end
	local source = definitionsIndex.sourceOf(index, found.uri)
	if not source then return nil end

	local lines = { sourceHelpers.lineAt(source, sourceHelpers.lineStart(source, found.start)) }
	local fields = {}
	for fieldName, where in pairs(index.fields) do
		---@cast fieldName string
		---@cast where lye.DefinitionLocation
		if fieldName:sub(1, #name + 1) == name .. "." then fields[#fields + 1] = where end
	end
	table.sort(fields, function(left, right) return left.start < right.start end)
	for _, where in ipairs(fields) do
		lines[#lines + 1] = sourceHelpers.lineAt(source, sourceHelpers.lineStart(source, where.start))
	end
	return { location = found, lines = table.concat(lines, "\n") }
end

--- Where a class's field is written. A document's own annotations are read first, because a
--- buffer that was never saved is as real as one on disk; then the workspace and the packages it
--- links, whose index kept every annotation's span; then the definitions a builtin lives in. The
--- hover over a table key uses this to point at the field the key is supposed to be.
---@param className string
---@param fieldName string
---@param uri string? the document the question came from
---@return lye.DefinitionLocation?
---@param self lye.Declarations
function locate.fieldLocation(self, className, fieldName, uri)
	---@param annotations (lye.doc.Annotation|lye.lsp.IndexAnnotation)[]
	---@param documentUri string?
	local function inAnnotations(annotations, documentUri)
		local current
		for _, annotation in ipairs(annotations) do
			if annotation.tag == "class" or annotation.tag == "alias" then
				current = annotation.name
			elseif annotation.tag == "field" and current == className and annotation.name == fieldName then
				return {
					uri = documentUri,
					start = annotation.nameStart or annotation.start,
					stop = annotation.nameStop or annotation.stop,
				}
			end
		end
	end

	local names = uri and self.lye.names[uri]
	local found = names and inAnnotations(names.doc.annotations, uri)
	if found then return found end

	---@param index lye.lsp.Index
	local function inIndex(index)
		for path, file in pairs(index:fullFiles()) do
			local held = inAnnotations(file.annotations, "file://" .. path)
			if held then return held end
		end
	end
	for _, index in pairs(self.workspaceIndexes) do
		local held = inIndex(index)
		if held then return held end
	end
	local roots = {}
	for root in pairs(self.packageIndexes) do roots[#roots + 1] = root end
	table.sort(roots)
	for _, root in ipairs(roots) do
		local held = inIndex(self.packageIndexes[root])
		if held then return held end
	end

	local lye = self.lye
	local definitions = assert(lye:definitionIndex())
	return definitions.fields[className .. "." .. fieldName]
end

--- The class or alias a name declares: in this document, in another the server has analysed, or in
--- the definitions — which is where the builtin types live.
---@param name string
---@param uri string
---@return lye.DefinitionLocation?
---@param self lye.Declarations
function locate.targetOfType(self, name, uri)
	local lye = self.lye
	---@param documentUri string
	---@param names lye.analyzer.Result?
	local function inDocument(documentUri, names)
		for _, annotation in ipairs(names and names.doc and names.doc.annotations or {}) do
			local isType = annotation.tag == "class" or annotation.tag == "alias"
			if isType and annotation.name == name then
				return {
					uri = documentUri,
					start = annotation.nameStart or annotation.start,
					stop = annotation.nameStop or annotation.stop,
				}
			end
		end
	end

	local indexed = lye.typeLocations and lye.typeLocations[name]
	if indexed then return indexed.location end

	local mine = inDocument(uri, lye.names[uri])
	if mine then return mine end
	for otherUri, names in pairs(lye.names) do
		---@cast otherUri string
		---@cast names lye.analyzer.Result
		if otherUri ~= uri then
			local found = inDocument(otherUri, names)
			if found then return found end
		end
	end
	return definitionsIndex.find(assert(lye:definitionIndex()), name)
end


return locate
