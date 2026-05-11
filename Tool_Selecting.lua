-- Tool_Selecting: Handles hover, selection, dragging, and preview placement
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local CollectionService = game:GetService("CollectionService")
local mouse = game.Players.LocalPlayer:GetMouse()
local playerGui = game.Players.LocalPlayer:WaitForChild("PlayerGui")

local Database_Parts = require(game.ReplicatedStorage.Database_Parts)
local BuildPropertyRegistry = require(game.ReplicatedStorage.BuildPropertyRegistry)
local Utility_Raycast_Central = require(game.ReplicatedStorage.Utility_Raycast_Central)
local Utility_Tool_Visuals = require(game.ReplicatedStorage.Utility_Tool_Visuals)
local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Tool_Gizmo = require(game.ReplicatedStorage.Tool_Gizmo);Tool_Gizmo.Init()

local Remotes = (function()
	local remotesFolder = game.ReplicatedStorage:WaitForChild("Remotes_Building")
	return {
		PlaceModel = remotesFolder:WaitForChild("RequestPlaceModel"),
		SyncParts = remotesFolder:WaitForChild("RequestSyncParts"),
		DuplicateModels = remotesFolder:WaitForChild("RequestDuplicateModels"),
		DeleteModels = remotesFolder:WaitForChild("RequestDeleteModels"),
		QuiesceParts = remotesFolder:WaitForChild("RequestQuiesceParts"),
	}
end)()

local ActiveScene = {
	BoundingBox = workspace.Parts_Active:WaitForChild("BoundingBox"),
	Outline = workspace.Parts_Active:WaitForChild("BoundingBoxOutline"),
	Gizmo = workspace:WaitForChild("GUI_Gizmo"),
}

local TAG_IGNORE = "BuildingToolIgnore"
local TAG_SPHERE_SCALING = "SphereScaling"
local TAG_CYLINDER_SCALING = "CylinderScaling"

local Tool_Selecting = {}

function Tool_Selecting.IsRunningIgnoredStaticPart(staticPart: BasePart?)
	return Manager_Central.EditMode == "Running"
		and staticPart ~= nil
		and staticPart:IsA("BasePart")
		and staticPart:GetAttribute("BuildRunSessionUserAnchored") == false
		and staticPart:GetAttribute("BuildRunDeferred") ~= true
end

function Tool_Selecting.FilterSelectableStaticParts(parts)
	local filteredParts = {}

	for _, part in ipairs(parts or {}) do
		if not Tool_Selecting.IsRunningIgnoredStaticPart(part) then
			table.insert(filteredParts, part)
		end
	end

	return filteredParts
end
local hiddenStaticPartProperties = {}
local hiddenStaticConstraintStates = {}
local activeCloneBaselines = {}
local activeCloneHistoryEntry = nil
local activeSelectionBaselineSnapshot = nil
local activeCloneConstraintLinks = {}
local activeConstraintHostsByStaticModel = {}
local activeConstraintPreviewFolder = nil
local pendingHistoryFreezeToken = nil
local historySelectionLogicalStates = {}
local dragging = false
local isMouseDown = false
local dragStartPos = nil
local mouseDownStaticPart = nil
local mouseDownGrabPos = nil
local mouseDownHoveredGizmo = nil
local dragLeader = nil
local dragSurfaceState = nil
local previewSurfaceState = nil
local suppressMultiDragGizmoModeSync = false
local bboxStickAnchorPart = nil
local bboxStickAnchorToBox = nil
local bboxStickRememberedRecordsByStaticPart = {}

local HoveredGizmo = nil  -- "MoveX", "MoveY", "MoveZ" while dragging a gizmo arrow
local DraggedGizmo = nil
local dragAxisWorld = nil
local dragAxisOrigin = nil
local dragInitialProjected = nil
local dragInitialCameraDistance = nil
local GIZMO_ZOOM_COMPENSATION_SCALAR = 0.24 -- tweak this
local dragInitialSize = nil
local dragScaleAxisIndex = nil -- 1=X 2=Y 3=Z
local dragInitialVector = nil
local dragRotationAxisIndex = nil -- 1=X 2=Y 3=Z
local dragInitialRotation = nil
local dragScalePartData = {}
local dragIndividualScaling = false
local dragAxialScaling = false

local dragPlaneNormal = nil
local dragPlanePoint = nil

local dragPlaneX = nil
local dragPlaneZ = nil
local dragLastValidPos = nil
local dragGrabOffsetLocal = nil
local dragLastPlaneHit = nil
local dragYawForwardMemory = nil
local dragLastPlaneNormal = nil
local dragEdgeLockTimer = 0
local dragGridOrigin = nil
local dragLastGoodRotation = nil

local DRAG_THRESHOLD = 1  -- Pixels to start drag
local DRAG_MAX_DISTANCE = 100
local queuedDuplicateModelIdBatches = {}
local Confirm
local clearBoundingBoxStick
local refreshBoundingBoxStick
local updateBoundingBoxStick
local rebaseBoundingBoxStickToCurrentPivot
local flushQueuedDuplicateRequests
local findStaticPartByBuildId
local hasPendingActiveChanges

local function shouldDeferDuplicateRequests()
	return Manager_Central.JustPlaced == true
end

-- Ensure model has PrimaryPart
local function ensurePrimaryPart(model: Model)
	if not model.PrimaryPart then
		local part = model:FindFirstChildWhichIsA("BasePart")
		if part then
			model.PrimaryPart = part
		end
	end
end

local getScaleModeForStaticPart

local function getSelectedScaleMode()
	if #Manager_Central.SelectedParts ~= 1 then
		return "3D"
	end

	local staticPart = Manager_Central.SelectedParts[1]
	return getScaleModeForStaticPart(staticPart)
end

getScaleModeForStaticPart = function(staticPart: BasePart)
	if not staticPart then
		return "1D"
	end

	if CollectionService:HasTag(staticPart, TAG_SPHERE_SCALING) then
		return "3D"
	end

	if CollectionService:HasTag(staticPart, TAG_CYLINDER_SCALING) then
		return "2D_YZ"
	end

	return "1D"
end

local function getVectorAxisComponent(vector: Vector3, axis: number)
	if axis == 1 then
		return vector.X
	elseif axis == 2 then
		return vector.Y
	end

	return vector.Z
end

local function getClosestLocalScaleAxisForPart(partCFrame: CFrame, desiredDirection: Vector3)
	local localAxes = {
		partCFrame:VectorToWorldSpace(Vector3.new(1, 0, 0)),
		partCFrame:VectorToWorldSpace(Vector3.new(0, 1, 0)),
		partCFrame:VectorToWorldSpace(Vector3.new(0, 0, 1)),
	}

	local bestAxis = 1
	local bestDirection = localAxes[1].Unit
	local bestDot = -math.huge

	for axis, worldAxis in ipairs(localAxes) do
		local dot = worldAxis:Dot(desiredDirection)
		local absDot = math.abs(dot)
		if absDot > bestDot then
			bestDot = absDot
			bestAxis = axis
			bestDirection = (dot >= 0 and worldAxis or -worldAxis).Unit
		end
	end

	return bestAxis, bestDirection
end

local function isIndividualScalingModifierHeld()
	return Manager_Central.IndividualScalingHeld == true
		or UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
end

local function shouldUseIndividualScaling()
	return #Manager_Central.SelectedParts > 1
		and Manager_Central.RuntimeGizmoMode == "Scale"
		and isIndividualScalingModifierHeld()
end

local function isAxialScalingModifierHeld()
	return Manager_Central.AxialScalingHeld == true
		or UserInputService:IsKeyDown(Enum.KeyCode.LeftAlt)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightAlt)
end

local function shouldUseAxialScaling()
	return #Manager_Central.SelectedParts >= 1
		and Manager_Central.RuntimeGizmoMode == "Scale"
		and isAxialScalingModifierHeld()
end

local function getScaleHandleDirectionSign(gizmoName: string)
	if gizmoName == "Arrow_X" or gizmoName == "Sphere_X" then
		return -1
	elseif gizmoName == "Arrow_Y" or gizmoName == "Sphere_Y" then
		return -1
	elseif gizmoName == "ArrowZ" or gizmoName == "SphereZ" then
		return -1
	elseif gizmoName == "Arrow_Z" or gizmoName == "Sphere_Z" then
		return 1
	end

	return 1
end

local function setIndividualScalingActive(isActive: boolean)
	if Manager_Central.IndividualScalingActive == isActive then
		return
	end

	Manager_Central.IndividualScalingActive = isActive
	Manager_Central.KeybindStateChanged:Fire("IndividualScalingActive", isActive)
end

local function setAxialScalingActive(isActive: boolean)
	if Manager_Central.AxialScalingActive == isActive then
		return
	end

	Manager_Central.AxialScalingActive = isActive
	Manager_Central.KeybindStateChanged:Fire("AxialScalingActive", isActive)
end

local function refreshLiveScaleModifierStates()
	local individual = shouldUseIndividualScaling()
	local axial = shouldUseAxialScaling()

	if dragIndividualScaling ~= individual then
		dragIndividualScaling = individual
		setIndividualScalingActive(individual)
	end

	if dragAxialScaling ~= axial then
		dragAxialScaling = axial
		setAxialScalingActive(axial)
	end

	return individual, axial
end

local function getScaledSizeForMode(initialSize: Vector3, axis: number, clampedSize: number, scaleFactor: number, scaleMode: string)
	if scaleMode == "3D" then
		return initialSize * scaleFactor
	end

	if scaleMode == "2D_YZ" then
		if axis == 1 then
			return Vector3.new(clampedSize, initialSize.Y, initialSize.Z)
		end

		return Vector3.new(initialSize.X, initialSize.Y * scaleFactor, initialSize.Z * scaleFactor)
	end

	return axis == 1 and Vector3.new(clampedSize, initialSize.Y, initialSize.Z)
		or axis == 2 and Vector3.new(initialSize.X, clampedSize, initialSize.Z)
		or Vector3.new(initialSize.X, initialSize.Y, clampedSize)
end

local function getScaledLocalPositionForMode(position: Vector3, axis: number, scaleFactor: number, scaleMode: string)
	if scaleMode == "3D" then
		return position * scaleFactor
	end

	if scaleMode == "2D_YZ" then
		if axis == 1 then
			return Vector3.new(position.X * scaleFactor, position.Y, position.Z)
		end

		return Vector3.new(position.X, position.Y * scaleFactor, position.Z * scaleFactor)
	end

	if axis == 1 then
		return Vector3.new(position.X * scaleFactor, position.Y, position.Z)
	elseif axis == 2 then
		return Vector3.new(position.X, position.Y * scaleFactor, position.Z)
	end

	return Vector3.new(position.X, position.Y, position.Z * scaleFactor)
end

local function getDirectChildBaseParts(model: Model)
	local parts = {}
	if not model then
		return parts
	end

	for _, child in ipairs(model:GetChildren()) do
		if child:IsA("BasePart") then
			table.insert(parts, child)
		end
	end

	return parts
end

local function getPreferredSelectablePart(model: Model)
	if not model then
		return nil
	end

	if model.PrimaryPart
		and model.PrimaryPart.Parent == model
		and not Tool_Selecting.IsRunningIgnoredStaticPart(model.PrimaryPart) then
		return model.PrimaryPart
	end

	for _, child in ipairs(model:GetChildren()) do
		if child:IsA("BasePart") and not Tool_Selecting.IsRunningIgnoredStaticPart(child) then
			return child
		end
	end

	return nil
end

local function getOwningStaticModel(staticPart: BasePart)
	if staticPart
		and staticPart:IsA("BasePart")
		and staticPart.Parent
		and staticPart.Parent:IsA("Model")
		and staticPart.Parent.Parent == workspace.Parts_Static then
		return staticPart.Parent
	end

	return nil
end

local function getActiveClonePart(activeClone: Model)
	if not activeClone then
		return nil
	end

	if activeClone.PrimaryPart and activeClone.PrimaryPart.Parent == activeClone then
		return activeClone.PrimaryPart
	end

	for _, child in ipairs(activeClone:GetChildren()) do
		if child:IsA("BasePart") then
			return child
		end
	end

	return nil
end

local function getBuildUserAnchoredFromPart(part: BasePart, fallbackPart: BasePart?)
	local userAnchored = part and part:GetAttribute("BuildUserAnchored")
	if type(userAnchored) == "boolean" then
		return userAnchored
	end

	local fallbackUserAnchored = fallbackPart and fallbackPart:GetAttribute("BuildUserAnchored")
	if type(fallbackUserAnchored) == "boolean" then
		return fallbackUserAnchored
	end

	return true
end

local function areNumbersClose(a, b)
	return math.abs(a - b) <= 0.0001
end

local function areVector3Equal(a: Vector3, b: Vector3)
	return areNumbersClose(a.X, b.X)
		and areNumbersClose(a.Y, b.Y)
		and areNumbersClose(a.Z, b.Z)
end

local function areCFramesEqual(a: CFrame, b: CFrame)
	local aComponents = {a:GetComponents()}
	local bComponents = {b:GetComponents()}

	for index = 1, 12 do
		if not areNumbersClose(aComponents[index], bComponents[index]) then
			return false
		end
	end

	return true
end

local function isFiniteNumber(value)
	return typeof(value) == "number"
		and value == value
		and value > -math.huge
		and value < math.huge
end

local function deserializeVector3(value)
	if typeof(value) == "Vector3" then
		return value
	end

	if type(value) ~= "table" then
		return nil
	end

	local x = value.X
	local y = value.Y
	local z = value.Z
	if not (isFiniteNumber(x) and isFiniteNumber(y) and isFiniteNumber(z)) then
		return nil
	end

	return Vector3.new(x, y, z)
end

local function deserializeCFrame(value)
	if typeof(value) == "CFrame" then
		return value
	end

	if type(value) ~= "table" or #value ~= 12 then
		return nil
	end

	for _, component in ipairs(value) do
		if not isFiniteNumber(component) then
			return nil
		end
	end

	return CFrame.new(unpack(value))
end

local EDGE_PROBE_EXTRUDE = -0.001
local EDGE_PROBE_FORWARD = 1
local EDGE_PROBE_DEPTH = 1
local EDGE_PROBE_MIN_SPEED = 0.0005
local EDGE_PROBE_LOCK_TIME = 0.15
local EDGE_PROBE_RELEASE_TIME = 0.08

local function projectVectorOntoPlane(vector: Vector3, planeNormal: Vector3)
	local projected = vector - planeNormal * vector:Dot(planeNormal)
	if projected.Magnitude <= 1e-4 then
		return nil
	end

	return projected.Unit
end

local function projectPointOntoPlane(point: Vector3, planePoint: Vector3, planeNormal: Vector3)
	local offset = point - planePoint
	return point - planeNormal * offset:Dot(planeNormal)
end

local GLOBAL_AXIS_DIRECTIONS = {
	Vector3.xAxis,
	-Vector3.xAxis,
	Vector3.yAxis,
	-Vector3.yAxis,
	Vector3.zAxis,
	-Vector3.zAxis,
}

local PREVIEW_CAMERA_AXIS_REMAP = {
	X = { Source = "Z", Sign = -1 },
	Y = { Source = "Y", Sign = -1 },
	Z = { Source = "X", Sign = 1 },
}

local function getPreviewDirectionComponent(direction: Vector3, axisName: string)
	if axisName == "X" then
		return direction.X
	elseif axisName == "Y" then
		return direction.Y
	elseif axisName == "Z" then
		return direction.Z
	end

	return 0
end

local function remapPreviewCameraDirection(direction: Vector3)
	local xRemap = PREVIEW_CAMERA_AXIS_REMAP.X
	local yRemap = PREVIEW_CAMERA_AXIS_REMAP.Y
	local zRemap = PREVIEW_CAMERA_AXIS_REMAP.Z

	return Vector3.new(
		getPreviewDirectionComponent(direction, xRemap.Source) * xRemap.Sign,
		getPreviewDirectionComponent(direction, yRemap.Source) * yRemap.Sign,
		getPreviewDirectionComponent(direction, zRemap.Source) * zRemap.Sign
	)
end

local function getClosestGlobalAxis(direction: Vector3, requiredOrthogonalAxis: Vector3?)
	if direction.Magnitude <= 1e-4 then
		for _, axis in ipairs(GLOBAL_AXIS_DIRECTIONS) do
			if not requiredOrthogonalAxis or math.abs(axis:Dot(requiredOrthogonalAxis)) < 0.01 then
				return axis
			end
		end

		return Vector3.yAxis
	end

	local unitDirection = direction.Unit
	local bestAxis = nil
	local bestDot = -math.huge

	for _, axis in ipairs(GLOBAL_AXIS_DIRECTIONS) do
		if not requiredOrthogonalAxis or math.abs(axis:Dot(requiredOrthogonalAxis)) < 0.01 then
			local dot = unitDirection:Dot(axis)
			if dot > bestDot then
				bestDot = dot
				bestAxis = axis
			end
		end
	end

	return bestAxis or Vector3.yAxis
end

local function getPreviewCameraFaceOffset(preferredAxis: Vector3)
	if preferredAxis == Vector3.xAxis
		or preferredAxis == -Vector3.xAxis
		or preferredAxis == Vector3.zAxis
		or preferredAxis == -Vector3.zAxis then
		-- Horizontal camera directions should make the preview stand on its back face,
		-- not roll onto its side.
		return CFrame.Angles(math.pi / 2, 0, 2)
	end

	return CFrame.new()
end

local function getCameraDrivenPreviewTargetRotation(camera: Camera)
	local remappedLook = remapPreviewCameraDirection(camera.CFrame.LookVector)
	local remappedUp = remapPreviewCameraDirection(camera.CFrame.UpVector)
	local remappedRight = remapPreviewCameraDirection(camera.CFrame.RightVector)

	local preferredY = getClosestGlobalAxis(remappedLook)
	local forwardHint = projectVectorOntoPlane(remappedUp, preferredY)
		or projectVectorOntoPlane(remappedRight, preferredY)
		or projectVectorOntoPlane(-remappedLook, preferredY)
		or Vector3.zAxis

	local preferredZ = getClosestGlobalAxis(forwardHint, preferredY)
	if not preferredZ then
		return nil
	end

	local targetRotation = CFrame.lookAt(Vector3.zero, -preferredZ, preferredY)
	return targetRotation - targetRotation.Position, preferredY
end

local function clampPositionAlongRay(rayOrigin: Vector3, rayDir: Vector3, position: Vector3, maxDistance: number)
	local distanceAlongRay = (position - rayOrigin):Dot(rayDir)
	if distanceAlongRay > maxDistance then
		return rayOrigin + rayDir * maxDistance, true
	end

	return position, false
end

local function getSurfaceBasisFromHit(hitCF: CFrame, planeNormal: Vector3)
	local baseX = projectVectorOntoPlane(hitCF.RightVector, planeNormal)
	local baseZ = projectVectorOntoPlane(hitCF.LookVector, planeNormal)

	baseX = baseX
		or baseZ
		or projectVectorOntoPlane(Vector3.xAxis, planeNormal)
		or projectVectorOntoPlane(Vector3.zAxis, planeNormal)
		or Vector3.xAxis

	baseZ = baseZ or planeNormal:Cross(baseX).Unit
	baseX = baseZ:Cross(planeNormal).Unit

	return baseX, baseZ
end

local function getSurfaceGridOrigin(resultInstance: Instance, hitPosition: Vector3, planePoint: Vector3, planeNormal: Vector3)
	if not resultInstance or not resultInstance:IsA("BasePart") then
		return nil
	end

	local localHit = resultInstance.CFrame:PointToObjectSpace(hitPosition)
	local halfSize = resultInstance.Size * 0.5

	local ax = math.abs(localHit.X / halfSize.X)
	local ay = math.abs(localHit.Y / halfSize.Y)
	local az = math.abs(localHit.Z / halfSize.Z)

	local faceNormal
	if ax > ay and ax > az then
		faceNormal = Vector3.new(math.sign(localHit.X), 0, 0)
	elseif ay > az then
		faceNormal = Vector3.new(0, math.sign(localHit.Y), 0)
	else
		faceNormal = Vector3.new(0, 0, math.sign(localHit.Z))
	end

	local faceCorners = {}
	for sx = -1, 1, 2 do
		for sy = -1, 1, 2 do
			for sz = -1, 1, 2 do
				local vertex = Vector3.new(sx, sy, sz)
				if vertex:Dot(faceNormal) > 0.9 then
					table.insert(faceCorners, vertex * halfSize)
				end
			end
		end
	end

	local bestCorner
	local bestDistance
	for _, corner in ipairs(faceCorners) do
		local worldCorner = resultInstance.CFrame:PointToWorldSpace(corner)
		local distance = (worldCorner - hitPosition).Magnitude
		if not bestDistance or distance < bestDistance then
			bestCorner = worldCorner
			bestDistance = distance
		end
	end

	if not bestCorner then
		return nil
	end

	return projectPointOntoPlane(bestCorner, planePoint, planeNormal)
end

local function getEdgeProbeCandidate(probePos: Vector3, tangentDir: Vector3, planeNormal: Vector3, baseZ: Vector3)
	if not tangentDir or tangentDir.Magnitude <= 1e-4 then
		return nil
	end

	local probeParams = RaycastParams.new()
	probeParams.FilterType = Enum.RaycastFilterType.Exclude
	probeParams.FilterDescendantsInstances = CollectionService:GetTagged(TAG_IGNORE)
	probeParams.IgnoreWater = true

	local origin = probePos + tangentDir.Unit * EDGE_PROBE_FORWARD
	local direction = probePos - origin
	if direction.Magnitude <= 1e-4 then
		return nil
	end

	local probe = workspace:Raycast(origin, direction.Unit * EDGE_PROBE_DEPTH, probeParams)
	if not probe or not probe.Normal then
		return nil
	end

	local probeNormal = probe.Normal.Unit
	if math.abs(probeNormal:Dot(planeNormal)) >= 0.98 then
		return nil
	end

	local projectedForward = projectVectorOntoPlane(-probeNormal, planeNormal)
	if not projectedForward then
		return nil
	end

	if projectedForward:Dot(baseZ) < 0 then
		projectedForward = -projectedForward
	end

	return {
		Forward = projectedForward,
		Distance = (probe.Position - probePos).Magnitude,
		Position = probe.Position,
		Instance = probe.Instance,
		Normal = probeNormal,
	}
end

local function createSurfacePlacementState(options)
	options = options or {}

	return {
		UsePivotAnchor = options.UsePivotAnchor == true,
		SnapToHitOnInit = options.SnapToHitOnInit == true,
		CameraDrivenTargetAxis = options.CameraDrivenTargetAxis == true,
		GrabPos = options.GrabPos,
		Initialized = false,
		TemplateRotation = nil,
		GrabOffsetLocal = nil,
		LastPlaneHit = nil,
		YawForwardMemory = nil,
		LastPlaneNormal = nil,
		EdgeLockTimer = 0,
		EdgeMissTimer = 0,
		GridOrigin = nil,
		EdgeGridOrigin = nil,
		LastGoodRotation = nil,
		PlaneNormal = nil,
		PlanePoint = nil,
		PlaneX = nil,
		PlaneZ = nil,
		LastValidPos = nil,
		LastGoodCFrame = nil,
		StartRotation = nil,
	}
end

local function getLeaderLocalCorners(leader)
	local corners = {}
	local pivotCF = leader:GetPivot()

	local function addCorners(localPartCFrame: CFrame, size: Vector3)
		local halfX, halfY, halfZ = size.X / 2, size.Y / 2, size.Z / 2

		for sx = -1, 1, 2 do
			for sy = -1, 1, 2 do
				for sz = -1, 1, 2 do
					table.insert(corners, localPartCFrame * Vector3.new(sx * halfX, sy * halfY, sz * halfZ))
				end
			end
		end
	end

	if leader:IsA("BasePart") then
		addCorners(CFrame.new(), leader.Size)
	elseif leader:IsA("Model") then
		for _, descendant in ipairs(leader:GetDescendants()) do
			if descendant:IsA("BasePart") then
				addCorners(pivotCF:ToObjectSpace(descendant.CFrame), descendant.Size)
			end
		end
	end

	if #corners == 0 then
		table.insert(corners, Vector3.zero)
	end

	return corners
end

local function updateSurfaceAlignedLeader(leader, state, result, deltaTime: number)
	if not leader or not leader.Parent or not state then
		return
	end

	local cam = workspace.CurrentCamera
	if not cam then
		return
	end

	local ray = cam:ScreenPointToRay(mouse.X, mouse.Y)
	local rayOrigin = ray.Origin
	local rayDir = ray.Direction.Unit

	if not state.Initialized then
		local pivotCF = leader:GetPivot()

		if state.SnapToHitOnInit and result and result.Position then
			local clampedInitPos = clampPositionAlongRay(rayOrigin, rayDir, result.Position, DRAG_MAX_DISTANCE)
			local initCF = CFrame.new(clampedInitPos) * pivotCF.Rotation
			leader:PivotTo(initCF)
			pivotCF = initCF
		end

		if not state.UsePivotAnchor and state.GrabPos then
			state.GrabOffsetLocal = pivotCF:PointToObjectSpace(state.GrabPos)
		else
			state.GrabOffsetLocal = Vector3.zero
		end

		state.StartRotation = pivotCF - pivotCF.Position
		state.TemplateRotation = state.StartRotation
		state.YawForwardMemory = nil
		state.LastPlaneNormal = nil
		state.EdgeLockTimer = 0
		state.EdgeMissTimer = 0
		state.LastGoodRotation = nil
		state.LastGoodCFrame = pivotCF
		state.Initialized = true
	end

	if not state.StartRotation then
		return
	end

	if state.CameraDrivenTargetAxis then
		local previewTargetRotation, preferredAxis = getCameraDrivenPreviewTargetRotation(cam)
		if previewTargetRotation then
			local faceOffset = getPreviewCameraFaceOffset(preferredAxis)
			if state.TemplateRotation then
				state.StartRotation = previewTargetRotation * faceOffset * state.TemplateRotation
			else
				state.StartRotation = previewTargetRotation * faceOffset
			end
		end
	end

	if result and result.Position and result.Normal and result.Instance then
		local primaryPos, hitWasClamped = clampPositionAlongRay(rayOrigin, rayDir, result.Position, DRAG_MAX_DISTANCE)
		local normal = result.Normal.Unit

		state.PlaneNormal = normal
		state.PlanePoint = primaryPos

		local hitCF = result.Instance.CFrame
		local baseX, baseZ = getSurfaceBasisFromHit(hitCF, normal)

		local finalX = baseX
		local finalZ = baseZ
		local surfaceGridOrigin = nil
		if not hitWasClamped then
			surfaceGridOrigin = getSurfaceGridOrigin(result.Instance, result.Position, state.PlanePoint, state.PlaneNormal)
		end
		local probePos = primaryPos + normal * EDGE_PROBE_EXTRUDE

		if state.LastPlaneNormal and state.LastPlaneNormal:Dot(normal) < 0.999 then
			state.YawForwardMemory = nil
			state.EdgeGridOrigin = nil
			state.EdgeLockTimer = 0
			state.EdgeMissTimer = 0
		end
		state.LastPlaneNormal = normal

		if state.EdgeLockTimer and state.EdgeLockTimer > 0 then
			state.EdgeLockTimer = math.max(0, state.EdgeLockTimer - deltaTime)
		end

		local velocity = nil
		if state.LastPlaneHit then
			velocity = probePos - state.LastPlaneHit
		end
		state.LastPlaneHit = probePos

		local movementDir = nil
		if velocity then
			local planarVelocity = velocity - normal * velocity:Dot(normal)
			if planarVelocity.Magnitude > EDGE_PROBE_MIN_SPEED then
				movementDir = planarVelocity.Unit
			end
		end

		local lockActive = state.EdgeLockTimer and state.EdgeLockTimer > 0
		local shouldProbe = false
		if not hitWasClamped then
			if not lockActive then
				if movementDir then
					shouldProbe = true
				elseif not state.YawForwardMemory then
					shouldProbe = true
				end
			end
		else
			state.EdgeMissTimer = 0
			state.YawForwardMemory = nil
			state.EdgeGridOrigin = nil
		end

		if shouldProbe then
			local probeCandidate = getEdgeProbeCandidate(probePos, movementDir or baseZ, normal, baseZ)

			if probeCandidate then
				state.YawForwardMemory = probeCandidate.Forward
				state.EdgeLockTimer = EDGE_PROBE_LOCK_TIME
				state.EdgeMissTimer = 0

				if probeCandidate.Instance and probeCandidate.Instance:IsA("MeshPart") then
					state.EdgeGridOrigin = projectPointOntoPlane(probeCandidate.Position, state.PlanePoint, normal)
				else
					state.EdgeGridOrigin = nil
				end
			elseif movementDir and state.YawForwardMemory then
				state.EdgeMissTimer = (state.EdgeMissTimer or 0) + deltaTime
				if state.EdgeMissTimer >= EDGE_PROBE_RELEASE_TIME then
					state.YawForwardMemory = nil
					state.EdgeGridOrigin = nil
					state.EdgeMissTimer = 0
				end
			else
				state.EdgeMissTimer = 0
			end
		elseif lockActive or not movementDir then
			state.EdgeMissTimer = 0
		end

		if state.YawForwardMemory then
			finalZ = state.YawForwardMemory
			finalX = finalZ:Cross(normal).Unit
			finalZ = normal:Cross(finalX).Unit
		end

		state.PlaneX = finalX
		state.PlaneZ = finalZ
		state.GridOrigin = state.EdgeGridOrigin or surfaceGridOrigin
	end

	if not state.PlaneNormal or not state.PlanePoint or not state.PlaneX or not state.PlaneZ then
		return
	end

	local denom = rayDir:Dot(state.PlaneNormal)
	local finalPos = state.LastValidPos

	if math.abs(denom) > 1e-4 then
		local t = (state.PlanePoint - rayOrigin):Dot(state.PlaneNormal) / denom
		if t > 0 then
			t = math.min(t, DRAG_MAX_DISTANCE)
			finalPos = rayOrigin + rayDir * t
			state.LastValidPos = finalPos
		end
	end

	if not finalPos then
		return
	end

	local axes = {
		state.PlaneX, -state.PlaneX,
		state.PlaneNormal, -state.PlaneNormal,
		state.PlaneZ, -state.PlaneZ
	}

	local orig = state.StartRotation
	local origX = orig.RightVector
	local origY = orig.UpVector
	local origZ = -orig.LookVector
	local threshold = math.cos(math.rad(45))

	local bestY, bestDotY = state.PlaneNormal, -1
	for _, axis in ipairs(axes) do
		local dot = origY:Dot(axis)
		if dot > bestDotY then
			bestDotY = dot
			bestY = axis
		end
	end
	if bestDotY < threshold then
		bestY = state.PlaneNormal
	end

	local bestZ, bestDotZ = state.PlaneZ, -1
	for _, axis in ipairs(axes) do
		if math.abs(axis:Dot(bestY)) < 0.01 then
			local dot = origZ:Dot(axis)
			if dot > bestDotZ then
				bestDotZ = dot
				bestZ = axis
			end
		end
	end
	if bestDotZ < threshold then
		bestZ = state.PlaneZ
	end

	if bestZ:Dot(origZ) < 0 then
		bestZ = -bestZ
	end

	local newX = bestZ:Cross(bestY).Unit
	if newX:Dot(origX) < 0 then
		newX = -newX
		bestZ = -bestZ
	end

	bestZ = bestY:Cross(newX).Unit
	local finalRotation = CFrame.fromMatrix(Vector3.zero, newX, bestY, -bestZ)

	if (finalPos - rayOrigin).Magnitude >= DRAG_MAX_DISTANCE - 1e-3 then
		if state.LastGoodRotation then
			finalRotation = state.LastGoodRotation
		end
	else
		state.LastGoodRotation = finalRotation
	end

	local origin = finalPos
	if not state.UsePivotAnchor and state.GrabOffsetLocal then
		local worldOffset = finalRotation:VectorToWorldSpace(state.GrabOffsetLocal)
		origin = finalPos - worldOffset
	end

	if state.GridOrigin then
		local toPoint = state.GridOrigin - state.PlanePoint
		local height = toPoint:Dot(state.PlaneNormal)
		state.GridOrigin = state.GridOrigin - state.PlaneNormal * height
	end

	local localCorners = getLeaderLocalCorners(leader)

	if state.GridOrigin and (finalPos - rayOrigin).Magnitude < DRAG_MAX_DISTANCE - 1e-3 then
		if state.UsePivotAnchor then
			local relative = origin - state.GridOrigin
			local x = relative:Dot(state.PlaneX)
			local z = relative:Dot(state.PlaneZ)

			x = math.round(x / Manager_Central.Grid_Move) * Manager_Central.Grid_Move
			z = math.round(z / Manager_Central.Grid_Move) * Manager_Central.Grid_Move

			origin =
				state.GridOrigin +
				state.PlaneX * x +
				state.PlaneZ * z
		else
			local bestCorner = nil
			local bestDistance = nil

			for _, localCorner in ipairs(localCorners) do
				local worldCorner = origin + finalRotation:VectorToWorldSpace(localCorner)
				local distance = (worldCorner - state.GrabPos).Magnitude
				if not bestDistance or distance < bestDistance then
					bestCorner = localCorner
					bestDistance = distance
				end
			end

			if bestCorner then
				local worldCorner = origin + finalRotation:VectorToWorldSpace(bestCorner)
				local relative = worldCorner - state.GridOrigin
				local x = relative:Dot(state.PlaneX)
				local z = relative:Dot(state.PlaneZ)

				x = math.round(x / Manager_Central.Grid_Move) * Manager_Central.Grid_Move
				z = math.round(z / Manager_Central.Grid_Move) * Manager_Central.Grid_Move

				local snappedCorner =
					state.GridOrigin +
					state.PlaneX * x +
					state.PlaneZ * z

				local worldOffset = finalRotation:VectorToWorldSpace(bestCorner)
				origin = snappedCorner - worldOffset
			end
		end
	end

	local worst = 0
	for _, localCorner in ipairs(localCorners) do
		local worldCorner = origin + finalRotation:VectorToWorldSpace(localCorner)
		local distance = (worldCorner - state.PlanePoint):Dot(state.PlaneNormal)
		if distance < worst then
			worst = distance
		end
	end

	if worst < 0 then
		origin = origin - state.PlaneNormal * worst
	end

	local newCF = CFrame.new(origin) * finalRotation

	local function finite(v)
		return v.X == v.X and v.Y == v.Y and v.Z == v.Z
	end

	local position = newCF.Position
	local rx, ry, rz = newCF.RightVector, newCF.UpVector, newCF.LookVector

	if not (finite(position) and finite(rx) and finite(ry) and finite(rz)) then
		if state.LastGoodCFrame then
			leader:PivotTo(state.LastGoodCFrame)
		end
		return
	end

	if state.LastGoodCFrame and (position - state.LastGoodCFrame.Position).Magnitude > 200 then
		leader:PivotTo(state.LastGoodCFrame)
		return
	end

	local DRIFT_EPS = 0.001
	if state.LastGoodCFrame and (newCF.Position - state.LastGoodCFrame.Position).Magnitude < DRIFT_EPS then
		newCF = state.LastGoodCFrame
	end

	state.LastGoodCFrame = newCF
	leader:PivotTo(newCF)
end

local function refreshSelectionState()
	local validParts = {}
	local seenParts = {}
	local selectedModels = {}
	local seenModels = {}

	for _, staticPart in ipairs(Manager_Central.SelectedParts) do
		local staticModel = getOwningStaticModel(staticPart)
		if staticModel and not seenParts[staticPart] then
			seenParts[staticPart] = true
			table.insert(validParts, staticPart)

			if not seenModels[staticModel] then
				seenModels[staticModel] = true
				table.insert(selectedModels, staticModel)
			end
		end
	end

	Manager_Central.SelectedParts = validParts
	Manager_Central.SelectedModels = selectedModels
	Manager_Central.ActiveParts = #validParts > 0
end

local function setLatestFromPart(staticPart: BasePart)
	local staticModel = getOwningStaticModel(staticPart)
	if not staticModel then
		return
	end

	Manager_Central.LatestSelectedPart = staticPart
	Manager_Central.LatestSelected = staticModel
end

local function reconcileLatestSelection()
	if #Manager_Central.SelectedParts == 0 then
		return
	end

	if Manager_Central.LatestSelectedPart
		and table.find(Manager_Central.SelectedParts, Manager_Central.LatestSelectedPart) then
		setLatestFromPart(Manager_Central.LatestSelectedPart)
		return
	end

	setLatestFromPart(Manager_Central.SelectedParts[#Manager_Central.SelectedParts])
end

local function hideStaticPart(staticPart: BasePart)
	local staticModel = getOwningStaticModel(staticPart)
	local partId = staticPart:GetAttribute("BuildPartId")
	local logicalState = partId and historySelectionLogicalStates[partId]
	-- stores original properties
	if not hiddenStaticPartProperties[staticPart] then
		hiddenStaticPartProperties[staticPart] = {
			Transparency = type(logicalState and logicalState.Transparency) == "number"
				and logicalState.Transparency
				or staticPart.Transparency,
			Anchored = type(logicalState and logicalState.Anchored) == "boolean"
				and logicalState.Anchored
				or staticPart.Anchored,
			CanCollide = type(logicalState and logicalState.CanCollide) == "boolean"
				and logicalState.CanCollide
				or staticPart.CanCollide,
			Massless = type(logicalState and logicalState.Massless) == "boolean"
				and logicalState.Massless
				or staticPart.Massless,
		}
	end

	if partId and logicalState then
		historySelectionLogicalStates[partId] = nil
	end
	-- hides static
	CollectionService:AddTag(staticPart, TAG_IGNORE)
	staticPart.Transparency = 1
	staticPart.Anchored = true
	staticPart.CanCollide = false

	if staticModel then
		local constraintState = hiddenStaticConstraintStates[staticModel]
		if not constraintState then
			constraintState = {
				RefCount = 0,
				Constraints = {},
				EnabledByConstraint = {},
			}
			hiddenStaticConstraintStates[staticModel] = constraintState

			for _, child in ipairs(staticModel:GetChildren()) do
				if child:IsA("Constraint") and not child:IsA("WeldConstraint") then
					local enabledValue = nil
					local hasEnabled = pcall(function()
						enabledValue = child.Enabled
					end)

					table.insert(constraintState.Constraints, {
						Constraint = child,
						Enabled = hasEnabled and enabledValue or nil,
					})
					constraintState.EnabledByConstraint[child] = hasEnabled and enabledValue or nil

					if hasEnabled then
						pcall(function()
							child.Enabled = false
						end)
					end
				end
			end
		end

		constraintState.RefCount += 1
	end
end

local function restoreStaticPart(staticPart: BasePart)
	local staticModel = getOwningStaticModel(staticPart)
	CollectionService:RemoveTag(staticPart, TAG_IGNORE)
	-- restores original properties
	local cachedState = hiddenStaticPartProperties[staticPart]
	if cachedState then
		staticPart.Transparency = cachedState.Transparency
		staticPart.Anchored = cachedState.Anchored
		staticPart.CanCollide = cachedState.CanCollide
		staticPart.Massless = cachedState.Massless
		hiddenStaticPartProperties[staticPart] = nil
	end

	if staticModel then
		local constraintState = hiddenStaticConstraintStates[staticModel]
		if constraintState then
			constraintState.RefCount = math.max(0, constraintState.RefCount - 1)
			if constraintState.RefCount == 0 then
				for _, record in ipairs(constraintState.Constraints) do
					local constraint = record.Constraint
					if constraint and constraint.Parent == staticModel and type(record.Enabled) == "boolean" then
						pcall(function()
							constraint.Enabled = record.Enabled
						end)
					end
				end

				hiddenStaticConstraintStates[staticModel] = nil
			end
		end
	end
end

local function applyResolvedStaticPartState(staticPart: BasePart, resolvedState)
	if not staticPart or type(resolvedState) ~= "table" then
		return
	end

	local targetCFrame = deserializeCFrame(resolvedState.CFrame)
	local targetSize = deserializeVector3(resolvedState.Size)

	if targetCFrame then
		staticPart.CFrame = targetCFrame
	end

	if targetSize then
		staticPart.Size = targetSize
	end

	if type(resolvedState.Transparency) == "number" then
		staticPart.Transparency = resolvedState.Transparency
	end

	if type(resolvedState.Anchored) == "boolean" then
		staticPart.Anchored = resolvedState.Anchored
	end

	if type(resolvedState.CanCollide) == "boolean" then
		staticPart.CanCollide = resolvedState.CanCollide
	end

	if type(resolvedState.Massless) == "boolean" then
		staticPart.Massless = resolvedState.Massless
	end

	if type(resolvedState.UserAnchored) == "boolean" then
		staticPart:SetAttribute("BuildUserAnchored", resolvedState.UserAnchored)
	end
end

local function buildResolvedStateMap(response)
	local resolvedStateMap = {}

	if type(response) ~= "table" then
		return resolvedStateMap
	end

	for _, resolvedState in ipairs(response.ResolvedPartStates or {}) do
		local partId = resolvedState and resolvedState.PartId
		if type(partId) == "string" and partId ~= "" then
			resolvedStateMap[partId] = resolvedState
		end
	end

	return resolvedStateMap
end

local function applyResolvedModelPropertyStates(responseLike)
	if type(responseLike) ~= "table" then
		return
	end

	local unresolvedStates = {}

	local function applyModelState(modelState)
		local modelId = modelState and modelState.ModelId
		local propertyValues = modelState and modelState.PropertyValues
		if type(modelId) ~= "string" or modelId == "" or type(propertyValues) ~= "table" then
			return true
		end

		for _, model in ipairs(workspace.Parts_Static:GetChildren()) do
			if model:IsA("Model") and model:GetAttribute("BuildModelId") == modelId then
				BuildPropertyRegistry.applyModelPropertyValues(model, propertyValues)
				return true
			end
		end

		return false
	end

	for _, modelState in ipairs(
		responseLike.ResolvedModelPropertyStates
			or responseLike.AffectedModelPropertyStates
			or {}
		) do
		if not applyModelState(modelState) then
			table.insert(unresolvedStates, modelState)
		end
	end

	local deadline = os.clock() + 0.25
	while #unresolvedStates > 0 and os.clock() <= deadline do
		for index = #unresolvedStates, 1, -1 do
			if applyModelState(unresolvedStates[index]) then
				table.remove(unresolvedStates, index)
			end
		end
	end
end

local function buildParallelCloneMap(originalInstance: Instance, cloneInstance: Instance, map)
	map[originalInstance] = cloneInstance

	local originalChildren = originalInstance:GetChildren()
	local cloneChildren = cloneInstance:GetChildren()

	for index, originalChild in ipairs(originalChildren) do
		local cloneChild = cloneChildren[index]
		if cloneChild then
			buildParallelCloneMap(originalChild, cloneChild, map)
		end
	end
end

local function buildActiveCloneConstraintLinkData(staticPart: BasePart, activePart: BasePart)
	local originalToClone = {}
	local attachmentMap = {}

	buildParallelCloneMap(staticPart, activePart, originalToClone)

	for originalDescendant, cloneDescendant in pairs(originalToClone) do
		if cloneDescendant:IsA("Attachment") then
			attachmentMap[originalDescendant] = cloneDescendant
		end
	end

	return {
		Attachments = attachmentMap,
	}
end

local function getConstraintPreviewPropertyIds(constraint: Constraint)
	local propertyIds = {}

	if constraint:IsA("SpringConstraint") then
		table.insert(propertyIds, "SpringFreeLength")
	elseif constraint:IsA("HingeConstraint")
		and constraint.ActuatorType == Enum.ActuatorType.Motor then
		table.insert(propertyIds, "MotorAngularVelocity")
	end

	return propertyIds
end

local function resolveActiveCloneAttachment(originalAttachment: Attachment?)
	if not originalAttachment or not originalAttachment:IsA("Attachment") then
		return nil
	end

	local originalPart = originalAttachment:FindFirstAncestorWhichIsA("BasePart")
	local linkData = originalPart and activeCloneConstraintLinks[originalPart]
	local clonedAttachment = linkData
		and linkData.Attachments
		and linkData.Attachments[originalAttachment]

	return clonedAttachment or originalAttachment
end

local function ensureActiveConstraintPreviewFolder()
	if activeConstraintPreviewFolder and activeConstraintPreviewFolder.Parent ~= nil then
		return activeConstraintPreviewFolder
	end

	activeConstraintPreviewFolder = Instance.new("Folder")
	activeConstraintPreviewFolder.Name = "ActiveConstraints"
	activeConstraintPreviewFolder.Parent = workspace.Parts_Active

	return activeConstraintPreviewFolder
end

local function cleanupActiveConstraintPreviewFolder()
	if activeConstraintPreviewFolder
		and activeConstraintPreviewFolder.Parent ~= nil
		and #activeConstraintPreviewFolder:GetChildren() == 0 then
		activeConstraintPreviewFolder:Destroy()
		activeConstraintPreviewFolder = nil
	end
end

local function rebindActiveConstraintHost(staticModel: Model)
	local hostState = activeConstraintHostsByStaticModel[staticModel]
	if not hostState then
		return
	end

	for _, constraintLink in ipairs(hostState.Constraints) do
		local originalConstraint = constraintLink.Original
		local clonedConstraint = constraintLink.Clone

		if clonedConstraint and clonedConstraint.Parent ~= nil then
			pcall(function()
				clonedConstraint.Attachment0 = resolveActiveCloneAttachment(originalConstraint.Attachment0)
			end)
			pcall(function()
				clonedConstraint.Attachment1 = resolveActiveCloneAttachment(originalConstraint.Attachment1)
			end)
		end
	end
end

local function ensureActiveConstraintHost(staticModel: Model)
	local hostState = activeConstraintHostsByStaticModel[staticModel]
	if not hostState then
		hostState = {
			Constraints = {},
			RefCount = 0,
		}
		activeConstraintHostsByStaticModel[staticModel] = hostState
		local previewFolder = ensureActiveConstraintPreviewFolder()

		for _, child in ipairs(staticModel:GetChildren()) do
			if child:IsA("Constraint") and not child:IsA("WeldConstraint") then
				local cloneConstraint = child:Clone()
				pcall(function()
					cloneConstraint.Enabled = true
				end)
				cloneConstraint.Parent = previewFolder
				table.insert(hostState.Constraints, {
					Original = child,
					Clone = cloneConstraint,
					PropertyIds = getConstraintPreviewPropertyIds(child),
				})
			end
		end

		if #hostState.Constraints == 0 then
			activeConstraintHostsByStaticModel[staticModel] = nil
			cleanupActiveConstraintPreviewFolder()
			return nil
		end
	end

	hostState.RefCount += 1
	rebindActiveConstraintHost(staticModel)
	return hostState
end

local function releaseActiveConstraintHost(staticModel: Model)
	local hostState = activeConstraintHostsByStaticModel[staticModel]
	if not hostState then
		return
	end

	hostState.RefCount = math.max(0, hostState.RefCount - 1)
	if hostState.RefCount == 0 then
		for _, constraintLink in ipairs(hostState.Constraints) do
			local cloneConstraint = constraintLink.Clone
			if cloneConstraint and cloneConstraint.Parent ~= nil then
				cloneConstraint:Destroy()
			end
		end
		activeConstraintHostsByStaticModel[staticModel] = nil
		cleanupActiveConstraintPreviewFolder()
	else
		rebindActiveConstraintHost(staticModel)
	end
end

local function rebindAllActiveConstraintHosts()
	for staticModel, hostState in pairs(activeConstraintHostsByStaticModel) do
		local hasLiveClone = false
		for _, constraintLink in ipairs(hostState.Constraints) do
			if constraintLink.Clone and constraintLink.Clone.Parent ~= nil then
				hasLiveClone = true
				break
			end
		end

		if staticModel.Parent == workspace.Parts_Static and hasLiveClone then
			rebindActiveConstraintHost(staticModel)
		else
			for _, constraintLink in ipairs(hostState.Constraints) do
				local cloneConstraint = constraintLink.Clone
				if cloneConstraint and cloneConstraint.Parent ~= nil then
					cloneConstraint:Destroy()
				end
			end
			activeConstraintHostsByStaticModel[staticModel] = nil
		end
	end

	cleanupActiveConstraintPreviewFolder()
end

local function applyConstraintPreviewPropertyToModel(staticModel: Model, propertyId: string, value)
	local propertyDefinition = BuildPropertyRegistry.getPropertyDefinition(propertyId)
	local hostState = staticModel and activeConstraintHostsByStaticModel[staticModel]
	local coercedValue = BuildPropertyRegistry.coercePropertyValue(propertyId, value)

	if not propertyDefinition or propertyDefinition.Scope ~= "Model" or coercedValue == nil or not hostState then
		return
	end

	for _, constraintLink in ipairs(hostState.Constraints) do
		for _, supportedPropertyId in ipairs(constraintLink.PropertyIds or {}) do
			if supportedPropertyId == propertyId then
				propertyDefinition.SetConstraintValue(constraintLink.Clone, coercedValue)
				break
			end
		end
	end
end

local function resolveActivePreviewConstraint(activePart: BasePart?, fallbackStaticPart: BasePart?, propertyId: string)
	local staticPart = fallbackStaticPart
	if not staticPart and activePart then
		local activeModel = activePart.Parent
		if activeModel and activeModel:IsA("Model") then
			staticPart = Manager_Central.ActiveCloneLookup[activeModel]
		end
	end

	local staticModel = staticPart and getOwningStaticModel(staticPart)
	local hostState = staticModel and activeConstraintHostsByStaticModel[staticModel]
	if not hostState then
		return nil
	end

	for _, constraintLink in ipairs(hostState.Constraints) do
		if constraintLink.Clone and constraintLink.Clone.Parent ~= nil then
			for _, supportedPropertyId in ipairs(constraintLink.PropertyIds or {}) do
				if supportedPropertyId == propertyId then
					return constraintLink.Clone
				end
			end
		end
	end

	return nil
end

BuildPropertyRegistry.setActivePreviewConstraintResolver(resolveActivePreviewConstraint)

local function createActiveClone(staticPart: BasePart)
	-- create clones
	local activePart = staticPart:Clone()
	local activeModel = Instance.new("Model")
	local constraintLinkData = buildActiveCloneConstraintLinkData(staticPart, activePart)
	local staticModel = getOwningStaticModel(staticPart)

	activeModel.Name = staticPart.Name
	CollectionService:RemoveTag(activePart, TAG_IGNORE)

	for _, descendant in ipairs(activePart:GetDescendants()) do
		if descendant:IsA("BasePart") then
			descendant.Transparency = 0
			descendant.Anchored = true
			descendant.CanCollide = false
		elseif descendant:IsA("Constraint")
			or descendant:IsA("WeldConstraint")
			or descendant:IsA("JointInstance") then
			descendant:Destroy()
			continue
		end

		if descendant:IsA("SelectionBox") or descendant:IsA("Highlight") then
			descendant:Destroy()
		end
	end

	activePart.Parent = activeModel
	activePart.Transparency = 0
	activeModel.PrimaryPart = activePart
	activeModel.Parent = ActiveScene.BoundingBox

	BuildPropertyRegistry.seedActivePartProperties(activePart, staticPart)

	activeCloneBaselines[staticPart] = {
		CFrame = activePart.CFrame,
		Size = activePart.Size,
		UserAnchored = getBuildUserAnchoredFromPart(activePart, staticPart),
		PropertyValues = BuildPropertyRegistry.captureSyncPropertyValues(activePart, staticPart),
	}
	activeCloneConstraintLinks[staticPart] = constraintLinkData
	if staticModel then
		ensureActiveConstraintHost(staticModel)
	end

	Manager_Central.ActiveClones[staticPart] = activeModel
	Manager_Central.ActiveCloneLookup[activeModel] = staticPart

	return activeModel
end

local function destroyActiveClone(staticPart: BasePart)
	-- cleanup clones
	local activeClone = Manager_Central.ActiveClones[staticPart]
	if activeClone then
		Manager_Central.ActiveCloneLookup[activeClone] = nil
		activeClone:Destroy()
		Manager_Central.ActiveClones[staticPart] = nil
	end

	activeCloneBaselines[staticPart] = nil
	activeCloneConstraintLinks[staticPart] = nil

	local staticModel = getOwningStaticModel(staticPart)
	if staticModel then
		releaseActiveConstraintHost(staticModel)
	end
end

local function isActiveCloneDirty(staticPart: BasePart)
	local activeClone = Manager_Central.ActiveClones[staticPart]
	local activePart = activeClone and getActiveClonePart(activeClone)
	local baseline = activeCloneBaselines[staticPart]
	if not activePart or not baseline then
		return false
	end

	return not areCFramesEqual(activePart.CFrame, baseline.CFrame)
		or not areVector3Equal(activePart.Size, baseline.Size)
		or getBuildUserAnchoredFromPart(activePart, staticPart) ~= baseline.UserAnchored
		or not BuildPropertyRegistry.arePropertyValueMapsEquivalent(
			BuildPropertyRegistry.captureSyncPropertyValues(activePart, staticPart),
			baseline.PropertyValues
		)
end

local function buildSyncPayload(staticParts)
	local payload = {}

	for _, staticPart in ipairs(staticParts) do
		local activeClone = Manager_Central.ActiveClones[staticPart]
		local activePart = activeClone and getActiveClonePart(activeClone)
		if activePart then
			table.insert(payload, {
				Part = staticPart,
				CFrame = activePart.CFrame,
				Size = activePart.Size,
				Dirty = isActiveCloneDirty(staticPart),
				UserAnchored = getBuildUserAnchoredFromPart(activePart, staticPart),
				PropertyValues = BuildPropertyRegistry.captureSyncPropertyValues(activePart, staticPart),
			})
		end
	end

	return payload
end

local function requestServerSync(staticParts)
	-- request parts sync from server
	local payload = buildSyncPayload(staticParts)
	if #payload == 0 then
		return true
	end

	local ok, response = pcall(function()
		return Remotes.SyncParts:InvokeServer(payload)
	end)

	if not ok then
		warn("[Tool_Selecting] SyncParts request failed:", response)
		return false
	end

	if not response or response.Success ~= true then
		warn("[Tool_Selecting] SyncParts rejected:", response and response.Message or "No response")
		return false
	end

	return true, response
end

local function requestServerQuiesceParts(staticParts, historyFreezeToken)
	local parts = type(staticParts) == "table" and staticParts or {}

	local payload = parts
	if historyFreezeToken then
		payload = {
			Parts = parts,
			HistoryFreezeToken = historyFreezeToken,
		}
	end

	local ok, response = pcall(function()
		return Remotes.QuiesceParts:InvokeServer(payload)
	end)

	if not ok then
		warn("[Tool_Selecting] QuiesceParts request failed:", response)
		return false
	end

	if not response or response.Success ~= true then
		warn("[Tool_Selecting] QuiesceParts rejected:", response and response.Message or "No response")
		return false
	end

	return true
end

local function finalizeCommittedParts(staticParts, response)
	-- trigger cleanup
	clearBoundingBoxStick()
	local resolvedStateMap = buildResolvedStateMap(response)
	applyResolvedModelPropertyStates(response)

	for _, staticPart in ipairs(staticParts) do
		local partId = staticPart:GetAttribute("BuildPartId")
		local resolvedState = partId and resolvedStateMap[partId]
		if resolvedState then
			applyResolvedStaticPartState(staticPart, resolvedState)

			local cachedState = hiddenStaticPartProperties[staticPart]
			if cachedState then
				if type(resolvedState.Transparency) == "number" then
					cachedState.Transparency = resolvedState.Transparency
				end

				if type(resolvedState.Anchored) == "boolean" then
					cachedState.Anchored = resolvedState.Anchored
				end

				if type(resolvedState.CanCollide) == "boolean" then
					cachedState.CanCollide = resolvedState.CanCollide
				end

				if type(resolvedState.Massless) == "boolean" then
					cachedState.Massless = resolvedState.Massless
				end
			end
		end

		destroyActiveClone(staticPart)
		restoreStaticPart(staticPart)
	end
end

local function removeSelectedParts(staticParts)
	for _, staticPart in ipairs(staticParts or {}) do
		local index = table.find(Manager_Central.SelectedParts, staticPart)
		if index then
			table.remove(Manager_Central.SelectedParts, index)
		end
	end
end

local function requestServerPlaceModel(partType: string, targetCFrame: CFrame, userAnchored: boolean)
	-- request placement from server
	local ok, response = pcall(function()
		return Remotes.PlaceModel:InvokeServer(partType, targetCFrame, userAnchored)
	end)

	if not ok then
		warn("[Tool_Selecting] PlaceModel request failed:", response)
		return nil
	end

	if not response or response.Success ~= true then
		warn("[Tool_Selecting] PlaceModel rejected:", response and response.Message or "No response")
		return nil
	end

	return response.Model
end

local function requestServerDuplicateModels(modelIds)
	local ok, response = pcall(function()
		return Remotes.DuplicateModels:InvokeServer(modelIds)
	end)

	if not ok then
		warn("[Tool_Selecting] DuplicateModels request failed:", response)
		return nil
	end

	if not response or response.Success ~= true then
		warn("[Tool_Selecting] DuplicateModels rejected:", response and response.Message or "No response")
		return nil
	end

	return response
end

local function requestServerDeleteModels(payload)
	local ok, response = pcall(function()
		return Remotes.DeleteModels:InvokeServer(payload)
	end)

	if not ok then
		warn("[Tool_Selecting] DeleteModels request failed:", response)
		return nil
	end

	if not response or response.Success ~= true then
		warn("[Tool_Selecting] DeleteModels rejected:", response and response.Message or "No response")
		return nil
	end

	return response
end

local function getSelectableStaticPartFromInstance(instance: Instance)
	local current = instance

	while current and current ~= workspace do
		if current:IsA("BasePart") then
			local parent = current.Parent
			if parent
				and parent:IsA("Model")
				and parent.Parent == workspace.Parts_Static
				and not Tool_Selecting.IsRunningIgnoredStaticPart(current) then
				return current
			end
		end

		current = current.Parent
	end

	return nil
end

local function getSelectableActivePartFromInstance(instance: Instance)
	local current = instance

	while current and current ~= workspace do
		if current:IsA("BasePart") then
			local parent = current.Parent
			if parent
				and parent:IsA("Model")
				and parent.Parent == ActiveScene.BoundingBox
				and Manager_Central.ActiveCloneLookup[parent] then
				return current, parent
			end
		end

		current = current.Parent
	end

	return nil, nil
end

local function resolveStaticPart(target: Instance)
	if not target then
		return nil
	end

	if target:IsA("Model") then
		if target.Parent == ActiveScene.BoundingBox then
			return Manager_Central.ActiveCloneLookup[target]
		end

		if target.Parent == workspace.Parts_Static then
			return getPreferredSelectablePart(target)
		end
	end

	local staticPart = getSelectableStaticPartFromInstance(target)
	if staticPart then
		return staticPart
	end

	local _, activeModel = getSelectableActivePartFromInstance(target)
	if activeModel then
		return Manager_Central.ActiveCloneLookup[activeModel]
	end

	return nil
end

local function cloneArray(source)
	local cloned = {}
	for index, value in ipairs(source) do
		cloned[index] = value
	end
	return cloned
end

local function captureDragGrabPosition(staticPart: BasePart)
	if not staticPart then
		return nil
	end

	if mouseDownStaticPart == staticPart and mouseDownGrabPos then
		return mouseDownGrabPos
	end

	local dragStartResult = Utility_Raycast_Central:CastFromScreenPoint(mouse.X, mouse.Y)
	if dragStartResult and dragStartResult.Position then
		local hitStaticPart = resolveStaticPart(dragStartResult.Instance)
		if hitStaticPart == staticPart then
			return dragStartResult.Position
		end
	end

	local activeClone = Manager_Central.ActiveClones[staticPart]
	local activePart = activeClone and getActiveClonePart(activeClone)
	if activePart then
		return activePart.Position
	end

	return staticPart.Position
end

local syncActiveLayer

local function selectAllPartsInModel(model: Model)
	if not model or model.Parent ~= workspace.Parts_Static then
		return false
	end

	local parts = Tool_Selecting.FilterSelectableStaticParts(getDirectChildBaseParts(model))
	local deadline = os.clock() + 0.5

	while #parts == 0 and model.Parent == workspace.Parts_Static and os.clock() <= deadline do
		RunService.Heartbeat:Wait()
		parts = Tool_Selecting.FilterSelectableStaticParts(getDirectChildBaseParts(model))
	end

	if #parts == 0 then
		return false
	end

	Manager_Central.SelectedParts = parts
	Manager_Central.LatestSelected = model
	Manager_Central.LatestSelectedPart = getPreferredSelectablePart(model) or parts[1]

	refreshSelectionState()
	reconcileLatestSelection()
	syncActiveLayer()

	return true
end

-- SyncBoundingBox: Calc/update BoundingBox (called on selection/orientation change)
local function syncBoundingBox(suppressLog: boolean?)
	local activeModels = {}
	for _, child in ipairs(ActiveScene.BoundingBox:GetChildren()) do
		if child:IsA("Model") then
			table.insert(activeModels, child)
		end
	end

	if #activeModels == 0 then
		ActiveScene.Outline.Visible = false
		return
	end

	if Manager_Central.Orientation == "Local" then
		Manager_Central.RuntimeOrientation = "Local"
	elseif Manager_Central.Orientation == "Global"
		and Manager_Central.LatestOrientationHistory ~= nil
		and Manager_Central.RuntimeGizmoMode ~= "Scale" then
		Manager_Central.RuntimeOrientation = "Custom"
	else
		local shouldUseSinglePartLocalDrag =
			Manager_Central.CursorDragging == true and #Manager_Central.SelectedParts == 1

		if Manager_Central.RuntimeGizmoMode == "Scale" or shouldUseSinglePartLocalDrag then
			Manager_Central.RuntimeOrientation = "Local"
		else
			Manager_Central.RuntimeOrientation = "Global"
		end
	end

	local min = Vector3.new(math.huge, math.huge, math.huge)
	local max = Vector3.new(-math.huge, -math.huge, -math.huge)

	local referenceCFrame = CFrame.new()

	if Manager_Central.RuntimeOrientation == "Local" and Manager_Central.LatestSelectedPart then
		local activeClone = Manager_Central.ActiveClones[Manager_Central.LatestSelectedPart]

		if activeClone and activeClone.PrimaryPart then
			referenceCFrame = activeClone.PrimaryPart.CFrame
		end
	end

	if Manager_Central.RuntimeOrientation == "Custom" then
		local bboxCF = ActiveScene.BoundingBox.CFrame
		local position = bboxCF.Position
		local rotation = Manager_Central.LatestOrientationHistory

		if rotation then
			referenceCFrame = CFrame.new(position) * rotation
		end
	end

	for _, model in ipairs(activeModels) do
		for _, part in ipairs(model:GetDescendants()) do
			if part:IsA("BasePart") then
				local corners = {
					part.CFrame * Vector3.new(-part.Size.X / 2, -part.Size.Y / 2, -part.Size.Z / 2),
					part.CFrame * Vector3.new(part.Size.X / 2, -part.Size.Y / 2, -part.Size.Z / 2),
					part.CFrame * Vector3.new(-part.Size.X / 2, part.Size.Y / 2, -part.Size.Z / 2),
					part.CFrame * Vector3.new(part.Size.X / 2, part.Size.Y / 2, -part.Size.Z / 2),
					part.CFrame * Vector3.new(-part.Size.X / 2, -part.Size.Y / 2, part.Size.Z / 2),
					part.CFrame * Vector3.new(part.Size.X / 2, -part.Size.Y / 2, part.Size.Z / 2),
					part.CFrame * Vector3.new(-part.Size.X / 2, part.Size.Y / 2, part.Size.Z / 2),
					part.CFrame * Vector3.new(part.Size.X / 2, part.Size.Y / 2, part.Size.Z / 2),
				}

				for _, corner in ipairs(corners) do
					local localPos = referenceCFrame:PointToObjectSpace(corner)
					min = Vector3.new(
						math.min(min.X, localPos.X),
						math.min(min.Y, localPos.Y),
						math.min(min.Z, localPos.Z)
					)
					max = Vector3.new(
						math.max(max.X, localPos.X),
						math.max(max.Y, localPos.Y),
						math.max(max.Z, localPos.Z)
					)
				end
			end
		end
	end

	local size = max - min
	local localCenter = (min + max) / 2

	local boxCFrame = referenceCFrame * CFrame.new(localCenter)

	ActiveScene.BoundingBox.CFrame = boxCFrame
	ActiveScene.BoundingBox.Size = size
	ActiveScene.Outline.Visible = (#activeModels > 1)
	rebaseBoundingBoxStickToCurrentPivot()

	if not suppressLog then
		print("Synced BoundingBox")
	end
end

local function clonePropertyValueMap(propertyValues)
	local clone = {}

	for propertyId, value in pairs(propertyValues or {}) do
		clone[propertyId] = value
	end

	return clone
end

local function captureActivePartState(staticPart: BasePart, useBaseline: boolean?)
	local partId = getBuildPartId(staticPart)
	local activeClone = Manager_Central.ActiveClones[staticPart]
	local activePart = activeClone and getActiveClonePart(activeClone)
	if not partId or not activePart then
		return nil
	end

	local baseline = activeCloneBaselines[staticPart]
	local source = useBaseline and baseline or nil

	return {
		PartId = partId,
		CFrame = source and source.CFrame or activePart.CFrame,
		Size = source and source.Size or activePart.Size,
		UserAnchored = source and source.UserAnchored or getBuildUserAnchoredFromPart(activePart, staticPart),
		PropertyValues = clonePropertyValueMap(
			source and source.PropertyValues
				or BuildPropertyRegistry.captureSyncPropertyValues(activePart, staticPart)
		),
	}
end

local function captureActiveSnapshot(useBaseline: boolean?)
	local states = {}
	local partIdSet = {}

	for staticPart in pairs(Manager_Central.ActiveClones) do
		local state = captureActivePartState(staticPart, useBaseline)
		if state then
			table.insert(states, state)
			partIdSet[state.PartId] = true
		end
	end

	if #states == 0 then
		return nil
	end

	return {
		PartStates = states,
		PartIdSet = partIdSet,
		BoundingBoxCFrame = ActiveScene.BoundingBox.CFrame,
		BoundingBoxSize = ActiveScene.BoundingBox.Size,
		LatestOrientationHistory = Manager_Central.LatestOrientationHistory,
	}
end

local function activeSnapshotsHaveSamePartIds(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end

	local statesA = a.PartStates
	local statesB = b.PartStates
	if type(statesA) ~= "table" or type(statesB) ~= "table" or #statesA ~= #statesB then
		return false
	end

	local setA = a.PartIdSet or {}
	local setB = b.PartIdSet or {}
	for _, state in ipairs(statesA) do
		local partId = state and state.PartId
		if type(partId) ~= "string" or partId == "" or not setB[partId] then
			return false
		end
	end

	for _, state in ipairs(statesB) do
		local partId = state and state.PartId
		if type(partId) ~= "string" or partId == "" or not setA[partId] then
			return false
		end
	end

	return true
end

local function activeSnapshotMatchesCurrent(snapshot)
	if type(snapshot) ~= "table" or type(snapshot.PartStates) ~= "table" then
		return false
	end

	local currentCount = 0
	for staticPart in pairs(Manager_Central.ActiveClones) do
		local partId = getBuildPartId(staticPart)
		if not partId or not snapshot.PartIdSet or not snapshot.PartIdSet[partId] then
			return false
		end
		currentCount += 1
	end

	if currentCount ~= #snapshot.PartStates then
		return false
	end

	for _, state in ipairs(snapshot.PartStates) do
		local staticPart = findStaticPartByBuildId(state.PartId)
		local activeClone = staticPart and Manager_Central.ActiveClones[staticPart]
		local activePart = activeClone and getActiveClonePart(activeClone)
		if not staticPart or not activePart then
			return false
		end

		if not areCFramesEqual(activePart.CFrame, state.CFrame)
			or not areVector3Equal(activePart.Size, state.Size)
			or getBuildUserAnchoredFromPart(activePart, staticPart) ~= state.UserAnchored
			or not BuildPropertyRegistry.arePropertyValueMapsEquivalent(
				BuildPropertyRegistry.captureSyncPropertyValues(activePart, staticPart),
				state.PropertyValues
			) then
			return false
		end
	end

	return true
end

local function applyActiveSnapshot(snapshot)
	if type(snapshot) ~= "table" or type(snapshot.PartStates) ~= "table" then
		return false
	end

	if typeof(snapshot.LatestOrientationHistory) == "CFrame" then
		Manager_Central.LatestOrientationHistory = snapshot.LatestOrientationHistory
	else
		Manager_Central.LatestOrientationHistory = nil
	end

	for _, state in ipairs(snapshot.PartStates) do
		local staticPart = findStaticPartByBuildId(state.PartId)
		local activeClone = staticPart and Manager_Central.ActiveClones[staticPart]
		local activePart = activeClone and getActiveClonePart(activeClone)
		if not staticPart or not activePart then
			return false
		end
	end

	for _, state in ipairs(snapshot.PartStates) do
		local staticPart = findStaticPartByBuildId(state.PartId)
		local activeClone = Manager_Central.ActiveClones[staticPart]
		local activePart = getActiveClonePart(activeClone)
		local staticModel = getOwningStaticModel(staticPart)

		activePart.CFrame = state.CFrame
		activePart.Size = state.Size
		if type(state.UserAnchored) == "boolean" then
			activePart:SetAttribute("BuildUserAnchored", state.UserAnchored)
		end

		for propertyId, value in pairs(state.PropertyValues or {}) do
			BuildPropertyRegistry.setActivePartPropertyValue(activePart, propertyId, value)
			local propertyDefinition = BuildPropertyRegistry.getPropertyDefinition(propertyId)
			if propertyDefinition and propertyDefinition.Scope == "Model" and staticModel then
				applyConstraintPreviewPropertyToModel(staticModel, propertyId, value)
			end
		end
	end

	rebindAllActiveConstraintHosts()
	syncBoundingBox(true)
	Manager_Central.SelectionChanged:Fire("Active history applied")
	return true
end

local function refreshActiveSelectionBaselineSnapshot()
	if next(Manager_Central.ActiveClones) == nil then
		activeSelectionBaselineSnapshot = nil
		return
	end

	activeSelectionBaselineSnapshot = captureActiveSnapshot(false)
end

local function clearActiveCloneHistory()
	activeCloneHistoryEntry = nil
end

local function cancelActiveTransformGesture()
	if dragLeader then
		CollectionService:RemoveTag(dragLeader, TAG_IGNORE)
	end

	dragging = false
	isMouseDown = false
	dragLeader = nil
	dragSurfaceState = nil
	HoveredGizmo = nil
	Manager_Central.DraggedGizmo = nil
	Manager_Central.CursorDragging = false
	dragIndividualScaling = false
	dragAxialScaling = false
	setIndividualScalingActive(false)
	setAxialScalingActive(false)
	Manager_Central.HoverDisabled = false
	mouseDownStaticPart = nil
	mouseDownGrabPos = nil
	mouseDownHoveredGizmo = nil
end

local function tryUndoActiveChanges()
	if activeCloneHistoryEntry then
		if activeCloneHistoryEntry.Undone == false then
			local currentAfterSnapshot = captureActiveSnapshot(false)
			if currentAfterSnapshot
				and activeSnapshotsHaveSamePartIds(currentAfterSnapshot, activeCloneHistoryEntry.After)
				and not activeSnapshotMatchesCurrent(activeCloneHistoryEntry.Before) then
				cancelActiveTransformGesture()
				if not applyActiveSnapshot(activeCloneHistoryEntry.Before) then
					return false
				end
				activeCloneHistoryEntry.After = currentAfterSnapshot
				activeCloneHistoryEntry.Undone = true
				return true
			end
		end

		return false
	end

	if not hasPendingActiveChanges() then
		return false
	end

	local beforeSnapshot = activeSelectionBaselineSnapshot or captureActiveSnapshot(true)
	local afterSnapshot = captureActiveSnapshot(false)
	if not beforeSnapshot or not afterSnapshot or activeSnapshotMatchesCurrent(beforeSnapshot) then
		return false
	end

	activeCloneHistoryEntry = {
		Before = beforeSnapshot,
		After = afterSnapshot,
		Undone = true,
	}

	cancelActiveTransformGesture()
	return applyActiveSnapshot(beforeSnapshot)
end

local function tryRedoActiveChanges()
	if not activeCloneHistoryEntry or activeCloneHistoryEntry.Undone ~= true then
		return false
	end

	if not activeSnapshotMatchesCurrent(activeCloneHistoryEntry.Before) then
		return false
	end

	cancelActiveTransformGesture()
	if not applyActiveSnapshot(activeCloneHistoryEntry.After) then
		return false
	end

	activeCloneHistoryEntry.Undone = false
	return true
end

local function hasPendingActiveRedoChanges()
	return activeCloneHistoryEntry ~= nil
		and activeCloneHistoryEntry.Undone == true
		and activeSnapshotMatchesCurrent(activeCloneHistoryEntry.Before)
end

Manager_Central.GizmoModeChanged.Event:Connect(function()
	if suppressMultiDragGizmoModeSync and #Manager_Central.SelectedParts > 1 then
		if Manager_Central.CursorDragging then
			return
		end

		suppressMultiDragGizmoModeSync = false
		return
	end

	syncBoundingBox()
end)

local function clearActiveSelectionWithoutConfirm()
	local hadActiveSelection = next(Manager_Central.ActiveClones) ~= nil or #Manager_Central.SelectedParts > 0
	clearBoundingBoxStick()

	dragging = false
	isMouseDown = false
	dragLeader = nil
	dragSurfaceState = nil
	HoveredGizmo = nil
	Manager_Central.DraggedGizmo = nil
	Manager_Central.CursorDragging = false
	dragIndividualScaling = false
	dragAxialScaling = false
	setIndividualScalingActive(false)
	setAxialScalingActive(false)
	Manager_Central.HoverDisabled = false
	mouseDownStaticPart = nil
	mouseDownGrabPos = nil
	mouseDownHoveredGizmo = nil

	local activeStaticParts = {}
	for staticPart in pairs(Manager_Central.ActiveClones) do
		table.insert(activeStaticParts, staticPart)
	end

	for _, staticPart in ipairs(activeStaticParts) do
		destroyActiveClone(staticPart)
		restoreStaticPart(staticPart)
	end

	Manager_Central.SelectedParts = {}
	Manager_Central.SelectedModels = {}
	Manager_Central.ActiveParts = false
	Manager_Central.HoveredActive = false
	Manager_Central.LatestOrientationHistory = nil

	Manager_Central.SelectionChanged:Fire("Cleared without confirm")
	syncBoundingBox()
	activeSelectionBaselineSnapshot = nil

	return hadActiveSelection
end

local function cancelPreviewWithoutLatestReselect()
	if Manager_Central.CurrentlyToggled == nil and not Manager_Central.CurrentGhost then
		return false
	end

	if Manager_Central.CurrentGhost then
		CollectionService:RemoveTag(Manager_Central.CurrentGhost, TAG_IGNORE)
		Manager_Central.CurrentGhost:Destroy()
		Manager_Central.CurrentGhost = nil
		previewSurfaceState = nil
		Manager_Central.HoverDisabled = false
	end

	Manager_Central.SuppressLatestAutoSelect = true
	Manager_Central.CurrentlyToggled = nil
	Manager_Central.PreviewToggled:Fire(nil, "History cleanup")

	return true
end

-- Sync active layer with selection
syncActiveLayer = function()
	clearBoundingBoxStick()

	local newlySelectedParts = {}

	for _, staticPart in ipairs(Manager_Central.SelectedParts) do
		if not Manager_Central.ActiveClones[staticPart] then
			table.insert(newlySelectedParts, staticPart)
		end
	end

	local historyFreezeToken = pendingHistoryFreezeToken
	pendingHistoryFreezeToken = nil
	requestServerQuiesceParts(Manager_Central.SelectedParts, historyFreezeToken)

	for _, staticPart in ipairs(newlySelectedParts) do
		hideStaticPart(staticPart)
		createActiveClone(staticPart)
	end

	for staticPart, activeClone in pairs(Manager_Central.ActiveClones) do
		if not table.find(Manager_Central.SelectedParts, staticPart) then
			destroyActiveClone(staticPart)
			restoreStaticPart(staticPart)
		end
	end

	rebindAllActiveConstraintHosts()

	syncBoundingBox()
	refreshActiveSelectionBaselineSnapshot()

	if next(Manager_Central.ActiveClones) ~= nil and not Manager_Central.CurrentGhost then
		refreshBoundingBoxStick()
	end
end

Manager_Central.PropertiesChanged.Event:Connect(function(propertyId, value)
	local propertyDefinition = BuildPropertyRegistry.getPropertyDefinition(propertyId)
	if not propertyDefinition or propertyDefinition.Scope ~= "Model" then
		return
	end

	local processedModels = {}
	for _, staticPart in ipairs(Manager_Central.SelectedParts) do
		if BuildPropertyRegistry.partSupportsProperty(staticPart, propertyId) then
			local staticModel = getOwningStaticModel(staticPart)
			if staticModel and not processedModels[staticModel] then
				processedModels[staticModel] = true
				applyConstraintPreviewPropertyToModel(staticModel, propertyId, value)
			end
		end
	end
end)

findStaticPartByBuildId = function(partId: string)
	if type(partId) ~= "string" or partId == "" then
		return nil
	end

	for _, model in ipairs(workspace.Parts_Static:GetChildren()) do
		if model:IsA("Model") then
			for _, part in ipairs(getDirectChildBaseParts(model)) do
				if part:GetAttribute("BuildPartId") == partId then
					return part
				end
			end
		end
	end

	return nil
end

local function findStaticModelByBuildId(modelId: string)
	if type(modelId) ~= "string" or modelId == "" then
		return nil
	end

	for _, model in ipairs(workspace.Parts_Static:GetChildren()) do
		if model:IsA("Model") and model:GetAttribute("BuildModelId") == modelId then
			return model
		end
	end

	return nil
end

hasPendingActiveChanges = function()
	for staticPart in pairs(Manager_Central.ActiveClones) do
		if isActiveCloneDirty(staticPart) then
			return true
		end
	end

	return false
end

local function getActiveSelectionModels()
	local models = {}
	local seenModels = {}

	for staticPart in pairs(Manager_Central.ActiveClones) do
		local staticModel = getOwningStaticModel(staticPart)
		if staticModel and not seenModels[staticModel] then
			seenModels[staticModel] = true
			table.insert(models, staticModel)
		end
	end

	return models
end

local function buildModelIdList(models)
	local modelIds = {}

	for _, model in ipairs(models) do
		local modelId = model:GetAttribute("BuildModelId")
		if type(modelId) == "string" and modelId ~= "" then
			table.insert(modelIds, modelId)
		end
	end

	return modelIds
end

local function buildDeletePayload(models)
	local payload = {}

	for _, model in ipairs(models) do
		local modelId = model:GetAttribute("BuildModelId")
		if type(modelId) ~= "string" or modelId == "" then
			continue
		end

		local partOverrides = {}

		for _, staticPart in ipairs(getDirectChildBaseParts(model)) do
			local activeClone = Manager_Central.ActiveClones[staticPart]
			local activePart = activeClone and getActiveClonePart(activeClone)
			local partId = staticPart:GetAttribute("BuildPartId")

			if activePart and type(partId) == "string" and partId ~= "" then
				table.insert(partOverrides, {
					PartId = partId,
					CFrame = activePart.CFrame,
					Size = activePart.Size,
					UserAnchored = getBuildUserAnchoredFromPart(activePart, staticPart),
				})
			end
		end

		table.insert(payload, {
			ModelId = modelId,
			PartOverrides = partOverrides,
		})
	end

	return payload
end

clearBoundingBoxStick = function()
	bboxStickAnchorPart = nil
	bboxStickAnchorToBox = nil
	bboxStickRememberedRecordsByStaticPart = {}
end

rebaseBoundingBoxStickToCurrentPivot = function()
	-- Runtime stick tracking was retired with server-owned run simulation.
end

refreshBoundingBoxStick = function()
	clearBoundingBoxStick()
	return false
end

updateBoundingBoxStick = function()
	clearBoundingBoxStick()
end
local function selectStaticPartsByIds(partIds, partStates, removedModelIds, options)
	options = type(options) == "table" and options or {}

	local uniqueParts = {}
	local selectedParts = {}
	local removedModelIdSet = {}
	local historyFreezeToken = type(options.HistoryFreezeToken) == "string"
		and options.HistoryFreezeToken
		or nil

	pendingHistoryFreezeToken = historyFreezeToken
	historySelectionLogicalStates = {}
	applyResolvedModelPropertyStates(options)

	if historyFreezeToken and type(partStates) == "table" then
		for _, partState in ipairs(partStates) do
			local partId = partState and partState.PartId
			if type(partId) == "string" and partId ~= "" then
				historySelectionLogicalStates[partId] = {
					Transparency = partState.Transparency,
					Anchored = partState.Anchored,
					CanCollide = partState.CanCollide,
					Massless = partState.Massless,
				}
			end
		end
	end

	for _, modelId in ipairs(removedModelIds or {}) do
		if type(modelId) == "string" and modelId ~= "" then
			removedModelIdSet[modelId] = true
		end
	end

	for staticPart in pairs(Manager_Central.ActiveClones) do
		local staticModel = getOwningStaticModel(staticPart)
		local staticModelId = staticModel and staticModel:GetAttribute("BuildModelId")
		if staticModelId and removedModelIdSet[staticModelId] then
			destroyActiveClone(staticPart)
			hiddenStaticPartProperties[staticPart] = nil
		end
	end

	for _, modelId in ipairs(removedModelIds or {}) do
		local staticModel = findStaticModelByBuildId(modelId)
		if staticModel then
			staticModel:Destroy()
		end
	end

	local activeStaticParts = {}
	for staticPart in pairs(Manager_Central.ActiveClones) do
		table.insert(activeStaticParts, staticPart)
	end

	clearBoundingBoxStick()

	for _, staticPart in ipairs(activeStaticParts) do
		destroyActiveClone(staticPart)
		restoreStaticPart(staticPart)
	end

	Manager_Central.SelectedParts = {}
	Manager_Central.SelectedModels = {}
	Manager_Central.ActiveParts = false
	Manager_Central.HoveredActive = false

	if type(partStates) == "table" and #partStates > 0 then
		local unresolvedStates = {}
		local deadline = os.clock() + 0.25

		local function applyPartState(partState)
			local staticPart = findStaticPartByBuildId(partState.PartId)
			if not staticPart then
				return nil
			end

			local targetCFrame = deserializeCFrame(partState.CFrame)
			local targetSize = deserializeVector3(partState.Size)

			if targetCFrame then
				staticPart.CFrame = targetCFrame
			end

			if targetSize then
				staticPart.Size = targetSize
			end

			if type(partState.UserAnchored) == "boolean" then
				staticPart:SetAttribute("BuildUserAnchored", partState.UserAnchored)
			end

			if type(partState.Massless) == "boolean" then
				staticPart.Massless = partState.Massless
			end

			return staticPart
		end

		for _, partState in ipairs(partStates) do
			local staticPart = applyPartState(partState)
			if staticPart and not Tool_Selecting.IsRunningIgnoredStaticPart(staticPart) and not uniqueParts[staticPart] then
				uniqueParts[staticPart] = true
				table.insert(selectedParts, staticPart)
			elseif staticPart == nil then
				table.insert(unresolvedStates, partState)
			end
		end

		while #unresolvedStates > 0 and os.clock() <= deadline do
			for index = #unresolvedStates, 1, -1 do
				local partState = unresolvedStates[index]
				local staticPart = applyPartState(partState)
				if staticPart and not Tool_Selecting.IsRunningIgnoredStaticPart(staticPart) then
					if not uniqueParts[staticPart] then
						uniqueParts[staticPart] = true
						table.insert(selectedParts, staticPart)
					end

					table.remove(unresolvedStates, index)
				end
			end

			if #unresolvedStates > 0 then
				RunService.Heartbeat:Wait()
			end
		end
	else
		for _, partId in ipairs(partIds or {}) do
			local staticPart = findStaticPartByBuildId(partId)
			if staticPart and not Tool_Selecting.IsRunningIgnoredStaticPart(staticPart) and not uniqueParts[staticPart] then
				uniqueParts[staticPart] = true
				table.insert(selectedParts, staticPart)
			end
		end
	end

	Manager_Central.SelectedParts = selectedParts
	refreshSelectionState()
	if #Manager_Central.SelectedParts > 0 then
		reconcileLatestSelection()
	else
		Manager_Central.LatestSelected = nil
		Manager_Central.LatestSelectedPart = nil
	end
	syncActiveLayer()
	historySelectionLogicalStates = {}
	Manager_Central.SelectionChanged:Fire("History-selected parts")

	return #Manager_Central.SelectedParts
end

flushQueuedDuplicateRequests = function()
	if shouldDeferDuplicateRequests() or #queuedDuplicateModelIdBatches == 0 then
		return
	end

	while not shouldDeferDuplicateRequests() and #queuedDuplicateModelIdBatches > 0 do
		local modelIds = table.remove(queuedDuplicateModelIdBatches, 1)
		if type(modelIds) ~= "table" or #modelIds == 0 then
			continue
		end

		local response = requestServerDuplicateModels(modelIds)
		if not response then
			table.clear(queuedDuplicateModelIdBatches)
			break
		end

		selectStaticPartsByIds(
			response.AffectedPartIds or {},
			response.AffectedPartStates or {},
			response.RemovedModelIds or {},
			{
				AffectedModelPropertyStates = response.AffectedModelPropertyStates,
			}
		)
	end
end

-- Start preview placement
local function startPlacement(partType)
	if Manager_Central.CurrentGhost then
		return
	end

	clearBoundingBoxStick()

	local config = Database_Parts.Parts[partType]
	if not config then
		return
	end

	local preview = config.PreviewTemplate:Clone()
	ensurePrimaryPart(preview)
	preview.Parent = workspace.Layers_GUI_Previews
	Utility_Tool_Visuals:ApplyGhostStyle(preview)
	CollectionService:AddTag(preview, TAG_IGNORE)

	Manager_Central.CurrentGhost = preview
	previewSurfaceState = createSurfacePlacementState({
		UsePivotAnchor = true,
		SnapToHitOnInit = true,
		CameraDrivenTargetAxis = true,
	})
	Manager_Central.HoverDisabled = true

	print("- [" .. partType .. "] Preview Made")
	Manager_Central.PlacementStarted:Fire("Preview Made: " .. partType)
end

-- End preview placement
local function endPlacement()
	if not Manager_Central.CurrentGhost then
		return
	end

	local partType = Manager_Central.CurrentlyToggled
	if not partType then
		return
	end

	local config = Database_Parts.Parts[partType]
	if not config then
		return
	end

	-- Guard the release/click path for the full placement transaction.
	Manager_Central.JustPlaced = true
	clearActiveCloneHistory()

	local placed = requestServerPlaceModel(
		partType,
		Manager_Central.CurrentGhost:GetPivot(),
		Manager_Central.AutoAnchor == true
	)
	if not placed then
		Manager_Central.JustPlaced = false
		if #queuedDuplicateModelIdBatches > 0 then
			task.defer(flushQueuedDuplicateRequests)
		end
		return
	end

	CollectionService:RemoveTag(Manager_Central.CurrentGhost, TAG_IGNORE)
	Manager_Central.CurrentGhost:Destroy()
	Manager_Central.CurrentGhost = nil
	previewSurfaceState = nil
	Manager_Central.HoverDisabled = false

	print("- [" .. partType .. "] Preview Removed")
	print("- [" .. partType .. "] Placed")

	local didSelectPlacedModel = selectAllPartsInModel(placed)
	Manager_Central.SelectionChanged:Fire(
		didSelectPlacedModel and ("Placed+Selected: " .. placed.Name) or ("Placed: " .. placed.Name)
	)

	Manager_Central.CurrentlyToggled = nil
	Manager_Central.PreviewToggled:Fire(nil, "Untoggled GUI: " .. partType)
end

-- Atomic ToggleSelect: direct-child part based
local function ToggleSelect(target: Instance)

	local staticPart = resolveStaticPart(target)
	if not staticPart then
		return
	end

	local staticModel = getOwningStaticModel(staticPart)
	if not staticModel then
		return
	end

	local index = table.find(Manager_Central.SelectedParts, staticPart)
	local isSelected = index ~= nil

	if isSelected then
		local syncOk, syncResponse = requestServerSync({staticPart})
		if not syncOk then
			return
		end

		finalizeCommittedParts({staticPart}, syncResponse)
		removeSelectedParts({staticPart})
		Manager_Central.LatestOrientationHistory = nil
		print("| cleared history")
		print("- [Selection] Deselected single:", staticModel.Name, staticPart.Name)
	else
		table.insert(Manager_Central.SelectedParts, staticPart)
		setLatestFromPart(staticPart)
		print("- [Selection] Selected:", staticModel.Name, staticPart.Name)
	end

	refreshSelectionState()
	reconcileLatestSelection()
	syncActiveLayer()
	Manager_Central.SelectionChanged:Fire("Set LatestSelected")
	print("set LatestSelected to", Manager_Central.LatestSelected and Manager_Central.LatestSelected.Name or "nil")
end

-- Confirm (All, Others, or Outer with exclude list)
Confirm = function(mode: string, exclude: SharedTable | Instance?)
	clearActiveCloneHistory()

	local excludeList = {}
	if typeof(exclude) == "table" then
		excludeList = exclude
	elseif exclude ~= nil then
		excludeList = {exclude}
	end

	local function isExcluded(staticPart, activeClone)
		for _, ex in ipairs(excludeList) do
			if ex == staticPart or ex == activeClone then
				return true
			end

			if typeof(ex) == "Instance" then
				local activePart = getActiveClonePart(activeClone)
				if ex == activePart then
					return true
				end
			end
		end

		return false
	end

	local toConfirm = {}

	for staticPart, activeClone in pairs(Manager_Central.ActiveClones) do
		local excluded = isExcluded(staticPart, activeClone)

		if (mode == "Others" or mode == "Outer") and excluded then
			continue
		end

		table.insert(toConfirm, staticPart)
	end

	local syncOk, syncResponse = requestServerSync(toConfirm)
	if not syncOk then
		return false
	end

	finalizeCommittedParts(toConfirm, syncResponse)

	removeSelectedParts(toConfirm)

	print("- [Selection] Confirmed " .. mode)

	refreshSelectionState()
	reconcileLatestSelection()
	syncActiveLayer()
	Manager_Central.SelectionChanged:Fire("Confirmed: " .. mode)

	if #Manager_Central.SelectedParts == 0 then
		Manager_Central.LatestOrientationHistory = nil
		print("| cleared history")
	end

	syncBoundingBox()
	return true
end

local function confirmAllActiveSelection()
	if not Manager_Central.ActiveParts and next(Manager_Central.ActiveClones) == nil then
		return true
	end

	return Confirm("All")
end

local function duplicateActiveSelection()
	local selectedModels = getActiveSelectionModels()
	local modelIds = buildModelIdList(selectedModels)
	if #modelIds == 0 then
		return false
	end

	if shouldDeferDuplicateRequests() then
		local queuedModelIds = {}
		for index, modelId in ipairs(modelIds) do
			queuedModelIds[index] = modelId
		end
		table.insert(queuedDuplicateModelIdBatches, queuedModelIds)
		return true
	end

	if not confirmAllActiveSelection() then
		return false
	end

	if shouldDeferDuplicateRequests() then
		local queuedModelIds = {}
		for index, modelId in ipairs(modelIds) do
			queuedModelIds[index] = modelId
		end
		table.insert(queuedDuplicateModelIdBatches, queuedModelIds)
		return true
	end

	local response = requestServerDuplicateModels(modelIds)
	if not response then
		return false
	end

	selectStaticPartsByIds(
		response.AffectedPartIds or {},
		response.AffectedPartStates or {},
		response.RemovedModelIds or {},
		{
			AffectedModelPropertyStates = response.AffectedModelPropertyStates,
		}
	)

	return true
end

local function deleteActiveSelection()
	clearActiveCloneHistory()

	local selectedModels = getActiveSelectionModels()
	local payload = buildDeletePayload(selectedModels)
	if #payload == 0 then
		return false
	end

	local response = requestServerDeleteModels(payload)
	if not response then
		return false
	end

	selectStaticPartsByIds(
		response.AffectedPartIds or {},
		response.AffectedPartStates or {},
		response.RemovedModelIds or {},
		{
			AffectedModelPropertyStates = response.AffectedModelPropertyStates,
		}
	)

	return true
end

-- BoxSelect on release (select contained statics, with shift/confirm)
local function BoxSelect(containedStatic, containedActive)
	containedStatic = containedStatic or Manager_Central.ContainedStatic
	containedActive = containedActive or Manager_Central.ContainedActive

	if Manager_Central.HoldingShift then
		for _, staticPart in ipairs(containedStatic) do
			ToggleSelect(staticPart)
		end
	else
		Confirm("Outer", containedActive)
		for _, staticPart in ipairs(containedStatic) do
			ToggleSelect(staticPart)
		end
	end

	print("- [BoxSelect] Selected contained statics")
end

-- Hover handling (dynamic visuals in Utility_Tool_Visuals)
local hoverVisualState = {
	PreviousModel = nil,
	PreviousPart = nil,
}

RunService.RenderStepped:Connect(function()
	local result = Utility_Raycast_Central:GetMouseTarget()

	local newHover = nil
	local newHoveredPart = nil

	if result and result.Instance then
		local staticPart = getSelectableStaticPartFromInstance(result.Instance)
		if staticPart then
			newHoveredPart = staticPart
			newHover = staticPart.Parent
		else
			local activePart, activeModel = getSelectableActivePartFromInstance(result.Instance)
			if activePart and activeModel then
				newHoveredPart = activePart
				newHover = activeModel
			end
		end
	end

	if Manager_Central.HoverDisabled then
		newHover = nil
		newHoveredPart = nil
	end

	if hoverVisualState.PreviousModel and hoverVisualState.PreviousModel ~= newHover then
		Utility_Tool_Visuals:CleanupPreviousHover(hoverVisualState.PreviousModel)
	elseif hoverVisualState.PreviousPart and hoverVisualState.PreviousPart ~= newHoveredPart then
		Utility_Tool_Visuals:CleanupPreviousHover(hoverVisualState.PreviousModel)
	end

	Utility_Tool_Visuals:UpdateDynamicVisuals(newHover, newHoveredPart)

	hoverVisualState.PreviousModel = newHover
	hoverVisualState.PreviousPart = newHoveredPart

	Manager_Central.HoveredModel = newHover
	Manager_Central.HoveredPart = newHoveredPart
	Manager_Central.HoveredActive =
		newHover and (newHover.Parent == ActiveScene.BoundingBox) or false
end)

-- Input handling

UserInputService.InputBegan:Connect(function(input, gp)
	if gp or input.UserInputType ~= Enum.UserInputType.MouseButton1 then return end

	mouseDownStaticPart = nil
	mouseDownGrabPos = nil
	mouseDownHoveredGizmo = Manager_Central.HoveredGizmo

	if Manager_Central.HoverDisabled then
		endPlacement()
		return
	end

	local mouseDownResult = Utility_Raycast_Central:CastFromScreenPoint(mouse.X, mouse.Y)
	if mouseDownResult then
		mouseDownStaticPart = resolveStaticPart(mouseDownResult.Instance)
		if mouseDownStaticPart and mouseDownResult.Position then
			local hitStaticPart = resolveStaticPart(mouseDownResult.Instance)
			if hitStaticPart == mouseDownStaticPart then
				mouseDownGrabPos = mouseDownResult.Position
			end
		end
	end

	isMouseDown = true
	dragStartPos = Vector2.new(mouse.X, mouse.Y)
	Manager_Central.HoldingShift = UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
end)

-- Drag Start
UserInputService.InputChanged:Connect(function(input, gp)
	if gp or not isMouseDown or input.UserInputType ~= Enum.UserInputType.MouseMovement then return end

	local currentPos = Vector2.new(mouse.X, mouse.Y)
	local delta = (currentPos - dragStartPos).Magnitude

	if delta > DRAG_THRESHOLD and not dragging then
		clearBoundingBoxStick()
		dragging = true
		dragSurfaceState = nil
		Manager_Central.HoverDisabled = true

		local startGizmo = mouseDownHoveredGizmo or Manager_Central.HoveredGizmo
		if startGizmo then
			HoveredGizmo = startGizmo

			local isMove = false
			local isScale = false

			if HoveredGizmo == "ArrowX" or HoveredGizmo == "Arrow_X" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.RightVector
				isMove = true
			elseif HoveredGizmo == "ArrowY" or HoveredGizmo == "Arrow_Y" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.UpVector
				isMove = true
			elseif HoveredGizmo == "ArrowZ" or HoveredGizmo == "Arrow_Z" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.LookVector
				isMove = true
			elseif HoveredGizmo == "SphereX" or HoveredGizmo == "Sphere_X" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.RightVector
				dragScaleAxisIndex = 1
				isScale = true
			elseif HoveredGizmo == "SphereY" or HoveredGizmo == "Sphere_Y" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.UpVector
				dragScaleAxisIndex = 2
				isScale = true
			elseif HoveredGizmo == "SphereZ" or HoveredGizmo == "Sphere_Z" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.LookVector
				dragScaleAxisIndex = 3
				isScale = true
			elseif HoveredGizmo == "RingX" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.RightVector
				dragRotationAxisIndex = 1

			elseif HoveredGizmo == "RingY" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.UpVector
				dragRotationAxisIndex = 2

			elseif HoveredGizmo == "RingZ" then
				dragAxisWorld = ActiveScene.BoundingBox.CFrame.LookVector
				dragRotationAxisIndex = 3

			else
				return
			end

			Manager_Central.DraggedGizmo = HoveredGizmo

			dragAxisWorld = dragAxisWorld.Unit
			dragAxisOrigin = ActiveScene.BoundingBox.Position
			dragInitialSize = ActiveScene.BoundingBox.Size
			dragIndividualScaling = isScale and shouldUseIndividualScaling()
			dragAxialScaling = isScale and shouldUseAxialScaling()
			setIndividualScalingActive(dragIndividualScaling)
			setAxialScalingActive(dragAxialScaling)

			-- Capture clone scaling data
			dragScalePartData = {}

			for staticPart, clone in pairs(Manager_Central.ActiveClones) do
				local part = getActiveClonePart(clone)
				if part then
					local localCF = ActiveScene.BoundingBox.CFrame:ToObjectSpace(part.CFrame)
					local scaleData = {
						part = part,
						staticPart = staticPart,
						initialSize = part.Size,
						initialCFrame = part.CFrame,
						initialPosition = part.Position,
						initialRotation = part.CFrame.Rotation,
						localCF = localCF,
						scaleMode = getScaleModeForStaticPart(staticPart),
					}

					table.insert(dragScalePartData, scaleData)
				end
			end

			-- ROTATION INITIALIZATION
			if HoveredGizmo:find("Ring") then
				local cam = workspace.CurrentCamera

				dragInitialRotation = ActiveScene.BoundingBox.CFrame.Rotation

				-- Plane normal = rotation axis (fixed plane)
				local planeNormal = dragAxisWorld
				local ray = cam:ScreenPointToRay(mouse.X, mouse.Y)
				local rayOrigin = ray.Origin
				local rayDir = ray.Direction.Unit

				local denom = rayDir:Dot(planeNormal)
				if math.abs(denom) < 1e-6 then
					dragInitialVector = nil
				else
					local t = (dragAxisOrigin - rayOrigin):Dot(planeNormal) / denom
					local worldHit = rayOrigin + rayDir * t

					dragInitialVector =
						(worldHit - dragAxisOrigin).Unit
				end

				print("[Gizmo] Rotate started:", HoveredGizmo)
				return
			end

			local cam = workspace.CurrentCamera

			-- Depth reference for zoom compensation
			dragInitialCameraDistance =
				(dragAxisOrigin - cam.CFrame.Position):Dot(cam.CFrame.LookVector)

			-- Build initial plane that faces camera
			local cameraDir = (cam.CFrame.Position - dragAxisOrigin).Unit
			local planeNormal = (dragAxisWorld:Cross(cameraDir)):Cross(dragAxisWorld)

			if planeNormal.Magnitude < 1e-4 then
				return
			end

			planeNormal = planeNormal.Unit

			local ray = cam:ScreenPointToRay(mouse.X, mouse.Y)
			local rayOrigin = ray.Origin
			local rayDir = ray.Direction.Unit

			local denom = rayDir:Dot(planeNormal)
			if math.abs(denom) < 1e-6 then
				dragInitialProjected = 0
			else
				local t = (dragAxisOrigin - rayOrigin):Dot(planeNormal) / denom
				local worldHit = rayOrigin + rayDir * t
				dragInitialProjected =
					(worldHit - dragAxisOrigin):Dot(dragAxisWorld)
			end

			print("[Gizmo] Dragging started:", HoveredGizmo)
			return
		end

		local staticPart = mouseDownStaticPart or resolveStaticPart(Manager_Central.HoveredPart)
		if staticPart then
			local staticModel = staticPart and getOwningStaticModel(staticPart) or nil

			if not staticPart or not staticModel then
				return
			end

			local initialGrabPos = captureDragGrabPosition(staticPart)
			local isSelected = table.find(Manager_Central.SelectedParts, staticPart) ~= nil

			if not isSelected then
				if not Manager_Central.HoldingShift then
					Confirm("All")
				end
				ToggleSelect(staticPart)
			end

			dragLeader = ActiveScene.BoundingBox
			CollectionService:AddTag(dragLeader, TAG_IGNORE)
			dragSurfaceState = createSurfacePlacementState({
				GrabPos = initialGrabPos,
			})

			dragSurfaceState.LastGoodCFrame = dragLeader:GetPivot()
			suppressMultiDragGizmoModeSync = (#Manager_Central.SelectedParts > 1)
			Manager_Central.CursorDragging = true

			if #Manager_Central.SelectedParts == 1 then
				Manager_Central.LatestOrientationHistory = nil
				print("| cleared history")
				syncBoundingBox()
			end

			print("- [Selection] Dragging started: [" .. staticModel.Name .. ":" .. staticPart.Name .. "] (Leader)")
		else
			Manager_Central.Drawing = true
			Manager_Central.dragStartPos = dragStartPos
			print("- [Dragbox] Drawing started")
		end
	end
end)

UserInputService.InputEnded:Connect(function(input, gp)
	if gp or input.UserInputType ~= Enum.UserInputType.MouseButton1 then return end

	isMouseDown = false
	Manager_Central.HoldingShift = UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)

	if Manager_Central.Drawing then
		local containedStatic = cloneArray(Manager_Central.ContainedStatic)
		local containedActive = cloneArray(Manager_Central.ContainedActive)

		if Manager_Central.DragboxGui then
			Manager_Central.DragboxGui:Destroy()
			Manager_Central.DragboxGui = nil
			Manager_Central.DragboxFrame = nil
		end
		Manager_Central.ContainedStatic = {}
		Manager_Central.ContainedActive = {}
		Manager_Central.Drawing = false
		dragging = false
		Manager_Central.HoverDisabled = false

		BoxSelect(containedStatic, containedActive)

		print("- [Dragbox] Drawing stopped (cleanup)")
		mouseDownStaticPart = nil
		mouseDownGrabPos = nil
		mouseDownHoveredGizmo = nil
		return  -- No extra click
	end

	if dragging then
		CollectionService:RemoveTag(dragLeader, TAG_IGNORE)

		if Manager_Central.RuntimeGizmoMode == "Rotate" then
			-- Store rotation history
			Manager_Central.LatestOrientationHistory = ActiveScene.BoundingBox.CFrame.Rotation
			print("| set history")
		elseif #Manager_Central.SelectedParts > 1 then
			Manager_Central.LatestOrientationHistory = ActiveScene.BoundingBox.CFrame.Rotation
			print("| preserved drag history")
		end

		dragging = false
		dragLeader = nil
		dragSurfaceState = nil
		HoveredGizmo = nil
		Manager_Central.DraggedGizmo = nil
		dragIndividualScaling = false
		dragAxialScaling = false
		setIndividualScalingActive(false)
		setAxialScalingActive(false)
		Manager_Central.HoverDisabled = false
		Manager_Central.CursorDragging = false
		refreshBoundingBoxStick()

		print("- [Selection] Dragging Stopped")
	else
		-- Handle click
		if Manager_Central.JustPlaced then
			Manager_Central.JustPlaced = false
			if #queuedDuplicateModelIdBatches > 0 then
				task.defer(flushQueuedDuplicateRequests)
			end
			mouseDownStaticPart = nil
			mouseDownGrabPos = nil
			mouseDownHoveredGizmo = nil
			return
		end

		local hoveredPart = Manager_Central.HoveredPart

		if hoveredPart then
			if Manager_Central.HoldingShift then
				ToggleSelect(hoveredPart)
			else
				if Manager_Central.HoveredActive then
					Confirm("Others", Manager_Central.HoveredModel)
				else
					Confirm("All")
					ToggleSelect(hoveredPart)
				end
			end
		else
			if not Manager_Central.HoldingShift and #Manager_Central.SelectedParts > 0 then
				Confirm("All")
			end
		end
	end

	mouseDownStaticPart = nil
	mouseDownGrabPos = nil
	mouseDownHoveredGizmo = nil
end)

-- Drag update
RunService.RenderStepped:Connect(function(deltaTime)
	if dragging and dragLeader and not HoveredGizmo and dragSurfaceState then
		updateSurfaceAlignedLeader(dragLeader, dragSurfaceState, Utility_Raycast_Central:GetMouseTarget(), deltaTime)
		return
	end

	if Manager_Central.CurrentGhost and previewSurfaceState and not dragging then
		updateSurfaceAlignedLeader(Manager_Central.CurrentGhost, previewSurfaceState, Utility_Raycast_Central:GetMouseTarget(), deltaTime)
		return
	end

	updateBoundingBoxStick()
end)

-- Gizmo drag handler (Incremental 3D projected axis method – drift free)
RunService.RenderStepped:Connect(function()
	if not dragging or not HoveredGizmo then return end
	if not dragAxisWorld or not dragAxisOrigin then return end

	local cam = workspace.CurrentCamera

	-- =========================
	-- ROTATE
	-- =========================
	if HoveredGizmo:find("Ring") then
		if not dragInitialVector or not dragInitialRotation then return end

		local planeNormal = dragAxisWorld

		local ray = cam:ScreenPointToRay(mouse.X, mouse.Y)
		local rayOrigin = ray.Origin
		local rayDir = ray.Direction.Unit

		local denom = rayDir:Dot(planeNormal)
		if math.abs(denom) < 1e-6 then return end

		local t = (dragAxisOrigin - rayOrigin):Dot(planeNormal) / denom
		local worldHit = rayOrigin + rayDir * t

		local currentVector =
			(worldHit - dragAxisOrigin).Unit

		local cross = dragInitialVector:Cross(currentVector)
		local dot = math.clamp(dragInitialVector:Dot(currentVector), -1, 1)

		local angle = math.deg(math.atan2(
			cross:Dot(dragAxisWorld),
			dot
			))

		local snappedAngle =
			math.round(angle / Manager_Central.Grid_Rotate) * Manager_Central.Grid_Rotate

		local rotation =
			CFrame.fromAxisAngle(
				dragAxisWorld,
				math.rad(snappedAngle)
			)

		local newCF =
			CFrame.new(dragAxisOrigin) *
			(rotation * dragInitialRotation)

		ActiveScene.BoundingBox:PivotTo(newCF)

		return
	end

	-- =========================
	-- MOVE / SCALE
	-- =========================
	if dragInitialProjected == nil then return end

	-- Rebuild plane each frame (billboard about axis)
	local cameraDir = (cam.CFrame.Position - dragAxisOrigin).Unit
	local planeNormal = (dragAxisWorld:Cross(cameraDir)):Cross(dragAxisWorld)

	if planeNormal.Magnitude < 1e-4 then return end
	planeNormal = planeNormal.Unit

	local ray = cam:ScreenPointToRay(mouse.X, mouse.Y)
	local rayOrigin = ray.Origin
	local rayDir = ray.Direction.Unit

	local denom = rayDir:Dot(planeNormal)
	if math.abs(denom) < 1e-6 then return end

	local t = (dragAxisOrigin - rayOrigin):Dot(planeNormal) / denom
	local worldHit = rayOrigin + rayDir * t

	local currentProjected =
		(worldHit - dragAxisOrigin):Dot(dragAxisWorld)

	local delta = currentProjected - dragInitialProjected
	local snapped = math.round(delta / Manager_Central.Grid_Move) * Manager_Central.Grid_Move

	-- ======================
	-- ZOOM COMPENSATION
	-- ======================

	local currentDepth =
		(dragAxisOrigin - cam.CFrame.Position):Dot(cam.CFrame.LookVector)

	local depthDelta = currentDepth - dragInitialCameraDistance

	local rawCompensation =
		depthDelta * GIZMO_ZOOM_COMPENSATION_SCALAR

	local compensation =
		math.round(rawCompensation / Manager_Central.Grid_Move) * Manager_Central.Grid_Move

	local sign = getScaleHandleDirectionSign(HoveredGizmo)

	snapped = snapped - (compensation * sign)

	if HoveredGizmo:find("Arrow") then

		local newPos = dragAxisOrigin + dragAxisWorld * snapped
		ActiveScene.BoundingBox:PivotTo(CFrame.new(newPos) * ActiveScene.BoundingBox.CFrame.Rotation)

	elseif HoveredGizmo:find("Sphere") and dragInitialSize then
		local liveIndividualScaling, liveAxialScaling = refreshLiveScaleModifierStates()

		local sizeDelta = snapped * sign
		local axis = dragScaleAxisIndex
		local minSize = Manager_Central.Grid_Move
		local scaleMode = getSelectedScaleMode()
		local axialMultiplier = liveAxialScaling and 2 or 1

		if liveIndividualScaling then
			local appliedDelta = sizeDelta * axialMultiplier
			local desiredScaleDirection = dragAxisWorld * sign

			for _, data in ipairs(dragScalePartData) do
				local scaleAxisIndex = select(1, getClosestLocalScaleAxisForPart(data.initialCFrame, desiredScaleDirection.Unit))
				local originalAxisSize = getVectorAxisComponent(data.initialSize, scaleAxisIndex)
				appliedDelta = math.max(appliedDelta, minSize - originalAxisSize)
			end

			for _, data in ipairs(dragScalePartData) do
				local part = data.part
				local size = data.initialSize
				local scaleAxisIndex, matchedAxisWorld = getClosestLocalScaleAxisForPart(data.initialCFrame, desiredScaleDirection.Unit)
				local axisSize = getVectorAxisComponent(size, scaleAxisIndex)
				local newAxisSize = math.max(minSize, axisSize + appliedDelta)
				local scaleFactor = newAxisSize / axisSize

				part.Size = getScaledSizeForMode(size, scaleAxisIndex, newAxisSize, scaleFactor, data.scaleMode)
				if liveAxialScaling then
					part.CFrame = CFrame.new(data.initialPosition) * data.initialRotation
				else
					part.CFrame = CFrame.new(
						data.initialPosition + matchedAxisWorld * (appliedDelta / 2)
					) * data.initialRotation
				end
			end

			syncBoundingBox(true)
		else
			local proposedSize =
				axis == 1 and dragInitialSize.X + (sizeDelta * axialMultiplier) or
				axis == 2 and dragInitialSize.Y + (sizeDelta * axialMultiplier) or
				dragInitialSize.Z + (sizeDelta * axialMultiplier)

			local clampedSize = math.max(minSize, proposedSize)

			local originalAxisSize =
				axis == 1 and dragInitialSize.X or
				axis == 2 and dragInitialSize.Y or
				dragInitialSize.Z

			local appliedDelta = clampedSize - originalAxisSize
			local scaleFactor = clampedSize / originalAxisSize
			local newSize = getScaledSizeForMode(dragInitialSize, axis, clampedSize, scaleFactor, scaleMode)
			local centerOffset = liveAxialScaling
				and Vector3.zero
				or (dragAxisWorld * (appliedDelta / 2) * sign)

			ActiveScene.BoundingBox.Size = newSize
			ActiveScene.BoundingBox:PivotTo(
				CFrame.new(dragAxisOrigin + centerOffset)
					* ActiveScene.BoundingBox.CFrame.Rotation
			)

			for _, data in ipairs(dragScalePartData) do
				local part = data.part
				local size = data.initialSize
				local localCF = data.localCF

				local pos = localCF.Position
				local rot = localCF - localCF.Position

				if #Manager_Central.SelectedParts == 1 then
					pos = getScaledLocalPositionForMode(pos, axis, scaleFactor, scaleMode)
					local newLocalCF = CFrame.new(pos) * rot
					part.CFrame = ActiveScene.BoundingBox.CFrame * newLocalCF
					part.Size = getScaledSizeForMode(size, axis, clampedSize, scaleFactor, scaleMode)
				else
					pos = pos * scaleFactor
					local newLocalCF = CFrame.new(pos) * rot
					part.CFrame = ActiveScene.BoundingBox.CFrame * newLocalCF
					part.Size = size * scaleFactor
				end
			end
		end
	end
end)

-- DragboxSelection draw loop
RunService.RenderStepped:Connect(function()
	if not Manager_Central.Drawing then
		return
	end

	local currentPos = Vector2.new(mouse.X, mouse.Y)
	local startPos = Manager_Central.dragStartPos

	if not Manager_Central.DragboxGui then
		Manager_Central.DragboxGui, Manager_Central.DragboxFrame = Utility_Tool_Visuals:CreateDragboxGui()
		Manager_Central.DragboxGui.Parent = playerGui
	end

	local minX = math.min(startPos.X, currentPos.X)
	local minY = math.min(startPos.Y, currentPos.Y)
	local maxX = math.max(startPos.X, currentPos.X)
	local maxY = math.max(startPos.Y, currentPos.Y)

	Manager_Central.DragboxFrame.Position = UDim2.new(0, minX, 0, minY)
	Manager_Central.DragboxFrame.Size = UDim2.new(0, maxX - minX, 0, maxY - minY)

	local camera = workspace.CurrentCamera

	local ignoreList = CollectionService:GetTagged(TAG_IGNORE)

	local overlapParams = OverlapParams.new()
	overlapParams.FilterType = Enum.RaycastFilterType.Exclude
	overlapParams.FilterDescendantsInstances = ignoreList

	local searchCenter = camera.CFrame.Position + camera.CFrame.LookVector * 100
	local largeSize = Vector3.new(200, 200, 200)
	local candidates = workspace:GetPartBoundsInBox(CFrame.new(searchCenter), largeSize, overlapParams)

	local newContainedStatic = {}
	local newContainedActive = {}
	local seenStatic = {}
	local seenActive = {}

	local function pointInDrawnFrustum(point: Vector3)
		local localPos = camera.CFrame:PointToObjectSpace(point)

		if localPos.Z >= 0 then
			return false
		end

		local projX = -localPos.X / localPos.Z
		local projY = -localPos.Y / localPos.Z

		local halfFovY = math.tan(math.rad(camera.FieldOfView / 2))
		local halfFovX = halfFovY * (camera.ViewportSize.X / camera.ViewportSize.Y)

		local normX = projX / halfFovX
		local normY = (projY / halfFovY) + 0.19

		local viewportSize = camera.ViewportSize
		local normStartX = (minX / viewportSize.X) * 2 - 1
		local normStartY = 1 - (minY / viewportSize.Y) * 2
		local normEndX = (maxX / viewportSize.X) * 2 - 1
		local normEndY = 1 - (maxY / viewportSize.Y) * 2

		local minNormX = math.min(normStartX, normEndX)
		local maxNormX = math.max(normStartX, normEndX)
		local minNormY = math.min(normStartY, normEndY)
		local maxNormY = math.max(normStartY, normEndY)

		return normX >= minNormX and normX <= maxNormX
			and normY >= minNormY and normY <= maxNormY
	end

	for _, candidate in ipairs(candidates) do
		local staticPart = getSelectableStaticPartFromInstance(candidate)
		if staticPart then
			if not seenStatic[staticPart] and pointInDrawnFrustum(staticPart.Position) then
				seenStatic[staticPart] = true
				table.insert(newContainedStatic, staticPart)
			end
		else
			local activePart, activeModel = getSelectableActivePartFromInstance(candidate)
			if activePart and activeModel then
				if not seenActive[activeModel] and pointInDrawnFrustum(activePart.Position) then
					seenActive[activeModel] = true
					table.insert(newContainedActive, activeModel)
				end
			end
		end
	end

	Manager_Central.ContainedStatic = newContainedStatic
	Manager_Central.ContainedActive = newContainedActive
end)

-- Dynamic preview based on CurrentlyToggled
task.spawn(function()

	Manager_Central.OrientationChanged.Event:Connect(syncBoundingBox)

	local currentToggled = Manager_Central.CurrentlyToggled

	if currentToggled and not Manager_Central.HoverDisabled then
		startPlacement(currentToggled)
	end

	while true do
		task.wait()
		local newToggled = Manager_Central.CurrentlyToggled

		if newToggled ~= currentToggled then
			if Manager_Central.CurrentGhost then
				CollectionService:RemoveTag(Manager_Central.CurrentGhost, TAG_IGNORE)
				Manager_Central.CurrentGhost:Destroy()
				Manager_Central.CurrentGhost = nil
				previewSurfaceState = nil
				Manager_Central.HoverDisabled = false
				print("- [Preview] Removed")
			end

			if newToggled == nil and Manager_Central.LatestSelected and not Manager_Central.SuppressLatestAutoSelect then
				local latestParts = Tool_Selecting.FilterSelectableStaticParts(getDirectChildBaseParts(Manager_Central.LatestSelected))
				if #latestParts > 0 then
					Manager_Central.SelectedParts = latestParts
					Manager_Central.LatestSelectedPart =
						(table.find(latestParts, Manager_Central.LatestSelectedPart) and Manager_Central.LatestSelectedPart)
						or getPreferredSelectablePart(Manager_Central.LatestSelected)
						or latestParts[1]

					refreshSelectionState()
					reconcileLatestSelection()
					syncActiveLayer()
					Manager_Central.SelectionChanged:Fire("Auto-selected latest")
					print("- [Preview] Auto-selected latest on cancel")
				end
			end

			if newToggled == nil then
				Manager_Central.SuppressLatestAutoSelect = false
			end

			if newToggled then
				startPlacement(newToggled)
			end

			currentToggled = newToggled
		end
	end
end)

Tool_Selecting.ClearActiveSelectionWithoutConfirm = clearActiveSelectionWithoutConfirm
Tool_Selecting.CancelPreviewWithoutLatestReselect = cancelPreviewWithoutLatestReselect
Tool_Selecting.ConfirmAllActiveSelection = confirmAllActiveSelection
Tool_Selecting.HasPendingActiveChanges = hasPendingActiveChanges
Tool_Selecting.HasPendingActiveRedoChanges = hasPendingActiveRedoChanges
Tool_Selecting.TryUndoActiveChanges = tryUndoActiveChanges
Tool_Selecting.TryRedoActiveChanges = tryRedoActiveChanges
Tool_Selecting.SelectStaticPartsByIds = selectStaticPartsByIds
Tool_Selecting.DuplicateActiveSelection = duplicateActiveSelection
Tool_Selecting.DeleteActiveSelection = deleteActiveSelection

return Tool_Selecting

