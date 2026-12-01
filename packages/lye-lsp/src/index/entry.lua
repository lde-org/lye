--[[
	The shape of a saved index entry: its digest, what it declares, and whether it is still
the entry this build would write. Nothing read from one is code, so every check is a miss
rather than an error.
]]

local rapidhash = require("rapidhash")
local classes = require("lye-doc.class")
local methodIndex = require("lye-lsp.method_index")
local cache = require("lye-lsp.cache")

local SCHEMA = 5

local indexEntry = {}
indexEntry.SCHEMA = SCHEMA

--- A root as a key and an entry name it: no trailing separator, so two spellings of one directory
--- share one entry.
---@param root string
function indexEntry.normalize(root)
	local trimmed = root:gsub("[/\\]+$", "")
	return trimmed == "" and root or trimmed
end

---@param name string
function indexEntry.isHidden(name)
	return name:sub(1, 1) == "."
end

--- Whether a file's entry still describes it: size and modification time are what a stat says
--- without reading the text, which is the whole cost the load is avoiding.
---@param record lye.lsp.IndexFile
---@param held fs.Stat
function indexEntry.isCurrent(record, held)
	return record.size == tonumber(held.size) and record.mtime == tonumber(held.modifyTime)
end


---@param entry lye.lsp.IndexEntry
---@return string[]
function indexEntry.pathsOf(entry)
	local paths = {}
	for path in pairs(entry.files) do paths[#paths + 1] = path end
	table.sort(paths)
	return paths
end

--- The digest of what every file declares: the same parts, in the same order, the cold scan
--- computed, so a module read against this workspace is only reused for a workspace that declares
--- the same things.
---@param entry lye.lsp.IndexEntry
---@return string
function indexEntry.digestOf(entry)
	local parts = {}
	---@param annotations lye.lsp.IndexAnnotation[]?
	local function addAnnotations(annotations)
		for _, annotation in ipairs(annotations or {}) do
			parts[#parts + 1] = annotation.tag .. "\0" .. (annotation.name or "") .. "\0"
				.. (annotation.text or "") .. "\0" .. (annotation.type or "")
		end
	end
	for _, path in ipairs(indexEntry.pathsOf(entry)) do
		local record = entry.files[path]
		addAnnotations(record.annotations)
		addAnnotations(record.pluginAnnotations)
		for _, method in ipairs(record.methods or {}) do
			parts[#parts + 1] = "method\0" .. (method.class or method.owner) .. "\0" .. method.name
		end
	end
	return rapidhash.hex(table.concat(parts, "\1"))
end

--- What a package's links are: each path and the hash of the text behind it. A module cache keys
--- on this, so a change to any linked file is a different set of links.
---@param entry lye.lsp.IndexEntry
---@return string
function indexEntry.linkDigestOf(entry)
	local parts = {}
	for _, path in ipairs(indexEntry.pathsOf(entry)) do
		parts[#parts + 1] = path .. "\0" .. entry.files[path].hash
	end
	return rapidhash.hex(table.concat(parts, "\1"))
end

---@param entry lye.lsp.IndexEntry
---@param base lye.doc.Namespace?
---@return table<string, boolean|lye.Type>
function indexEntry.knownOf(entry, base)
	local files = {} ---@type lye.doc.File[]
	for _, path in ipairs(indexEntry.pathsOf(entry)) do
		local record = entry.files[path]
		local annotations = record.annotations
		if record.pluginAnnotations and #record.pluginAnnotations > 0 then
			-- The source's own annotations and the ones its cdef blocks declare are one reading:
			-- a class in either can name a type from either, and both are workspace-wide.
			local combined = {} ---@type lye.doc.Annotation[]
			for _, annotation in ipairs(annotations) do combined[#combined + 1] = annotation end
			for _, annotation in ipairs(record.pluginAnnotations) do
				combined[#combined + 1] = annotation
			end
			annotations = combined
		end
		files[#files + 1] = { annotations = annotations }
	end
	local found = classes.declare(files, base)
	for _, path in ipairs(indexEntry.pathsOf(entry)) do
		methodIndex.add(found, entry.files[path].methods or {})
	end
	return found
end

---@param entry lye.lsp.IndexEntry
function indexEntry.typesOf(entry)
	local into = {}
	for _, path in ipairs(indexEntry.pathsOf(entry)) do
		for name, held in pairs(entry.files[path].types) do
			if into[name] == nil then into[name] = held end
		end
	end
	return into
end

---@param entry unknown
---@param root string
---@return boolean
function indexEntry.isValidEntry(entry, root)
	if type(entry) ~= "table" then return false end
	local raw = entry --[[@as table<string, unknown> ]]
	if raw.schema ~= SCHEMA then return false end
	if raw.root ~= root then return false end
	if raw.codeVersion ~= cache.codeVersion() then return false end
	if type(raw.annotationsDigest) ~= "string" then return false end
	if raw.linkDigest ~= nil and type(raw.linkDigest) ~= "string" then return false end
	if raw.known ~= nil and type(raw.known) ~= "table" then return false end
	local files = raw.files
	if type(files) ~= "table" then return false end
	for path, record in pairs(files) do
		---@cast path string
		local held = record --[[@as table<string, unknown> ]]
		if type(path) ~= "string" or type(held) ~= "table" then return false end
		if type(held.hash) ~= "string" then return false end
		if type(held.size) ~= "number" or type(held.mtime) ~= "number" then return false end
		if type(held.annotations) ~= "table" or type(held.types) ~= "table" then return false end
		if type(held.methods) ~= "table" then return false end
		if held.isDefinition ~= nil and type(held.isDefinition) ~= "boolean" then return false end
	end
	return true
end

--- The unit a file is grouped into when a build is split: the package it belongs to, so a
--- package's files stay in one process, or the directory it is written in. A group is not a
--- correctness boundary — one file's record does not depend on another's — only what keeps a
--- split from cutting a package across processes.
---@param root string
---@param path string
function indexEntry.packageOf(root, path)
	local prefix = root .. "/"
	if path:sub(1, #prefix) ~= prefix then return root end
	local relative = path:sub(#prefix + 1)
	local pkg = relative:match("^packages/([^/]+)/")
	if pkg then return root .. "/packages/" .. pkg end
	local dir = relative:match("^(.*)/[^/]+$")
	if dir then return root .. "/" .. dir end
	return root
end

--- How many bytes each file is, from its metadata alone, and the root's total. A build that stays
--- serial pays for no stat it did not already need; one that may split needs the bytes to decide
--- whether the split can pay for itself.
---@param paths string[]
---@param stat fun(path: string): fs.Stat?
---@return table<string, integer> sizes
---@return integer bytes
function indexEntry.sizesOf(paths, stat)
	local sizes, bytes = {}, 0
	for _, path in ipairs(paths) do
		local held = stat(path)
		local size = held and tonumber(held.size) or 0
		sizes[path] = size
		bytes += size
	end
	return sizes, bytes
end

--- The groups a build is split across, each with the bytes its files are so the split is by cost
--- and not only by count.
---@param root string
---@param paths string[]
---@param sizes table<string, integer>
function indexEntry.groupsOf(root, paths, sizes)
	local groups = {} ---@type lye.parallel.Group[]
	local at = {} ---@type table<string, lye.parallel.Group>
	for _, path in ipairs(paths) do
		local owner = indexEntry.packageOf(root, path)
		local group = at[owner]
		if not group then
			group = { files = {}, sizes = {}, bytes = 0 }
			at[owner] = group
			groups[#groups + 1] = group
		end
		local size = sizes[path] or 0
		group.files[#group.files + 1] = path
		group.sizes[#group.sizes + 1] = size
		group.bytes += size
	end
	return groups
end


---@param entry lye.lsp.IndexEntry
function indexEntry.countFiles(entry)
	local count = 0
	for _ in pairs(entry.files) do count += 1 end
	return count
end


return indexEntry
