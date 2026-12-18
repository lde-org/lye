--[[
	Process-global names for the IR.

	The parser numbers strings in first-occurrence order in the file, deliberately equal to a cold
	parse. An edit before a function therefore permutes every later string id, and the IR stores
	those ids (global/field/operator/annotation/constant names, fact fields and names). A retained
	body's columns and checkpoints would then name other texts. Lowering interns every name here
	instead and writes this id, so an id is a function of the text, not of the edit history.

	The table doubles as `body.text`, which the checker and dump read. `reset` is called only when
	the last document closes (`lower.resetState`); a body must not outlive that call.
]]

local names = { text = {}, ids = {} }

---@param text string
---@return integer
function names.id(text)
	local held = names.ids[text]
	if held ~= nil then return held end
	local id = #names.text + 1
	names.text[id] = text
	names.ids[text] = id
	return id
end

---@return nil
function names.reset()
	names.text = {}
	names.ids = {}
end

return names
