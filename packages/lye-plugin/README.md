# lye-plugin

The plugin system: what a plugin is, how a workspace names one, and what lye hands it.

A plugin is a Lua module that returns a table of hooks. lye calls them where a document is about to
be read and where an editor has asked something about one:

| Hook | Answers | For |
|---|---|---|
| `lower(context)` | the edits that turn a document into Lua | a language that is not Lua: the plugin compiles what it can, lye reads the result |
| `tokens(context)` | extra semantic tokens | colours for a language or a library lye does not know |
| `types(context)` | classes, aliases and provider hooks | a dialect whose types the analyzer does not know: the shipped `ffi` plugin is one |
| `hover(context)` | markdown or `{ contents, from, to }` | what a dialect construct means, where the lowered Lua says nothing |
| `definition(context)` | `{ uri?, from, to }` | where a dialect name is declared |
| `references(context)` | `{ uri?, from, to }[]` | every place a dialect name is written |
| `codeAction(context)` | code actions | a quickfix for a dialect diagnostic |
| `extensions` | a list like `{ "moon" }` | the files a language is written in, so `lye check .` checks them |

A plugin is handed a **context** and nothing else — the document, the text lye reads, and what the
analysis worked out. Nothing about the server is visible, so a plugin cannot come to depend on how
the server happens to be written today.

```lua
-- toysyntax.lua — `let name: type = value` is Lua with a type annotation.
local toy = {}

function toy.lower(context)
	local edits = {}
	for each statement of context.source do
		edits[#edits + 1] = { from = …, to = …, text = "---@type number\nlocal x = 1" }
	end
	return edits
end

function toy.tokens(context)
	-- Spans are in the offsets of `context.source`, the text the editor holds.
	return { { from = 4, to = 10, type = "property" } }
end

return toy
```

The same plugin is what `lye check` reads with: a check loads the plugins a package asked for, and
a file is analysed in the language its package said it is written in. `extensions` is what makes
`lye check .` reach those files at all — a walk that only knew `.lua` would check none of a
MoonScript project.

## Naming one

`lye.json`, beside a package or at the workspace root, lists the plugins that document is read with,
in the order it wants them asked. The package's entries come first, the workspace's after them, and
a path is read from the file that wrote it:

```json
{
	"plugins": [
		"./tools/moonscript.lua",
		"lye-plugin-moonscript",
		"!patterns"
	]
}
```

A path is a file of the workspace's own. A name is a module, resolved the way `require` is: one the
package installed with `lde add`, which is what a plugin installed from lde's registry is, so there
is no plugin registry of lye's own to publish to or to search — `lye-plugin-<name>` is the
convention that keeps one findable. A `!` turns a plugin off: lye's own are on unless a workspace
says otherwise, and the name after the `!` has to be one of those. A name that resolves to nothing,
a file that does not load, and a `!` naming something lye does not ship are each reported through
`window/logMessage` (or the error stream under `lye check`) and then left out: an editor with a
mistyped plugin name still reads Lua.

`lye init [dir]` writes this file with both keys lye reads and nothing said yet.

## `lower`: a language of your own

`lower` answers a list of **edits**. Each replaces a span of the document with new text, which is what
compiling a statement of another language to Lua is:

```lua
---@class lye.plugin.Edit
---@field from integer byte offset of the first byte replaced, 1-based
---@field to integer byte offset one past the last byte replaced, so `from == to` is an insertion
---@field text string what stands there in the lowered text
---@field same boolean? the text is the original span written again, which maps one to one
```

The edits may be written in any order and must not overlap. lye reads the text they make, and carries
every position and every range the other way:

* An offset in material no edit touched is moved by the length the edits before it added or removed.
* An offset inside a replacement the plugin wrote is not moved at all when it is asked about — the
  text that was there is gone — and an answer the analysis produced inside it is reported over the
  whole span the edit replaced. That is the code a reader of the original can be pointed at: a fault
  lye finds in the Lua you wrote lands on the line the reader wrote.
* `same` is the promise that the replacement is the original span written again, which a plugin makes
  when it re-emits a statement unchanged or wraps it in something.

An edit list that overlaps or runs past the document is refused and reported: the document is read as
it was rather than damaged.

Plugins are asked in the order lye has them, and each one's edits are written against the text the
one before it produced — so a plugin for a second language can sit on top of a first.

## `tokens`: colours of your own

`tokens` answers spans to colour, in the offsets of `context.source` — the document as the editor
holds it, which is the text the colour lands on. Each names a token type from the legend lye
advertises: `keyword`, `string`, `number`, `comment`, `operator`, `variable`, `function`, `parameter`,
`type`, `namespace`, `class`, `property`, `method`, `regexp`.

```lua
---@class lye.plugin.Span
---@field from integer byte offset into `context.source`, 1-based
---@field to integer byte offset one past the last byte
---@field type string a token type from the legend
---@field modifiers integer? 1 for `documentation`, the only modifier lye asks for
```

A span a plugin asks for wins over the one lye's own walk found: the string is written around the
conversion in it, so a plugin can colour `%d` inside a literal without hiding the literal. What lye
read *inside text a plugin wrote* is not sent at all — a `local` that exists only in the lowered text
has nowhere to be pointed at in the document — so a plugin that lowers a language is also the one
that colours it.

A plugin that works from `context.parsed` is reading the *lowered* text, and its spans are in those
offsets; `context.map` carries them back, and `context.map:rangeIsWritten(from, to)` says whether a
range has a place in the document at all. Ask the parse tree for what you want rather than walking
every node — `context.parsed:kindCount(ast.KIND.call)` is the index — because the hook is called
again on every keystroke. The shipped colour plugins do exactly that:

```lua
local ast = require("lye-parser.ast")
local KIND, FLAG = ast.KIND, ast.FLAG

local tree = context.parsed
for at = 1, tree:kindCount(KIND.call) do
	local node = tree:kindAt(KIND.call, at)
	local field = tree:field(node) or tree:field(tree:target(node))
	if field == "gsub" then
		local first, last = tree:start(node), tree:stop(node)
		if not map:rangeIsWritten(first, last) then
			local from, to = map:toOriginalRange(first, last)
			spans[#spans + 1] = { from = from, to = to, type = "regexp" }
		end
	end
end
```

## Reading the parse tree

`context.parsed` is a `lye.Tree`: one struct-of-arrays arena, reached by **integer node ids**
(`1 .. tree:nodeCount()`, never 0). There are no per-node tables and no field access — a node's
kind is an integer, a flag is a bit test, and a string is interned once per tree:

```lua
local ast = require("lye-parser.ast")
local KIND, FLAG, STR = ast.KIND, ast.FLAG, ast.STR

tree:kind(id)                 -- KIND.call, KIND.table, KIND["function"], …
tree:kindName(id)             -- "call", for display
tree:is(id, FLAG.METHOD)      -- a method call
tree:start(id), tree:stop(id) -- 1-based inclusive byte span in the text lye read
tree:parent(id)               -- integer id, or nil at the top
tree:callee(id)               -- "require" for a prefix or call, nil otherwise
tree:calleeId(id) == STR.require  -- the same comparison without a string
tree:field(id), tree:op(id), tree:text(id), tree:value(id)
tree:argCount(id), tree:argAt(id, index)   -- -1 = no argument list, 0 = `f()`
tree:childCount(id), tree:childAt(id, index)
tree:target(id), tree:key(id), tree:left(id), tree:right(id), tree:body(id)
```

Lists are a count and an indexed getter (`argCount`/`argAt`, `childCount`/`childAt`,
`bodyCount`/`bodyAt`, `targetCount`/`targetAt`, `iteratorCount`/`iteratorAt`, `fieldCount` plus
`fieldKind/fieldName/fieldKey/fieldValue/fieldSeparator`, `mapCount` plus `mapName/mapKind/mapValue/
mapAnchor`, `elementCount`/`elementAt`). A count of `-1` means the list is absent; `0` means it is
present and empty. `tree:node(id)` makes a by-value `lye.Node` handle carrying the same methods
(`node:kind()`, `node:argCount()`, `node:eachArg()`), which is what hooks are handed when lye is
asking about a particular node. Use the integer id to key a table, never the handle.

Declarations and parser scopes have their own arenas: `tree:declarationCount()` /
`tree:declarationAt(index)` gives a `lye.Declaration` (`name`, `qualifier`, `start`, `stop`,
`valueIndex`, `isFunction`, `inlineType`, …), and `tree:scopeCount()`/`tree:scopeAt(index)` a
`lye.Scope`. The hot names are interned at fixed ids, so `tree:calleeId(id) == STR.require` is the
same test as comparing the string; `require("lye-parser")` exports `KIND`, `FLAG` and `STR` as well.

## `types`: types of your own

`types` is asked once per analysis, before the analyzer resolves the document's names. It answers
the classes and aliases the plugin's constructs declare, and a provider table the analyzer consults
once the namespace exists:

```lua
local doc = require("lye-doc")

function ffi.types(context)
	return {
		annotations = { doc.parse("---@class Vec\n---@field x number\n") },
		diagnostics = { { message = "…", start = 10, stop = 12, severity = 1 } },
		attach = function(resolve)
			local tree = context.parsed
			return {
				-- `node` is a `lye.Node` handle: `node:kind()`, `node:argCount()`, and
				-- `tree:argAt(node:index(), 1)` for the integer API the plugins use internally.
				call = function(node) … end,          -- what a call gives
				field = function(base, baseName, field, offset) … end,
				-- `declaration` is a `lye.Declaration`: `declaration:name()`, `:inlineType()`, …
				parameter = function(declaration) … end,
				-- Keyed by the integer id of the function node, not by a node table.
				callbackReturns = { [nodeId] = type },
			}
		end,
	}
end
```

`annotations` is a list of `lye.doc.File`s, one per declaration block. They are merged into the
document's namespace before the resolver exists, which is why provider hooks are behind `attach`:
it is handed the resolver, so a type the plugin contributes and a class the writer declared mean the
same thing to one another. Every provider hook is optional; the first plugin in workspace order
that answers wins. `parameter` is asked only for a parameter whose own annotation says nothing, and
`callbackReturns` promises what a function literal handed to C returns, by the node id of the
function literal.

A type these hooks take or return is a `lye-doc` handle, not a table. The methods are the API:
`type:kind()` gives the closed kind, `type:is(types.KIND.class)` tests it, `type:field(name)` reads a
field, `type:display()` renders it, and the constructors in `lye-doc.type` (`types.classType`,
`types.object`, `types.union`, …) make one. A handle copied by `types.copy` is a row of its own, so
a provider that changes a field of its answer does not change the type it copied.

The shipped `ffi` plugin is the worked example. It parses every `ffi.cdef` block once, contributes
the classes, aliases and enum constants it declares, types `ffi.new`, `ffi.cast`, `ffi.typeof`,
`ffi.metatype`, `ffi.load` and `ffi.C`, and colours the same block. A metatype's instances carry the
struct's C fields and the metatable's `__index` fields and operators; when `__index` is a table with
a `---@class` annotation, the instance is that class — it displays as the class name and satisfies
`---@param x X` — and otherwise it displays as the C type name. Turn it off with `"!ffi"` and the file
still reads, with `ffi.new("Vec")` typed as the plain `ffi.cdata` its definitions say — the analyzer
has no ffi code in it at all.

## Context

| Field | What it is |
|---|---|
| `uri` | the document |
| `source` | the document as the editor holds it |
| `text` | what lye reads: the lowered text, once a plugin has lowered it |
| `root` | the package the document belongs to, for a plugin with files of its own |
| `parsed` | the parse tree lye read, a `lye.Tree` over integer node ids (`tokens` and `types`) |
| `annotations` | the `---@` annotations the document wrote (`types` only) |
| `callName(node)` | the dotted name a call is written with; `node` is a `lye.Node` handle (`tokens` and `types`) |
| `analysis` | what the analyzer worked out: declarations, variables, classes (`tokens` only) |
| `map` | the way from the text lye reads back to the document (`tokens` only) |
| `typeOf(nodeIdx)` | the type the analyzer gave a node, or nil (`tokens` only) |
| `ownerOf(type)` | the name a value's fields are found under: a class's name, or `string` (`tokens` only) |
| `offset` | the byte offset a hover, definition, reference or action is about, in `source` |
| `diagnostics` | the diagnostics a code-action request carried (`codeAction` only) |

A navigation hook answers in the offsets of `source`. A plugin that reads `parsed` is reading the
lowered text; `map:toLowered(offset)` takes the question there and `map:toOriginalRange` brings an
answer back. The server asks every plugin in workspace order and uses the first answer.


## The plugins lye ships

* `patterns` — a literal handed to a function that reads it as a pattern is not text: the escapes
  and magic characters of `s:gsub("%s+", "-")` are marked inside it, and so are the escapes of a
  `gsub`'s replacement.
* `formats` — the same for a format string: the conversions of `string.format("%d/%s")`, and of
  `string.pack`, `string.unpack`, `string.packsize` and `os.date`.
* `ffi` — the whole `ffi.cdef` dialect. It colours the C (a keyword, a builtin type, the name the
  block declared, a member, a constant an `enum` named) and contributes its types: the classes,
  aliases and enum constants the blocks declare, `ffi.new`/`ffi.cast`/`ffi.typeof`, the functions
  `ffi.load` and `ffi.C` give back, and the signature a callback cast to a C type has. The brackets
  stay the string token lye's walk writes, and the plugin's spans are cut out of it.

These three started in the server. The `ffi` one is the proof that a plugin can carry a dialect
all the way — parse, types and colours — and the tests that they still answer what they used to are
in `lye-plugin`, `lye-analyzer` and `lye-lsp`.

## Layout

`src/source.lua` is the map: edits into a text, and a text's offsets back into the document's.
`src/init.lua` is the loader and the hook calls. `src/plugins/` holds the plugins lye ships, each
`require`d from `SHIPPED` in `init.lua` — a name looked up at runtime would be a file a compiled
binary does not carry.
