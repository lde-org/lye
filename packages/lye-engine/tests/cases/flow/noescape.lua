--- workspace: m2
--- file: main.lua
---@type string?
local direct = nil
if direct ~= nil then
	local ok = pcall(function() return direct:upper() end)
end
direct = "s"
---@type string?
local called = nil
if called ~= nil then
	local ok = (function() return called:upper() end)()
end
called = "s"
---@type string?
local sorted = nil
if sorted ~= nil then
	table.sort({}, function(a, b) return sorted:upper() < "z" end)
end
sorted = "s"
---@type string?
local replaced = nil
if replaced ~= nil then
	string.gsub("s", "s", function() return replaced:upper() end)
end
replaced = "s"
---@type string?
local guarded = nil
local function outer()
	if guarded ~= nil then
		local ok = pcall(function() return guarded:upper() end)
	end
end
guarded = "s"
---@param noescape callback fun(...): any
local function frame(callback)
	return callback()
end
---@type string?
local guardedParam = nil
if guardedParam ~= nil then
	local ok = frame(function() return guardedParam:upper() end)
end
guardedParam = "s"
---@type string?
local retained = nil
---@param callback fun(): string
local function on(callback) end
if retained ~= nil then
	on(function() return retained:upper() end) --! error[nil-read]
end
retained = "s"
---@type string?
local value = nil
if value ~= nil then
	value = nil
	local ok = pcall(function() return value:upper() end) --! error[nil-read]
end
value = "s"
return { direct, called, sorted, replaced, outer, frame, on }
