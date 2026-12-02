--[[
	What a kept module record says it required, and whether those requirements still stand: a
	missing entry is a miss, and one whose type digest moved is a miss too.
]]

local rapidhash = require("rapidhash")

local requires = {}

--- Whether the files a stored entry required still hold the text it read.
---@param self lye.Modules
---@param entry { requires: table<string, { path: string?, textHash: string?, typeHash: string? }>? }
---@return boolean
function requires.requiresStored(self, entry)
	for _, required in pairs(entry.requires or {}) do
		if required.path and required.textHash then
			local held = self.entries[required.path]
			local textHash = held and held.textHash
			if not textHash then
				-- An editor buffer is the text the module was read against; an unsaved edit is a
				-- different answer even though the file on disk has not moved.
				local document = self.lye.server.documents
					and self.lye.server.documents:get("file://" .. required.path)
				if document then
					textHash = rapidhash.hex(document.text)
				else
					local handle = io.open(required.path, "rb")
					if not handle then return false end
					textHash = rapidhash.hex(handle:read("*a"))
					handle:close()
				end
			end
			if textHash ~= required.textHash then return false end
		end
	end
	return true
end

--- What one resolved module is kept as: its own text and exported type, what they hash to, and the
--- requires and declaration names the key depended on, so an unrelated change can leave it alone.

--- Whether the requires this module was kept against still say what they did.
---@param self lye.Modules
---@param entry lye.ModuleRecord
---@return boolean
function requires.requiresCurrent(self,entry)
	for _, required in pairs(entry.requires or {}) do
		if required.path then
			local held = self.entries[required.path]
			local trusted = held == nil and self.trusted[required.path] or nil
			-- A require whose answer this session never loaded is answered by what the entry that
			-- named it recorded: the dependency's own persisted entry says the same thing, and
			-- decoding it only to compare a hash is what made a warm lookup read the whole
			-- closure. Evidence this session holds or clears still wins; an invalidation drops
			-- the dependents whose records named the path.
			local textHash = held and held.textHash or trusted and trusted.textHash
			local typeHash = held and held.typeHash or trusted and trusted.typeHash
			-- A require whose entry is gone cannot be shown to still say the same thing. The plan
			-- makes a missing require entry a miss: re-analyzing this module is cheaper than
			-- handing out a type built from something this session no longer holds.
			if textHash == nil and typeHash == nil then return false end
			if required.typeHash then
				if typeHash ~= required.typeHash then return false end
			elseif required.textHash and textHash ~= required.textHash then
				return false
			end
		end
	end
	return true
end

--- The record of what the analyser said a module's `require`s resolved to. It is read from the
--- entries already kept — an analysis of the file being kept has just asked for them — so a key
--- never pays for a second analysis.
---@param self lye.Modules
---@param from string
---@param names table<string, boolean>?
function requires.requiresOf(self,from, names)
	if not names then return nil end
	local requires = {}
	for name in pairs(names) do
		---@cast name string
		local path = self.lye.declarations:moduleFile(name, from)
		local held = path and self.entries[path]
		local textHash = held and held.textHash
		if path and not textHash then
			-- A cycle or a failed resolution kept no entry. An editor buffer is the text that was
			-- actually read; the file on disk is the fallback.
			local document = self.lye.server.documents
				and self.lye.server.documents:get("file://" .. path)
			if document then
				textHash = rapidhash.hex(document.text)
			else
				local handle = io.open(path, "rb")
				if handle then
					textHash = rapidhash.hex(handle:read("*a"))
					handle:close()
				end
			end
		end
		requires[name] = {
			path = path,
			textHash = textHash,
			typeHash = held and held.typeHash,
		}
	end
	return requires
end

return requires
