--[[
	What invalidates a kept module: its own file changed, a document closed, or a document's text
	moved in a way its recorded declarations or requirements no longer describe.
]]

local lifecycle = {}

--- A document's code changed but its annotations did not: what it declares to another document
--- still stands, but a module that requires its file was read through the old text's exports and
--- is no longer valid. Only that dependency drops; a module that merely resolved one of its
--- declaration names keeps its answer.
---@param uri string
---@param self lye.Modules
function lifecycle.fileChanged(self, uri)
	local changed = uri:gsub("^file://", "")
	-- What an earlier entry said this file came to is no longer an answer about it.
	self.trusted[changed] = nil
	for path, entry in pairs(self.entries) do
		for _, required in pairs(entry.requires or {}) do
			if required.path == changed then
				self.bytes -= entry.bytes
				self.entries[path] = nil
				self.blocked[path] = true
				break
			end
		end
	end
end

--- A document closed. Whatever this session invalidated because of its buffer is no longer blocked
--- from the entry on disk: the persisted record is now the answer to compare against, and its
--- foreign-name and requires digests say whether it is still the right one.
---@param self lye.Modules
function lifecycle.documentClosed(self)
	self.version += 1
	-- The declarations every held answer was read against just changed. The persisted record is the
	-- one to ask now: its foreign-name and requires digests say whether its answer still holds, and
	-- a module that really depended on the closed buffer is re-analysed. Keeping the in-memory
	-- records would block that question with the answer it is replacing.
	self.entries = {}
	self.blocked = {}
	self.trusted = {}
	self.bytes = 0
	self.lastPath = nil
end

--- A document's text moved on. A module read against its declarations, or requiring its file, no
--- longer has the answer this session kept for it. The changed document's declarations are what
--- it used to say, so a module whose record names none of them and which requires no such path
--- survives. An entry whose dependency set is not known falls back to the broad rule and goes.
--- The persisted entries are keyed by the documents that were open, so a later session reading
--- under a different digest does not find them anyway.
---@param uri string
---@param declarations table<string, boolean|lye.Type>? what the document declared before it changed
---@param self lye.Modules
function lifecycle.documentChanged(self, uri, declarations)
	local changed = uri and uri:gsub("^file://", "") or nil
	if changed then self.trusted[changed] = nil end
	for path, entry in pairs(self.entries) do
		local drop
		for _, required in pairs(entry.requires or {}) do
			if changed and required.path == changed then
				drop = true
				break
			end
		end
		if not drop then
			if entry.declarationNames then
				if not declarations then
					drop = true
				else
					for name in pairs(entry.declarationNames) do
						if declarations[name] ~= nil then
							drop = true
							break
						end
					end
				end
			else
				drop = true
			end
		end
		if drop then
			self.bytes -= entry.bytes
			self.entries[path] = nil
			self.blocked[path] = true
		end
	end
end


return lifecycle
