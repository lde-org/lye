--[[
	The semantic token legend and the type-word walk both the walk and the comment carver use.
]]

local TYPE_KIND = require("lye-types.kind").KIND

---@class lye.lsp.TokenLegend
---@field TOKEN_LEGEND { tokenTypes: string[], tokenModifiers: string[] }
---@field KIND_NAME table<integer, string>
---@field TOKEN_TYPE table<string, integer>
---@field TOKEN_MODIFIER table<string, integer>
---@field TYPE_KEYWORD table<string, boolean>
---@field DOC_TAG string
---@field DOC_TAG_NAME string
---@field typeWords fun(text: string, from: integer, stop: integer, visit: fun(start: integer, stop: integer, target: string))

local TOKEN_LEGEND = {
	tokenTypes = {
		"keyword", "string", "number", "comment", "operator", "variable", "function", "parameter",
		"type", "namespace", "class", "property", "method", "regexp",
	},
	tokenModifiers = { "documentation" },
}

local KIND_NAME = {}
for name, kind in pairs(TYPE_KIND) do
	if kind ~= TYPE_KIND.invalid then KIND_NAME[kind] = name end
end

local TOKEN_TYPE = {}
for index, name in ipairs(TOKEN_LEGEND.tokenTypes) do TOKEN_TYPE[name] = index - 1 end

local TOKEN_MODIFIER = {}
for index, name in ipairs(TOKEN_LEGEND.tokenModifiers) do TOKEN_MODIFIER[name] = 2 ^ (index - 1) end

local TYPE_KEYWORD = {
	const = true, fun = true, fn = true, async = true,
	infer = true, extends = true, keyof = true,
	["true"] = true, ["false"] = true, ["nil"] = true,
}

local DOC_TAG = "%-%-%-[ \t]*@"
local DOC_TAG_NAME = "[%a_][%w_]*"

--- Walk the words of a type and hand each to `visit` with the kind it reads as.
---@param text string
---@param from integer
---@param stop integer
---@param visit fun(start: integer, stop: integer, target: string)
local function typeWords(text, from, stop, visit)
	local written = text:sub(from, stop)
	local cursor = 1
	while cursor <= #written do
		local quoteAt = written:find("['\"]", cursor)
		local nameAt = written:find("[%a_]", cursor)
		local numberAt = written:find("%d", cursor)
		local barAt = written:find("|", cursor, true)
		if quoteAt and (not nameAt or quoteAt < nameAt) then
			local quote = written:sub(quoteAt, quoteAt)
			local closeAt = written:find(quote, quoteAt + 1, true) or #written
			visit(from + quoteAt - 1, from + closeAt - 1, "string")
			cursor = closeAt + 1
		elseif nameAt and (not numberAt or nameAt < numberAt) and (not barAt or nameAt < barAt) then
			local _, nameStop = written:find("^[%a_][%w_%.]*", nameAt)
			nameStop = assert(nameStop, "a type name starts at a letter")
			local word = written:sub(nameAt, nameStop)
			visit(from + nameAt - 1, from + nameStop - 1, TYPE_KEYWORD[word] and "keyword" or "type")
			cursor = nameStop + 1
		elseif numberAt and (not barAt or numberAt < barAt) then
			local _, numberStop = written:find("^%d[%w%.]*", numberAt)
			numberStop = assert(numberStop, "a type number starts at a digit")
			visit(from + numberAt - 1, from + numberStop - 1, "number")
			cursor = numberStop + 1
		elseif barAt then
			visit(from + barAt - 1, from + barAt - 1, "operator")
			cursor = barAt + 1
		else
			break
		end
	end
end

---@type lye.lsp.TokenLegend
local legend = {
	TOKEN_LEGEND = TOKEN_LEGEND, KIND_NAME = KIND_NAME, TOKEN_TYPE = TOKEN_TYPE,
	TOKEN_MODIFIER = TOKEN_MODIFIER, TYPE_KEYWORD = TYPE_KEYWORD,
	DOC_TAG = DOC_TAG, DOC_TAG_NAME = DOC_TAG_NAME, typeWords = typeWords,
}
return legend
