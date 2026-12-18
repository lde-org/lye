local function basename(s)
	return string.match(s, "([^/\\]+)$") or ""
end
---@param s string
local function methodMatch(s)
	return s:match("([^/\\]+)$") or ""
end
local function pair(s)
	return string.match(s, "(%a+)=(%a+)")
end
return { basename = basename, methodMatch = methodMatch, pair = pair }
--? export: { basename: fn(any) -> string, methodMatch: fn(string) -> string, pair: fn(any) -> string? }
