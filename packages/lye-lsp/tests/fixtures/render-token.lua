
---@class wonderland.plugin.Render<Message>: wonderland.Plugin, { onWindowCreate: Message }
---@field windowPlugin wonderland.plugin.Window<any>
---@field mainCtx wonderland.plugin.Render.Context?
---@field contexts table<wonderland.RenderWindow, wonderland.plugin.Render.Context>
---@field targets { surface: wonderland.Surface, draw: fun(encoder: hood.CommandEncoder, view: hood.TextureView, width: number, height: number), width: number, height: number }[] # The surfaces the app fills, in the order they were made
---@field sharedResources wonderland.plugin.Render.SharedResources?
---@field device hood.Device? # Made when a window is first registered: see `RenderPlugin:getDevice`
---@field depthFormat string? # The depth format this device draws with, worked out with the first pipeline
---@field presentMode string # How frames reach the display
---@field draw fun(self: wonderland.plugin.Render, context: wonderland.plugin.Render.Context)
---@field getContext fun(self: wonderland.plugin.Render, window: wonderland.RenderWindow): wonderland.plugin.Render.Context
---@field getDevice fun(self: wonderland.plugin.Render): hood.Device
---@field size fun(self: wonderland.plugin.Render, window: wonderland.RenderWindow): number, number
---@field getPixels fun(self: wonderland.plugin.Render, context: wonderland.plugin.Render.Context): string?, string?
---@field target fun(self: wonderland.plugin.Render, width: number, height: number, opts: { format: string?, draw: fun(encoder: hood.CommandEncoder, view: hood.TextureView, width: number, height: number)? }?): wonderland.Surface
local RenderPlugin = {}
function RenderPlugin:target(width, height, opts)
	local surface = assert(self.sharedResources).textureManager:renderTarget(width, height, opts)
	local draw = opts ~= nil and opts.draw or nil

	if draw ~= nil then
		self.targets[#self.targets + 1] = { surface = surface, draw = draw, width = width, height = height }
	end

	return surface
end
