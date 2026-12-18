--- workspace: m2
--- file: main.lua
---@alias ExhKey "keyPress" | "scroll" | "quit"
---@param value never
local function assertNever(value)
	error("unhandled case: " .. tostring(value))
end
---@param key ExhKey
local function literalPartial(key)
	if key == "quit" then return end
	assertNever(key) --! error[type]: unhandled cases: `"keyPress"`, `"scroll"`
end
---@param key ExhKey
local function literalExhaustive(key)
	if key == "keyPress" then return 1
	elseif key == "scroll" then return 2
	elseif key == "quit" then return 3
	else assertNever(key) end
end
---@alias ExhMessage
--- | { type: "keyPress", key: string }
--- | { type: "scroll", dy: number }
--- | { type: "quit" }
---@param message ExhMessage
local function taggedPartial(message)
	if message.type == "quit" then return end
	assertNever(message) --! error[type]: unhandled cases: `"keyPress"`, `"scroll"`
end
---@class ExhKeyPress
---@field type "keyPress"
---@field key string
---@class ExhScroll
---@field type "scroll"
---@field dy number
---@class ExhQuit
---@field type "quit"
---@param message ExhKeyPress | ExhScroll
local function classPartial(message)
	if message.type == "keyPress" then return end
	assertNever(message) --! error[type]: unhandled cases: `"scroll"`
end
---@alias IncompleteKey "a" | "b" | "c"
---@return number
---@param key IncompleteKey
local function incompleteReturn(key) --! error[missing-return]: not all paths return a value of type `number`
	if key == "a" then return 1
	elseif key == "b" then return 2
	end
end
---@alias CompleteKey "a" | "b" | "c"
---@return number
---@param key CompleteKey
local function completeReturn(key)
	if key == "a" then return 1
	elseif key == "b" then return 2
	elseif key == "c" then return 3
	end
end
---@alias OptionalKey "a" | "b"
---@return number?
---@param key OptionalKey
local function optionalReturn(key)
	if key == "a" then return 1 end
end
return { literalPartial, literalExhaustive, taggedPartial, classPartial, incompleteReturn,
	completeReturn, optionalReturn }
