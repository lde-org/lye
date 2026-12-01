--[[
	Format strings, coloured as what they are.

	A literal handed to `string.format`, `string.pack`, `string.unpack`, `string.packsize` or
	`os.date` is not text: `"%d/%s"` holds two conversions and a reader wants them marked rather than
	spelled. Which argument of which function is interpreted that way is a property of the library
	rather than of Lua, so it lives here instead of in the server.
]]

local cdef = require("lye-cdef")
local ast = require("lye-parser.ast")

local KIND, FLAG = ast.KIND, ast.FLAG

local formats = {}

--- A conversion in a format string: `%d`, `%.2f`, `%%`, with the flags and the width a reader may
--- write between the `%` and the letter.
local SPECIFIER = "^%%[-+ #0]*%d*%.?%d*[cdiouxXeEfgGqs%%]"

--- Which argument of which function is a format: all of them write it first, so a dotted call and
--- a method call differ only in where the subject sits.
---@type table<string, integer>
local FORMAT_ARGUMENT = {
	["string.format"] = 1,
	["string.pack"] = 1,
	["string.unpack"] = 1,
	["string.packsize"] = 1,
	["os.date"] = 1,
}

--- The conversions of a format string.
---@param content string the text between the delimiters
---@return { start: integer, stop: integer }[] offsets into the content, 1-based
local function conversions(content)
	local marks = {}
	local at = 1
	while true do
		local percent = content:find("%", at, true)
		if not percent then break end
		local spec = content:match(SPECIFIER, percent)
		if type(spec) == "string" then
			marks[#marks + 1] = { start = percent, stop = percent + #spec - 1 }
			at = percent + #spec
		else
			at = percent + 1
		end
	end
	return marks
end

---@param context lye.plugin.TokenContext
---@return lye.plugin.Span[]
function formats.tokens(context)
	local text, parsed, map = context.text, context.parsed, context.map
	local spans = {}
	-- The calls of the document, from the index the parser keeps: a plugin is asked about
	-- the same document on every keystroke, and walking every node to find a call is the walk
	-- this one is over.
	for at = 1, parsed:kindCount(KIND.call) do
		local node = parsed:kindAt(KIND.call, at)
		if parsed:argCount(node) >= 1 then
			local target = parsed:target(node)
			local field = parsed:field(node) or (target and parsed:field(target))
			-- Who the field belongs to, as it is written where a namespace is named — the
			-- definitions call the `string` table's class `stringlib`, so a dotted call is read by
			-- the name in the source — and by the receiver's own type for a method call.
			local owner
			if field then
				if parsed:is(node, FLAG.METHOD) then
					if target then owner = context.ownerOf(context.typeOf(target)) end
				else
					local base = target and parsed:target(target)
					owner = base and parsed:callee(base)
				end
			end
			local index = field and owner and FORMAT_ARGUMENT[owner .. "." .. field]
			-- The format of a method call is the receiver — `("%d"):format(1)` — and of a dotted
			-- one it is the first argument.
			local argument = index and parsed:argAt(node, index)
			local from = argument and parsed:kind(argument) == KIND.string
				and cdef.textStart(text, parsed:start(argument), parsed:stop(argument))
			-- Only where the literal reads as it was written: an escape inside it moves every offset
			-- after it, and marking the wrong bytes is worse than marking none.
			if from then
				local value = parsed:value(argument)
				if type(value) == "string" then
					local plain = text:sub(from, parsed:stop(argument) - 1) == value
					if plain then
						for _, mark in ipairs(conversions(value)) do
							local first, last = from + mark.start - 1, from + mark.stop - 1
							local newline = text:find("\n", first, true)
							local sameLine = not newline or newline > last
							if sameLine and not map:rangeIsWritten(first, last) then
								local firstByte, stop = map:toOriginalRange(first, last)
								spans[#spans + 1] = { from = firstByte, to = stop, type = "regexp" }
							end
						end
					end
				end
			end
		end
	end
	return spans
end

return formats
