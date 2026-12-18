--- workspace: m1
--- file: main.lua
---@class Builder
---@field value number
---@field add fun(self: Self, amount: number): Self
local Builder = {}
---@class Extra: Builder
---@field label string
local Extra = {}
---@param b Extra
local function use(b)
	local nextBuilder = b:add(1)
	local text: string = nextBuilder.label --! error[type]: global `string`: expected `stringlib`, found `string`
--?                   ^ Extra
	return text
end
