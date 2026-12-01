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
  `plain-table`) and reports each use of an `any` value (`unsafe-any`).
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
- LuaLS `---@` annotations: classes, aliases, literal/union/`never`/`const` types, casts and `as`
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
takesNumber(s)      -- error: takesNumber expects number, got string
```

## LuaJIT and FFI

The shipped `ffi` plugin parses every `ffi.cdef` block in a file:

- structs, unions, enums, typedefs, function pointers, arrays and bitfields
- fixed arrays as `ffi.array<T, N>`, scalar pointers as `ffi.ptr<T>`, 64-bit scalars as
  `ffi.size_t`/`ffi.int64_t`/…, callbacks as `ffi.cb`
- `ffi.new`, `ffi.cast`, `ffi.typeof`, `ffi.load` and `ffi.C` typed from the file's declarations
- `ffi.typeof` gives a typed constructor: calling it makes the C type, so a constructor already
  cached for a hot path stays a constructor
- inline callbacks get the header's parameter types, and their returns are checked
- semantic tokens colour the C inside the cdef block

```lua
local ffi = require("ffi")
ffi.cdef[[
	typedef unsigned long size_t;
	typedef struct { double x, y; } Vec;
	typedef size_t (*write_cb)(char *ptr, size_t size, void *userdata);
]]

local v = ffi.new("Vec")      -- Vec
v.x = 1.5                     -- ok
v.nope = 1                    -- error: `nope` is not a field of Vec

local write = ffi.cast("write_cb", function(ptr, size, _)
	return size * 2           -- ptr: ffi.ptr<ffi.char>, size: ffi.size_t
end)

local ints = ffi.new("int[4]") -- ffi.array<ffi.int, 4>
local first = ints[0]          -- ffi.int
```

`!ffi` turns it off; the same file still reads as plain Lua.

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
packages all work. A window may open several folders; each document is read against the folder
that contains it, and workspace symbols and pull diagnostics cover all of them.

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
`redundant-return`, `deprecated`, `discard`, and so on. A workspace can set a code's severity or
turn it off in `lye.json`, and a file can control a line or a range with a directive.

Three codes are off unless a workspace turns them on, because the type rules already accept what
they report — `any` is assignable everywhere and a bare `table` is a table, TypeScript's defaults:

- `no-any` reports `any` written in a type;
- `plain-table` reports a bare `table` written in a type;
- `unsafe-any` reports each use of an `any` value — indexing it, calling it, an operator, or
  writing it where a type was named.

`"strict": true` turns all three on as errors. A code named in `severity` keeps the severity
written there, `off` included:

```json
{
	"strict": true,
	"diagnostics": {
		"severity": {
			"redundant-return": "off",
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

`lye check [paths...]` checks a tree in CI, handing each package to a worker (`LYE_WORKERS=1` for
one). Results are cached under `./.lye`; `--cache <dir>` or `LYE_CACHE_DIR` moves it, `--cold` and
`LYE_CACHE=off` disable reuse. `lye init` writes `lye.json`; `lye extensions [dir]` prints the
file extensions the workspace's plugins claim, which is what an editor wrapper needs to attach a
dialect's buffers.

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
