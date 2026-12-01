--[[
	Where a request's answer comes from.

	A clean file is answered from its frozen record, read for the duration of the query and
	dropped after it. A file the editor has edited, or one the indexer has not written yet, is
	answered by the engine thread. This module is the main thread's only view of the workspace:
	the store of each root, its manifest, and the text of a file that is not open.
]]

local fs = require("fs")
local position = require("lye-framework.position")
local files = require("lye-lsp.store.files")

local query = {}

-- The manifest a store was opened from, so an indexer that writes a new one is noticed. A store
-- holds the manifest in memory; this is a timestamp, not a second copy.
---@type table<string, string>
local stamps = {}

--- An absolute path from a `file://` URI.
---@param uri string
function query.pathOf(uri)
	return (uri:gsub("^file://", ""))
end

--- The URI of a path.
---@param path string
function query.uriOf(path)
	if path:sub(1, 7) == "file://" then return path end
	return "file://" .. path
end

---@param root string
local function manifestStamp(root)
	local stat = fs.stat(root .. "/" .. files.DIRECTORY .. "/" .. files.MANIFEST)
	if not stat then return "none" end
	return tostring(tonumber(stat.size)) .. ":" .. tostring(tonumber(stat.modifyTime))
end

--- The store of the root a file belongs to, opened on first use and reopened when the indexer has
--- written a manifest. A store is cheap: it holds the manifest and nothing else, and the manifest
--- is the one file the main thread keeps resident.
---@param host lye.Host
---@param uri string
---@return lye.store.Files?
function query.storeFor(host, uri)
	local root = host.server:rootFor(uri) or host.server.rootPath
	if not root then
		local paths = host.server.rootPaths
		root = paths and paths[1] or nil
	end
	if not root then return nil end
	root = root:gsub("[/\\]+$", "")
	host.stores = host.stores or {}
	local held = host.stores[root]
	local stamp = manifestStamp(root)
	if held == nil or stamps[root] ~= stamp then
		held = files.open(root)
		stamps[root] = stamp
		host.stores[root] = held
	end
	return held
end

--- Whether the editor holds an unsaved edit of this document.
---@param host lye.Host
---@param uri string
---@return boolean
function query.isDirty(host, uri)
	local engine = require("lye-lsp.engine")
	return engine.isDirty(uri) == true
end

---@param host lye.Host
---@param uri string
---@return lye.framework.Document?
function query.document(host, uri)
	local documents = host.server.documents
	return documents and documents:get(uri) or nil
end

--- The text and line table of a file: the editor's when it is open, the disk's otherwise.
---@param host lye.Host
---@param uri string
---@param path string
---@return string? text
---@return lye.framework.LineIndex? index
function query.textOf(host, uri, path)
	local document = query.document(host, uri)
	if document then return document.text, document.lineIndex end
	local text = fs.read(path)
	if type(text) ~= "string" then return nil, nil end
	return text, position.buildLineIndex(text)
end

--- Every record the manifest names, one at a time. The record is handed to `visit` and dropped
--- after it returns: a workspace query never holds more than the file it is reading.
---@param host lye.Host
---@param visit fun(uri: string, path: string, record: lye.store.Record)
function query.eachRecord(host, visit)
	local roots = host.server.rootPaths or { host.server.rootPath }
	for _, root in ipairs(roots) do
		if root then
			local store = query.storeFor(host, "file://" .. root)
			if store then
				local manifest = store:manifest()
				for path in pairs(manifest) do
					local record = store:read(path)
					if record then visit(query.uriOf(path), path, record) end
				end
			end
		end
	end
end

--- A file a save just changed is being re-indexed.
---@param path string
---@return boolean
function query.pending(path)
	return require("lye-lsp.store.indexer").pending(path)
end

--- Whether the indexer has a batch in flight or queued, so a query may wait briefly for its
--- record rather than asking the engine for an answer.
---@return boolean
function query.indexing()
	return require("lye-lsp.store.indexer").active()
end

return query
