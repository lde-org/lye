--[[
	A tiny WebAssembly-like stack machine written entirely in the type system.
	The program is a string literal of space-separated instructions, the stack is a
	cons list of number literals with a depth counter, and locals live in a mapped
	fixed table.

	    lye check tools/type-wasm.lua

	`WasmParsePos` turns a decimal token into a number literal by matching its
	leading digit, `WasmAfterEnd` finds the `end` matching a `loop` or `block`,
	and `WasmRun` dispatches one instruction at a time. Branches use depth 0
	(the innermost `loop` or `block`); other depths return an error marker.
]]

--- Replace one cell of a fixed table through a mapped type.
---@alias WasmSet<Table, Value, Position> { [K in keyof Table]: K extends Position ? Value : Table[K] }

--- Append a value to a tuple.
---@alias WasmAppend<Table, Value> { ...Table, Value }

--- Turn a nonnegative decimal string into a number literal.
---@alias WasmParsePos<Text, Acc = 0> Text extends "" ? Acc : Text extends `0${infer Rest}` ? WasmParsePos<Rest, Acc * 10> : Text extends `1${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 1> : Text extends `2${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 2> : Text extends `3${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 3> : Text extends `4${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 4> : Text extends `5${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 5> : Text extends `6${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 6> : Text extends `7${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 7> : Text extends `8${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 8> : Text extends `9${infer Rest}` ? WasmParsePos<Rest, Acc * 10 + 9> : "bad-number"

--- An integer token: optional leading `-`.
---@alias WasmParseNum<Text> Text extends `-${infer Rest}` ? WasmNeg<WasmParsePos<Rest, 0>> : WasmParsePos<Text, 0>

--- Negate through an alias so the operand is canonicalized before arithmetic.
---@alias WasmNeg<Value> 0 - Value
---@alias WasmAdd<Left, Right> Left + Right
---@alias WasmSub<Left, Right> Left - Right
---@alias WasmMul<Left, Right> Left * Right

--- Signed less-than on number literals. `Text` detects the sign and the two
--- nonnegative cases walk both operands down to zero.
---@alias WasmIsNeg<Value> `${Value}` extends `-${infer _}` ? 1 : 0
---@alias WasmLtPos<Left, Right> Left extends 0 ? WasmPosZeroCase<Right> : Right extends 0 ? 0 : WasmLtPos<Left - 1, Right - 1>
---@alias WasmPosZeroCase<Right> Right extends 0 ? 0 : 1
---@alias WasmLtBothNeg<Left, Right> WasmLtPos<WasmNeg<Right>, WasmNeg<Left>>
---@alias WasmLtSigns<LeftNeg, RightNeg, Left, Right> LeftNeg extends 1 ? RightNeg extends 1 ? WasmLtBothNeg<Left, Right> : 1 : RightNeg extends 1 ? 0 : WasmLtPos<Left, Right>
---@alias WasmLtSigned<Left, Right> WasmLtSigns<WasmIsNeg<Left>, WasmIsNeg<Right>, Left, Right>

--- Stack helpers. A stack is a table `{ Top, Rest }`; depth is tracked separately.
---@alias WasmPush<Stack, Value> { Value, Stack }
---@alias WasmGetLocal<Locals, Index> Locals[Index + 1]
---@alias WasmSetLocal<Locals, Value, Index> WasmSet<Locals, Value, Index + 1>

--- Flatten the top `Depth` cells of a cons stack into a bottom-to-top tuple.
---@alias WasmCollect<Stack, Depth> Depth extends 0 ? {} : WasmAppend<WasmCollect<Stack[2], Depth - 1>, Stack[1]>

--- Control frames are `{ Kind, Rest }`, where `Rest` is the text right after
--- the `loop` or `block` token. `WasmAfterEnd` skips to the matching `end`.
---@alias WasmAfterEnd<Program, Nesting = 0> Program extends "" ? "" : Program extends `block ${infer Rest}` ? WasmAfterEnd<Rest, Nesting + 1> : Program extends `loop ${infer Rest}` ? WasmAfterEnd<Rest, Nesting + 1> : Program extends `end ${infer Rest}` ? Nesting extends 0 ? Rest : WasmAfterEnd<Rest, Nesting - 1> : Program extends `${infer _} ${infer Rest}` ? WasmAfterEnd<Rest, Nesting> : ""

--- Execute one instruction, then recurse on the rest of the program.
---@alias WasmRun<Program, Stack, Locals, Controls, Depth> Program extends "" ? WasmCollect<Stack, Depth> : Program extends `i32.const ${infer N} ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack, WasmParseNum<N>>, Locals, Controls, Depth + 1> : Program extends `i32.add ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack[2][2], WasmAdd<Stack[2][1], Stack[1]>>, Locals, Controls, Depth - 1> : Program extends `i32.sub ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack[2][2], WasmSub<Stack[2][1], Stack[1]>>, Locals, Controls, Depth - 1> : Program extends `i32.mul ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack[2][2], WasmMul<Stack[2][1], Stack[1]>>, Locals, Controls, Depth - 1> : Program extends `i32.eqz ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack[2], Stack[1] extends 0 ? 1 : 0>, Locals, Controls, Depth> : Program extends `i32.lt_s ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack[2][2], WasmLtSigned<Stack[2][1], Stack[1]>>, Locals, Controls, Depth - 1> : Program extends `local.get ${infer N} ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack, WasmGetLocal<Locals, WasmParseNum<N>>>, Locals, Controls, Depth + 1> : Program extends `local.set ${infer N} ${infer Rest}` ? WasmRun<Rest, Stack[2], WasmSetLocal<Locals, Stack[1], WasmParseNum<N>>, Controls, Depth - 1> : Program extends `local.tee ${infer N} ${infer Rest}` ? WasmRun<Rest, Stack, WasmSetLocal<Locals, Stack[1], WasmParseNum<N>>, Controls, Depth> : Program extends `drop ${infer Rest}` ? WasmRun<Rest, Stack[2], Locals, Controls, Depth - 1> : Program extends `select ${infer Rest}` ? WasmRun<Rest, WasmPush<Stack[2][2][2], Stack[1] extends 0 ? Stack[2][1] : Stack[2][2][1]>, Locals, Controls, Depth - 2> : Program extends `br_if 0 ${infer Rest}` ? Stack[1] extends 0 ? WasmRun<Rest, Stack[2], Locals, Controls, Depth - 1> : Controls[1][1] extends "loop" ? WasmRun<Controls[1][2], Stack[2], Locals, Controls, Depth - 1> : WasmRun<`${WasmAfterEnd<Controls[1][2]>}`, Stack[2], Locals, Controls[2], Depth - 1> : Program extends `br_if ${infer _} ${infer _}` ? { "unsupported-branch-depth", Program } : Program extends `br 0 ${infer Rest}` ? Controls[1][1] extends "loop" ? WasmRun<Controls[1][2], Stack, Locals, Controls, Depth> : WasmRun<`${WasmAfterEnd<Controls[1][2]>}`, Stack, Locals, Controls[2], Depth> : Program extends `br ${infer _} ${infer _}` ? { "unsupported-branch-depth", Program } : Program extends `block ${infer Rest}` ? WasmRun<Rest, Stack, Locals, { { "block", Rest }, Controls }, Depth> : Program extends `loop ${infer Rest}` ? WasmRun<Rest, Stack, Locals, { { "loop", Rest }, Controls }, Depth> : Program extends `end ${infer Rest}` ? WasmRun<Rest, Stack, Locals, Controls[2], Depth> : { "unknown", Program }

--- Entry point: pad the program so every instruction ends in a space.
---@alias Wasm<Program> WasmRun<`${Program} `, {}, { 0, 0, 0, 0, 0, 0, 0, 0 }, {}, 0>

---@type Wasm<"i32.const 6 i32.const 7 i32.mul">
local mul
---@type { 42 }
local mulCheck = mul

---@type Wasm<"i32.const 10 i32.const 3 i32.sub">
local sub
---@type { 7 }
local subCheck = sub

---@type Wasm<"i32.const 4 i32.const 5 i32.add">
local add
---@type { 9 }
local addCheck = add

---@type Wasm<"i32.const 5 local.set 0 local.get 0 i32.const 1 i32.add">
local localArith
---@type { 6 }
local localArithCheck = localArith

---@type Wasm<"i32.const 5 local.tee 0 drop local.get 0 i32.const 9 i32.mul">
local tee
---@type { 45 }
local teeCheck = tee

---@type Wasm<"i32.const 1 i32.const 2 i32.const 0 select">
local selectZero
---@type { 2 }
local selectZeroCheck = selectZero

---@type Wasm<"i32.const 1 i32.const 2 i32.const 7 select">
local selectNonZero
---@type { 1 }
local selectNonZeroCheck = selectNonZero

---@type Wasm<"i32.const 2 i32.const 3 i32.lt_s">
local lt
---@type { 1 }
local ltCheck = lt

---@type Wasm<"i32.const 3 i32.const 3 i32.lt_s">
local ltEq
---@type { 0 }
local ltEqCheck = ltEq

---@type Wasm<"i32.const -5 i32.const 3 i32.add">
local negative
---@type { -2 }
local negativeCheck = negative

---@type Wasm<"i32.const 0 i32.eqz i32.const 5 i32.eqz">
local eqz
---@type { 1, 0 }
local eqzCheck = eqz

---@type Wasm<"i32.const -3 i32.const -1 i32.lt_s">
local ltNeg
---@type { 1 }
local ltNegCheck = ltNeg

---@type Wasm<"i32.const -1 i32.const -3 i32.lt_s">
local ltNeg2
---@type { 0 }
local ltNeg2Check = ltNeg2

---@type Wasm<"i32.const 4 i32.const -2 i32.lt_s">
local ltMixed
---@type { 0 }
local ltMixedCheck = ltMixed

---@type Wasm<"block i32.const 7 br_if 0 i32.const 9 drop end i32.const 3">
local blockBreak
---@type { 3 }
local blockBreakCheck = blockBreak

---@type Wasm<"block i32.const 5 br 0 i32.const 9 end">
local blockBr
---@type { 5 }
local blockBrCheck = blockBr

---@type Wasm<"i32.const 5 local.set 0 i32.const 0 local.set 1 loop local.get 1 local.get 0 i32.add local.set 1 local.get 0 i32.const 1 i32.sub local.tee 0 br_if 0 end local.get 1">
local sum
---@type { 15 }
local sumCheck = sum

---@type Wasm<"i32.const 5 local.set 0 i32.const 1 local.set 1 loop local.get 1 local.get 0 i32.mul local.set 1 local.get 0 i32.const 1 i32.sub local.tee 0 br_if 0 end local.get 1">
local factorial
---@type { 120 }
local factorialCheck = factorial

---@type Wasm<"i32.const 0 local.set 0 block loop local.get 0 i32.const 1 i32.add local.tee 0 i32.const 5 i32.lt_s br_if 0 end end local.get 0">
local countToFive
---@type { 5 }
local countToFiveCheck = countToFive

return mulCheck, subCheck, addCheck, localArithCheck, teeCheck, selectZeroCheck, selectNonZeroCheck, ltCheck, ltEqCheck, negativeCheck, eqzCheck, ltNegCheck, ltNeg2Check, ltMixedCheck, blockBreakCheck, blockBrCheck, sumCheck, factorialCheck, countToFiveCheck
