--[[
	The counters a session reports for `LYE_TIMING=1`: what every loaded index built and read.
]]

local stats = {}

--- What the scans and the view hold, for `LYE_TIMING=1`. `index` is the time spent reading and
--- validating entries; the rest are counts across the workspace and every loaded package, with
--- `workers` the processes the builds used and `fellBack` the shards a failed child left behind.
---@return { known: integer, locations: integer, packages: integer, open: integer, generation: integer, index: number, built: integer, loaded: integer, files: integer, reads: integer, workers: integer, fellBack: integer }
---@param self lye.Declarations
function stats.stats(self)
	local lye = self.lye
	local known, packages = 0, 0
	for _, held in pairs(self.knownByRoot) do
		for _ in pairs(held) do known += 1 end
	end
	if lye.packageNames then for _ in pairs(lye.packageNames) do packages += 1 end end
	local locations = 0
	if lye.typeLocations then for _ in pairs(lye.typeLocations) do locations += 1 end end
	local open = 0
	for _ in pairs(self.open) do open += 1 end
	local built, loaded, files, reads, spent = 0, 0, 0, 0, 0
	local workers, fellBack = 0, 0
	---@param index lye.lsp.Index?
	local function add(index)
		if not index then return end
		local held = index:stats()
		built += held.built
		loaded += held.loaded
		files += held.files
		reads += held.reads
		spent += held.index
		workers += held.workers or 0
		fellBack += held.fellBack or 0
	end
	for _, index in pairs(self.workspaceIndexes) do add(index) end
	for _, index in pairs(self.packageIndexes) do add(index) end
	return {
		known = known,
		locations = locations,
		packages = packages,
		open = open,
		generation = self.generation,
		index = spent,
		built = built,
		loaded = loaded,
		files = files,
		reads = reads,
		workers = workers,
		fellBack = fellBack,
	}
end

return stats
