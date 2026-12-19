--[[
	The closed numeric vocabulary of the lowered IR: instruction ops, block flags, edge kinds,
	fact kinds and the packed encodings the checker reads.

	Every branch in the lowering engine and in the checker is a comparison on one of these
	numbers, so a consumer reads the names here and never compares strings on a hot path.
]]

---@opaque lye.SlotId integer

local ops = {}

--- Instruction opcodes.
ops.OP_CONST = 1
ops.OP_MOVE = 2
ops.OP_GETLOCAL = 3
ops.OP_SETLOCAL = 4
ops.OP_GETUPVALUE = 5
ops.OP_SETUPVALUE = 6
ops.OP_GETGLOBAL = 7
ops.OP_SETGLOBAL = 8
ops.OP_GETFIELD = 9
ops.OP_SETFIELD = 10
ops.OP_GETINDEX = 11
ops.OP_SETINDEX = 12
ops.OP_SELF = 13
ops.OP_CALL = 14
ops.OP_CALLM = 15
ops.OP_VARARG = 16
ops.OP_RETURN = 17
ops.OP_NEWTABLE = 18
ops.OP_TABLEELEM = 19
ops.OP_TABLENAME = 20
ops.OP_TABLEKEY = 21
ops.OP_CLOSURE = 22
ops.OP_ARITH = 23
ops.OP_COMPARE = 24
ops.OP_UNARY = 25
ops.OP_BRANCH = 26
ops.OP_JUMP = 27
ops.OP_FORINIT = 28
ops.OP_FORSTEP = 29
ops.OP_GITER = 30
ops.OP_LIST = 32
ops.OP_INVALIDATE = 33

ops.OP_NAMES = {
	[ops.OP_CONST] = "CONST",
	[ops.OP_MOVE] = "MOVE",
	[ops.OP_GETLOCAL] = "GETLOCAL",
	[ops.OP_SETLOCAL] = "SETLOCAL",
	[ops.OP_GETUPVALUE] = "GETUPVALUE",
	[ops.OP_SETUPVALUE] = "SETUPVALUE",
	[ops.OP_GETGLOBAL] = "GETGLOBAL",
	[ops.OP_SETGLOBAL] = "SETGLOBAL",
	[ops.OP_GETFIELD] = "GETFIELD",
	[ops.OP_SETFIELD] = "SETFIELD",
	[ops.OP_GETINDEX] = "GETINDEX",
	[ops.OP_SETINDEX] = "SETINDEX",
	[ops.OP_SELF] = "SELF",
	[ops.OP_CALL] = "CALL",
	[ops.OP_CALLM] = "CALLM",
	[ops.OP_VARARG] = "VARARG",
	[ops.OP_RETURN] = "RETURN",
	[ops.OP_NEWTABLE] = "NEWTABLE",
	[ops.OP_TABLEELEM] = "TABLEELEM",
	[ops.OP_TABLENAME] = "TABLENAME",
	[ops.OP_TABLEKEY] = "TABLEKEY",
	[ops.OP_CLOSURE] = "CLOSURE",
	[ops.OP_ARITH] = "ARITH",
	[ops.OP_COMPARE] = "COMPARE",
	[ops.OP_UNARY] = "UNARY",
	[ops.OP_BRANCH] = "BRANCH",
	[ops.OP_JUMP] = "JUMP",
	[ops.OP_FORINIT] = "FORINIT",
	[ops.OP_FORSTEP] = "FORSTEP",
	[ops.OP_GITER] = "GITER",
	[ops.OP_LIST] = "LIST",
	[ops.OP_INVALIDATE] = "INVALIDATE",
}

-- Constant kinds.
ops.K_NIL = 1
ops.K_TRUE = 2
ops.K_FALSE = 3
ops.K_NUMBER = 4
ops.K_STRING = 5
ops.K_RAW = 6

ops.CONSTANT_NAMES = {
	[ops.K_NIL] = "nil",
	[ops.K_TRUE] = "true",
	[ops.K_FALSE] = "false",
	[ops.K_NUMBER] = "number",
	[ops.K_STRING] = "string",
	[ops.K_RAW] = "raw",
}

-- Block flags.
ops.BLOCK_ENV = 1
ops.BLOCK_LOOP_HEADER = 2
ops.BLOCK_JOIN = 4
ops.BLOCK_UNREACHABLE_BY_CONST = 8

-- Edge kinds.
ops.EK_FALL = 1
ops.EK_TRUE = 2
ops.EK_FALSE = 3
ops.EK_JUMP = 4
ops.EK_BACK = 5
ops.EK_BREAK = 7

ops.EDGE_NAMES = {
	[ops.EK_FALL] = "fall",
	[ops.EK_TRUE] = "true",
	[ops.EK_FALSE] = "false",
	[ops.EK_JUMP] = "jump",
	[ops.EK_BACK] = "back",
	[ops.EK_BREAK] = "break",
}

-- Fact kinds.
ops.F_TRUTHY = 1
ops.F_FALSY = 2
ops.F_FIELD_TRUTHY = 3
ops.F_FIELD_FALSY = 4
ops.F_NIL = 5
ops.F_NONNIL = 6
ops.F_TYPEIS = 7
ops.F_NOTTYPE = 8
ops.F_EQLIT = 9
ops.F_NELIT = 10
ops.F_FIELDEQ = 11
ops.F_FIELDNE = 12
ops.F_PREDICATE = 13
ops.F_PLATFORM = 14
ops.F_LOOPEXIT = 15
ops.F_UPTRUTHY = 16
ops.F_UPFALSY = 17
ops.F_UPNONNIL = 18
-- `getmetatable(v) == Class`: `slot` is the subject, `value` the class table's body slot, `aux`
-- its upvalue ordinal when the class table is a capture.
ops.F_METAIS = 19

ops.FACT_NAMES = {
	[ops.F_TRUTHY] = "truthy",
	[ops.F_FALSY] = "falsy",
	[ops.F_FIELD_TRUTHY] = "fieldtruthy",
	[ops.F_FIELD_FALSY] = "fieldfalsy",
	[ops.F_NIL] = "eqnil",
	[ops.F_NONNIL] = "nenil",
	[ops.F_TYPEIS] = "typeeq",
	[ops.F_NOTTYPE] = "typene",
	[ops.F_EQLIT] = "literal",
	[ops.F_NELIT] = "neliteral",
	[ops.F_FIELDEQ] = "fieldeq",
	[ops.F_FIELDNE] = "fieldne",
	[ops.F_PREDICATE] = "pred",
	[ops.F_PLATFORM] = "platform",
	[ops.F_LOOPEXIT] = "loopexit",
	[ops.F_UPTRUTHY] = "uptruthy",
	[ops.F_UPFALSY] = "upfalsy",
	[ops.F_UPNONNIL] = "upnonnil",
	[ops.F_METAIS] = "metaeq",
}

-- Operand-list entries. A plain entry is a slot. The two high bits say the entry expands a
-- vararg or the multiple results of the instruction whose first result is that slot.
ops.ENTRY_MULTI = 0x80000000
ops.ENTRY_VARARG = 0x40000000
ops.ENTRY_MASK = 0x3FFFFFFF

-- A list word is `start * 256 + length`. A list longer than 255 entries uses the high bit and
-- an index into the body's overflow lists; the corpus never reaches that path.
ops.LIST_LENGTH_MASK = 255
ops.LIST_OVERFLOW = 0x80000000

-- A CALL/CALLM `argMap` is another operand list, parallel to the argument list: two entries per
-- argument, its tree node id and its position. The position is the parameter position, so a
-- method call starts with the receiver at 1 and its written arguments at 2. A vararg or
-- multi-value argument contributes one pair, at the position where its expansion starts.

-- Instruction flags (`instrFlags`). `INSTR_SAFE` marks a GETFIELD/GETINDEX/CALL/CALLM produced
-- by safe navigation (`a?.b`, `a?:m()`); its nil guard is already an explicit BRANCH in the CFG.
ops.INSTR_SAFE = 1
-- `INSTR_JOINSEED` marks the `MOVE result <- left` that seeds an `and`/`or` value: the other arm
-- writes the same slot, so the checker must not treat it as a plain copy of the left operand.
ops.INSTR_JOINSEED = 2
-- An index write whose path pseudo-slots are invalidated immediately after it (the lowered
-- OP_INVALIDATE list); the checker fills those slots with the written value.
ops.INSTR_INDEX_WRITE = 4

-- Slot flags.
ops.SLOT_PARAM = 1
ops.SLOT_CONST = 2
ops.SLOT_LOOP = 8
ops.SLOT_TEMP = 16
ops.SLOT_CAPTURED = 32
ops.SLOT_FIELDREF = 64
ops.SLOT_FIELDUP = 128
-- A pseudo-slot whose value can cross a basic block: the staging slots of a statement whose
-- sub-expressions branch, and the internals of a `for` header. It joins the checker's persistent
-- environment like a local does; unlike a TEMP, it may be read in a later block.
ops.SLOT_JOINTEMP = 256
-- An index path pseudo-slot: `slotFieldBase` is the base slot and `slotFieldName` is the key
-- tag (a local slot, upvalue ordinal, literal value hash or expression node), not a name id.
ops.SLOT_INDEXREF = 512

-- Upvalue flags.
ops.UP_READ = 1
ops.UP_WRITE = 2

-- Closure `b` flags: bit 0 is a call argument, bits 1-8 its position.
ops.CLOSURE_CALL_ARG = 1
ops.CLOSURE_ARG_SHIFT = 1

-- Call `c`: resultCount * 4 + method bit + statement bit.
ops.CALL_METHOD = 1
ops.CALL_STATEMENT = 2
ops.CALL_COUNT_SHIFT = 2

-- NEWTABLE `c`: the literal is passed to `setmetatable` as argument 2.
ops.TABLE_METATABLE = 1

-- Resolution outcomes for a name.
ops.R_LOCAL = 1
ops.R_UPVALUE = 2
ops.R_GLOBAL = 3

return ops
