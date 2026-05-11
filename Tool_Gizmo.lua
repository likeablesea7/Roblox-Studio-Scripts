local Tool_Gizmo = {}

local RunService = game:GetService("RunService")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)  -- added for HoveredGizmo
local Utility_Raycast_Central = require(game.ReplicatedStorage.Utility_Raycast_Central)

local boundingBox = workspace.Parts_Active:WaitForChild("BoundingBox")
local Highlight = workspace.GUI_Gizmo:WaitForChild("Highlight")

local previousGizmo = nil
local lastRuntimeMode = "Initialized"

local ArrowX = workspace.GUI_Gizmo.Arrows:WaitForChild("ArrowX")
local Arrow_X = workspace.GUI_Gizmo.Arrows:WaitForChild("Arrow_X")
local ArrowY = workspace.GUI_Gizmo.Arrows:WaitForChild("ArrowY")
local Arrow_Y = workspace.GUI_Gizmo.Arrows:WaitForChild("Arrow_Y")
local ArrowZ = workspace.GUI_Gizmo.Arrows:WaitForChild("ArrowZ")
local Arrow_Z = workspace.GUI_Gizmo.Arrows:WaitForChild("Arrow_Z")

local SphereX = workspace.GUI_Gizmo.Spheres:WaitForChild("SphereX")
local Sphere_X = workspace.GUI_Gizmo.Spheres:WaitForChild("Sphere_X")
local SphereY = workspace.GUI_Gizmo.Spheres:WaitForChild("SphereY")
local Sphere_Y = workspace.GUI_Gizmo.Spheres:WaitForChild("Sphere_Y")
local SphereZ = workspace.GUI_Gizmo.Spheres:WaitForChild("SphereZ")
local Sphere_Z = workspace.GUI_Gizmo.Spheres:WaitForChild("Sphere_Z")

local RingX = workspace.GUI_Gizmo.Rings:WaitForChild("RingX")
local RingY = workspace.GUI_Gizmo.Rings:WaitForChild("RingY")
local RingZ = workspace.GUI_Gizmo.Rings:WaitForChild("RingZ")

local RingX_1 = workspace.GUI_Gizmo.Rings:WaitForChild("RingX_1")
local RingY_1 = workspace.GUI_Gizmo.Rings:WaitForChild("RingY_1")
local RingZ_1 = workspace.GUI_Gizmo.Rings:WaitForChild("RingZ_1")

local RingX_Proxy = workspace.GUI_Gizmo.Rings:WaitForChild("RingX_Proxy")
local RingY_Proxy = workspace.GUI_Gizmo.Rings:WaitForChild("RingY_Proxy")
local RingZ_Proxy = workspace.GUI_Gizmo.Rings:WaitForChild("RingZ_Proxy")

local Arrows_Offset = 1
local Spheres_Offset = .5
local Rings_Offset = 5
local DefaultRingSize = Vector3.new(8.84, 8.84, 0.24)
local DefaultRing_1Size = Vector3.new(8.72, 8.72, 0.12)
local DefaultProxyRingSize = 9.4
local DefaultProxyRingThickness = 0.24

local DistanceClamp = 20
local DistanceScaleRate = .055
local DistanceOffsetRate = 0.14

local DefaultArrowSize = ArrowX.Size
local DefaultSphereSize = SphereX.Size

local RingLevel1_MinScale = 0
local RingLevel1_MaxScale = 2
local RingLevel2_MinScale = 2
local RingLevel2_MaxScale = 9999

-- ==========================================================
-- GIZMO MODE CONTROL
-- ==========================================================

local MoveGizmos = {ArrowX, Arrow_X, ArrowY, Arrow_Y, ArrowZ, Arrow_Z}
local ScaleGizmos = {SphereX, Sphere_X, SphereY, Sphere_Y, SphereZ, Sphere_Z}
local RotateGizmos = {
	RingX, RingY, RingZ,
	RingX_1, RingY_1, RingZ_1,
	RingX_Proxy, RingY_Proxy, RingZ_Proxy
}

local AllGizmos = {}

for _, group in ipairs({MoveGizmos, ScaleGizmos, RotateGizmos}) do
	for _, g in ipairs(group) do
		table.insert(AllGizmos, g)
	end
end

-- runtime gizmo mode resolver
local function ResolveRuntimeGizmoMode()

	-- Prevent runtime mode changes while dragging a gizmo
	if Manager_Central.DraggedGizmo then
		return
	end

	if #Manager_Central.SelectedParts == 0 or Manager_Central.CursorDragging == true then

		Manager_Central.RuntimeGizmoMode = nil
	elseif #Manager_Central.SelectedParts == 1 and Manager_Central.GizmoMode == "Scale" then
		Manager_Central.RuntimeGizmoMode = "Scale"
	else
		Manager_Central.RuntimeGizmoMode = Manager_Central.GizmoMode
	end
end

local function SetGizmoEnabled(gizmo, enabled)

	local gui = gizmo:FindFirstChildWhichIsA("BillboardGui", true)

	if enabled then
		gizmo.CanQuery = true

		-- Restore baseline transparency
		if gizmo.Name:find("Proxy") then
			gizmo.Transparency = 1

		elseif gizmo.Name:find("Sphere") then
			gizmo.Transparency = 0.3

		else
			gizmo.Transparency = 0.5
		end

		if gui then
			gui.Enabled = true
		end

	else
		gizmo.CanQuery = false
		gizmo.Transparency = 1

		if gui then
			gui.Enabled = false
		end
	end
end

local function ApplyGizmoMode()

	local mode = Manager_Central.RuntimeGizmoMode

	if mode == lastRuntimeMode then
		return
	end

	lastRuntimeMode = mode
	-- Notify systems that gizmo mode changed (used for bbox orientation sync)
	Manager_Central.GizmoModeChanged:Fire(mode)

	local enabledGroup = nil

	if mode == "Move" then
		enabledGroup = MoveGizmos
	elseif mode == "Scale" then
		enabledGroup = ScaleGizmos
	elseif mode == "Rotate" then
		enabledGroup = RotateGizmos
	end

	for _, gizmo in ipairs(AllGizmos) do
		local shouldEnable = enabledGroup and table.find(enabledGroup, gizmo)
		SetGizmoEnabled(gizmo, shouldEnable and true or false)
	end

	-- Clear hover + drag if mode disabled or mismatched
	if not enabledGroup then
		Manager_Central.HoveredGizmo = nil
		Manager_Central.DraggedGizmo = nil
	end

	-- Clear highlight if previous gizmo is now disabled
	if previousGizmo and not previousGizmo.CanQuery then
		Highlight.Adornee = nil
		previousGizmo = nil
	end
end

local function updateGizmos()
	ResolveRuntimeGizmoMode()
	ApplyGizmoMode()
	local halfX = boundingBox.Size.X / 2
	local halfY = boundingBox.Size.Y / 2
	local halfZ = boundingBox.Size.Z / 2

	-- Distance scaling (arrows + spheres only)
	local cam = workspace.CurrentCamera
	local dist = (cam.CFrame.Position - boundingBox.Position).Magnitude
	local effDist = math.max(dist, DistanceClamp)
	local scaleFactor = effDist * DistanceScaleRate
	local offsetAdj = (effDist) * DistanceOffsetRate

	-- ArrowX
	local weld = ArrowX:FindFirstChild("Weld")
	local pos = weld.C1.Position ; weld.C1 = CFrame.new(halfX + Arrows_Offset + offsetAdj, pos.Y, pos.Z) * (weld.C1 - pos)
	ArrowX.Size = DefaultArrowSize * scaleFactor

	-- Arrow-X
	weld = Arrow_X:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(-halfX - Arrows_Offset - offsetAdj, pos.Y, pos.Z) * (weld.C1 - pos)
	Arrow_X.Size = DefaultArrowSize * scaleFactor

	-- ArrowY
	weld = ArrowY:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, halfY + Arrows_Offset + offsetAdj, pos.Z) * (weld.C1 - pos)
	ArrowY.Size = DefaultArrowSize * scaleFactor

	-- Arrow-Y
	weld = Arrow_Y:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, -halfY - Arrows_Offset - offsetAdj, pos.Z) * (weld.C1 - pos)
	Arrow_Y.Size = DefaultArrowSize * scaleFactor

	-- ArrowZ
	weld = ArrowZ:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, pos.Y, halfZ + Arrows_Offset + offsetAdj) * (weld.C1 - pos)
	ArrowZ.Size = DefaultArrowSize * scaleFactor

	-- Arrow-Z
	weld = Arrow_Z:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, pos.Y, -halfZ - Arrows_Offset - offsetAdj) * (weld.C1 - pos)
	Arrow_Z.Size = DefaultArrowSize * scaleFactor

	-- SphereX
	weld = SphereX:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(halfX + Spheres_Offset + offsetAdj, pos.Y, pos.Z) * (weld.C1 - pos)
	SphereX.Size = DefaultSphereSize * scaleFactor

	-- Sphere-X
	weld = Sphere_X:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(-halfX - Spheres_Offset - offsetAdj, pos.Y, pos.Z) * (weld.C1 - pos)
	Sphere_X.Size = DefaultSphereSize * scaleFactor

	-- SphereY
	weld = SphereY:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, halfY + Spheres_Offset + offsetAdj, pos.Z) * (weld.C1 - pos)
	SphereY.Size = DefaultSphereSize * scaleFactor

	-- Sphere-Y
	weld = Sphere_Y:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, -halfY - Spheres_Offset - offsetAdj, pos.Z) * (weld.C1 - pos)
	Sphere_Y.Size = DefaultSphereSize * scaleFactor

	-- SphereZ
	weld = SphereZ:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, pos.Y, halfZ + Spheres_Offset + offsetAdj) * (weld.C1 - pos)
	SphereZ.Size = DefaultSphereSize * scaleFactor

	-- Sphere-Z
	weld = Sphere_Z:FindFirstChild("Weld")
	pos = weld.C1.Position ; weld.C1 = CFrame.new(pos.X, pos.Y, -halfZ - Spheres_Offset - offsetAdj) * (weld.C1 - pos)
	Sphere_Z.Size = DefaultSphereSize * scaleFactor

	-- Rings (largest dimension scaling)
	local maxDim = math.max(boundingBox.Size.X, boundingBox.Size.Y, boundingBox.Size.Z)
	local target = maxDim + Rings_Offset
	local ringScale = target / 8.84
	RingX.Size = DefaultRingSize * ringScale
	RingY.Size = DefaultRingSize * ringScale
	RingZ.Size = DefaultRingSize * ringScale

	-- LOD rings now scale identically to main rings
	RingX_1.Size = DefaultRing_1Size * ringScale
	RingY_1.Size = DefaultRing_1Size * ringScale
	RingZ_1.Size = DefaultRing_1Size * ringScale

	-- Proxy rings (thick invisible hitboxes) scale identically
	RingX_Proxy.Size = Vector3.new(DefaultProxyRingSize * ringScale, DefaultProxyRingSize * ringScale, DefaultProxyRingThickness)
	RingY_Proxy.Size = Vector3.new(DefaultProxyRingSize * ringScale, DefaultProxyRingSize * ringScale, DefaultProxyRingThickness)
	RingZ_Proxy.Size = Vector3.new(DefaultProxyRingSize * ringScale, DefaultProxyRingSize * ringScale, DefaultProxyRingThickness)

	-- RingScaleLOD – skips hovered ring so hover can keep it at 0
	local mainTrans = (ringScale >= RingLevel1_MinScale and ringScale <= RingLevel1_MaxScale) and 0.5 or 1
	local lodTrans  = (ringScale >= RingLevel2_MinScale and ringScale <= RingLevel2_MaxScale) and 0.5 or 1

	if RingX.CanQuery and previousGizmo ~= RingX then RingX.Transparency = mainTrans end
	if RingX_1.CanQuery and previousGizmo ~= RingX_1 then RingX_1.Transparency = lodTrans end
	if RingY.CanQuery and previousGizmo ~= RingY then RingY.Transparency = mainTrans end
	if RingY_1.CanQuery and previousGizmo ~= RingY_1 then RingY_1.Transparency = lodTrans end
	if RingZ.CanQuery and previousGizmo ~= RingZ then RingZ.Transparency = mainTrans end
	if RingZ_1.CanQuery and previousGizmo ~= RingZ_1 then RingZ_1.Transparency = lodTrans end

	-- Gizmo hover detection – now returns mode string for arrows
	local result = Utility_Raycast_Central:GetMouseTarget()

	if not Manager_Central.RuntimeGizmoMode then
		Manager_Central.HoveredGizmo = nil
		return
	end

	-- Gizmo hover highlight – smart proxy remapping + depth check
	local gizmoInstance = result and result.GizmoResult and result.GizmoResult.Instance
	if gizmoInstance then
		local name = gizmoInstance.Name
		if name == "RingX_Proxy" then
			gizmoInstance = (ringScale <= RingLevel1_MaxScale) and RingX or RingX_1
		elseif name == "RingY_Proxy" then
			gizmoInstance = (ringScale <= RingLevel1_MaxScale) and RingY or RingY_1
		elseif name == "RingZ_Proxy" then
			gizmoInstance = (ringScale <= RingLevel1_MaxScale) and RingZ or RingZ_1
		end
	end

	-- Depth occlusion: block gizmo only if ACTIVE parts are in front
	if gizmoInstance 
		and result 
		and result.Distance 
		and result.GizmoResult 
		and result.GizmoResult.Distance 
		and result.Instance 
		and result.Instance:IsDescendantOf(boundingBox) then
		if result.GizmoResult.Distance > result.Distance then
			gizmoInstance = nil
		end
	end

	-- Store canonical gizmo name (LOD normalized)
	local hoveredName = nil

	if gizmoInstance and gizmoInstance:IsDescendantOf(workspace.GUI_Gizmo) then
		local name = gizmoInstance.Name

		-- Normalize LOD ring names
		if name == "RingX_1" or name == "RingX_Proxy" then
			hoveredName = "RingX"
		elseif name == "RingY_1" or name == "RingY_Proxy" then
			hoveredName = "RingY"
		elseif name == "RingZ_1" or name == "RingZ_Proxy" then
			hoveredName = "RingZ"
		else
			hoveredName = name
		end
	end

	Manager_Central.HoveredGizmo = hoveredName

	-- ==========================================================
	-- DRAG LOCK HIGHLIGHT OVERRIDE (LOD SAFE)
	-- ==========================================================

	local activeName = Manager_Central.DraggedGizmo or Manager_Central.HoveredGizmo
	local activeInstance = nil

	if activeName then
		-- Rings need LOD selection
		if activeName == "RingX" then
			activeInstance = (ringScale <= RingLevel1_MaxScale) and RingX or RingX_1
		elseif activeName == "RingY" then
			activeInstance = (ringScale <= RingLevel1_MaxScale) and RingY or RingY_1
		elseif activeName == "RingZ" then
			activeInstance = (ringScale <= RingLevel1_MaxScale) and RingZ or RingZ_1
		else
			-- Non-ring gizmos resolve directly
			activeInstance = workspace.GUI_Gizmo:FindFirstChild(activeName, true)
		end
	end

	if activeInstance then
		if previousGizmo ~= activeInstance then
			if previousGizmo then
				previousGizmo.Transparency =
					previousGizmo.Name:find("Sphere") and 0.3 or 0.5
			end

			activeInstance.Transparency = 0
			Highlight.Adornee = activeInstance
			previousGizmo = activeInstance
		end
	else
		if previousGizmo then
			previousGizmo.Transparency =
				previousGizmo.Name:find("Sphere") and 0.3 or 0.5
			Highlight.Adornee = nil
			previousGizmo = nil
		end
	end
end

function Tool_Gizmo.Init()
	RunService.RenderStepped:Connect(updateGizmos)
end

return Tool_Gizmo