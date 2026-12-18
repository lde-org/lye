---@class rawState
---@field ptr integer
---@class State
---@field name string
---@field L rawState?
---@param state State
---@param raw rawState
local function take(state, raw) end
---@param state State
local function narrowCall(state)
	local L = assert(state.L, "closed")
	take(state, L)
end
---@param state State
local function mismatchCall(state)
	take(state, 1) --! error[type]: argument to `take`
end
---@alias Ev {name:"a"}|{name:"b", w:number}
---@param e Ev
local function copied(e)
	local name = e.name
	if name == "b" then return e.w end
	return 0
end
---@param e Ev
---@param other Ev
local function copiedBaseReassigned(e, other)
	local name = e.name
	e = other
	if name == "b" then return e.w end --! error[missing-field]
	return 0
end
---@param e Ev
local function copiedReassigned(e)
	local name = e.name
	name = "a"
	if name == "b" then return e.w end --! error[missing-field]
	return 0
end
---@alias EvKind {kind:"a"}|{kind:"b", w:number}
---@param e EvKind
local function copiedFieldWritten(e)
	local k = e.kind
	e.kind = "b"
	if k == "a" then return e.w end --! error[missing-field]
	return 0
end
---@interface Face
---@field path string
---@param m table<string, Face | false>
---@param k string
local function falseEqual(m, k)
	local v = m[k]
	if v == false then
		local held = v --? held: false
		return held
	end
	return nil
end
---@param m table<string, Face | false>
---@param k string
local function falseTruthy(m, k)
	local v = m[k]
	if v then
		local heldTruthy = v --? heldTruthy: interface Face
		return heldTruthy.path
	end
	return nil
end
---@param m table<string, Face | false>
---@param k string
local function falseNonNil(m, k)
	local v = m[k]
	if v ~= nil then
		local heldNonNil = v --? heldNonNil: false|interface Face
		return heldNonNil
	end
	return nil
end
---@class FalseMap
---@field faces table<string, Face | false>
local FalseMap = {}
---@param key string
function FalseMap:set(key)
	self.faces[key] = false
end
---@alias DEvent
--- | { name: "keyPress", text: string? }
--- | { name: "redraw", window: number }
---@param event DEvent
local function earlyGuard(event)
	if event.name ~= "keyPress" then return nil end
	local text = event.text
	if text == nil then return nil end
	return text
end
---@param event DEvent
local function equalityBranch(event)
	if event.name == "keyPress" then
		return event.text
	end
	return nil
end
---@param event DEvent
local function unguarded(event)
	return event.text --! error[missing-field]
end
---@param u { a: number } | { b: string }
local function undiscriminated(u)
	return u.a --! error[missing-field]
end
---@class R.Window
---@field title string
---@class R.MouseMove
---@field name "mouseMove"
---@field window R.Window
---@field x number
---@field y number
---@class R.KeyRelease
---@field name "keyRelease"
---@field key string
---@field modifiers number
---@param e R.MouseMove|R.KeyRelease
local function eventReason(e) end
local function reasonTests()
	local bad = { name = "mouseMove", window = "nope", x = 1, y = 2 }
	eventReason(bad) --! error[type]: window
	---@type R.Window
	local w = { title = "t" }
	eventReason({ name = "mouseMove", window = w, x = 1, y = 2 })
	return w
end
---@class R.Win
---@field title string
---@alias R.Modifiers { shift: boolean, lock: boolean, ctrl: boolean, alt: boolean, super: boolean }
---@alias R.Event
--- | { window: R.Win, name: "mouseMove", x: number, y: number }
--- | { window: R.Win, name: "keyPress", key: string, modifiers: R.Modifiers }
---@type R.Modifiers
local NO_MODIFIERS = { shift = false, lock = false, ctrl = false, alt = false, super = false }
---@param e R.Event
local function handleEvent(e) end
local function aliasReason()
	---@type R.Win
	local win = { title = "t" }
	handleEvent({ name = "keyPress", window = win, key = "f12", modifiers = NO_MODIFIERS })
	handleEvent({ name = "keyPress", window = win, key = "f12", modifiers = 5 }) --! error[type]: modifiers
	return win, NO_MODIFIERS
end
---@alias R2.Mouse { name: "mouseMove", x: number, y: number }
---@alias R2.Key { name: "keyPress", key: string, modifiers: R.Modifiers }
---@alias R2.Event R2.Mouse|R2.Key
---@alias R2.WindowEvent { name: "close" }
---@param e R2.Event|R2.WindowEvent
local function handleNested(e) end
local function nestedReason()
	handleNested({ name = "keyPress", key = "f12", modifiers = 5 }) --! error[type]: modifiers
end
---@alias Cmd
--- | { type: "endRendering" }
--- | { type: "setViewport", x: number }
--- | { type: "a" }
--- | { type: "b" }
--- | { type: "c" }
--- | { type: "d" }
---@param commands Cmd[]
local function commandLoop(commands)
	for _, command in ipairs(commands) do
		if command.type == "setViewport" then
			print(command.x)
		elseif command.type == "endRendering" then
			error("x")
		end
	end
end
---@alias Mode "a"|"b"
---@param m Mode
local function aliasNever(m)
	if m == "a" then return 1 end
	if m == "b" then return 2 end
	local rest = m --? rest: never
	return rest
end
---@param entry table<string, unknown>
local function mapMissingField(entry)
	if entry.isParsed ~= true then return false end
	local same = entry --? same: table<string, unknown>
	return entry.isParsed, same
end
local function typeAliasGuard()
	local value = "other"
	local kind = type(value)
	if kind == "number" then
		local total = value + 1
		return total
	elseif kind == "string" then
		return value:upper()
	end
	return value
end
local function typeAliasReassigned()
	local value = 5
	local kind = type(value)
	value = "s"
	if kind == "number" then
		return value + 1 --! error[operator]: operator `+`
	end
	return value
end
return { take, narrowCall, mismatchCall, copied, copiedBaseReassigned, copiedReassigned,
	copiedFieldWritten, falseEqual, falseTruthy, falseNonNil, FalseMap, earlyGuard, equalityBranch, unguarded,
	undiscriminated, eventReason, reasonTests, aliasReason, nestedReason, commandLoop,
	aliasNever, mapMissingField, typeAliasGuard, typeAliasReassigned }
