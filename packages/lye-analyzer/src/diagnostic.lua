--[[
	One finding, in the shape every pass reports in.
]]

local diagnostic = {}

--- The message every `unsafe-any` finding carries. `any` is assignable everywhere, so the use
--- itself is the problem: the rule reports uses, not the written annotation (`no-any` does that).
--- It is off unless a workspace names a severity for it in `lye.json`.
diagnostic.UNSAFE_ANY = "uses a value of type `any`; narrow it or give it a type"

---@param self lye.analyzer.Result
---@param message string
---@param start integer
---@param stop integer
---@param severity integer? 1 error, 2 warning, 3 hint
---@param code string? the stable name a directive or a policy can name
function diagnostic.add(self, message, start, stop, severity, code)
	local list = self.diagnostics
	list[#list + 1] = {
		message = message, start = start, stop = stop, severity = severity or 1, code = code,
	}
end

return diagnostic
