# lye: type solver issues

Audit of the type solver as of `1825d60` plus the uncommitted `argumentAt` cast change.
Scope is result correctness: wrong types, false positives, false negatives. Performance and
memory are covered only where something is clearly out of line (section 7).

Every item is tagged:

- **observed**: reproduced against the working tree; the snippet and the output are real.
- **read**: found by reading the code and not reproduced through the analyzer.

The analyzer test suite passes (253/253), so none of this is covered by a test today.

## How the solver works

`lye` is a LuaJIT language server. The solver is `packages/lye-analyzer` on top of the type
algebra in `packages/lye-doc/src/type.lua`.

| Piece | File | Role |
|---|---|---|
| Type algebra | `lye-doc/src/type.lua` | `union`, `combine`, `fits`/`satisfies`, narrowing primitives, operators, parse, display |
| Expression typing | `lye-analyzer/src/infer.lua` | `of(ctx, idx)`: type of one node, cached per node index |
| Variable typing | `lye-analyzer/src/typing.lua` | `typeAll`, `inferParameters`, `contextualize`, return inference |
| Flow facts | `lye-analyzer/src/narrow.lua` | reads conditions into `Narrowing` facts with a byte span, attached to scopes |
| Driver, `typeAt`, call checks | `lye-analyzer/src/init.lua` | scopes, rounds, `typeAt`, `fieldTypeAt`, `checkCalls` |
| Other checks | `lye-analyzer/src/checks.lua` | arithmetic, nil reads, missing fields, unknown uses |

The model, in four rules:

1. A variable has no single type. `typeAt(variable, offset)` rebuilds it for each read: the
   declared type, or the union of the initializer and every assignment written above `offset`.
2. "Above" is byte order, not control flow. There is no CFG and no join at the end of a branch.
3. Narrowing is a list of facts per scope. A fact holds over a byte span and is applied on top
   of rule 1.
4. Unknowns are `{ variant = "unknown", isMutable = true }` placeholders that are promoted *in
   place* when something learns their type. Typing runs a fixed number of rounds (not a
   fixpoint): `typeVariables`, `inferParameters`, `contextualize` up to 4 times, `callsChanged`
   up to 2 times (`init.lua:4103-4140`).

Most of the wrong results below come from rules 2 and 4, and from two places where a name's
type is kept (the `infer` node cache and `typeAt`).

## Where to focus

| # | Area | Why first | Items |
|---|---|---|---|
| 1 | `fits` soundness | Wrong answers in the one function every check depends on; small, local fixes | 1.1, 1.2, 1.3 |
| 2 | Flow model | False negatives on the most common nil bugs, wrong hover types | 2.1, 2.2, 2.3, 2.4 |
| 3 | Unannotated code | Errors (severity 1) on correct, idiomatic Lua | 3.1, 3.2, 3.3, 3.4 |
| 4 | Multiple values | Second and later values silently become `nil` | 4.1 |
| 5 | Missing checks | Arity, missing return, non-arithmetic operators, optional operands | 5.x |
| 6 | Quadratic `typeAt` / `fieldTypeAt` | Only clear performance defect | 7.1 |

## 1. `fits` / `satisfies` (`lye-doc/src/type.lua`)

### 1.1 A pair that already failed is answered `true` the second time — observed

`fits` keeps a `seen[type][constraint]` set to stop on recursive types (`type.lua:1078-1084`).
The entry is never cleared and does not record the answer, so it is a "visited" set and not an
"in progress" set. The first time a pair is asked it is compared; any later ask of the same
two tables in the same `satisfies` call returns `true`, whatever the first answer was.

A resolved class is one shared table, so this fires whenever a union constraint mentions the
same class twice:

```lua
---@class Vec
---@field x number
---@class Str
---@field s string

---@param v { a: Vec }
local function g0(v) end
---@param v { a: Vec } | { b: Vec }
local function g(v) end
---@param v Vec[] | table<string, Vec>
local function f(v) end

---@type Str
local s = { s = "x" }
---@type Str[]
local list = {}

g0({ a = s })        -- error (correct)
g({ a = s, b = s })  -- no error
f(list)              -- no error
```

Fix: record the pair as in progress on entry and remove it (or store the result) on exit.

### 1.2 Any class fits a subclass of its parent — observed

`type.lua:1384-1386`: "a value that fits what the class extends fits the class". This was
written for `---@class ffi.cdecl*: string`, where the parent is a builtin. It applies to every
class, so a parent fits its child and siblings fit each other:

```lua
---@class Animal
---@class Dog: Animal
---@field breed string
---@class Cat: Animal

---@param d Dog
local function takeDog(d) return d.breed end

---@param c Cat
---@param a Animal
local function f(c, a)
	takeDog(c)          -- no error
	takeDog(a)          -- no error
	---@type Dog
	local down = a      -- no error
end
```

Fix: limit the rule to parents that are builtin (`SIMPLE`) types.

### 1.3 A comparison mutates its operands — observed

`fits` promotes a mutable constraint to the type it is compared with
(`type.lua:1085`), before the answer is known and whether or not the caller meant to commit:

```lua
local m = types.mutable()
types.satisfies(types.STRING, m)  -- true, and m is now `string`
types.satisfies(types.NUMBER, m)  -- false
```

Every caller of `satisfies` is affected: `narrowToType`, `combine`, `binaryResult`, overload
selection. A placeholder is fixed by whichever question reaches it first, so results depend on
check order. **read**: overload probing (`infer.lua:192`) would commit a placeholder to the
first overload tried even when that overload is then rejected; not reproduced.

`promote` also drops the whole display cache on every call, including the calls that return
`false` (`type.lua:83-85`).

### 1.4 `string` fits a string literal — observed, deliberate

`type.lua:1222-1226`. Documented in the code as intentional, but it removes the check literal
unions exist for:

```lua
---@alias Mode "r"|"w"
---@param m Mode
local function open(m) end

---@param s string
local function wrap(s)
	open(s)             -- no error
	---@type Mode
	local m = s         -- no error
end

---@type Mode
local m3 = "w"
m3 = "q"                -- no error (the assigned literal is widened to `string` first)
```

`open("x")` with the literal written in the call is reported. The cause the comment names is
that a string literal expression is typed `string` (`infer.lua:314-315`) while a number literal
keeps its value. Typing string literals as their value and widening on assignment to an
unannotated name, as numbers already do, would allow removing the rule.

### 1.5 Smaller `fits` items — observed

- Depth cap returns `true` (`type.lua:1073`): past 64 levels everything fits.
- Key types of `table<K, V>` and `{ [K]: V }` are never compared: `{ 1, 2 }` fits
  `table<string, number>`.
- `file*` does not fit `userdata`.
- `checkCalls.mismatch` treats two types with the same `display` text as equal before asking
  `fits` (`init.lua:1024`).

## 2. Flow model

### 2.1 Narrowing on a variable survives a write to that variable — observed

`narrow.lua:588` looks for a disturbance only `if condition.field`. A fact about a plain name
runs to the end of its scope, and is applied on top of whatever was assigned:

```lua
---@class Node
---@field next Node?
---@field value number

---@param head Node?
local function walk(head)
	local cur = head
	while cur do
		cur = cur.next
		local v = cur.value   -- cur: Node (should be Node?), no nil-read
	end
end

local x = os.getenv("A")
if x then
	x = os.getenv("B")
	local y = x:upper()       -- x: string (should be string?)
end
```

This is the linked-list walk and the "re-read after a guard" pattern; both hide the nil read
the `nil-read` check exists to find. Fix: cut variable facts at the first write to the name,
the way field facts are cut.

### 2.2 For a declared variable the textually last write wins — observed

`init.lua:747-751`. Branches are not joined, so a write inside an `if` replaces the declared
type for everything below it:

```lua
---@param c boolean
local function f(c)
	---@type string?
	local s
	if c then s = "x" end
	return s:upper()          -- s: string, no error

	---@type string|number
	local v = "a"
	if c then v = 1 end       -- v: 1 from here on
	if type(v) == "string" then
		-- v: 1; the guard is a contradiction, see 2.5
	end
end

---@param x number?
---@param c boolean
local function g(x, c)
	if c then x = 5 end
	return x + 1              -- x: 5
end
```

A write inside a nested function counts as well: after `local function clear() x = nil end`,
every read below that line is `nil`, called or not.

### 2.3 Narrowing is kept inside closures — observed

```lua
---@param v string?
local function g(v)
	if not v then return end
	local function inner() return v end   -- v: string
	v = nil
	return inner
end
```

### 2.4 A local declared without a value never gets a type — observed

`typeAt` starts from `types.mutable()` (`init.lua:715`) and `types.combine` returns the mutable
side unchanged (`type.lua:849-850`), so every later assignment is absorbed:

```lua
local t
t = 1                     -- t: unknown

local s
if c then s = "x" else s = 5 end   -- s: unknown

local found
for _, item in ipairs(list) do
	if item == "x" then found = item end
end
return found:upper()      -- found: unknown, nothing reported
```

`local n = nil; n = 5` gives `number?`, so only the form without `=` is affected. This
contradicts the README ("a local's type evolves as it is reassigned") and removes all checking
from the "declare, then assign in branches" pattern.

### 2.5 Contradictions hide diagnostics, and the list grows on every query — observed (growth), read (suppression)

When a fact rules out every member, `typeAt` appends `{ from = offset, stop = scope.stop }` to
`self.unreachable` (`init.lua:774-780`) and `diagnostic.add` drops any later diagnostic that
starts inside such a range (`diagnostic.lua:16-22`).

- The range is added during a *read*, with no check for an existing entry. 1000 `typeAt`
  calls at one offset (what hover does on a cached result) leave 1001 entries, and
  `diagnostic.add` scans the list linearly.
- Suppression depends on order: a diagnostic added before the contradicting read is evaluated
  is kept, one added after is dropped.
- 2.1, 2.2 and 2.6 produce contradictions that are the solver's own imprecision, so code can
  be marked dead when it is not. I could not build a snippet where a real diagnostic is
  dropped this way; the mechanism makes it possible.

### 2.6 Smaller narrowing items — observed

- `local t = type(v); if t == "number"` narrows from the declared type of `v` and ignores an
  earlier guard that already removed `number`.
- `type(v) == "string" or type(v) == "number"` does not narrow the positive branch.
- `type(t.k) == "string"` does not narrow `t` in a union of shapes.
- The last `else` of an exhaustive discriminant chain shows the full union, not `never`.
- `assert`, `select` and `type` are recognised by name (`infer.lua:447`, `:482`;
  `narrow.lua:305`), so a local of the same name is treated as the builtin:
  `local function assert(x) return 5 end; local v = assert("s")` gives `v: string`.

## 3. Unannotated code is reported as wrong

These are severity-1 errors on programs that run correctly.

### 3.1 The first call fixes a parameter's type — observed

`typing.lua:323-349`. An unannotated parameter takes the type of the first argument it is
handed; later primitive arguments are unioned in, anything else is checked against it ("the
first class a parameter is handed is its type, and a later argument is checked against it").
The inferred type is stored in `variable.declared`, the same slot an annotation uses.

```lua
local function untyped(a, b) return a end
untyped(1, 2)
untyped("a", {})          -- error: untyped expects number, got table
```

Swapping the two calls reverses it: `untyped expects table, got 2`. Related:

- A wrong call is reported inside the callee: `local function user(n) return n * 2 end;
  user("a")` reports `'*' needs numbers, but this is a string` on `n`, not at the call.
- The call sites override a `---@type fun(...)` on the function: with
  `---@type fun(a: number): number` on `local typed = function(a) ... end`, one bad call
  `typed("s")` makes `a` read as `number|string` in the body and adds a second error on the
  declaration.
- Body-use inference reads `<`, `<=`, `>`, `>=` as proof of `number` (`typing.lua:294`);
  strings compare too.

### 3.2 `any` cannot be passed to an inferred parameter — observed

`any` is treated as TypeScript's `unknown` when it meets a typed parameter (tested:
"rejects any against a union or a table"). Combined with 3.1 the "typed parameter" may be one
nobody wrote:

```lua
local function later(n) return n * 2 end
later(1)

---@param q any
local function pass(q) return later(q) end   -- error: later expects number, got any
```

The same applies to values from `io.read()`, `rawget`, a JSON decode, or any library returning
`any`. The strict rule is a defensible choice for annotated parameters; applying it to
inferred ones is the problem. An unresolved `require` reports the import and then also reports
`cannot index a value of unknown type` at each use of the module.

### 3.3 `self` is unknown in methods of an unannotated table — observed

```lua
local obj = { n = 1 }
function obj:inc() self.n = self.n + 1 end   -- error x2: cannot index a value of unknown type

local Class = {}
Class.__index = Class
function Class.new(x)
	local self = setmetatable({}, Class)     -- self: {}
	self.x = x
	return self
end
function Class:get() return self.x end       -- error: cannot index a value of unknown type
local inst = Class.new(5)                    -- inst: {}
local bad = inst:nope()                      -- nothing reported
```

The plain metatable class produces errors in every method and no checking at the use sites.
`self` should be the table the method is declared on, and `setmetatable(t, C)` should give
`t`'s shape with `C`'s `__index`.

### 3.4 A `---@class` does not learn fields from its constructor — observed

```lua
---@class Counter
local Counter = {}
Counter.__index = Counter
function Counter.new()
	local self = setmetatable({}, Counter)
	self.count = 0                           -- error: `count` is not a field of Counter
	return self
end
```

LuaLS accepts this and adds `count` to the class. Code migrated with `skills/lye-migrate` will
hit it on most classes. If requiring `---@field` is intended, the migration skill and README
should say so; reads of an undeclared field on the instance (`c.zzz`) are not reported in the
same file, so the rule is applied in one direction only.

### 3.5 Annotated generics and callbacks — observed

- A constrained generic is reported at its own declaration:
  ```lua
  ---@generic T: number
  ---@param v T
  ---@return T
  local function num(v) return v end
  -- error: num is declared as fn(number) -> number but is assigned fn(T) -> T
  ```
  The existing test only matches the call-site message, so it passes with this extra error.
- `---@type fun(a: number): number` over `function(a, b) return a end` reports
  `is assigned the result of any`. The extra parameter stops contextual typing, `a` falls back
  to `any`, and the message comes from `opaqueWhere`. The same literal passed as a callback
  argument is accepted.
- An unresolved generic leaks out of `pcall`: `local ok, val = pcall(id, 1)` gives `val: T`.
- `same(1, "s")` for `fun<T>(a: T, b: T): T` binds `T` to the first argument, reports nothing
  and returns `1`.
- `keys({ a = 1 })` for `fun<K, V>(t: table<K, V>): K[]` gives `unknown[]`; `K` is not bound
  from an object literal.

## 4. Multiple values

### 4.1 Only a literal `return a, b` carries more than one value — observed

`typing.inferredValuesOf` (`typing.lua:73-104`) types each returned expression as one value,
and table constructors, `select` and parentheses do the same:

```lua
local function two() return 1, "a" end

local function fwd() return two() end
local x1, x2 = fwd()              -- x2: nil      (string)

local function fwd2() return 0, two() end
local y1, y2, y3 = fwd2()         -- y3: nil      (string)

local function vr(...) return ... end
local v1, v2 = vr(1, "a")         -- v2: nil      (any)

local t = { two() }               -- 1[]          ((1|string)[])
local s = select(2, two())        -- nil          (string)
local p1, p2 = (two())            -- p2: string   (nil)
```

A wrapper function is the normal way results are forwarded in Lua, so `nil` for the second
value produces follow-on `nil-read` and `type` errors on correct code.

### 4.2 Falling off the end is not a return — observed

```lua
local function h(x)
	if x then return 1 end
end
local hv = h(true)                -- hv: 1 (should be 1?)
```

Explicit `return nil` gives `1?`. Same for a `return` inside a loop body.

## 5. Checks that do not exist

All observed; none of these lines is reported.

| Code | Expected |
|---|---|
| `two()` / `two(1)` for `---@param x number`, `---@param y string` | missing argument |
| `two(1, "a", 2)` | too many arguments |
| `---@return number` over an empty body, or a body that returns on one path only | missing return |
| `---@return number, string` over `return 1` | missing second value |
| `nil .. "x"`, `"x" .. {}` | operator error; `arithmeticChecks` covers arithmetic operators only |
| `1 < "2"`, `{} < {}` | operator error |
| `#5`, `-{}`, `#nil` | operator error; unary operators are not checked |
| `5()`, `("x")()`, `local aa = nil; aa()`, `aa.x = 1` | call or index of a non-callable / nil |
| `(5).x`, `bool.x = 1` | index of a number / boolean |
| `("s").nope` | typed `string`; should be an error |
| `opt + 1`, `#o.b`, `o.b .. "x"` with an optional operand | may be nil; only field reads (`m.value`) are checked |
| `opened:read("*a")` on `file*?`, `s:upper()` on `string?` | may be nil; method calls on an optional are not checked |
| `dict.bar = "s"` on `table<string, number>` | value type; only class fields are checked on write |
| `o.c = 1` on `{ a: number }` | unknown field; reported for a class, not for a shape |
| `kk += "s"` on a number | operator error |

Inconsistency inside the arithmetic check: it reads operands with `infer.at`
(`checks.lua:583-584`) where the nil, unknown and call checks re-read a name through `typeAt`
"because inference may have cached the placeholder". With `x = nil` assigned inside an
`if x then`, `x + 1` shows `x: nil` on hover and reports nothing. The node cache and `typeAt`
are two sources for the same answer; each check picks one.

## 6. Wrong types

All observed.

| Code | Got | Expected | Where |
|---|---|---|---|
| `nil ?? 5` | `5?` | `5` | `type.lua:1929`: `??` is `combine(left, right)`; nil is never removed from the left |
| `opt ?? 0` with `opt: number?` | `number?` | `number` | same |
| `local m = { 1, "a", x = 2 }; m["x"]` | `1\|string` | `2` | a bracketed key reads the integer index signature before the named field; `m.x` is right |
| `map["a"] = 1; map[1] = "s"` | `(1\|string)[]` | a map; `pairs` key shows `number` | computed-key writes are merged into one list |
| `local arr = { 1, 2, 3 }` | `(1\|2\|3)[]` | `number[]` | element literals are not widened |
| `arr[#arr + 1] = "s"`, `table.insert(arr, true)` | `arr` unchanged, no error | widen or report | writes through an index or `table.insert` do not reach the list type |
| `G = 5; local a = G` | `unknown` | `number` | assigned globals carry no type (a global function does) |
| `1 / 0`, `0 / 0`, `1e308 * 10` | `inf`, `nan`, `inf` | `number` | constant folding makes literal types that no value equals |
| `cache[k] = k .. "!"` with unknown `k` | `table<union, string>` | key type shown | `display` prints the variant name |
| recursive `local function rec(n) ... return n * rec(n - 1) end` | `fn(number) -> unknown` | `number` | the recursive call is a placeholder when the return is read |
| `local a, b = 1, "two"` | `a: 1`, `b: string` | consistent | see 1.4 |

## 7. Performance and memory

### 7.1 `typeAt` and `fieldTypeAt` are quadratic — observed

`typeAt` walks every assignment of the variable on every read and calls `types.combine`, which
compares two `types.display` strings (`init.lua:718-737`, `type.lua:853`). `fieldTypeAt` does
the same over every write to `base.field` and calls `infer.at` per write (`init.lua:678-699`).

| Lines | `local xN = N + N` (baseline) | `x = x + N` | `t.x = t.x + N` |
|---:|---:|---:|---:|
| 1000 | 0.05 s | 0.11 s | 0.18 s |
| 2000 | 0.04 s | 0.33 s | 0.60 s |
| 4000 | 0.10 s | 1.32 s | 2.15 s |

Real code reaches this with a counter, an accumulator string, or a state field written in a
long function or generated file. Fix: keep a running prefix type per assignment (assignments
are already in source order) and bisect on `offset`.

### 7.2 `self.unreachable` — observed

Unbounded growth on a cached result and a linear scan per diagnostic; see 2.5.

### 7.3 Smaller items — read

- `enableCompareCache` sets the cache to `nil`; the cache branches in `satisfies` and `promote`
  are dead code (`type.lua:924-957`).
- The `assert` handling in `infer.of` is written twice; the second block is reached only when
  `excludeType` returns nil (`infer.lua:447-455`, `:473-477`).
- `init.lua` is 4455 lines and `type.lua` 3842 against the 400-line rule in `STYLE.md`.
  `fits` alone is 470 lines, about a third of it FFI special cases ahead of the general rules,
  which is how 1.2 came to apply to every class.

### 7.4 Memory — observed, no defect

Retained size per analysis (analysis plus parse tree, after a full collection) is 90-96x the
source on `init.lua`, `language.lua` and `type.lua`: 14.6-21.6 MiB each. That matches the
`ANALYSIS_BYTES_PER_BYTE = 96` estimate behind the 32 MiB cache budget. A file of short
statements reaches 167x, so the budget undercounts for dense or generated code, but the
`MAX_ANALYSES = 4` cap bounds it.

## Reproducing

The snippets were run through the analyzer with the shipped definitions:

```lua
-- probe.lua; run with: lde run -C packages/lye-lsp /path/to/probe.lua file.lua
local analyzer = require("lye-analyzer")
local types = require("lye-doc.type")
local prelude = analyzer.prelude(require("lye-defs"))
local text = assert(io.open(arg[1], "rb")):read("*a")
local result = analyzer.analyze(text, prelude, nil, nil, nil, nil, nil, nil, nil, nil,
	{ uri = "file://" .. arg[1] })
for _, d in ipairs(result.diagnostics) do print(d.start, d.code, d.message) end
-- a `--? name` comment prints the type of `name` at that point
for at, name in text:gmatch("()%-%-%? *([%w_]+)") do
	local variable = analyzer.lookupAt(result, name, at)
	print(at, name, variable and types.display(analyzer.typeAt(result, variable, at)))
end
```

This path does not pass `options.methods`, so the method-call half of `missingFieldReads`
(`checks.lua:1201`) is off; `lde run -C packages/lye-lsp -- check --cold file.lua` runs the
full CLI path. I re-ran 1.1, 3.1, 3.2, 3.4, 3.5 and the `nil-read` cases through it and got
the same diagnostics.
