--# strict
--# severity no-any=hint,unsafe-any=hint
--# hide plain-table,opaque-cdata,untyped-param
---@class AccentState
---@field h number
---@field s number
---@field v number
---@field draft AccentDraft?
---@class AccentDraft
---@field h number
---@field s number
---@field v number
---@class Overlay<V>
---@field state V
---@field view string
---@param overlay Overlay<AccentState>
local function view(overlay)
	local state = overlay.state
	local h, s, v = state.h, state.s, state.v
	local draft = state.draft
	if draft == nil then
		draft = { h = h, s = s, v = v }
		state.draft = draft
	end
	local redraw = function()
		draft.h = h
		draft.s = s
		draft.v = v
		return h + s + v + draft.h + draft.s + draft.v
	end
	return redraw, state, overlay
end
return view
