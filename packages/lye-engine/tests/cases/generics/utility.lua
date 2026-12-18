--- workspace: m3
--- file: main.lua
---@class PartialNode
---@field x number
---@field y number
---@type Partial<PartialNode>
local partial = { x = 1 } --? partial: { x: number?, y: number? }
local partialX = partial.x --? partialX: number?
local partialY = partial.y --? partialY: number?
---@class PatchTarget
---@field width number
---@field title string
---@param patch Partial<PatchTarget>
---@return string?
local function titleOf(patch)
	return patch.title
end
local title = titleOf({ width = 1 }) --? title: string?
---@class FullNode
---@field x number
---@field y number
---@param node FullNode
local function takeFullNode(node) end
---@type Partial<FullNode>
local partialFull = { x = 1, y = 2 }
takeFullNode(partialFull) --! error[type]: argument to `takeFullNode`
---@class Needed
---@field x number
---@field y? number
---@type Required<Needed>
local goodRequired = { x = 1, y = 2 } --? goodRequired: { x: number, y: number }
local goodY = goodRequired.y --? goodY: number
---@class Needed
---@field x number
---@field y? number
---@type Required<Needed>
local missingRequired = { x = 1 } --! error[type]: missing
---@class PickBase
---@field id integer
---@field note? string
---@class PickChild: PickBase
---@field name string
---@field count number
---@type Pick<PickChild, "id" | "name">
local pickedValue = { id = 1, name = "n" } --? pickedValue: { id: integer, name: string }
local pickedId = pickedValue.id --? pickedId: integer
local pickedName = pickedValue.name --? pickedName: string
---@class OmitBase
---@field id integer
---@field note? string
---@class OmitChild: OmitBase
---@field name string
---@field count number
---@type Omit<OmitChild, "count" | "note">
local omittedValue = { id = 1, name = "n" } --? omittedValue: { id: integer, name: string }
---@class NeedPick
---@field id integer
---@field name string
---@type Pick<NeedPick, "id" | "name">
local needPickValue = { id = 1 } --! error[type]: `name`
---@class ExtraPick
---@field id integer
---@field name string
---@type Pick<ExtraPick, "id">
local extraPickValue = { id = 1, name = "n" } --! error[type]: `name`
---@class AliasNode
---@field x number
---@field y string
---@alias OptAlias<T> Partial<T>
---@type OptAlias<AliasNode>
local aliasPartial = { x = 1 } --? aliasPartial: { x: number?, y: string? }
---@interface FaceBase
---@field id integer
---@field name string
---@interface FaceChild: FaceBase
---@field count number
---@type Omit<FaceChild, "name">
local interfaceOmit = { id = 1, count = 2 } --? interfaceOmit: { count: number, id: integer }
---@type Partial<{ a: number, b: string }>
local shapePartial = {} --? shapePartial: { a: number?, b: string? }
---@type Partial<{ a: number }>
local shapeSmall = { a = 1 }
---@type { a: number }
local shapeFull = shapeSmall --! error[type]
---@class GenericBase<T>
---@field id T
---@class GenericChild<T>: GenericBase<T>
---@field name string
---@type Partial<GenericChild<integer>>
local genericPartial = {}
local genericId = genericPartial.id --? genericId: integer?
local genericName = genericPartial.name --? genericName: string?
return { partial, partialX, partialY, title, goodRequired, goodY, pickedValue, pickedId,
	pickedName, omittedValue, aliasPartial, interfaceOmit, shapePartial, genericPartial,
	genericId, genericName }
