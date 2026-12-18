--[[
	The one place the JIT's limits are raised.

	Rule 11 of the rewrite's LuaJIT rules: every entry point — the language server, `lye check`,
	the benches, the test harness — raises the trace limits once at startup, from one shared
	module. The defaults hold 1000 traces and 512 KiB of machine code, and a run that reaches
	them flushes every trace it compiled and starts again; one parse of a 4.4k-line file reaches
	both, so at the defaults the traces a warm parse needs are never there.

	`lye-lexer` is the lowest package in the graph, so the module lives here and every entry
	point requires it first:

	    require("lye-lexer.jit")

	The require is what applies it: this module is cached, so a second require is a table hit,
	and the limits are set once per process. Everything the entry point requires after it sees
	them.
]]

--- `maxtrace`/`maxmcode` are the cache size: at 2000 the editor's edit loop reached the limit
--- within two edits, flushed every trace and paid the compiler again (29% of edit time, measured
--- with `jit.v`/`jit.p`), so the warm path was never warm. The editor drives this machine; 65535
--- is LuaJIT's clamp and the machine-code arena is doubled to match. A mixed latency run after
--- this change has zero flushes and its end-edit p50 drops from ~248 to ~132 ms.
---
--- `hotloop`/`hotexit` are the recording thresholds: at the defaults a loop is recorded after 56
--- iterations and a side exit after 10, which for this grammar records many short, half-useful
--- traces. Measured over all `packages/*/src` parsed once each (253 files, 107.7k lines), cold:
--- 395-674 ms (3.7-6.2 us/line) at the defaults against 319-379 ms (3.0-3.5 us/line) at 150/250,
--- with 2400-7000 traces started and 240-4300 aborted against 860-930 started and 130-220
--- aborted; the warm pass over the same files is 273-412 ms against 240-287. On the 4.4k-line
--- corpus parsed a hundred times the difference is inside the run-to-run noise (7.7-8.6 ms
--- either way), so the cold saving is not paid for warm.
--- `maxrecord=2000` and `tryside=2` trim the recorder's work on the checker's many short loops
--- without the register-pressure cost `loopunroll` showed on beat.
local ok, jit = pcall(require, "jit")
if ok and jit and jit.opt then
	jit.opt.start("maxtrace=65535", "maxmcode=65536", "hotloop=150", "hotexit=250",
		"maxrecord=2000", "tryside=2")
	-- The engine asserts this flag: an entry point that skipped this module has already started
	-- compiling with the defaults, and raising the limits then would not undo the first flush.
	jit._lyeTraceLimits = true
end

return true
