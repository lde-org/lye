--[[
The workspace as a name index: every token and annotation of every file, kept per file and
rebuilt only when that file's text moves.

The declaration index answers what a file declares. This answers where a name is written — the
other half of find - references, rename and a module - file rename. It is deliberately lexical: the
analysis still decides what a position means, and the caller filters these occurrences against
the symbol it resolved.

Each file's occurrences are one packed section rather than a table per occurrence, and the text of
a file that is not open is read from disk for the query that needs it. The section is the shape
the frozen record stores; a session that has the record reads the same bytes from the store
instead of scanning the file.
]]

local fs = require("fs")
local lexer = require("lye-lexer")
local rapidhash = require("rapidhash")
local cache = require("lye-lsp.cache")
local methodIndex = require("lye-lsp.method_index")
local occurrences = require("lye-lsp.workspace.occurrences")
local scan = require("lye-lsp.workspace.scan")

---@class lye.WorkspaceOccurrence
---@field start integer
---@field stop integer
---@field field boolean? written after `.` or `:`
---@field colon boolean? written after `:`
---@field annotation boolean? written inside an annotation
---@field typeText boolean? written in the type part of an annotation
---@field declaration boolean? the occurrence declares the name rather than reading it
---@field fieldTag boolean? the name or type word of an annotation's `---@field`

---@class lye.WorkspaceMethod
---@field owner string
---@field name string
---@field start integer
---@field stop integer
---@field isMethod boolean? declared with `:`, so `self` is implicit
---@field isField boolean? a field a write gives a class, not a method declaration
---@field class string? the class the owner table declares, when an annotation says so
---@field typeText string? the `---@type fun(...)` written above it
---@field params { name: string, type: string? }[]? its `---@param` lines, when it has no `@type`
---@field paramNames string[]? the body's parameter names in order, which say where each type sits
---@field returns string[]? the result types it proves, from `---@return` or from a `return self.field` body
---@field predicates { param: string, type: string, negated: boolean }[]? its `---@return v is T` lines
---@field generics string[]? its `---@generic` lines

---@class lye.WorkspaceRequire
---@field value string
---@field start integer
---@field stop integer

---@class lye.WorkspaceFile
---@field uri string
---@field path string
---@field key string
---@field bytes string the packed occurrences section
---@field names string the sorted 64-bit hashes of the names it writes
---@field nameCount integer how many names that string holds
---@field methods lye.WorkspaceMethod[]
---@field requires lye.WorkspaceRequire[]

-- The most the packed sections and structures of the whole workspace may hold. A file's section
-- is about a fortieth of the tables it replaces, and its methods are small; a workspace large
-- enough to pass this is answered from its declarations alone rather than growing without bound.
local MAX_BYTES = 24 * 1024 * 1024
-- The methods every file declares are indexed for the whole workspace; a project large enough to
-- have more than this many is answered from its declarations and the rest are left out rather
-- than allowed to grow the session without a bound.
local MAX_METHODS = 20000

---@class lye.Workspace
---@field lye lye.Server
---@field cached table<string, { key: string, info: lye.WorkspaceFile, bytes: integer }>
---@field order string[] the cached files, least recently read first
---@field bytes integer the estimate of everything `cached` holds
---@field files_ lye.WorkspaceFile[]?
---@field methods_ table<string, table<string, lye.Type>>?
---@field trimmed integer how many times the budget has dropped an entry
local Workspace = {}
Workspace.__index = Workspace
Workspace.MAX_BYTES = MAX_BYTES

function Workspace.new(lye)
	return setmetatable({
		lye = lye, cached = {}, order = {}, bytes = 0, trimmed = 0,
		files_ = nil, methods_ = nil,
	}, Workspace)
end

--- What one file's record costs the session: its packed section and its structures.
---@param info lye.WorkspaceFile
local function estimate(info)
	return 256 + #info.bytes + #info.names + #info.methods * 256 + #info.requires * 64
end

--- Keep `info` as the current record of `uri`, dropping whatever it replaces.
---@param uri string
---@param key string
---@param info lye.WorkspaceFile
function Workspace:remember(uri, key, info)
	local held = self.cached[uri]
	if held then self.bytes -= held.bytes end
	local bytes = estimate(info)
	self.cached[uri] = { key = key, info = info, bytes = bytes }
	self.bytes += bytes
	self:touch(uri)
	self:trim(uri)
	self.files_ = nil
	self.methods_ = nil
end

--- The record for a file, rebuilt when its text or its metadata moved. A request about a document
--- the editor holds always reads that text; a request about a file on disk reuses the record until
--- its size or modification time changes.
---@param uri string
---@return lye.WorkspaceFile?
function Workspace:file(uri)
	local path = scan.pathOf(uri)
	local document = self.lye.server.documents and self.lye.server.documents:get(uri)
	local source, key
	if document then
		source = document.text
		key = "open\0" .. source
	else
		local stat = fs.stat(path)
		if not stat then return nil end
		key = tostring(tonumber(stat.size)) .. "\0" .. tostring(tonumber(stat.modifyTime))
		source = fs.read(path)
		if type(source) ~= "string" then return nil end
	end
	local held = self.cached[uri]
	if held and held.key == key then
		self:touch(uri)
		return held.info
	end
	local result = self:scanOf(source, document ~= nil)
	---@type lye.WorkspaceFile
	local info = {
		uri = uri, path = path, key = key,
		bytes = result.bytes, names = result.names, nameCount = math.floor(#result.names / 8),
		methods = result.methods, requires = result.requires,
	}
	self:remember(uri, key, info)
	return info
end

-- What a file's lexical scan is written under: the text it read, and the shape this code writes.
-- The version is in the key so a change to what a scan answers is a miss rather than an earlier
-- run's structures read as this one's; the cache's code version covers the packages the scan
-- calls, and this covers the scan itself.
local SCAN_VERSION = "scan1"

--- The scan of one file's text, from the cache when an earlier session worked it out. The scan is
--- a lexer pass plus an annotation parse for every file of the workspace; it depends on the text
--- alone, so a text seen before is not read again. A buffer being edited is read but not kept: its
--- text is a keystroke's, and a file per keystroke would push the module answers out of the cache.
---@param self lye.Workspace
---@param source string
---@param isBuffered boolean? the text is an editor's, not the file's
---@return { bytes: string, names: string, methods: lye.WorkspaceMethod[], requires: lye.WorkspaceRequire[] }
function Workspace:scanOf(source, isBuffered)
	local key = cache.key("scan", SCAN_VERSION, rapidhash.hex(source))
	---@type unknown
	local held = cache.load(key)
	if type(held) == "table" then
		local bytes, names = held.bytes, held.names
		local methods, requires = held.methods, held.requires
		if type(bytes) == "string" and type(names) == "string"
			and type(methods) == "table" and type(requires) == "table" then
			return {
				bytes = bytes, names = names, methods = methods, requires = requires,
			}
		end
	end
	local result = scan.read(source, lexer.tokenize(source))
	if not isBuffered then
		cache.save(key, {
			bytes = result.bytes, names = result.names,
			methods = result.methods, requires = result.requires,
		})
	end
	return result
end

--- Say this file was just read. One move per lookup is all the order needs.
---@param uri string
---@param self lye.Workspace
function Workspace:touch(uri)
	local order = self.order
	for index = #order, 1, -1 do
		if order[index] == uri then table.remove(order, index) end
	end
	order[#order + 1] = uri
end

--- Drop the least recently read files until the index is inside its budget. `keep` is the file
--- being answered with, and is never the victim.
---@param keep string?
---@param self lye.Workspace
---@return boolean dropped whether anything left
function Workspace:trim(keep)
	if self.bytes <= MAX_BYTES then return false end
	local dropped = false
	while self.bytes > MAX_BYTES and #self.order > 0 do
		local victim
		for index = 1, #self.order do
			if self.order[index] ~= keep then
				victim = index
				break
			end
		end
		if not victim then break end
		local uri = table.remove(self.order, victim)
		local held = self.cached[uri]
		if held then
			self.bytes -= held.bytes
			self.cached[uri] = nil
			dropped = true
		end
	end
	if dropped then
		-- The array a caller is reading still holds what was dropped; only the entries that
		-- survived may be kept for the next request.
		self.trimmed += 1
		self.files_ = nil
		self.methods_ = nil
	end
	return dropped
end

--- Every file the workspace search reaches: the declaration index's manifest, plus any open
--- document outside it. A file that cannot be read is left out rather than made an error.
---@param self lye.Workspace
---@return lye.WorkspaceFile[]
function Workspace:files()
	if self.files_ then return self.files_ end
	local trimmedBefore = self.trimmed
	---@type lye.WorkspaceFile[]
	local out = {}
	---@type table<string, boolean>
	local seen = {}
	---@param uri string
	local function add(uri)
		if seen[uri] then return end
		seen[uri] = true
		local info = self:file(uri)
		if info then out[#out + 1] = info end
	end
	-- The open buffers first: a file the editor holds is the text every answer is about.
	if self.lye.server.documents then
		for uri in pairs(self.lye.server.documents.byUri) do add(uri) end
	end
	local roots = self.lye.server.rootPaths or { self.lye.server.rootPath }
	for _, root in ipairs(roots) do
		local index = self.lye.declarations:ensureWorkspace(root)
		if index then
			for path in pairs(index:files()) do
				---@cast path string
				add(scan.uriOf(path))
			end
		end
	end
	if self.trimmed ~= trimmedBefore or self:trim(nil) then
		-- Nothing may keep a record the budget dropped: the array this request answers with is
		-- its own, and rebuilding it next time is cheaper than holding a workspace's index twice.
		return out
	end
	self.files_ = out
	return out
end

--- Every file that writes `name`, by the hashes of the names it holds. A file whose hash list
--- matches is opened once by the caller, with `record`.
---@param self lye.Workspace
---@param name string
---@return { file: lye.WorkspaceFile }[]
function Workspace:occurrences(name)
	local hash = rapidhash.hash(name)
	local out = {}
	for _, info in ipairs(self:files()) do
		if occurrences.hasHash(info.names, hash) then out[#out + 1] = { file = info } end
	end
	return out
end

--- Whether `info` writes `name`.
---@param self lye.Workspace
---@param info lye.WorkspaceFile
---@param name string
---@return boolean
function Workspace:hasName(info, name)
	return occurrences.hasHash(info.names, rapidhash.hash(name))
end

--- The packed occurrences of a file, opened for a query.
---@param self lye.Workspace
---@param info lye.WorkspaceFile
---@return lye.Occurrences?
function Workspace:record(info)
	return occurrences.open(info.bytes)
end

--- The text a file's offsets are read against. A file the editor holds is that text; a file on
--- disk is read for the duration of the query.
---@param self lye.Workspace
---@param info lye.WorkspaceFile
---@return string?
function Workspace:text(info)
	local document = self.lye.server.documents and self.lye.server.documents:get(info.uri)
	if document then return document.text end
	local source = fs.read(info.path)
	if type(source) == "string" then return source end
	return nil
end

--- Every method every file declares, by class name. A method declared twice keeps the first
--- spelling; the analysis that reads it has the real signature when the declaration is in the
--- document being analysed.
---@param self lye.Workspace
---@return table<string, table<string, lye.Type>>
function Workspace:methods()
	if self.methods_ then return self.methods_ end
	---@type table<string, table<string, lye.Type>>
	local out = {}
	local added = 0
	for _, info in ipairs(self:files()) do
		for _, method in ipairs(info.methods) do
			if added >= MAX_METHODS then break end
			local owner = method.class or method.owner
			---@type table<string, lye.Type>?
			local fields = out[owner]
			if not fields then
				fields = {}
				out[owner] = fields
			end
			if not fields[method.name] then
				-- The body is not read here, so the callable accepts any arguments and says nothing
				-- about what it returns. The analysis that declares the method replaces this with
				-- the written signature; this entry exists so a reader in another file knows the
				-- name is a field of the class rather than reporting it missing.
				fields[method.name] = methodIndex.signatureOf(method, {})
				added += 1
			end
		end
	end
	self.methods_ = out
	return out
end

--- Every string a `require` is handed, by file.
---@param self lye.Workspace
---@return lye.WorkspaceFile[]
function Workspace:requires()
	local out = {}
	for _, info in ipairs(self:files()) do
		if #info.requires > 0 then out[#out + 1] = info end
	end
	return out
end

--- Forget one file, because its text is about to change or it closed.
---@param self lye.Workspace
---@param uri string
function Workspace:invalidate(uri)
	local held = self.cached[uri]
	if held then
		self.bytes -= held.bytes
		self.cached[uri] = nil
	end
	for index = #self.order, 1, -1 do
		if self.order[index] == uri then table.remove(self.order, index) end
	end
	self.files_ = nil
	self.methods_ = nil
end

--- Forget every file. The declaration index moved, or the workspace root did.
---@param self lye.Workspace
function Workspace:clear()
	self.cached = {}
	self.order = {}
	self.bytes = 0
	self.trimmed = 0
	self.files_ = nil
	self.methods_ = nil
end

Workspace.pathOf = scan.pathOf
Workspace.uriOf = scan.uriOf
Workspace.unquote = scan.unquote

return Workspace
