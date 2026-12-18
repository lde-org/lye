--[[
	ANSI colour helpers for the lye command line, mirroring lde's palette and rules so the two
	tools look the same when run side by side. Lye cannot depend on lde's `ansi` packagecleanly
	(it is part of lde itself), so the small palette and the enable rules live here once rather
	than as ad-hoc escape sequences in each command.

	Colour is off unless stdout is a terminal that supports it, so pipes, CI logs and tests stay
	plain. NO_COLOR turns it off even on a terminal; CLICOLOR_FORCE (and FORCE_COLOR) forces it on
	for a caller that wants colour in a log. `--no-color`/`--color` are applied by the report on
	top of this initial decision.
]]

local ffi = require("ffi")

pcall(ffi.cdef, "int isatty(int fd);")

---@class lye.ansi
---@field isTTY boolean
---@field hasColor boolean
local ansi = {}

---@param fd integer
---@return boolean
local function isTTY(fd)
	local ok, result = pcall(function() return ffi.C.isatty(fd) ~= 0 end)
	return ok and result == true
end

ansi.isTTY = isTTY(1)

---@type table<string, string>
local colors = {
	reset = "\27[0m",
	red = "\27[31m",
	green = "\27[32m",
	yellow = "\27[33m",
	orange = "\27[38;5;208m",
	blue = "\27[34m",
	magenta = "\27[35m",
	cyan = "\27[36m",
	white = "\27[37m",
	gray = "\27[90m",
	bold = "\27[1m",
	underline = "\27[4m",
	bg_red = "\27[41m",
	bg_green = "\27[42m",
	bg_yellow = "\27[43m",
	bg_blue = "\27[44m",
	bg_magenta = "\27[45m",
	bg_cyan = "\27[46m",
	bg_white = "\27[47m",
	bg_gray = "\27[100m",
}

local colorEnabled = ansi.isTTY
if colorEnabled and ffi.os ~= "Windows" then
	local term = os.getenv("TERM")
	colorEnabled = term ~= nil and term ~= "dumb"
end
-- A CI log is not a terminal, so it stays plain unless the caller forces colour: lye also writes
-- GitHub workflow annotations there, and escape codes inside them are not wanted.
local noColor = os.getenv("NO_COLOR")
if noColor and noColor ~= "0" then colorEnabled = false end
local forceColor = os.getenv("CLICOLOR_FORCE")
if forceColor and forceColor ~= "0" then colorEnabled = true end
local forceColorEnv = os.getenv("FORCE_COLOR")
if forceColorEnv and forceColorEnv ~= "0" then colorEnabled = true end

if not colorEnabled then
	for key in pairs(colors) do colors[key] = "" end
end

ansi.hasColor = colorEnabled

--- Wrap `text` in the named palette colour. Names are the lde palette keys (`red`, `green`,
--- `yellow`, `cyan`, `gray`, `bold`, ...). With colour off this returns `text` unchanged.
---@param name string
---@param text string
---@return string
function ansi.colorize(name, text)
	local color = colors[name]
	if color == nil then return text end
	local reset = colors.reset or ""
	return color .. text .. reset
end

return ansi
