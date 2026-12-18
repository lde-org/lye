--- workspace: m2
--- file: main.lua
---@class Shaped
---@field n number
---@class Piece
---@field atlas number
---@field shaped Shaped?
---@class Font
---@field pieces Piece[]
local Font = {}
function Font:loopFor()
	local pieces = self.pieces
	for index = 1, #pieces do
		local piece = pieces[index]
		local shaped = piece.shaped --? shaped: Shaped?
		local pieceChecked = piece --? pieceChecked: Piece
		if shaped == nil then
			piece.shaped = { n = 1 }
		end
		return pieceChecked
	end
end
function Font:loopWhile()
	local pieces = self.pieces
	local index = 1
	while index <= #pieces do
		local piece = pieces[index]
		local shaped = piece.shaped --? shaped: Shaped?
		local pieceChecked = piece --? pieceChecked: Piece
		if shaped == nil then
			piece.shaped = { n = 1 }
		end
		return pieceChecked
	end
end
function Font:loopRepeat()
	local pieces = self.pieces
	local index = 1
	repeat
		if index <= #pieces then
			local piece = pieces[index]
			local shaped = piece.shaped --? shaped: Shaped?
			local pieceChecked = piece --? pieceChecked: Piece
			if shaped == nil then
				piece.shaped = { n = 1 }
			end
			return pieceChecked
		end
		index = index + 1
	until index > #pieces
end
function Font:sameIterationWrite()
	local pieces = self.pieces
	for index = 1, #pieces do
		local piece = pieces[index]
		piece.shaped = { n = 1 }
		local s = piece.shaped --? s: Shaped
		return s
	end
end
---@class UI
---@field frameInterval number
---@class PluginsUI
---@field ui UI
---@class Screen
---@field plugins PluginsUI
local Screen = {}
function Screen:draw() end
---@return Screen screen
---@return fun(): number boxes
local function make() return Screen, function() return 1 end end
local function nestedDeclared()
	local screen, boxes = make()
	screen.plugins.ui.frameInterval = 0
	screen:draw()
	return screen.plugins.ui.frameInterval + boxes()
end
local function plainNestedShape()
	local t = {}
	t.a = { b = 0 }
	t.a.b = 1
	local n = t.a.b --? n: number
	return n
end
---@class W
---@field width number
---@class PluginsW
---@field ui W
---@class SWindow
---@field window W
---@field plugins PluginsW
---@return SWindow
local function newWindow() return {} --[[@as SWindow]] end
local function declaredClassNested()
	local s = newWindow()
	s.window.width = 2
	local keep = s --? keep: SWindow
	s.plugins.ui.width = 3
	local again = s --? again: SWindow
	return keep, again
end
return { Font, Screen, make, nestedDeclared, plainNestedShape, newWindow, declaredClassNested }
