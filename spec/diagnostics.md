# Diagnostic catalogue

Every `code` the live pipeline emits: `lye-check` for body findings, `lye-signature` for
annotations and declarations, `lye` for modules and the CLI, and `lye-lexer`/`lye-parser`/
`lye-cdef` for syntax.

Default severity is what the emitter passes before a workspace policy runs. `no-any`,
`plain-table`, `unsafe-any` and `opaque-cdata` are off unless a workspace turns them on through
`lye.json` (or `"strict": true`).

## Style

Every message is a lowercase fragment with no trailing period, one sentence, and backticks around
every identifier, type, operator and module. A mismatch is `expected X, found Y`; absence is
`no field f on T` / `cannot find type T`; an impossible operation is `cannot <verb> ...`; operators
are `operator `+` cannot be applied to T`. A span carries the position, so messages do not say
"this value", "the annotation says", or "but is assigned".

A diagnostic may carry notes: `help:` for a concrete fix and `note:` for context. The default
renderer prints each on its own line as `  = help: …`; `--pretty` uses the rustc layout with the
source line and carets; `--github` appends them to the workflow annotation. An LSP client that
declares `textDocument.publishDiagnostics.relatedInformation` gets them as related information,
otherwise they are appended to the message after a newline.

Each fixture can be run with:

```
lde run -C packages/lye src/main.lua -- check spec/fixtures/diagnostics --no-color --codes
```

## Body findings (`lye-check/src/diag.lua`)

| Code | Default severity | Templates |
|---|---|---|
| `type` | 1 | ``argument to `f`: expected `X`, found `Y` ``; ``expected `X`, found `Y` `` (assignment, return, field and global mismatches; the span names the target); ``field `x`: expected `X`, found `Y` ``; ``table key: expected `X`, found `Y` ``; ``table value: expected `X`, found `Y` ``; ``global `x`: expected `X`, found `Y` ``; `` `type()` never returns `"s"` ``; ``the other operand can never be `v` ``; structural reasons: ``missing field `a` from `T` ``, ``missing fields `a`, `b`, `c` and 4 more from `T` ``, ``field `f`: expected `X`, found `Y` ``, ``no field `f` on `T` `` |
| `call` | 1 | ``cannot call value of type `T` ``; ``cannot call `nil` `` |
| `index` | 1 | ``cannot index value of type `T` ``; ``cannot index `nil` ``; ``cannot index `T` with a number``; ``cannot index `T` with a string``; ``cannot index `T`: pointee type is `void` `` |
| `index-out-of-bounds` | 2 | ``index 5 is out of bounds for `[number, number]` `` |
| `missing-field` | 1 | ``no field `x` on `T` `` (a read, or a write to a closed type); ``no field `x` on `A|B` `` + ``note: `B` has no field `x` `` |
| `unknown-param` | 1 | ``no parameter named `x` `` |
| `unused-local` | 2 | ``unused local `a` `` + ``help: prefix it with `_` if it is intentional`` |
| `undefined-global` | 2 | ``undefined global `x` `` |
| `nil-read` | 1 | ``` `x` is possibly nil ``` / ``value is possibly nil``; ``` `x` is nil ``` / ``value is nil`` |
| `operator` | 1 | ``operator `+` cannot be applied to `T` ``; ``operator `<` cannot be applied to `A` and `B` ``; ``right operand of `+`: expected `T`, found `U` ``; ``left operand of `+`: expected `T`, found `U` `` (only the right operand declares the operator) |
| `missing-argument` | 2 | ``missing argument `x` in call to `f` `` |
| `too-many-arguments` | 2 | ``too many arguments to `f`: expected 3, found 4`` |
| `missing-return` | 1 | ``missing return value of type `T` ``; ``not all paths return a value of type `T` ``; ``wrong number of return values: expected `T, U`, found 1`` |
| `unknown` | 1 | ``cannot index value of type `unknown` ``; ``cannot call value of type `unknown` ``; ``operator `+` cannot be applied to `unknown` `` + ``help: narrow it with a type check first`` |
| `unsafe-any` | 3 (off) | ``unsafe use of value of type `any` `` |
| `no-any` | 1 (off) | `` `any` disables type checking `` + ``help: write the type, or `unknown` if it is not known`` |
| `plain-table` | 1 (off) | `` `table` has no key or value types `` + ``help: write `table<K, V>`, a shape `{ k: T }`, or a class`` |
| `visibility` | 1 | ``field `x` is private to `C` `` |
| `const` | 1 | ``cannot assign to const `x` `` |
| `const-field` | 1 | ``cannot assign to const field `x` `` |
| `dead-code` | 1 | ``unreachable code: `stop` never returns`` |
| `deprecated` | 3 | ``use of deprecated `x` `` |
| `discard` | 2 | ``unused result of `f` `` |
| `metamethod` | 1 | ``unknown metamethod `__pluss` `` + did-you-mean help; ``receiver of `__index`: expected `T` ``; ``receiver of `F`: expected `T`, found `U` `` |

## Declaration findings (`lye-signature`)

| Code | Default severity | Templates |
|---|---|---|
| `invalid-annotation` | 1 | ``invalid type annotation `fun(x:` ``; ``invalid predicate annotation``; ``invalid `@overload` annotation``; ``invalid type `T` in `@field` `` |
| `unknown-type` | 1 | ``cannot find type `X` ``; ``cannot use `Self` outside a class method`` |
| `type` | 1 | ``type argument `number` does not satisfy constraint `ffi.cdata*` ``; ``method `event` does not match its field type: expected `T`, found `U` ``; ``class `C` is missing fields `a`, `b`, `c` and 4 more required by interface `I` ``; ``class `C` does not implement interface `I`: field `f`: expected `T`, found `U` `` |
| `prelude-extension` | 1 | ``cannot extend prelude class `X` `` + ``note: its fields are ignored`` |
| `unresolved-module` | 1 | ``cannot find module `m` `` (a `require` inside a `pcall`-protected function is not reported) |
| `duplicate-type` | 1 | ``duplicate type `X` `` + ``note: first declared in `path` `` |
| `opaque-cdata` | 1 (off) | `` `ffi.cdata*` is an untyped pointer `` + ``help: write `ffi.ptr<T>`, `ffi.array<T, N>` or a cdef struct type`` |

## Module and syntax

| Code | Emitter | Templates |
|---|---|---|
| `missing-module` | `lye` | ``cannot find module `x` `` + ``help: did you mean `pkg.x`?``; ``module `x` requires feature `f` `` / ``module `x` requires features `a`, `b` `` |
| `syntax` | lexer/parser | ``unexpected `:` ``, ``invalid byte 0x7f in source``, ``unterminated string``, ``unterminated long string or comment``, ``unterminated label``, ``malformed number``, ``expected `end`, found `x` ``, ``expected identifier, found `x` ``, ``expected expression, found `x` `` |
| `cdef` | `lye-cdef`, `lye-plugin` | ``expected `int`, found `x` ``, ``expected identifier, found `x` ``, ``cannot find C type `x` ``, plus LuaJIT's own wording with ``, near `x` `` (no line number) |

## Fixture examples

| Code | Fixture | Output after the redesign |
|---|---|---|
| `type` | `type.lua` | ``type — expected `number`, found `"s"` `` |
| `call` | `call.lua` | ``call — cannot call value of type `string` `` |
| `index` | `index.lua` | ``index — cannot index value of type `number` `` |
| `missing-field` | `missing-field.lua` | ``missing-field — no field `b` on `{ a: number }` `` |
| `unknown-param` | `unknown-param.lua` | ``unknown-param — no parameter named `missing` `` |
| `unused-local` | `unused-local.lua` | ``unused-local — unused local `a` `` + help |
| `undefined-global` | `undefined-global.lua` | ``undefined-global — undefined global `noSuchGlobal` `` |
| `nil-read` | `nil-read.lua` | ``` nil-read — `value` is possibly nil ``` |
| `operator` | `operator.lua` | ``operator — operator `#` cannot be applied to `number` `` |
| `missing-argument` | `missing-argument.lua` | ``missing-argument — missing argument `x` in call to `two` `` |
| `too-many-arguments` | `too-many-arguments.lua` | ``too-many-arguments — too many arguments to `two`: expected 2, found 3`` |
| `missing-return` | `missing-return.lua` | ``missing-return — missing return value of type `number` `` |
| `unknown` | `unknown.lua` | ``unknown — cannot index value of type `unknown` `` + help |
| `unsafe-any` | `unsafe-any.lua` | ``no-any — `any` disables type checking``; ``unsafe-any — unsafe use of value of type `any` `` |
| `no-any` | `no-any.lua` | ``no-any — `any` disables type checking`` + help |
| `plain-table` | `plain-table.lua` | ``plain-table — `table` has no key or value types`` + help |
| `visibility` | `visibility.lua` | ``visibility — field `x` is private to `C` `` |
| `const` | `const.lua` | ``const — cannot assign to const `x` `` |
| `dead-code` | `dead-code.lua` | ``dead-code — unreachable code: `stop` never returns`` |
| `deprecated` | `deprecated.lua` | ``deprecated — use of deprecated `old` `` |
| `discard` | `discard.lua` | ``discard — unused result of `compute` `` |
| `metamethod` | `metamethod.lua` | ``metamethod — unknown metamethod `__pluss` `` + did-you-mean help |
