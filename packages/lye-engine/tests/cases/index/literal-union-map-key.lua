--- workspace: m1
--- file: main.lua
-- A map filled through string keys is a string-keyed map: a named read is one of its keys.
local t = {}
for _, k in ipairs({ "a", "b" }) do
	t[k] = true
end
local a = t.a --? a: boolean
return a
