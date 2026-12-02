--[[
	What a `require("name")` gives back: the type a module file returns, analysed once and kept
	until the text it was read from changes. Extracted from `language.lua`, so the record and the
	key can change without the server that asks.
]]

local timing = require("lye-lsp.timing")
local records = require("lye-lsp.modules.records")
local requiresModule = require("lye-lsp.modules.requires")
local resolve = require("lye-lsp.modules.resolve")
local lifecycle = require("lye-lsp.modules.lifecycle")

--- What a caller hands `keep` when part of the record is already known.
---@class lye.ModuleRecordSeed
---@field textHash string?
---@field target string? the platform digest the analysis read it against
---@field typeHash string?
---@field requires table<string, { path: string?, textHash: string?, typeHash: string? }>?
---@field declarationNames table<string, boolean>?
---@field foreignNames table<string, boolean>?
---@field foreign string?
---@field key string?

--- The persisted shape of an entry: the module cache's record, plus the exported type under the
--- name a serialized entry writes it with.
---@class lye.ModuleEntry
---@field text string
---@field key string
---@field module lye.Type|false
---@field typeHash string
---@field requires table<string, { path: string?, textHash: string?, typeHash: string? }>?
---@field declarationNames table<string, boolean>?
---@field foreignNames table<string, boolean>?
---@field foreign string?

---@class lye.ModuleRecord
---@field text string the source the type was read from
---@field textHash string
---@field target string? the platform digest the type was read against
---@field type lye.Type? what the module returns; nil for the `false` answer
---@field typeHash string? identity of the exported type, or of the `false` answer
---@field requires table<string, { path: string?, textHash: string?, typeHash: string? }>? the names it required and what they were
---@field declarationNames table<string, boolean>? names it resolved from another document's declarations
---@field foreignNames table<string, boolean>? every name it asked of another document, true when found
---@field foreign string? the digest of those names' answers
---@field key string? the persisted key, when one was written for it
---@field bytes integer
---@field used integer how recently the entry was read or written; higher is more recent

--- How much held answers may cost before the least recently used one goes. The entries are
--- persisted, so what an eviction costs is one analysis on the next lookup, never correctness.
local MAX_MODULE_BYTES = 16 * 1024 * 1024

--- The part of a server the resolution reads: the definitions and the declaration views it reads
--- a module against, the names and digests a record is keyed by, and the places a module or
--- plugin is found. A pre-warm's thread has no framework server, only these, and the resolution
--- asks for nothing else.
---@class lye.ModuleHostDeclarations
---@field moduleFile fun(self: lye.ModuleHostDeclarations, name: string, from: string?): string?
---@field workspace fun(self: lye.ModuleHostDeclarations): table<string, boolean|lye.Type>
---@field package fun(self: lye.ModuleHostDeclarations, root: string?): table<string, boolean|lye.Type>
---@field view fun(self: lye.ModuleHostDeclarations, uri: string?): table<string, boolean|lye.Type>
---@field base fun(self: lye.ModuleHostDeclarations, uri: string?): table<string, boolean|lye.Type>

---@class lye.ModuleHostDocuments
---@field get fun(self: lye.ModuleHostDocuments, uri: string): lye.framework.Document?

---@class lye.ModuleHostServer
---@field documents lye.ModuleHostDocuments
---@field log fun(self: lye.ModuleHostServer, message: string, level: integer?): nil?

---@class lye.ModuleHost
---@field prelude lye.analyzer.Prelude?
---@field names table<string, lye.analyzer.Result>
---@field declarations lye.ModuleHostDeclarations
---@field server lye.ModuleHostServer
---@field annotationsDigest string?
---@field packageDigests table<string, string>?
---@field packageRoot fun(self: lye.ModuleHost, uri: string): string?
---@field plugins fun(self: lye.ModuleHost, uri: string?): lye.plugin.Spec[]
---@field isDefinition fun(self: lye.ModuleHost, uri: string): boolean

--- The module cache: one entry per resolved module path, keyed by the path and validated by the
--- text it was read from.
---@class lye.Modules
---@field lye lye.Server|lye.ModuleHost
---@field entries table<string, lye.ModuleRecord> what each resolved module gives
---@field requiring table<string, boolean> the files being required now, so a cycle ends
---@field hits integer
---@field misses integer
---@field bytes integer
---@field maxBytes integer the budget `bytes` is kept under
---@field evictions integer
---@field clock integer the last use stamp; a higher one is more recently used
---@field version integer bumped whenever a held answer changes, for a caller's reuse fast path
---@field lastPath string? the module the outermost lookup answered, which is never evicted
---@field blocked table<string, boolean> modules whose kept answer was invalidated here, so the
--- persisted entry they still have is not read back until they are analysed again
---@field trusted table<string, { textHash: string?, typeHash: string? }> what a loaded entry said
--- about the modules it required, so a later check of them does not have to decode their types
local Modules = {}
Modules.__index = Modules
Modules.MAX_MODULE_BYTES = MAX_MODULE_BYTES

---@param lye lye.Server|lye.ModuleHost
---@param options { maxBytes: integer? }? a budget other than the default, for a test or a host
function Modules.new(lye, options)
	return setmetatable({
		lye = lye, entries = {}, requiring = {}, blocked = {}, trusted = {},
		hits = 0, misses = 0, bytes = 0,
		maxBytes = (options and options.maxBytes) or MAX_MODULE_BYTES,
		evictions = 0, clock = 0, version = 0,
	}, Modules)
end

--- What `require("name")` is: the type the module file returns, analysed once and kept until its
--- text changes. A module that requires the file being analysed comes back around, so a name
--- already in progress answers nothing rather than recursing.
---@param name string
---@param from string? the document the require is written in, which is what says which package it
--- resolves within
---@param target lye.Target? the platform the module's comparisons are read against
---@param self lye.Modules
function Modules:type(name, from, target)
	local started = timing.detailed() and timing.now() or nil
	local outermost = next(self.requiring) == nil
	if outermost then self.lastPath = nil end
	local held = self:resolve(name, from, target)
	if outermost then
		-- A resolve may have kept several modules; now that none is in progress the budget can be
		-- enforced without cutting a cycle. The answer just handed back is never the victim.
		self:trim(self.lastPath)
	end
	if started and outermost then
		-- A nested require is part of the outer lookup's time; only the lookup the caller asked
		-- for writes the mark, so one keystroke does not print a chain of them.
		timing.detail("module", started, "hits=%d misses=%d bytes=%d",
			self.hits, self.misses, self.bytes)
	end
	return held
end

--- What a resolved module path comes to. The pre-warm's workers know the files the closure is
--- made of before they know a name that reaches each one; this answers by path.
---@param path string
---@param target lye.Target?
---@param self lye.Modules
function Modules:typeAt(path, target)
	local started = timing.detailed() and timing.now() or nil
	local outermost = next(self.requiring) == nil
	if outermost then self.lastPath = nil end
	local held = self:resolvePath(path, target)
	if outermost then self:trim(self.lastPath) end
	if started and outermost then
		timing.detail("module", started, "hits=%d misses=%d bytes=%d",
			self.hits, self.misses, self.bytes)
	end
	return held
end

---@return { entries: integer, hits: integer, misses: integer, bytes: integer, maxBytes: integer, evictions: integer }
---@param self lye.Modules
function Modules:stats()
	local entries = 0
	for _ in pairs(self.entries) do entries += 1 end
	return {
		entries = entries,
		hits = self.hits,
		misses = self.misses,
		bytes = self.bytes,
		maxBytes = self.maxBytes,
		evictions = self.evictions,
	}
end

--- Drop every held answer. They are persisted, so a miss is one analysis, not correctness.
---@param self lye.Modules
function Modules:clear()
	self.version += 1
	self.entries = {}
	self.requiring = {}
	self.blocked = {}
	self.trusted = {}
	self.bytes = 0
	self.evictions = 0
	self.clock = 0
	self.lastPath = nil
end

Modules.trim = records.trim
Modules.keep = records.keep
Modules.requiresCurrent = requiresModule.requiresCurrent
Modules.requiresOf = requiresModule.requiresOf
Modules.resolve = resolve.resolve
Modules.resolvePath = resolve.resolvePath
Modules.fileChanged = lifecycle.fileChanged
Modules.documentClosed = lifecycle.documentClosed
Modules.documentChanged = lifecycle.documentChanged

return Modules
