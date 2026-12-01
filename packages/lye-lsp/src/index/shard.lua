--[[
	The record file one shard writes and its parent reads back: the same serializer the cache
	uses, and a reader that accepts only the shard it handed out.
]]

local fs = require("fs")
local serial = require("lye-doc.serial")
local cache = require("lye-lsp.cache")

local shard = {}

--- Where a forked shard writes its records: the cache's own directory when there is one, a
--- temporary one when `LYE_CACHE=off`, so a run that keeps no cache leaves nothing behind.
function shard.recordDirectory()
	local dir
	if cache.enabled() then
		dir = cache.root() .. "/index-records"
	else
		dir = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "") .. "/lye-index-records"
	end
	fs.mkdirAll(dir)
	return dir
end

--- One shard's records in one file, written by the same serialiser the cache uses. The paths the
--- shard was handed travel with them, so a parent can tell a short record from a file that could
--- not be read.
---@param slice lye.parallel.Slice
---@param files table<string, lye.lsp.IndexFile>
---@param reads integer
function shard.writeShard(slice, files, reads)
	local text = serial.write({ files = files, paths = slice.files, reads = reads })
	if not text then return false end
	return cache.writeWhole(slice.out, text)
end

--- Read and validate one shard's records. Anything that is not exactly the shard that was handed
--- out — missing, truncated, of another shape or about other files — is no record at all.
---@param slice lye.parallel.Slice
---@return { files: table<string, lye.lsp.IndexFile>, reads: integer }?
function shard.readShard(slice)
	local text = fs.read(slice.out)
	os.remove(slice.out)
	if type(text) ~= "string" then return nil end
	local isOk, value = pcall(serial.read, text)
	if not isOk or type(value) ~= "table" or type(value.files) ~= "table" then return nil end
	local listed = value.paths
	if type(listed) ~= "table" or #listed ~= #slice.files then return nil end
	for index, path in ipairs(slice.files) do
		if listed[index] ~= path then return nil end
	end
	for path, record in pairs(value.files) do
		if type(path) ~= "string" or type(record) ~= "table" or type(record.hash) ~= "string" then
			return nil
		end
	end
	return value
end

return shard
