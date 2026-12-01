--[[
	Reading one file's annotations: the lines that declare a class or an alias, and where
each type is written.
]]

local source = {}

---@param source string
---@param offset integer
local function lineStart(source, offset)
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
local function lineAt(source, at)
	local to = source:find("\n", at, true) or (#source + 1)
	return (source:sub(at, to - 1):gsub("^%s+", ""))
end

--- The lines that declare a class or an alias: the comment above it, its own line, and the fields
--- written under it. The annotation above the comment is another type's business.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param at integer
local function declarationLines(source, annotations, at)
	local annotation = annotations[at]
	local declaration = lineStart(source, annotation.start)
	local lines = {}
	local above = declaration
	while #lines < 8 and above > 1 do
		local previous = lineStart(source, above - 1)
		local text = lineAt(source, previous)
		if not text:match("^%-%-") or text:match("^%-%-%-@") then break end
		table.insert(lines, 1, text)
		above = previous
	end
	lines[#lines + 1] = lineAt(source, declaration)
	for following = at + 1, #annotations do
		local next_ = annotations[following]
		if next_.tag ~= "field" or not next_.name then break end
		lines[#lines + 1] = lineAt(source, lineStart(source, next_.start))
	end
	return table.concat(lines, "\n")
end

--- Where each class or alias of one file is written, with the lines that declare it. The first
--- file to declare a name is the one the root answers with, and the files are read in path order
--- so a build and a load of the same tree answer the same.
---@param into table<string, lye.lsp.IndexType>
---@param path string
---@param source string
---@param annotations lye.doc.Annotation[]
function source.collectTypes(into, path, source, annotations)
	for index, annotation in ipairs(annotations) do
		local isType = annotation.tag == "class" or annotation.tag == "alias"
		if isType and annotation.name and not into[annotation.name] then
			into[annotation.name] = {
				location = {
					uri = "file://" .. path,
					start = annotation.nameStart or annotation.start,
					stop = annotation.nameStop or annotation.stop,
				},
				lines = declarationLines(source, annotations, index),
			}
		end
	end
end

---@param into lye.lsp.IndexAnnotation[]
---@param annotations lye.doc.Annotation[]
function source.appendAnnotations(into, annotations)
	for _, annotation in ipairs(annotations) do
		into[#into + 1] = {
			tag = annotation.tag,
			name = annotation.name,
			text = annotation.text,
			type = annotation.type,
			typeText = annotation.typeText,
			start = annotation.start,
			stop = annotation.stop,
			typeStart = annotation.typeStart,
			typeStop = annotation.typeStop,
			nameStart = annotation.nameStart,
			nameStop = annotation.nameStop,
		}
	end
end


return source
