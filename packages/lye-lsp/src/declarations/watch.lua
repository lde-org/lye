--[[
	Reading filesystem change events: which entry owns each path, and whether the workspace
and its package entries have to be read again.
]]

local watch = {}

---@param change { uri: string?, path: string? }
local function pathOfChange(change)
	local uri = change.uri or change.path
	if type(uri) ~= "string" then return nil end
	if uri:sub(1, 7) == "file://" then return uri:sub(8) end
	return uri
end

--- Files changed on disk. A source file belongs to the workspace entry; a file under a loaded
--- package's `target/` belongs to that package's entry. Each event is read or dropped by the entry
--- it belongs to, and the session's tables are rebuilt from those entries. A source event also
--- invalidates every loaded package: a source file may be linked into several `target/`
--- directories, so none of their answers can be trusted until they are read again. `false` is the
--- one answer that says the whole workspace has to be read again and the module cache cleared.
---@param params { changes: { uri: string?, path: string?, type: integer? }[] }?
---@return boolean
---@param self lye.Declarations
function watch.watchedFiles(self, params)
	local lye = self.lye
	local roots = lye.server.rootPaths or { lye.server.rootPath }
	if #roots == 0 then return false end
	local changes = type(params) == "table" and params.changes or nil
	if type(changes) ~= "table" then return false end

	-- Every event is attributed before anything is applied, so a partial update never stands in
	-- for an invalidation the caller was told to do.
	---@type table<string, { path: string, removed: boolean }[]>
	local sourceByRoot, packages = {}, {}
	for _, change in ipairs(changes) do
		if type(change) ~= "table" then return false end
		local path = pathOfChange(change)
		local kind = change.type
		if not path or (kind ~= 1 and kind ~= 2 and kind ~= 3) then return false end
		local root
		for _, candidate in ipairs(roots) do
			if candidate and candidate ~= ""
			and (path == candidate or path:sub(1, #candidate + 1) == candidate .. "/") then
				if not root or #candidate > #root then root = candidate end
			end
		end
		if not root or path == root then return false end
		local relative = path:sub(#root + 2)
		local packageRoot
		if relative:sub(1, 7) == "target/" then
			packageRoot = root
		else
			local prefix = relative:match("^(.-)/target/")
			if prefix then packageRoot = root .. "/" .. prefix end
		end
		local entry = { path = path, removed = kind == 3 }
		if packageRoot then
			if not self.packageIndexes[packageRoot] then return false end
			local list = packages[packageRoot]
			if not list then
				list = {}
				packages[packageRoot] = list
			end
			list[#list + 1] = entry
		else
			local list = sourceByRoot[root]
			if not list then
				list = {}
				sourceByRoot[root] = list
			end
			list[#list + 1] = entry
		end
	end

	for root, list in pairs(sourceByRoot) do
		local index = self.workspaceIndexes[root]
		if not index then return false end
		index:update(root, list, { kind = "workspace" })
		self.knownByRoot[root] = index:known()
		self.digestByRoot[root] = index:digest()
	end
	for packageRoot, list in pairs(packages) do
		self.packageIndexes[packageRoot]:update(packageRoot, list, { kind = "package" })
	end

	self:mergeKnown()
	lye.packageNames = lye.packageNames or {}
	lye.packageDigests = lye.packageDigests or {}

	if next(sourceByRoot) ~= nil then
		-- A source file can be linked into any number of packages' `target/`, so a package's
		-- answer may no longer be the one its links give. Every loaded root is cleared and read
		-- again by the next `package` call, and what a module resolved through those
		-- declarations is dropped with them.
		for packageRoot in pairs(self.packageIndexes) do
			lye.packageNames[packageRoot] = nil
			lye.packageDigests[packageRoot] = nil
		end
	end
	for packageRoot in pairs(packages) do
		local index = self.packageIndexes[packageRoot]
		lye.packageNames[packageRoot] = index:known()
		lye.packageDigests[packageRoot] = index:linkDigest() or ""
	end
	if next(sourceByRoot) ~= nil and lye.modules then lye.modules:clear() end
	-- Whatever a view was built from has moved: the workspace, a package, or both.
	self:invalidate()
	self:mergeLocations()
	return true
end


return watch
