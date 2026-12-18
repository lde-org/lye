--[[
	Merging the walk's spans with a plugin's, in the editor's own offsets: a plugin's span replaces
	the walk's inside it, and the result is sorted by position.
]]

local sourceMap = require("lye-lsp.language.source_map")
local tokensLegend = require("lye-lsp.language.tokens_legend")
local tokensSpans = require("lye-lsp.language.tokens_spans")

local tokenMerge = {}

---@param spans (integer|string)[]
---@param asked lye.plugin.Span[]
---@param view lye.View
---@return (integer|string)[] flat
---@return integer total
function tokenMerge.merge(spans, asked, view)
	-- Every span in the editor's own offsets, in order, with what a plugin coloured cut out of what
	-- the walk found: a `%d` inside a string is a conversion, and the string is written around it.
	-- Flat from the start, because this list is the other half of what a colour cache holds.
	---@type (integer|string)[]
	local flat = {}
	local total = 0
	if view.map:isEmpty() then
		-- The walk's offsets are already the editor's: plugin spans are the only thing that can
		-- cut them, and that overlay is merged in one pass over both lists.
		flat, total = tokensSpans.overlaySpans(spans, asked, #view.source)
	else
		---@type table<integer, string>
		local askedKind = {}
		---@type table<integer, integer>
		local askedMods = {}
		for _, span in ipairs(asked) do
			local from, to, kind = span.from, span.to, span.type
			if type(from) == "number" and type(to) == "number" and tokensLegend.TOKEN_TYPE[kind] and to >= from then
				for at = math.max(from, 1), math.min(to, #view.source) do
					askedKind[at] = kind
					askedMods[at] = span.modifiers or 0
				end
			end
		end
		---@type (integer|string)[]
		local pieces = {}
		local pieceCount = 0
		---@param from integer
		---@param to integer
		---@param kind string
		---@param modifiers integer?
		local function collect(from, to, kind, modifiers)
			if from > to then return end
			pieceCount += 4
			pieces[pieceCount - 3], pieces[pieceCount - 2] = from, to
			pieces[pieceCount - 1], pieces[pieceCount] = kind, modifiers or 0
		end
		for index = 1, #spans, 4 do
			local spanFrom = spans[index] --[[@as integer]]
			local spanTo = spans[index + 1] --[[@as integer]]
			local spanKind = spans[index + 2] --[[@as string]]
			local spanMods = spans[index + 3] --[[@as integer]]
			-- What lye read out of the text a plugin wrote has nowhere to be pointed at: `---@type
			-- number` exists in the lowered text, not in the line the reader wrote.
			if not view.map:rangeIsWritten(spanFrom, spanTo) then
				local from, to = sourceMap.originalRange(view.map, spanFrom, spanTo)
				local at = from
				while at <= to do
					local asked = askedKind[at]
					local kind = asked or spanKind
					local modifiers = asked and askedMods[at] or spanMods
					local stop = at
					while stop < to do
						local nextAsked = askedKind[stop + 1]
						if (nextAsked or spanKind) ~= kind
						or ((nextAsked and askedMods[stop + 1] or spanMods) ~= modifiers) then
							break
						end
						stop += 1
					end
					-- A span a plugin covers is the plugin's: the walk writes up to it and carries on
					-- after it, and the plugin's own span is written from its own list below.
					if not asked then collect(at, stop, kind, modifiers) end
					at = stop + 1
				end
			end
		end
		for _, span in ipairs(asked) do
			if tokensLegend.TOKEN_TYPE[span.type] and type(span.from) == "number" and type(span.to) == "number" then
				collect(math.max(span.from, 1), math.min(span.to, #view.source), span.type, span.modifiers)
			end
		end

		-- Sorting the flat list in place would need an order over four fields; sorting the positions
		-- of its spans is one small array and keeps the spans themselves flat.
		---@type integer[]
		local order = {}
		total = pieceCount / 4
		for index = 1, total do order[index] = index end
		table.sort(order, function(left, right)
			local leftAt, rightAt = (left - 1) * 4, (right - 1) * 4
			local leftFrom = pieces[leftAt + 1] --[[@as integer]]
			local rightFrom = pieces[rightAt + 1] --[[@as integer]]
			if leftFrom ~= rightFrom then return leftFrom < rightFrom end
			local leftTo = pieces[leftAt + 2] --[[@as integer]]
			local rightTo = pieces[rightAt + 2] --[[@as integer]]
			return leftTo > rightTo
		end)
		flat = {}
		for index = 1, total do
			local fromAt, toAt = (assert(order[index]) - 1) * 4, (index - 1) * 4
			flat[toAt + 1], flat[toAt + 2] = pieces[fromAt + 1], pieces[fromAt + 2]
			flat[toAt + 3], flat[toAt + 4] = pieces[fromAt + 3], pieces[fromAt + 4]
		end
	end

	return flat, total
end

return tokenMerge
