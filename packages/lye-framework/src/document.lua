

local position = require("lye-framework.position")
local Uri = require("lye-resolve.uri")

---@class lye.framework.Position
---@field line integer zero-based, as the protocol counts lines
---@field character integer zero-based, in the encoding the client negotiated

---@class lye.framework.Range
---@field start lye.framework.Position
---@field ["end"] lye.framework.Position

---@class lye.framework.Document
---@field uri string
---@field text string
---@field version integer?
---@field lineIndex lye.framework.LineIndex
local Document = {}
Document.__index = Document

---@class lye.framework.Change
---@field range lye.framework.Range?
---@field text string

---@param uri string
---@param text string
---@param version integer?
function Document.new(uri, text, version)
	return setmetatable({ uri = uri, text = text, version = version, lineIndex = position.buildLineIndex(text) }, Document)
end

---@param self lye.framework.Document
---@param text string
---@param version integer?
function Document:setText(text, version)
	self.text = text
	self.version = version
	self.lineIndex = position.buildLineIndex(text)
end

---@param self lye.framework.Document
---@param change lye.framework.Change
---@param encoding string
function Document:applyChange(change, encoding)
	if not change then return end

	local range = change.range
	if not range then
		self:setText(change.text or "", self.version)
		return
	end

	-- The index is the one this text was built with: a range is written in the text as it stands,
	-- and `setText` rebuilds the index for the text that replaces it. Rebuilding here as well made
	-- a keystroke scan the document twice more than it had to.
	local from = position.toOffset(
		self.text, self.lineIndex, range.start.line, range.start.character, encoding
	)
	local to = position.toOffset(
		self.text, self.lineIndex, range["end"].line, range["end"].character, encoding
	)
	if to < from then from, to = to, from end

	local inserted = change.text or ""
	local removed = self.text:sub(from, to - 1)
	local newText = self.text:sub(1, from - 1) .. inserted .. self.text:sub(to)
	local index = self.lineIndex
	-- A change that stays on one line keeps every later line start and only moves it by the length
	-- difference. A CRLF pair split by the change is not one line: `\r` before the edit or a line
	-- break at its end means the terminator itself moved, so the whole index is read again.
	local before = from > 1 and self.text:byte(from - 1) or nil
	local after = self.text:byte(to)
	if not removed:find("[\r\n]") and not inserted:find("[\r\n]")
		and before ~= 13 and after ~= 10 and after ~= 13 then
		local line = position.lineAt(index, from) + 1
		local delta = #inserted - #removed
		local oldStarts = index.starts
		---@type integer[]
		local starts = {}
		for position = 1, line do starts[position] = oldStarts[position] end
		for position = line + 1, #oldStarts do starts[position] = oldStarts[position] + delta end
		-- The index is immutable: a reader may still hold the one this text was built with.
		local wide
		if index.wide ~= nil then
			wide = {}
			for number in pairs(index.wide) do wide[number] = true end
		end
		local isWide = false
		for position = starts[line], (starts[line + 1] or (#newText + 1)) - 1 do
			if newText:byte(position) >= 0x80 then isWide = true; break end
		end
		if isWide then
			wide = wide or {}
			wide[line] = true
		elseif wide ~= nil then
			wide[line] = nil
		end
		self.text = newText
		self.lineIndex = { starts = starts, length = #newText, wide = wide }
		return
	end
	self:setText(newText, self.version)
end

---@class lye.framework.DocumentStore
---@field byUri table<string, lye.framework.Document>
---@field byPath table<string, lye.framework.Document> keyed by `Uri.pathKey`, not by the URI string
local DocumentStore = {}
DocumentStore.__index = DocumentStore

---@return lye.framework.DocumentStore
function DocumentStore.new()
	return setmetatable({ byUri = {}, byPath = {} }, DocumentStore)
end

---@param self lye.framework.DocumentStore
---@param uri string
---@param text string
---@param version integer?
---@return lye.framework.Document
function DocumentStore:open(uri, text, version)
	local document = Document.new(uri, text, version)
	self.byUri[uri] = document
	self.byPath[Uri.pathKey(uri)] = document
	return document
end

---@param self lye.framework.DocumentStore
---@param uri string
---@return lye.framework.Document?
function DocumentStore:get(uri)
	return self.byUri[uri]
end

--- The URI to publish or point at for a path: the one the client opened it with, when it is open,
--- and otherwise the form `Uri.fromPath` builds. A client keys a document by the string it sent,
--- and need not escape a path the way `Uri.fromPath` does; a publication under another spelling
--- is a second document to it.
---@param self lye.framework.DocumentStore
---@param path string a path or a URI
---@return string
function DocumentStore:uriFor(path)
	local document = self.byPath[Uri.pathKey(path)]
	if document then return document.uri end
	return Uri.fromPath(path)
end

---@param self lye.framework.DocumentStore
---@param uri string
---@return nil
function DocumentStore:close(uri)
	local document = self.byUri[uri]
	if document then self.byPath[Uri.pathKey(document.uri)] = nil end
	self.byUri[uri] = nil
end

---@param uri string
---@param version integer?
---@param changes lye.framework.Change[]
---@param encoding string
---@param self lye.framework.DocumentStore
---@return lye.framework.Document?
function DocumentStore:change(uri, version, changes, encoding)
	local document = self.byUri[uri]
	if not document then return nil end

	document.version = version
	for _, change in ipairs(changes) do
		document:applyChange(change, encoding)
	end
	return document
end

return DocumentStore
