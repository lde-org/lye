--[[
	The result record: the per-instruction type column, the diagnostic columns, the inferred
	returns and the inline-literal children.

	The checker writes `typeOf` and the diagnostic columns in place. Message text is built only
	when a caller asks for it, in `diag.message`, so the hot path never formats a string.
]]

local ffi = require("ffi")
local diag = require("lye-check.diag")


---@class lye.check.Result
---@field file lye.FileId
---@field fn integer
---@field instrCount integer
---@field typeOf ffi.array<ffi.int32_t> int32 per instruction
---@field captureRow ffi.array<ffi.int32_t>? int32 per instruction: capture row for a CLOSURE, 0 otherwise
---@field captureColumn ffi.array<ffi.int32_t>? int32 per slot: capture column, 0 when the slot is not captured
---@field captureSlot ffi.array<ffi.int32_t>? int32 per capture column: slot
---@field captureFirst ffi.array<ffi.int32_t>? int32 per captured slot: first instruction its binding covers
---@field captureLast ffi.array<ffi.int32_t>? int32 per captured slot: last instruction its binding covers
---@field captureValues ffi.array<ffi.uint32_t>? uint32 capture rows, `captureColumns` words per row
---@field captureColumns integer
---@field captureValueCount integer words in `captureValues`, registered as a type holder
---@field positivePaths table<integer, { rootUp: boolean?, root: integer, fields: integer[] }[]>? paths with a known positive length at each closure
---@field slotEntry ffi.array<ffi.int32_t> int32 narrowed read type per instruction
---@field upWrite ffi.array<ffi.uint32_t> uint32 upvalue an index write evolved, per instruction, 0 otherwise
---@field bindExit table<integer, integer> type a binding's slot holds at its scope-exit instruction
---@field bindExitCount integer number of bindings with a scope-exit snapshot
---@field bindExitMax integer highest binding index written to `bindExit`, its holder length
---@field diagCount integer
---@field dCode ffi.array<ffi.uint8_t>
---@field dSeverity ffi.array<ffi.uint8_t>
---@field dStart ffi.array<ffi.uint32_t>
---@field dStop ffi.array<ffi.uint32_t>
---@field dTag ffi.array<ffi.uint8_t>
---@field dArgs ffi.array<ffi.uint32_t>
---@field returnCount integer -1 = variadic tail
---@field returnTypes integer[]?
---@field implicitReturn boolean? whether the body's implicit fall-off return is reachable
---@field children lye.check.Result[]?
---@field blockReached ffi.array<ffi.uint8_t>? uint8 arrival of each lowered block
---@field overrideParams table<integer, integer[]>? contextual parameter types per inline literal function
---@field openParams table<integer, integer>? per inline literal function, a bit for each contextual parameter whose type the call learned from its arguments
---@field overrideSignature table<integer, integer[]>? callable signature an inline literal is checked against
---@field overrideRevision integer? signature workspace revision the overrides were recorded from
---@field noescapeClosures table<integer, boolean>?
---@field captureCall table<integer, integer>?
---@field captureUpvalues table<integer, { decl: integer, declStart: integer, type: integer }[]>?
---@field nodeTypesStale boolean?
---@field debugLog unknown
---@field store lye.types.Store
---@field text table<integer, string>? tree string id -> text for this body
---@field strings string[]? extra diagnostic strings, addressed by the high bit
---@field reasons table<integer, lye.types.Reason>? structural reasons by diagnostic row
---@field ir lye.lower.Body?
---@field req lye.check.Request?
---@field options lye.check.Options
---@field dCapacity integer
---@field dArgsLength integer
local result = {}

-- A result starts with no diagnostic columns: three bodies in four raise none, and the six columns
-- — six arrays the width of the body's instruction count — are then paid for by nobody. `diag.emit`
-- grows them on the first row; readers only touch them up to `diagCount`. Index 0 is unused, so the
-- empty columns are one-element arrays and every field stays a cdata column.
local EMPTY8 = ffi.new("uint8_t[1]")
local EMPTY32 = ffi.new("uint32_t[1]")

--- Answers `res.message(index)` on first use. A closure per result was one new function object per
--- body on the checker's hot path — a trace abort at this line — and most results never publish a
--- diagnostic at all. The callable carries only the result; the function itself is shared.
---@param message { res: lye.check.Result }
---@param index integer
---@return string
local function messageCall(message, index) return diag.message(message.res, index) end
local MESSAGE_MT = {
	__call = messageCall,
}
--- Answers `res.notes(index)` the same way, a function object per published result at most.
---@param notes { res: lye.check.Result }
---@param index integer
---@return { kind: string, text: string }[]?
local function notesCall(notes, index) return diag.notes(notes.res, index) end
local NOTES_MT = {
	__call = notesCall,
}
---@param res lye.check.Result
---@param key string
---@return unknown
local function resultIndex(res, key)
	if key ~= "message" and key ~= "notes" then return nil end
	local callable = setmetatable({ res = res }, key == "message" and MESSAGE_MT or NOTES_MT)
	rawset(res, key, callable)
	return callable
end
local RESULT_MT = {
	__index = resultIndex,
}

---@param req lye.check.Request
---@param instrCount integer
---@param capacity integer the caller's diagnostic estimate, no longer preallocated
---@return lye.check.Result
function result.new(req, instrCount, capacity)
	local _ = capacity
	local res = {
		file = req.file,
		fn = req.fn,
		instrCount = instrCount,
		typeOf = ffi.new("int32_t[?]", instrCount + 2),
		upWrite = ffi.new("uint32_t[?]", instrCount + 2),
		bindExit = {},
		bindExitCount = 0,
		bindExitMax = 0,
		slotEntry = nil,
		diagCount = 0,
		dCode = EMPTY8,
		dSeverity = EMPTY8,
		dStart = EMPTY32,
		dStop = EMPTY32,
		dTag = EMPTY8,
		dArgs = EMPTY32,
		returnCount = 0,
		returnTypes = {},
		children = {},
		store = req.store,
		text = req.ir.text or {},
		strings = {},
		ir = req.ir,
		req = req,
		options = req.options,
		dCapacity = 0,
		dArgsLength = 1,
	} --[[@as lye.check.Result]]
	res.slotEntry = res.typeOf
	-- A capture query reads the signature workspace from the parent result after the check
	-- finished; keep the request's workspace beside the columns so it does not have to retain the
	-- whole request just for that field.
	res.ws = req.ws
	return setmetatable(res, RESULT_MT)
end

---@param res lye.check.Result
---@param instruction integer
---@return integer
function result.typeOfAt(res, instruction)
	return res.typeOf[instruction]
end

---@param res lye.check.Result
---@param instruction integer
---@return integer
function result.slotEntryAt(res, instruction)
	return res.slotEntry[instruction]
end

---@param res lye.check.Result
---@param node integer
---@return integer
function result.typeAtNode(res, node)
	if node <= 0 then return 0 end
	local ir = res.ir
	if ir == nil then return 0 end
	local index = node - ir.nodeFirst + 1
	if index < 1 or index > ir.nodeCount then return 0 end
	local instruction = ir.instrOfNode[index]
	if instruction == 0 then return 0 end
	return res.typeOf[instruction]
end

---@param res lye.check.Result
---@param index integer
---@return string
function result.message(res, index)
	return diag.message(res, index)
end

return result
