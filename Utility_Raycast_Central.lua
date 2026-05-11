-- Utility_Raycast_Central: Robust tagging-based raycasting
local CollectionService = game:GetService("CollectionService")
local Workspace = game:GetService("Workspace")
local Players = game:GetService("Players")

local Utility_Raycast_Central = {}

local mouse = Players.LocalPlayer:GetMouse()

local TAG_IGNORE = "BuildingToolIgnore"

local function castFromScreenPoint(screenX: number, screenY: number)
	local camera = Workspace.CurrentCamera
	if not camera then
		return nil
	end

	local unitRay = camera:ScreenPointToRay(screenX, screenY)

	local raycastParams = RaycastParams.new()
	raycastParams.FilterType = Enum.RaycastFilterType.Exclude
	raycastParams.FilterDescendantsInstances = CollectionService:GetTagged(TAG_IGNORE)
	raycastParams.IgnoreWater = true

	local result = Workspace:Raycast(unitRay.Origin, unitRay.Direction * 1000, raycastParams)

	-- Secondary whitelist raycast for gizmos (always runs, never affects main result)
	local gizmoParams = RaycastParams.new()
	gizmoParams.FilterType = Enum.RaycastFilterType.Include
	gizmoParams.FilterDescendantsInstances = {workspace:WaitForChild("GUI_Gizmo")}
	local gizmoResult = Workspace:Raycast(unitRay.Origin, unitRay.Direction * 1000, gizmoParams)

	if not result then
		return {
			GizmoResult = gizmoResult
		}
	end

	-- Build a surface-aligned CFrame (plane from normal) - unchanged
	local normal = result.Normal
	local position = result.Position

	local right = normal:Cross(Vector3.new(0, 1, 0))
	if right.Magnitude < 0.01 then
		right = normal:Cross(Vector3.new(1, 0, 0))
	end
	right = right.Unit

	local forward = right:Cross(normal).Unit

	local surfaceCFrame = CFrame.fromMatrix(position, right, normal, -forward)

	-- Return extended data WITHOUT breaking old usage
	return {
		Instance = result.Instance,
		Position = position,
		Normal = normal,
		Material = result.Material,
		SurfaceCFrame = surfaceCFrame,
		Distance = result.Distance,
		GizmoResult = gizmoResult
	}
end

function Utility_Raycast_Central:CastFromScreenPoint(screenX: number, screenY: number)
	return castFromScreenPoint(screenX, screenY)
end

-- Always get fresh exclude list on call — no caching issues
function Utility_Raycast_Central:GetMouseTarget()
	return castFromScreenPoint(mouse.X, mouse.Y)
end

function Utility_Raycast_Central:GetMouseHitPosition()
	local result = self:GetMouseTarget()
	if result then
		return result.Position
	end
	return mouse.Hit.Position
end

return Utility_Raycast_Central
