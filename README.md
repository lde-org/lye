<div align="center">

<img src="demo.png" alt="lye inferring types for ffi code" width="400" />

# lye

**The LuaJIT-first language server.**
`4.8 ms` to diagnostics on a 63-line file · `14.6 MiB` resident · one standalone binary.

</div>

`lye` is a language server for [LuaJIT](https://luajit.org): inferred types, completion, hover,
declaration and definition, references, rename, document links, linked editing, monikers, document
and workspace symbols, signature help, type hierarchy, inlay hints, inline values, code actions and
lenses, semantic tokens and diagnostics. It is written in LuaJIT: it parses the engine's 3.0 syntax
backports and needs no Lua runtime, no `lde`, and no packages to install.

## Why lye

| Capability | lye | LuaLS | EmmyLua-RS |
|---|:---:|:---:|:---:|
| LuaJIT FFI: `ffi.cdef` parsed into typed C declarations | ✅ | partial [^5] | — |
| Generic classes and generic functions | ✅ | partial [^1] | ✅ |
| Overloads with call-site signature narrowing | ✅ | partial [^2] | ✅ |
| Type mismatches are LSP Errors by default | ✅ | config [^3] | config [^3] |
| Dialect plugins: lowering, tokens, types, `require` completion | ✅ | partial [^4] | — |
| lde `target/` module resolution | ✅ | — | — |

[^1]: LuaLS generics — [#1861](https://github.com/LuaLS/lua-language-server/issues/1861).
[^2]: LuaLS overloads — [#1456](https://github.com/LuaLS/lua-language-server/issues/1456).
[^3]: Both servers expose configurable diagnostic severities; lye defaults type mismatches to Error.
[^4]: LuaLS has plugin hooks for text/AST transforms and require resolution, but no unified lower/tokens/types/completion pipeline.
[^5]: LuaLS parses cdefs through the manual `Lua: Reload luajit ffi meta` command and maps 64-bit scalars to `integer`; lye parses every block automatically and keeps the C types.

## Design principles

- **Inference first.** Most types come from the code itself: what a function returns, what a table holds,
  the fields a class's constructor and methods write. Annotations describe what inference cannot see, such
  as a library's API or a value from outside the program. They are not needed to keep the checker quiet.
- **General rules, not special cases.** A library function is typed by its definition: overloads and
  generics carry everything the checker needs, so `table.insert(list, value)` gives an empty `{}` its
  element type through its generic signature, not through code written for `table.insert`. The analyzer
  special-cases only what a signature cannot express: the FFI's C declarations, Lua patterns, format
  strings. Each special case is code to maintain and a rule a user's own function cannot follow.
- **`unknown` is strict, `any` is a choice.** A value nothing is known about is `unknown` and must be
  narrowed before use. `any` is the explicit escape hatch, as in TypeScript, and a bare `table` is a table.
  Both are accepted by default; `"strict": true` in `lye.json` forbids writing them (`no-any`,
  `plain-table`), reports each use of an `any` value (`unsafe-any`), and flags the opaque
  `ffi.cdata*` annotation (`opaque-cdata`) with the precise pointer, array or cdef shape to use.
- **Correct before fast, and fast without shortcuts.** A change that makes the checker faster must keep
  every answer the same. A diagnostic on code that is correct is a bug in the checker; it is fixed in the
  checker, not silenced in the code it checks.
- **Bounded resources.** The language server's memory stays flat however long it runs, and a workspace's
  `.lye` cache stays within its budget.

## Types

`lye`'s type system is built for LuaJIT:

- inference from assignments, calls, tables and returns; a read sees the writes that can reach it,
  with a branch's write joined against the path that skips it (and that path's negated condition),
  and a loop's write joined with the value the loop may never have changed
- flow narrowing for truthiness, `nil` comparisons, `type(x)` guards, discriminated unions and
  early returns
- generic classes and functions with constraints; overloads are checked at the call site and
  narrowed in signature help
- built-in `Self` in class methods and method-shaped class fields: `---@return Self` is the
  receiver's actual type, so a base method returns the subclass when called on one and hover shows
  the substituted class; `Self` outside a class method is an annotation error
- `const` class fields: `---@field const id number` may be initialized by the class constructor
  (its table literal, or a `new`/`init`/`setmetatable(_, C)` function) and is readonly everywhere
  else, including through an interface; a later assignment reports ``const-field``
- LuaLS `---@` annotations: classes, interfaces, aliases, `---@opaque` nominal types,
  literal/union/`never`/`const` types, casts and `as`
 - synchronous callback parameters: `---@param noescape callback fun(): T` says the callee invokes
   the callback before returning, so its captures read the flow at the call; the same modifier works
   inside a function type (`fun(noescape body: fun(): T)`)
- declaration-driven callback guards: `---@guard condition false` on a function returning a
  registrar says the callback it registers runs only when that parameter has the given truth
  value, so module requires inside a `skipIf`-style callback are checked under the guard without
  matching a function name
- utility types `Partial<T>`, `Required<T>`, `Pick<T, K>` and `Omit<T, K>` over classes,
  interfaces and table shapes, including inherited and generic fields; they expand to the
  concrete shape, so hover shows every resulting field
- type-level forms: intersections (`A & B`), `keyof`, indexed access (`T["k"]`), conditional types
  (`T extends U ? X : Y`), mapped types (`{ [K in keyof T]: U }`) and template literal types
- assignment-aware field narrowing, optional-chain (`?.`) typing, and correlated `pcall` values
- LuaJIT's and Lua 5.1's standard library, from eighteen definition files, drives hover and
  completion
- FFI types are ordinary types, not `cdata` boxes
- type mismatches are LSP **Errors** and fail `lye --check`; they are never downgraded to hints

LuaLS still tracks generics in [#1861](https://github.com/LuaLS/lua-language-server/issues/1861);
`lye` implements generics and overloads now, and neither competitor makes FFI-derived types
first-class.

```lua
---@generic T
---@param value T
---@return T
local function id(value) return value end

---@param n number
local function takesNumber(n) end

local s = id("lye") -- string
takesNumber(s)      -- error: argument to `takesNumber`: expected `number`, found `string`
```

```lua
---@class Base
---@field const id number
local Base = {}

---@return Self
function Base:open()
	return self
end

---@class Child: Base
local Child = {}

local child = setmetatable({ id = 1 }, Child) -- the literal is the constructor
child.id = 2                                -- error: cannot assign to const field `id`
local opened = child:open()                 -- Child, because Self is the receiver's actual class
```
 
### Utility and opaque types
 
`Partial<T>` makes every field optional, `Required<T>` removes optionality (and `nil` from the
field type), and `Pick<T, K>` / `Omit<T, K>` select or drop the named literal fields. They work on
classes, interfaces and table shapes, including inherited fields and instantiated generic classes.
`Partial<T>` is a distinct shape: it is **not** assignable to `T`, because a required field may be
absent or `nil`.
 
```lua
---@class Window
---@field width number
---@field title string
 
---@type Partial<Window>
local patch = { width = 640 }  -- hover: { title: string?, width: number? }
 
---@type Window
local full = patch             -- error: missing fields `title` and `width`
 
---@param value Required<Partial<Window>>
local function restore(value) return value.width + #value.title end
restore({ width = 640, title = "lye" })
```
 
`---@opaque Name Base` declares a nominal type whose values are stored as `Base`. An integer (or
any other `Base` value) does not enter the opaque type without an explicit cast, two opaques over
the same base are not interchangeable, and an opaque value is usable wherever its base is read:
assigning it to the base type, passing it to a base parameter, arithmetic and comparisons all see
`Base`.
 
```lua
---@opaque NodeId integer
 
---@param id NodeId
local function parentOf(id)
  return id - 1                -- arithmetic sees integer; result is a base value
end
 
local raw: integer = 1
---@type NodeId
local bad = raw                -- error: expected `NodeId`, found `number`
local id = raw --[[@as NodeId]] -- explicit cast enters the nominal type
local n: integer = id          -- ok: readable as its base
parentOf(1)                    -- error: expected `NodeId`, found `number`
parentOf(id)                   -- ok
```

A total index signature `{ [K]!: V }` says that every key of the `---@opaque` key type `K`
holds a `V`, so reading `map[key]` has type `V` instead of `V?`. The `!` is accepted only
with an opaque key type (`total-key` otherwise; `[integer]!` and `[string]!` are rejected).
Writing a value that may be nil into the map (`map[key] = nil`) is a `total-write` error
because the signature is total; clearing a whole field that holds the map is still allowed.
The same form declares a class index signature, `---@field [K]! V`.

```lua
---@opaque NodeId integer
---@type { [NodeId]!: string }
local names = {}
---@type NodeId
local id = 1 --[[@as NodeId]]
local name = names[id] -- string, never nil
names[id] = "a"
names[id] = nil        -- error: cannot write nil into a total index signature
```
 
## LuaJIT and FFI

The shipped `ffi` plugin parses every `ffi.cdef` block in a file:

- structs, unions, enums, typedefs, function pointers, arrays and bitfields
- fixed arrays as `ffi.array<T, N>`, scalar pointers as `ffi.ptr<T>`, 64-bit scalars as
  `ffi.size_t`/`ffi.int64_t`/…, callbacks as `ffi.cb`
- `ffi.new`, `ffi.cast`, `ffi.typeof`, `ffi.load` and `ffi.C` typed from the file's declarations
- `ffi.typeof` and `ffi.metatype` return `ffi.ctype<T>`, a callable C type that constructs `T`
  and is accepted by `ffi.new`, `ffi.cast`, `ffi.istype`, `ffi.sizeof`, `ffi.alignof`,
  `ffi.offsetof` and `ffi.metatype`; a constructor cached for a hot path stays typed
- inline callbacks get the header's parameter types, and their returns are checked
- semantic tokens colour the C inside the cdef block

```lua
local ffi = require("ffi")
ffi.cdef[[
	typedef unsigned long size_t;
	typedef struct { double x, y; } Vec;
	typedef size_t (*write_cb)(char *ptr, size_t size, void *userdata);
]]

local vecType = ffi.typeof("Vec") -- ffi.ctype<Vec>
local v = ffi.new("Vec")      -- Vec
local v2 = vecType()          -- Vec
v.x = 1.5                     -- ok
v.nope = 1                    -- error: no field `nope` on `Vec`
local size = ffi.sizeof(vecType) -- integer
local isVec = ffi.istype(vecType, v2) -- boolean; narrows v2 to Vec in a guard

local write = ffi.cast("write_cb", function(ptr, size, _)
	return size * 2           -- ptr: ffi.ptr<ffi.char>, size: ffi.size_t
end)

local ints = ffi.new("int[4]") -- ffi.array<ffi.int, 4>
local first = ints[0]          -- ffi.int
```

`!ffi` turns it off; the same file still reads as plain Lua.

### FFI type hierarchy

`ffi.cdata*` is the nominal top of every C data value: cdef structs and unions, boxed scalars
(`ffi.int64_t`, `ffi.double`, …), pointers, arrays and function pointers all derive from it, and
it is the constraint every FFI generic states. `ffi.ptr<string>` or `ffi.array<table>` is an
annotation error.

`ffi.ctype<T>` is the type of a C type object (`ffi.typeof`, `ffi.metatype`). It derives from
`ffi.ct*`, is accepted wherever a C type argument is, and its `__call` constructs `T` with the
same rules as `ffi.new(ct, ...)` (a VLA length for `T[?]`, or an initializer). `ffi.new` and
`ffi.cast` return `T` when handed a `ffi.ctype<T>`, `ffi.istype` is a `v is T` type guard, and
passing a string C type keeps working as before. `ffi.metatype(ct, mt)` returns a `ffi.ctype<T>`
whose instances carry `mt`'s methods.

`ffi.ptr<T>` is the primitive pointer. It is indexed without a bounds check, and
`ffi.ptr<unknown>` is C `void *`: it has no element, so it cannot be indexed. Any pointer converts
to and from `void *`; a pointer to a derived type converts to a pointer to its base.

`ffi.array<T, N>` is a pointer with a declared length. It decays to `ffi.ptr<T>`, so it is
accepted wherever a pointer to its element is, and `ffi.array<T>` (no `N`) is a VLA. A constant
index outside `0..N-1` is a warning (`index-out-of-bounds`); pointers and VLAs are unchecked.

Lua values convert at a C-typed parameter or field: a number to a numeric ctype or enum, a
boolean to `ffi.bool`, a string to `char *`, `nil` to a NULL pointer, any cdata value to
`void *` (a struct value is its own address), and a table only as a struct or array initializer.

## Speed

Measured on one machine with one harness; medians:

| | lye | LuaLS | EmmyLua-RS |
|---|---:|---:|---:|
| keystroke → diagnostics (63-line fixture) | **4.78 ms** | 201.73 ms | 503.37 ms |
| resident (63-line fixture) | **14.6 MiB** | 35.0 MiB | 66.0 MiB |
| keystroke → diagnostics (2331-line file) | **82.6 ms** | 207.52 ms | 514.06 ms |
| resident (2331-line file) | **42.4 MiB** | 47.9 MiB | 76.9 MiB |

## Plugins

A workspace lists plugins in `lye.json` — a path, an installed module name, or `!name` to disable
a shipped plugin (`patterns`, `formats`, `ffi`). The file has a schema at
[`schemas/lye.schema.json`](schemas/lye.schema.json); point `$schema` at it for editor completion
and validation:

```json
{
	"$schema": "https://raw.githubusercontent.com/lde-org/lye/master/schemas/lye.schema.json",
	"plugins": ["./tools/moonscript.lua", "lye-plugin-moonscript", "!patterns"]
}
```

A plugin answers one or more hooks:

| Hook | Adds |
|---|---|
| `lower` | edits that turn another language into Lua, with positions mapped back to the original |
| `tokens` | semantic tokens; a plugin's span wins over the built-in walk |
| `types` | classes, aliases and providers for calls, fields, parameters and callback returns |
| `complete` | module names inside `require("...")` |

A type a plugin contributes through `types` is indexed with the workspace's own annotations, so a
class or alias one file's plugin declares is a type another file can name — the same rule a
`---@class` written in the source follows.

The built-in `lye-plugin-require` supplies the `require` completion hook. A plugin's
`extensions = { "moon" }` makes `lye check .` walk a dialect's files, and an editor that supports
LSP dynamic registration receives those extensions as document selectors, so a `.moon` document gets
the same diagnostics, hover and completion as a `.lua` one; one plugin can carry syntax, colour,
types and autocomplete. `packages/lye-plugin` documents the interface.

## lde

`lye` is [lde](https://lde.sh)-first. `lde run -C <package>` resolves a module against
`<package>/target/?.lua` and `<package>/target/?/init.lua`, and `target/` holds a link per
dependency. `lye` finds the nearest `lde.json`, resolves `require` through the same target layout,
indexes the types linked into `target/`, and offers those modules in completion — with nothing to
configure. A document resolves against its own package, so siblings, dependencies and monorepo
packages all work.

If a project with dependencies has no `target/`, its `.installed` receipt is older than
`lde.json`/`lde.lock`, or a declared dependency link is absent, `lye` runs `lde sync` for that
project automatically. `lye check` does it synchronously before checking and prints one note to
stderr; the language server does it in the background and refreshes diagnostics when it finishes.
It runs at most once per project and manifest state, only for paths inside a project with an
`lde.json`, and is skipped when `lde` is not on `PATH`. Turn it off for a workspace with
`"autoSync": false` in `lye.json`, or for a process with `LYE_AUTO_SYNC=off` (also `0`/`false`).

When the client advertises `window.workDoneProgress`, the editor shows an "lde sync" progress bar:
the server creates a token, begins the bar with the project name, reports each output line as lde
prints it, and ends with `done` or `failed`. The name is relative to the workspace folder that
contains the project (`examples/app`), is just the folder name for the workspace root itself
(`wonderland`), or is abbreviated from `$HOME` (`~/elsewhere/app`) when the project is outside
every workspace folder. A failed sync also gets a `window/showMessage` naming the project and the
last line of its output; the full output goes to `window/logMessage`. A successful run logs one
summary line naming the project. A client without work-done support gets only the log line, never
a progress notification. Sync output is captured and never written to the LSP stdout stream. A
window may open several folders; each document is read against the folder that contains it, and
workspace symbols and pull diagnostics cover all of them.

For a project not laid out that way, `lye.json` can name search paths the way `package.path` does:

```json
{ "requirePaths": ["lib/?.lua", "vendor/?/init.lua"] }
```

## Platform target

`jit.os` and `ffi.os` are the host's platform, and `jit.arch`/`ffi.arch` its processor. A
comparison of one against a string literal is known before the program runs, so a branch guarded
by it is read the way Rust reads a `cfg` branch: the branch that cannot run is not analysed — no
diagnostics inside it, no `require` resolved from it, and its writes do not reach a later read —
while the branch that can run is checked as usual. A branch left out this way is not reported as
unreachable code; it simply belongs to another platform.

```lua
if jit.os == "Windows" then
	loadWindowsOnlyThing() -- checked when the target is Windows
else
	loadPosixOnlyThing()   -- checked when the target is Linux, OSX, BSD or POSIX
end
```

The comparison also works through a constant (`local isWindows = jit.os == "Windows"`, `const` on
a declaration), and inside `and`, `or` and `not`. By default the target is the host LuaJIT runs
on; a workspace names another one in `lye.json`, which is what checking a Windows build from a
Linux machine needs:

```json
{ "target": { "os": "Windows", "arch": "x64" } }
```

`os` is one of `Windows`, `Linux`, `OSX`, `BSD`, `POSIX` and `Other`; `arch` is whatever LuaJIT
reports (`x86`, `x64`, `arm64`, …). Either may be omitted, and the host's value is used for it.

## Diagnostics

A diagnostic has a stable code — `unused-local`, `type`, `missing-field`, `operator`,
`missing-return`, `const-field`, `deprecated`, `discard`, and so on. Messages are lowercase fragments with
backticked names (``expected `number`, found `string` ``, ``no field `x` on `T` ``, ``cannot index
value of type `unknown` ``). A finding may carry `help:` or `note:` lines; `--pretty` prints the
rustc-style layout with the source line and carets. A workspace can set a code's severity or
turn it off in `lye.json`, and a file can control a line or a range with a directive. Writing a
function's parameters and return type is always encouraged, so no code reports an annotation as
redundant.

Four codes are off unless a workspace turns them on, because the type rules already accept what
they report — `any` is assignable everywhere, a bare `table` is a table, and `ffi.cdata*` is a
usable pointer, TypeScript's defaults:

- `no-any` reports `any` written in a type;
- `plain-table` reports a bare `table` written in a type;
- `unsafe-any` reports each use of an `any` value — indexing it, calling it, an operator, or
  writing it where a type was named;
- `opaque-cdata` reports `ffi.cdata*` written in an annotation, since it checks as
  `ffi.ptr<any>`; write `ffi.ptr<T>`, `ffi.array<T, N>`, or a cdef struct type instead.

`"strict": true` turns all four on as errors. A code named in `severity` keeps the severity
written there, `off` included:

```json
{
	"strict": true,
	"diagnostics": {
		"severity": {
			"unused-local": "off",
			"undefined-global": "warning",
			"unsafe-any": "warning"
		},
		"disable": ["visibility"]
	}
}
```

```lua
---@diagnostic disable-next-line: unused-local
local deliberate = 1

---@diagnostic disable
local quiet = 2
---@diagnostic enable
```

`error`, `warning`, `hint` and `off` are the severity names. A directive with no codes applies to
every diagnostic on the line or range. The editor and `lye check` read the same policy.

## Command line

`lye check [paths...]` checks a tree in CI, handing each package to a worker. The default is
`min(cores, 8, LYE_CHECK_MEMORY_MB / LYE_CHECK_WORKER_MB)`, normally `min(cores, 8, 2)` because
the budget is 600 MB and a worker is budgeted 250 MB; `LYE_WORKERS=1` for one, `LYE_WORKERS=N` for
N, and `--jobs N` for this run. Workers are forked processes; a platform without `fork` checks in
process.
Results are cached under `./.lye`; `--cache <dir>` or `LYE_CACHE_DIR` moves it, `--cold` and
`LYE_CACHE=off` disable reuse. `LYE_TRACE=<topics>` turns on optional diagnostics (comma-separated:
`timing`, `jit`, `memory`, `memory=path`, `scan`, `gc`, `quiet`); always-on startup marks are
written to stderr. `lye.json` may list `"exclude"` globs (or pass `--exclude <glob>`)
for files a check walks past; excluded files remain available to require and type resolution.
`lye init` writes `lye.json`; `lye extensions [dir]` prints the file extensions the workspace's
plugins claim, which is what an editor wrapper needs to attach a dialect's buffers.

`lye format [paths...]` lays out Lua files in place: indentation from the parser, one space
between the tokens of an expression, no trailing whitespace, one blank line between things and a
final newline. `--check` prints the files that would change and exits 1 without writing anything;
`lye format -` reads stdin and writes the result to stdout. `.editorconfig` indentation and
`insert_final_newline` are honoured, and a line inside a long string is left alone.

An editor that supports LSP pull diagnostics gets `textDocument/diagnostic` for the open document
and `workspace/diagnostic` for every Lua file in the workspace; either is a full check of the files
it names. Clients without workspace pull still publish the open document's diagnostics, and
`lye check` is the whole-tree pass for CI.

## Library

The `lye-lsp` package is also a library. `main.lua` is the executable; `src/init.lua` is what an
lde package gets from `require("lye-lsp")`, and it starts no server and reads no arguments. Add the
package as a dependency and drive the same check `lye check` runs:

```json
{ "dependencies": { "lye-lsp": { "path": "../lye/packages/lye-lsp" } } }
```

```lua
local lye = require("lye-lsp")
local reporter = lye.report.collect()
local isOk, err = lye.check.file("src/main.lua", nil, nil, reporter)

for _, finding in ipairs(reporter.collect) do
	print(string.format("%s:%d:%d: %s", finding.path, finding.line, finding.column, finding.message))
end
```

`check.files` checks a batch the way the command line does, and `check.discover`, `check.expand` and
`check.extensions` name the files and dialect extensions a run would use. A reporter from
`report.collect()` keeps findings as `{ path, line, column, severity, message }` tables; the default
reporter prints them.

## Building

The editor packages use a standalone executable. Build it from a snapshot of the working tree:

```sh
tools/compile.sh                     # packages/lye-lsp/lye-lsp
tools/compile.sh --target linux-aarch64 --outfile lye-linux-aarch64
```

The wrapper exists because `lde compile -C packages/lye-lsp` reads the package directory itself:
after `lde test`, generated fixtures under `packages/lye-lsp/target/` are picked up as source and
the build fails. The wrapper copies the tracked tree (local edits included, ignored build output
excluded) to a temporary directory and compiles there, leaving your `target/` alone. It needs
[lde](https://lde.sh/docs/general/getting-started/installation) on `PATH`.

## Editors

### Zed

Install `editors/zed/` as a dev extension.

### VS Code

Run `npm install && npm run package` in `editors/vscode`.

### Neovim

```lua
vim.lsp.config("lye", {
  cmd = { "lye", "--stdio" },
  root_markers = { "lde.json", "lye.json" },
  filetypes = { "lua" }
})
vim.lsp.enable("lye")
```

### Anything else

Speak LSP to `lye --stdio`.
