--[[
	Shared request and result types for the body checker.
]]

-- Rule 11: the body checker's entry point raises the trace limits before anything it loads.
require("lye-lexer.jit")

--- The public checker request shape. The checker package exposes these as its contract.
---@class lye.check.Options
---@field path string?
---@field root string?
---@field target lye.Target?
---@field strict boolean?
---@field ffi boolean?
---@field severities table<string, integer|false>?
---@field platform { os: integer, arch: integer }?
---@field deferContextClosure boolean? check a context-typed literal's body when a query needs it
---@field deferClosures boolean? let a call defer a callback body when its return is not read

---@class lye.check.Request
---@field ws lye.sig.Workspace
---@field file lye.FileId
---@field fn integer
---@field ir lye.lower.Body
---@field store lye.types.Store
---@field options lye.check.Options
---@field tree lye.Tree?
---@field upvalueTypes integer[]? enclosing body's type per upvalue at the closure
---@field positivePaths table<integer, boolean>? positive-length paths inherited from the parent, keyed by path key
---@field paramOverride integer[]? contextual parameter types the call site handed an inline literal
---@field openParams integer? a bit for each contextual parameter whose type the call learned from its arguments
---@field signatureOverride integer? callable signature an inline literal is checked against
---@field checkpoints boolean? allow the checker to record resumable snapshots
---@field resume lye.check.Resume? resume from a checkpoint when the prefix matches

---@class lye.check.Resume
---@field checkpoint lye.check.Checkpoint
---@field nodeDelta integer
---@field declDelta integer
---@field bodyDelta integer
---@field log unknown
---@field rawNodeDelta integer
---@field rawDeclDelta integer
---@field rawBodyDelta integer

return {}
