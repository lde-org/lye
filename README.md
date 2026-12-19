<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/lye-logo-dark.svg">
  <img src="assets/lye-logo-light.svg" alt="lye" width="420">
</picture>

**A fast, type-checking language server for LuaJIT.**

Catches the bugs your tests don't, understands `ffi.cdef`, and answers in milliseconds.<br>
One standalone binary. No Lua install, no config, no runtime to set up.

[Install](#install) · [Editors](#editors) · [What it checks](#what-it-checks) · [Speed](#speed) · [Guide](docs/guide.md)

</div>

---

```lua
---@class User
---@field name string
---@field age integer?

---@param user User
local function describe(user)
	return user.name .. " is " .. user.age
	--                             ^ error: `user.age` is possibly nil
end

local ffi = require("ffi")
ffi.cdef[[ typedef struct { double x, y; } Vec; ]]

local v = ffi.new("Vec")   -- v: Vec, straight from the C declaration
v.z = 1                    -- error: no field `z` on `Vec`
```

## Why lye

- **It finds real bugs.** Values that may be `nil`, misspelled fields, wrong argument types, missing
  returns. Type mismatches are errors, not hints, and `lye check` fails your CI on them.
- **It reads your code, not just your annotations.** Types come from assignments, calls, returns
  and `if` checks. Annotations help where inference can't see (a library's API, data from outside),
  but you don't need them to get value on day one.
- **It speaks LuaJIT.** Every `ffi.cdef` block becomes real types: structs, pointers, arrays,
  enums, callbacks. `ffi.new("Vec")` is a `Vec`, and `jit.os == "Windows"` branches are checked
  for the platform you target.
- **It's fast.** Diagnostics land before you've lifted your finger off the key, and the server stays
  small however long it runs.
- **It's a real type system.** Generics, overloads, unions, narrowing, `Self`, and TypeScript-style
  type-level tools (conditional, mapped and template literal types) when you need them.

|                                                            | lye |    LuaLS     | EmmyLua-RS |
| ---------------------------------------------------------- | :-: | :----------: | :--------: |
| `ffi.cdef` turned into typed C declarations, automatically | ✅  | partial [^1] |     —      |
| Generic classes and functions                              | ✅  | partial [^2] |     ✅     |
| Overloads chosen at the call site                          | ✅  | partial [^3] |     ✅     |
| Type errors are errors by default                          | ✅  |    config    |   config   |
| [lde](https://lde.sh) projects resolve with zero config    | ✅  |      —       |     —      |
| Plugins for other languages that compile to Lua            | ✅  |   partial    |     —      |

[^1]: LuaLS reads cdefs only through a manual reload command and maps 64-bit scalars to `integer`; lye reads every block as you type and keeps the C types.

[^2]: [LuaLS #1861](https://github.com/LuaLS/lua-language-server/issues/1861).

[^3]: [LuaLS #1456](https://github.com/LuaLS/lua-language-server/issues/1456).

## Install

### VS Code

Install **lye** from the [Visual Studio Marketplace](https://marketplace.visualstudio.com/items?itemName=lde-org.lye).
The extension brings its own server, so there is nothing else to install. Want the newest build?
Use **Switch to Pre-Release Version** on the extension page: a preview is published every night.

### The `lye` binary

Download the binary for your platform from the
[latest release](https://github.com/lde-org/lye/releases/latest), or from
[nightly](https://github.com/lde-org/lye/releases/tag/nightly) for the newest build:

| Platform            | File                      |
| ------------------- | ------------------------- |
| Linux x86-64        | `lye-linux-x86-64`        |
| Linux ARM64         | `lye-linux-aarch64`       |
| macOS Intel         | `lye-macos-x86-64`        |
| macOS Apple silicon | `lye-macos-aarch64`       |
| Windows x86-64      | `lye-windows-x86-64.exe`  |
| Windows ARM64       | `lye-windows-aarch64.exe` |

Put it on your `PATH` as `lye` (`chmod +x` it on Linux and macOS). That's the whole install.

To build from source instead, install [lde](https://lde.sh) and run `tools/compile.sh`.

## Editors

**VS Code:** install the extension above.

**Neovim** (0.11+):

```lua
vim.lsp.config("lye", {
	cmd = { "lye", "--stdio" },
	root_markers = { "lde.json", "lye.json", ".git" },
	filetypes = { "lua" },
})
vim.lsp.enable("lye")
```

**Zed:** install [`editors/zed`](editors/zed) as a dev extension.

**Anything else:** lye speaks the Language Server Protocol over stdio: run `lye --stdio`.

## Check a project from the command line

```sh
lye check            # the current directory
lye check src tests  # specific paths
```

```text
src/users.lua:7:32: error: `user.age` is possibly nil
src/vec.lua:12:1: error: no field `z` on `Vec`
lye: 2 files checked, 2 errors
```

`lye check` exits with `1` when it finds problems, so it drops straight into CI. Results are cached
in `.lye/`, so a second run over unchanged files takes a fraction of a second. Add `--pretty` for
source excerpts with carets.

`lye format` lays out Lua files; `lye init` writes a starter `lye.json`.

## What it checks

lye reports a problem as an error when the code can go wrong at runtime:

- **`nil` where a value is needed:** fields that may be missing, functions that can return `nil`,
  table lookups that may miss. `if x then`, `if not x then return end`, `x or default`, `assert(x)`
  and `type(x) == "string"` all narrow the type, so a checked value is clean.
- **Wrong types:** arguments, returns, assignments to annotated variables and fields, arithmetic on
  strings, calling something that isn't a function.
- **Typos:** unknown fields on classes, records and C structs; unknown methods; undefined globals.
- **C mistakes:** wrong struct fields, pointer and array mismatches, constant indexes out of bounds,
  callbacks with the wrong signature.
- **Code smells:** unused locals, unreachable code, discarded results, deprecated APIs.

Every diagnostic has a stable code (`type`, `missing-field`, `unused-local`, …) that you can tune per
project in `lye.json`, or per line:

```lua
---@diagnostic disable-next-line: unused-local
local deliberate = 1
```

## Types, when you want them

Annotations use the familiar LuaLS `---@` syntax:

```lua
---@generic T
---@param list T[]
---@param keep fun(item: T): boolean
---@return T[]
local function filter(list, keep) ... end

local names = filter({ "ada", "grace" }, function(name) return #name > 3 end) -- string[]

---@type integer
local count = 0
```

And when you need more, the type system goes as far as TypeScript's:

```lua
---@alias Shape { kind: "circle", radius: number } | { kind: "square", side: number }

---@param shape Shape
local function area(shape)
	if shape.kind == "circle" then
		return math.pi * shape.radius ^ 2 -- shape is the circle here
	end
	return shape.side ^ 2               -- and the square here
end
```

Generics with constraints, overloads, `Self`, `const` fields, `---@opaque` nominal types,
`Partial`/`Pick`/`Omit`, `keyof`, conditional, mapped and template literal types are all there.
Someone even wrote [a Brainfuck interpreter](tools/type-brainfuck.lua) in it.

## LuaJIT FFI

```lua
local ffi = require("ffi")
ffi.cdef[[
	typedef struct { int width, height; uint8_t *pixels; } Image;
	typedef void (*on_frame)(Image *image, double dt);
]]

local image = ffi.new("Image")          -- Image
local row = image.pixels + image.width  -- ffi.ptr<ffi.uint8_t>
local tick = ffi.cast("on_frame", function(img, dt)
	-- img: ffi.ptr<Image>, dt: number, from the C declaration
end)
```

C types are ordinary types: they flow through your functions, show up in hover and completion, and
mismatches are errors. See the [guide](docs/guide.md#luajit-and-ffi) for the full type mapping.

## Speed

Measured with [`editors/vscode/tests/compare.mjs`](editors/vscode/tests/compare.mjs), which drives
each server the way its editor does. Medians on an Intel i7-9700F, Linux; LuaLS 3.19.1, EmmyLua-RS
0.25.1.

**A 58-line file**

|                         |          lye |    LuaLS |  EmmyLua-RS |
| ----------------------- | -----------: | -------: | ----------: |
| keystroke → diagnostics |  **12.3 ms** | 201.1 ms |    503.8 ms |
| hover                   |      0.25 ms |  1.02 ms | **0.18 ms** |
| completion              |      0.75 ms |  8.01 ms | **0.67 ms** |
| memory                  | **24.1 MiB** | 44.6 MiB |    68.8 MiB |

**A 2,357-line file**

|                         |         lye |        LuaLS | EmmyLua-RS |
| ----------------------- | ----------: | -----------: | ---------: |
| keystroke → diagnostics |  **270 ms** |       655 ms |     593 ms |
| semantic tokens         | **11.4 ms** |     137.4 ms |    23.3 ms |
| memory                  |    83.8 MiB | **64.9 MiB** |  110.7 MiB |

Keystroke times include each server's own debounce, which is part of what you wait for.

## Configuration

Most projects need none. For an [lde](https://lde.sh) project, lye finds `lde.json`, resolves
`require` through `target/`, and runs `lde sync` for you when dependencies are missing.

Anything else goes in `lye.json` at the project root. It has a
[schema](schemas/lye.schema.json), so your editor completes it:

```json
{
	"$schema": "https://raw.githubusercontent.com/lde-org/lye/master/schemas/lye.schema.json",
	"requirePaths": ["lib/?.lua", "vendor/?/init.lua"],
	"strict": true,
	"exclude": ["vendor/**"],
	"diagnostics": { "severity": { "unused-local": "warning" } }
}
```

`"strict": true` also forbids `any` and bare `table` in annotations, for codebases that want every
value typed.

## Learn more

- **[The guide](docs/guide.md):** every type feature, the FFI type hierarchy, plugins, lde
  integration, platform targets, diagnostics and the command line, in detail.
- **[Diagnostic codes](spec/diagnostics.md)**
- **[Plugins](packages/lye-plugin):** teach lye a language that compiles to Lua.

## License

[MIT](LICENSE)
