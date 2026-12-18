---@meta lde-build

--- The guest build-script interface installed as `lde-build` (and `lpm-build`) in the state a
--- package's build.lua runs in. It exposes only the methods and fields that cross the state
--- boundary from `lde.build.Instance`; `dependency` is guest-only.
---@class lde.build.Instance
---@field outDir string
---@field cacheDir string
---@field gccBin string
---@field target string
---@field features table<string, boolean>
---@field fetch fun(self: lde.build.Instance, url: string): string
---@field write fun(self: lde.build.Instance, rel: string, content: string)
---@field read fun(self: lde.build.Instance, rel: string): string
---@field extract fun(self: lde.build.Instance, rel: string, dest: string)
---@field copy fun(self: lde.build.Instance, rel: string, dest: string)
---@field delete fun(self: lde.build.Instance, rel: string)
---@field move fun(self: lde.build.Instance, rel: string, dest: string)
---@field exists fun(self: lde.build.Instance, rel: string): boolean
---@field scan fun(self: lde.build.Instance, rel: string, glob?: string): string[]
---@field sh fun(self: lde.build.Instance, cmd: string)
---@field cc fun(self: lde.build.Instance, args: string[]): string, string
---@field feature fun(self: lde.build.Instance, name: string): boolean
---@field dependency fun(self: lde.build.Instance, alias: string): string
local build = {}

return build
