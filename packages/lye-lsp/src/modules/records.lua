--[[
	The record kept for one module: what it returned, what it required, and what it cost. The least
	recently used records are dropped when the budget no longer holds.
]]

local rapidhash = require("rapidhash")
local modulesPrelude = require("lye-lsp.modules.prelude")

local records = {}

--- Say this entry was just used. One stamp per lookup is all the order needs.
---@param self lye.Modules
---@param entry lye.ModuleRecord
function records.touched(self, entry)
	self.clock += 1
	entry.used = self.clock
	return entry
end

--- Drop the least recently used entries until the budget holds again. An entry whose resolve is
--- still in progress is skipped, so a cycle is never cut in half; `keepPath` is the entry the
--- caller is answering with, and it is never the victim. Evicting something a held module
--- required is allowed: `requiresCurrent` treats a missing require entry as a miss, so that
--- module is analysed again instead of handing out a type built from something gone.
---@param self lye.Modules
---@param keepPath string? the module the current lookup answered
function records.trim(self, keepPath)
	if self.bytes <= self.maxBytes then return end
	while self.bytes > self.maxBytes do
		local victim, victimUsed
		for path, entry in pairs(self.entries) do
			if path ~= keepPath and not self.requiring[path]
				and (not victim or (victimUsed ~= nil and (entry.used or 0) < victimUsed)) then
				victim = path
				victimUsed = entry.used or 0
			end
		end
		if not victim then break end
		local entry = self.entries[victim]
		self.bytes -= entry.bytes
		self.entries[victim] = nil
		self.evictions += 1
	end
end

--- Keep what a module gave, with the dependencies it was keyed against. `known` names the
--- definitions' own tables, so the exported type writes to the same bytes every session.
---@param self lye.Modules
---@param path string
---@param text string
---@param held lye.Type?
---@param known { names: table<unknown, string>, tables: table<string, unknown> }
---@param record lye.ModuleRecordSeed?
function records.keep(self, path, text, held, known, record)
	self.version += 1
	local previous = self.entries[path]
	if previous then self.bytes -= previous.bytes end
	local bytes = #text + modulesPrelude.estimateBytes(held)
	local entry = {
		text = text,
		textHash = record and record.textHash or rapidhash.hex(text),
		target = record and record.target,
		type = held,
		typeHash = record and record.typeHash or modulesPrelude.typeHash(held, known),
		requires = record and record.requires,
		declarationNames = record and record.declarationNames,
		foreignNames = record and record.foreignNames,
		foreign = record and record.foreign,
		key = record and record.key,
		bytes = bytes,
		used = 0,
	}
	self.entries[path] = entry
	self.bytes += bytes
	self.blocked[path] = nil
	records.touched(self, entry)
	self:trim(path)
	return entry
end


return records
