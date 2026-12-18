--- workspace: m6
--- file: main.lua
---@class Page
---@field category "albums"|"artists"|"tracks"|nil
---@param app any
---@param page Page
local function view(app, page)
	local category = page.category
	local search = app.services.search
	local albums, artists, tracks = search:results()
	local items = category == "albums" and albums or category == "artists" and artists or tracks
	if category == "albums" then return items end
	if category == "artists" then return items end
end
