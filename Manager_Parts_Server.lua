-- Manager_Parts_Server: Authoritative placement, sync, and history for static build parts
local CollectionService = game:GetService("CollectionService")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

local Database_Parts = require(game.ReplicatedStorage.Database_Parts)
local BuildPropertyRegistry = require(game.ReplicatedStorage.BuildPropertyRegistry)

local partsStatic = Workspace:WaitForChild("Parts_Static")
local queryProbeFolder = Workspace:FindFirstChild("BuildQueryProbes")
if not queryProbeFolder then
	queryProbeFolder = Instance.new("Folder")
	queryProbeFolder.Name = "BuildQueryProbes"
	queryProbeFolder.Parent = Workspace
end
local TAG_IGNORE = "BuildingToolIgnore"

local remotesFolder = ReplicatedStorage:FindFirstChild("Remotes_Building")
if not remotesFolder then
	remotesFolder = Instance.new("Folder")
	remotesFolder.Name = "Remotes_Building"
	remotesFolder.Parent = ReplicatedStorage
end

local function ensureRemoteFunction(name: string)
	local remote = remotesFolder:FindFirstChild(name)
	if remote and not remote:IsA("RemoteFunction") then
		remote:Destroy()
		remote = nil
	end

	if not remote then
		remote = Instance.new("RemoteFunction")
		remote.Name = name
		remote.Parent = remotesFolder
	end

	return remote
end

local function ensureRemoteEvent(name: string)
	local remote = remotesFolder:FindFirstChild(name)
	if remote and not remote:IsA("RemoteEvent") then
		remote:Destroy()
		remote = nil
	end

	if not remote then
		remote = Instance.new("RemoteEvent")
		remote.Name = name
		remote.Parent = remotesFolder
	end

	return remote
end

local Remotes = {
	RequestPlaceModel = ensureRemoteFunction("RequestPlaceModel"),
	RequestSyncParts = ensureRemoteFunction("RequestSyncParts"),
	RequestDuplicateModels = ensureRemoteFunction("RequestDuplicateModels"),
	RequestDeleteModels = ensureRemoteFunction("RequestDeleteModels"),
	RequestSetRunMode = ensureRemoteFunction("RequestSetRunMode"),
	RequestQuiesceParts = ensureRemoteFunction("RequestQuiesceParts"),
	RequestHistoryState = ensureRemoteFunction("RequestHistoryState"),
	RequestUndo = ensureRemoteFunction("RequestUndo"),
	RequestRedo = ensureRemoteFunction("RequestRedo"),
	HistoryStateChanged = ensureRemoteEvent("HistoryStateChanged"),
	RunModeChanged = ensureRemoteEvent("RunModeChanged"),
}

local StateMaps = {
	ActionHistoryByUserId = {},
	RunStateByUserId = {},
	HistoryFreezeLeaseByUserId = {},
	SelectionHoldByUserId = {},
	DeferredConstraintHoldByUserId = {},
}
local appendAction
local buildAffectedPartIds
local buildAffectedPartStates
local buildRemovedModelIds
local forgetRunModels
local findModelById
local findPartById
local getValidStaticPart
local buildPartIdSetFromArray
local buildRelativeAttachmentRecordsFromSnapshots
local buildLiveRelativeAttachmentRecords
local restoreModelSnapshotInPlace
local collectRunSnapshotsForPlayer
local buildAssemblyBlueprintsFromSnapshots
local applyAssemblyBlueprints
local captureAssemblyBlueprintsForPartIds
local collectRuntimeConnectedModelIdsForPartIds
local applyModelRuntimeAnchoring
local RuntimeSystemHelpers = {}
local PartAnchorStateHelpers = {}
local ConstraintHoldHelpers = { ByModelId = {} }

local Tunables = {
	AUTO_WELD_NAME = "BuildAutoWeld",
	AUTO_WELD_PADDING = Vector3.new(0.05, 0.05, 0.05),
	AUTO_WELD_TOLERANCE = 0.01,
	HISTORY_RESELECTION_FREEZE_TIMEOUT = 2.0,
}

local function getDirectChildBaseParts(model: Model)
	local parts = {}

	for _, child in ipairs(model:GetChildren()) do
		if child:IsA("BasePart") then
			table.insert(parts, child)
		end
	end

	return parts
end

local function ensurePrimaryPart(model: Model)
	if model.PrimaryPart then
		return
	end

	for _, child in ipairs(model:GetChildren()) do
		if child:IsA("BasePart") then
			model.PrimaryPart = child
			return
		end
	end
end

local function getModelOwnerUserId(model: Model)
	local ownerUserId = model and model:GetAttribute("PlacedByUserId")
	if typeof(ownerUserId) == "number" then
		return ownerUserId
	end

	return nil
end

local function getPartUserAnchored(part: BasePart)
	local userAnchored = part:GetAttribute("BuildUserAnchored")
	if type(userAnchored) == "boolean" then
		return userAnchored
	end

	return true
end

local function setPartUserAnchored(part: BasePart, userAnchored: boolean)
	part:SetAttribute("BuildUserAnchored", userAnchored)
end

PartAnchorStateHelpers.getRunSessionUserAnchored = function(part: BasePart)
	local runSessionUserAnchored = part:GetAttribute("BuildRunSessionUserAnchored")
	if type(runSessionUserAnchored) == "boolean" then
		return runSessionUserAnchored
	end

	return getPartUserAnchored(part)
end

PartAnchorStateHelpers.getStoredRunSessionUserAnchored = function(part: BasePart)
	local runSessionUserAnchored = part:GetAttribute("BuildRunSessionUserAnchored")
	if type(runSessionUserAnchored) == "boolean" then
		return runSessionUserAnchored
	end

	return nil
end

PartAnchorStateHelpers.setRunSessionUserAnchored = function(part: BasePart, userAnchored: boolean?)
	if type(userAnchored) == "boolean" then
		part:SetAttribute("BuildRunSessionUserAnchored", userAnchored)
	else
		part:SetAttribute("BuildRunSessionUserAnchored", nil)
	end
end

PartAnchorStateHelpers.snapshotIsRuntimeUnanchored = function(partSnapshot)
	if type(partSnapshot) ~= "table" then
		return false
	end

	local runSessionUserAnchored = partSnapshot.RunSessionUserAnchored
	if type(runSessionUserAnchored) ~= "boolean" then
		runSessionUserAnchored = partSnapshot.UserAnchored
	end

	return runSessionUserAnchored == false
		and partSnapshot.RunDeferred ~= true
end

local function getPartRunDeferred(part: BasePart)
	local runDeferred = part:GetAttribute("BuildRunDeferred")
	return runDeferred == true
end

local function setPartRunDeferred(part: BasePart, runDeferred: boolean)
	part:SetAttribute("BuildRunDeferred", runDeferred == true)
end

local function getPartPendingConfirm(part: BasePart)
	return part:GetAttribute("BuildPendingConfirm") == true
end

local function setPartPendingConfirm(part: BasePart, pendingConfirm: boolean)
	part:SetAttribute("BuildPendingConfirm", pendingConfirm == true)
end

local function isPartRuntimeUnanchored(part: BasePart, shouldRun: boolean)
	return shouldRun
		and PartAnchorStateHelpers.getRunSessionUserAnchored(part) == false
		and getPartRunDeferred(part) == false
end

local function getLogicalPartAnchored(part: BasePart, shouldRun: boolean)
	return not isPartRuntimeUnanchored(part, shouldRun)
end

local function canPartAutoWeld(part: BasePart?, shouldRun: boolean)
	return part ~= nil
		and part:IsA("BasePart")
		and PartAnchorStateHelpers.getRunSessionUserAnchored(part) == false
		and (not shouldRun or not isPartRuntimeUnanchored(part, true))
end

local function getBuildModelId(model: Model)
	local modelId = model and model:GetAttribute("BuildModelId")
	if type(modelId) == "string" and modelId ~= "" then
		return modelId
	end

	return nil
end

ConstraintHoldHelpers.holdModel = function(model: Model)
	local modelId = model and getBuildModelId(model)
	if type(modelId) ~= "string" or modelId == "" then
		return
	end

	local holdState = ConstraintHoldHelpers.ByModelId[modelId]
	if not holdState then
		holdState = {
			RefCount = 0,
			Constraints = {},
		}
		ConstraintHoldHelpers.ByModelId[modelId] = holdState
	end

	if holdState.RefCount == 0 then
		for _, descendant in ipairs(model:GetDescendants()) do
			if descendant:IsA("Constraint") and not descendant:IsA("WeldConstraint") then
				local enabledValue = nil
				local hasEnabled = pcall(function()
					enabledValue = descendant.Enabled
				end)

				table.insert(holdState.Constraints, {
					Constraint = descendant,
					Enabled = hasEnabled and enabledValue or nil,
				})

				if hasEnabled then
					pcall(function()
						descendant.Enabled = false
					end)
				end
			end
		end
	end

	holdState.RefCount += 1
end

ConstraintHoldHelpers.releaseModelById = function(modelId: string)
	local holdState = ConstraintHoldHelpers.ByModelId[modelId]
	if not holdState then
		return
	end

	holdState.RefCount = math.max(0, (holdState.RefCount or 0) - 1)
	if holdState.RefCount > 0 then
		return
	end

	for _, record in ipairs(holdState.Constraints or {}) do
		local constraint = record.Constraint
		if constraint and constraint.Parent ~= nil and type(record.Enabled) == "boolean" then
			pcall(function()
				constraint.Enabled = record.Enabled
			end)
		end
	end

	ConstraintHoldHelpers.ByModelId[modelId] = nil
end

ConstraintHoldHelpers.releaseDeferredByUserId = function(userId: number)
	local heldModelIds = StateMaps.DeferredConstraintHoldByUserId[userId]
	if type(heldModelIds) ~= "table" then
		return
	end

	StateMaps.DeferredConstraintHoldByUserId[userId] = nil

	for modelId in pairs(heldModelIds) do
		ConstraintHoldHelpers.releaseModelById(modelId)
	end
end

ConstraintHoldHelpers.applyDeferredForModels = function(player: Player, modelIds)
	ConstraintHoldHelpers.releaseDeferredByUserId(player.UserId)

	local heldModelIds = {}
	for modelId in pairs(modelIds or {}) do
		local model = findModelById(modelId)
		if model and getModelOwnerUserId(model) == player.UserId then
			heldModelIds[modelId] = true
			ConstraintHoldHelpers.holdModel(model)
		end
	end

	if next(heldModelIds) ~= nil then
		StateMaps.DeferredConstraintHoldByUserId[player.UserId] = heldModelIds
	end
end

local function seedPartAnchorIntentForPlacement(part: BasePart, userAnchored: boolean, shouldRun: boolean)
	setPartUserAnchored(part, userAnchored)

	if shouldRun then
		PartAnchorStateHelpers.setRunSessionUserAnchored(part, userAnchored)
	else
		PartAnchorStateHelpers.setRunSessionUserAnchored(part, nil)
	end
end

local function getRunState(player: Player)
	local state = StateMaps.RunStateByUserId[player.UserId]
	if not state then
		state = {
			Mode = "Normal",
			Models = {},
			Order = {},
			AttachedHomes = {},
			AttachmentOverrides = {},
			PlacedConstrainedHomes = {},
			InternalHomeSuppressedParts = {},
			AttachmentOrderCounter = 0,
		}
		StateMaps.RunStateByUserId[player.UserId] = state
	end

	if type(state.AttachedHomes) ~= "table" then
		state.AttachedHomes = {}
	end

	if type(state.AttachmentOverrides) ~= "table" then
		state.AttachmentOverrides = {}
	end

	if type(state.PlacedConstrainedHomes) ~= "table" then
		state.PlacedConstrainedHomes = {}
	end

	if type(state.InternalHomeSuppressedParts) ~= "table" then
		state.InternalHomeSuppressedParts = {}
	end

	if type(state.AttachmentOrderCounter) ~= "number" then
		state.AttachmentOrderCounter = 0
	end

	return state
end

local function isPlayerRunning(player: Player)
	return getRunState(player).Mode == "Running"
end

local function isUserIdRunning(userId: number)
	local state = StateMaps.RunStateByUserId[userId]
	return state ~= nil and state.Mode == "Running"
end

local function pushRunMode(player: Player, mode: string)
	Remotes.RunModeChanged:FireClient(player, mode)
end

local function isFiniteNumber(value)
	return typeof(value) == "number"
		and value == value
		and value > -math.huge
		and value < math.huge
end

local function isFiniteVector3(value)
	return typeof(value) == "Vector3"
		and isFiniteNumber(value.X)
		and isFiniteNumber(value.Y)
		and isFiniteNumber(value.Z)
end

local function isFiniteCFrame(value)
	if typeof(value) ~= "CFrame" then
		return false
	end

	local components = {value:GetComponents()}
	for _, component in ipairs(components) do
		if not isFiniteNumber(component) then
			return false
		end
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

local function serializeVector3(value: Vector3)
	return {
		X = value.X,
		Y = value.Y,
		Z = value.Z,
	}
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

local function serializeCFrame(value: CFrame)
	return {value:GetComponents()}
end

local function deserializeCFrame(value)
	if typeof(value) == "CFrame" then
		return value
	end

	if type(value) ~= "table" then
		return nil
	end

	if #value ~= 12 then
		return nil
	end

	for _, component in ipairs(value) do
		if not isFiniteNumber(component) then
			return nil
		end
	end

	return CFrame.new(unpack(value))
end

local function assignIdentifiers(model: Model)
	if not model:GetAttribute("BuildModelId") then
		model:SetAttribute("BuildModelId", HttpService:GenerateGUID(false))
	end

	for index, part in ipairs(getDirectChildBaseParts(model)) do
		if not part:GetAttribute("BuildPartId") then
			part:SetAttribute("BuildPartId", HttpService:GenerateGUID(false))
		end

		part:SetAttribute("BuildPartOrdinal", index)
	end
end

local function getBuildPartId(part: BasePart)
	local partId = part and part:GetAttribute("BuildPartId")
	if type(partId) == "string" and partId ~= "" then
		return partId
	end

	return nil
end

local function buildCanonicalWeldRecord(partIdA: string, partIdB: string)
	if type(partIdA) ~= "string" or partIdA == "" then
		return nil
	end

	if type(partIdB) ~= "string" or partIdB == "" or partIdA == partIdB then
		return nil
	end

	if partIdA < partIdB then
		return {
			PartAId = partIdA,
			PartBId = partIdB,
			Key = partIdA .. "|" .. partIdB,
		}
	end

	return {
		PartAId = partIdB,
		PartBId = partIdA,
		Key = partIdB .. "|" .. partIdA,
	}
end

local function getDirectChildBasePartSet(model: Model)
	local partSet = {}

	for _, part in ipairs(getDirectChildBaseParts(model)) do
		partSet[part] = true
	end

	return partSet
end

local function isAutoWeldJoint(instance: Instance)
	return instance:GetAttribute("BuildAutoWeld") == true
		and (instance:IsA("Weld") or instance:IsA("WeldConstraint"))
end

local function getAutoWeldConstraints()
	local welds = {}
	local seenWelds = {}

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") then
			for _, part in ipairs(getDirectChildBaseParts(model)) do
				for _, child in ipairs(part:GetChildren()) do
					if isAutoWeldJoint(child) and not seenWelds[child] then
						seenWelds[child] = true
						table.insert(welds, child)
					end
				end
			end
		end
	end

	return welds
end

local function collectAutoWeldRecords(filterPartIds)
	local records = {}
	local seenKeys = {}

	for _, weld in ipairs(getAutoWeldConstraints()) do
		local part0 = weld.Part0
		local part1 = weld.Part1
		local part0Id = part0 and getBuildPartId(part0)
		local part1Id = part1 and getBuildPartId(part1)
		local record = part0Id and part1Id and buildCanonicalWeldRecord(part0Id, part1Id)

		if record
			and (filterPartIds == nil or filterPartIds[record.PartAId] or filterPartIds[record.PartBId])
			and not seenKeys[record.Key] then
			seenKeys[record.Key] = true
			table.insert(records, {
				PartAId = record.PartAId,
				PartBId = record.PartBId,
			})
		end
	end

	return records
end

local function captureModelWeldRecords(model: Model)
	local filterPartIds = {}

	for _, part in ipairs(getDirectChildBaseParts(model)) do
		local partId = getBuildPartId(part)
		if partId then
			filterPartIds[partId] = true
		end
	end

	return collectAutoWeldRecords(filterPartIds)
end

local function getModelPartIds(snapshot)
	local partIds = {}

	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		local partId = partSnapshot and partSnapshot.PartId
		if type(partId) == "string" and partId ~= "" then
			partIds[partId] = true
		end
	end

	return partIds
end

local function capturePartSnapshot(part: BasePart)
	return {
		PartId = part:GetAttribute("BuildPartId"),
		Ordinal = part:GetAttribute("BuildPartOrdinal"),
		Name = part.Name,
		UserAnchored = getPartUserAnchored(part),
		RunSessionUserAnchored = PartAnchorStateHelpers.getRunSessionUserAnchored(part),
		RunDeferred = getPartRunDeferred(part),
		PendingConfirm = getPartPendingConfirm(part),
		CFrame = serializeCFrame(part.CFrame),
		Size = serializeVector3(part.Size),
		Transparency = part.Transparency,
		Anchored = part.Anchored,
		CanCollide = part.CanCollide,
		Color = part.Color,
		Material = part.Material,
		Reflectance = part.Reflectance,
		CanTouch = part.CanTouch,
		CanQuery = part.CanQuery,
		CastShadow = part.CastShadow,
		Massless = part.Massless,
	}
end

local function captureModelSnapshot(model: Model)
	local parts = {}

	for _, part in ipairs(getDirectChildBaseParts(model)) do
		table.insert(parts, capturePartSnapshot(part))
	end

	return {
		TemplateName = model:GetAttribute("BuildTemplateName") or model.Name,
		ModelId = model:GetAttribute("BuildModelId"),
		PlacedByUserId = model:GetAttribute("PlacedByUserId"),
		Parts = parts,
		PropertyValues = BuildPropertyRegistry.captureModelPropertyValues(model),
		Welds = captureModelWeldRecords(model),
	}
end

local function applyPartSnapshot(part: BasePart, snapshot)
	local targetCFrame = deserializeCFrame(snapshot.CFrame)
	local targetSize = deserializeVector3(snapshot.Size)
	if not targetCFrame or not targetSize then
		return false
	end

	if type(snapshot.Name) == "string" and snapshot.Name ~= "" then
		part.Name = snapshot.Name
	end

	if type(snapshot.UserAnchored) == "boolean" then
		setPartUserAnchored(part, snapshot.UserAnchored)
	end

	PartAnchorStateHelpers.setRunSessionUserAnchored(part, snapshot.RunSessionUserAnchored)

	if type(snapshot.RunDeferred) == "boolean" then
		setPartRunDeferred(part, snapshot.RunDeferred)
	else
		setPartRunDeferred(part, false)
	end

	if type(snapshot.PendingConfirm) == "boolean" then
		setPartPendingConfirm(part, snapshot.PendingConfirm)
	else
		setPartPendingConfirm(part, false)
	end

	part:SetAttribute("BuildPartId", snapshot.PartId)
	part:SetAttribute("BuildPartOrdinal", snapshot.Ordinal)
	part.CFrame = targetCFrame
	part.Size = targetSize
	part.Transparency = snapshot.Transparency
	part.Anchored = snapshot.Anchored
	part.CanCollide = snapshot.CanCollide

	if typeof(snapshot.Color) == "Color3" then
		part.Color = snapshot.Color
	end

	if typeof(snapshot.Material) == "EnumItem" then
		part.Material = snapshot.Material
	end

	if isFiniteNumber(snapshot.Reflectance) then
		part.Reflectance = snapshot.Reflectance
	end

	if type(snapshot.CanTouch) == "boolean" then
		part.CanTouch = snapshot.CanTouch
	end

	if type(snapshot.CanQuery) == "boolean" then
		part.CanQuery = snapshot.CanQuery
	end

	if type(snapshot.CastShadow) == "boolean" then
		part.CastShadow = snapshot.CastShadow
	end

	if type(snapshot.Massless) == "boolean" then
		part.Massless = snapshot.Massless
	end

	return true
end

findModelById = function(modelId)
	if not modelId then
		return nil
	end

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and model:GetAttribute("BuildModelId") == modelId then
			return model
		end
	end

	return nil
end

findPartById = function(partId)
	if not partId then
		return nil, nil
	end

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") then
			for _, part in ipairs(getDirectChildBaseParts(model)) do
				if part:GetAttribute("BuildPartId") == partId then
					return part, model
				end
			end
		end
	end

	return nil, nil
end

local function collectAutoWeldsTouchingPartIds(partIds)
	local welds = {}

	for _, weld in ipairs(getAutoWeldConstraints()) do
		local part0Id = weld.Part0 and getBuildPartId(weld.Part0)
		local part1Id = weld.Part1 and getBuildPartId(weld.Part1)
		if (part0Id and partIds[part0Id]) or (part1Id and partIds[part1Id]) then
			table.insert(welds, weld)
		end
	end

	return welds
end

local function destroyAutoWeldsTouchingPartIds(partIds)
	for _, weld in ipairs(collectAutoWeldsTouchingPartIds(partIds)) do
		weld:Destroy()
	end
end

local function collectAutoWeldRecordsWithinPartIds(partIds)
	local records = {}
	local seenKeys = {}

	for _, weld in ipairs(getAutoWeldConstraints()) do
		local part0Id = weld.Part0 and getBuildPartId(weld.Part0)
		local part1Id = weld.Part1 and getBuildPartId(weld.Part1)
		local canonical = part0Id and part1Id and buildCanonicalWeldRecord(part0Id, part1Id)
		if canonical
			and partIds[canonical.PartAId]
			and partIds[canonical.PartBId]
			and not seenKeys[canonical.Key] then
			seenKeys[canonical.Key] = true
			table.insert(records, {
				PartAId = canonical.PartAId,
				PartBId = canonical.PartBId,
			})
		end
	end

	return records
end

local function ensureAutoWeldBetweenParts(partA: BasePart, partB: BasePart)
	if not partA or not partB or partA == partB then
		return nil
	end

	local partAId = getBuildPartId(partA)
	local partBId = getBuildPartId(partB)
	local canonical = partAId and partBId and buildCanonicalWeldRecord(partAId, partBId)
	if not canonical then
		return nil
	end

	for _, weld in ipairs(getAutoWeldConstraints()) do
		local weldPart0Id = weld.Part0 and getBuildPartId(weld.Part0)
		local weldPart1Id = weld.Part1 and getBuildPartId(weld.Part1)
		local weldRecord = weldPart0Id and weldPart1Id and buildCanonicalWeldRecord(weldPart0Id, weldPart1Id)
		if weldRecord and weldRecord.Key == canonical.Key then
			if weld:IsA("Weld") then
				return weld
			end

			weld:Destroy()
		end
	end

	local parentPart = partAId <= partBId and partA or partB
	local weld = Instance.new("Weld")
	weld.Name = Tunables.AUTO_WELD_NAME
	weld.Part0 = partA
	weld.Part1 = partB
	weld.C0 = CFrame.new()
	weld.C1 = partB.CFrame:ToObjectSpace(partA.CFrame)
	weld:SetAttribute("BuildAutoWeld", true)
	weld.Parent = parentPart

	return weld
end

local function restoreAutoWeldsFromSnapshots(snapshots)
	local restoredKeys = {}

	for _, snapshot in ipairs(snapshots or {}) do
		for _, weldRecord in ipairs(snapshot.Welds or {}) do
			local canonical = buildCanonicalWeldRecord(weldRecord.PartAId, weldRecord.PartBId)
			if canonical and not restoredKeys[canonical.Key] then
				local partA = findPartById(canonical.PartAId)
				local partB = findPartById(canonical.PartBId)
				if partA and partB then
					ensureAutoWeldBetweenParts(partA, partB)
					restoredKeys[canonical.Key] = true
				end
			end
		end
	end
end

local function restoreAutoWeldsFromRecords(records)
	local restoredKeys = {}

	for _, weldRecord in ipairs(records or {}) do
		local canonical = buildCanonicalWeldRecord(weldRecord.PartAId, weldRecord.PartBId)
		if canonical and not restoredKeys[canonical.Key] then
			local partA = findPartById(canonical.PartAId)
			local partB = findPartById(canonical.PartBId)
			if partA and partB then
				ensureAutoWeldBetweenParts(partA, partB)
				restoredKeys[canonical.Key] = true
			end
		end
	end
end

local function buildPartIdsFromSnapshots(snapshots)
	local partIds = {}

	for _, snapshot in ipairs(snapshots or {}) do
		for _, partSnapshot in ipairs(snapshot.Parts or {}) do
			local partId = partSnapshot and partSnapshot.PartId
			if type(partId) == "string" and partId ~= "" then
				partIds[partId] = true
			end
		end
	end

	return partIds
end

local function restoreModelSnapshotsInPlace(snapshots)
	local affectedModelIds = {}

	for _, snapshot in ipairs(snapshots or {}) do
		if type(snapshot) == "table" and type(snapshot.ModelId) == "string" and snapshot.ModelId ~= "" then
			affectedModelIds[snapshot.ModelId] = true
		end
	end

	destroyAutoWeldsTouchingPartIds(buildPartIdsFromSnapshots(snapshots))

	for _, snapshot in ipairs(snapshots or {}) do
		restoreModelSnapshotInPlace(snapshot)
	end

	restoreAutoWeldsFromSnapshots(snapshots)

	return affectedModelIds
end

local function getBuildPartFromInstance(instance)
	local staticPart, staticModel = getValidStaticPart(instance)
	if staticPart and staticModel then
		return staticPart, staticModel
	end

	return nil, nil
end

local function gatherBroadPhaseWeldCandidates(targetCFrame: CFrame, targetSize: Vector3, ignorePart: BasePart?)
	local overlapParams = OverlapParams.new()
	overlapParams.FilterType = Enum.RaycastFilterType.Exclude
	overlapParams.FilterDescendantsInstances = {queryProbeFolder}

	local nearbyParts = workspace:GetPartBoundsInBox(
		targetCFrame,
		targetSize + Tunables.AUTO_WELD_PADDING,
		overlapParams
	)
	local candidates = {}
	local seenParts = {}

	for _, candidate in ipairs(nearbyParts) do
		local staticPart, staticModel = getBuildPartFromInstance(candidate)
		if staticPart
			and staticPart ~= ignorePart
			and not seenParts[staticPart]
			and staticModel ~= (ignorePart and ignorePart.Parent) then
			seenParts[staticPart] = true
			table.insert(candidates, staticPart)
		end
	end

	return candidates
end

local function createExactWeldQueryProbe(sourcePart: BasePart, targetCFrame: CFrame, targetSize: Vector3)
	local probe = sourcePart:Clone()

	for _, descendant in ipairs(probe:GetDescendants()) do
		descendant:Destroy()
	end

	probe.Name = "BuildQueryProbe"
	probe.Anchored = true
	probe.CanCollide = false
	probe.CanTouch = false
	probe.CanQuery = true
	probe.Transparency = 1
	probe.Massless = true
	probe.CFrame = targetCFrame
	probe.Size = targetSize
	CollectionService:AddTag(probe, TAG_IGNORE)
	probe.Parent = queryProbeFolder

	return probe
end

local function confirmExactWeldNeighborsForShape(targetCFrame: CFrame, targetSize: Vector3, ignorePart: BasePart?, broadPhaseCandidates)
	if not ignorePart or #broadPhaseCandidates == 0 then
		return {}
	end

	local probe = createExactWeldQueryProbe(ignorePart, targetCFrame, targetSize)
	local exactOverlapParams = OverlapParams.new()
	exactOverlapParams.FilterType = Enum.RaycastFilterType.Include
	exactOverlapParams.FilterDescendantsInstances = broadPhaseCandidates
	exactOverlapParams.Tolerance = Tunables.AUTO_WELD_TOLERANCE

	local ok, exactMatches = pcall(function()
		return workspace:GetPartsInPart(probe, exactOverlapParams)
	end)

	probe:Destroy()

	if not ok then
		warn("[Manager_Parts_Server] Exact weld overlap query failed:", exactMatches)
		return {}
	end

	local neighbors = {}
	local seenParts = {}

	for _, candidate in ipairs(exactMatches) do
		local staticPart, staticModel = getBuildPartFromInstance(candidate)
		if staticPart
			and staticPart ~= ignorePart
			and staticModel ~= (ignorePart and ignorePart.Parent)
			and not seenParts[staticPart] then
			seenParts[staticPart] = true
			table.insert(neighbors, staticPart)
		end
	end

	return neighbors
end

local function findPotentialWeldNeighborsForShape(targetCFrame: CFrame, targetSize: Vector3, ignorePart: BasePart?)
	local broadPhaseCandidates = gatherBroadPhaseWeldCandidates(targetCFrame, targetSize, ignorePart)
	return confirmExactWeldNeighborsForShape(targetCFrame, targetSize, ignorePart, broadPhaseCandidates)
end


local function modelIdSetToArray(modelIdSet)
	local modelIds = {}

	for modelId in pairs(modelIdSet or {}) do
		table.insert(modelIds, modelId)
	end

	return modelIds
end

collectOwnedModelsFromIdSet = function(modelIdSet, ownerUserId: number)
	local models = {}
	local seenModels = {}

	for modelId in pairs(modelIdSet or {}) do
		local model = findModelById(modelId)
		if model
			and not seenModels[model]
			and getModelOwnerUserId(model) == ownerUserId then
			seenModels[model] = true
			table.insert(models, model)
		end
	end

	return models
end

local function collectNeighborModelIdsFromPayloadEntries(entries, shouldRun: boolean)
	local modelIds = {}

	for _, entry in ipairs(entries or {}) do
		local staticPart = entry.StaticPart
		if canPartAutoWeld(staticPart, shouldRun) then
			for _, neighborPart in ipairs(findPotentialWeldNeighborsForShape(entry.CFrame, entry.Size, staticPart)) do
				if canPartAutoWeld(neighborPart, shouldRun) then
					local neighborModel = neighborPart.Parent
					local neighborModelId = neighborModel and getBuildModelId(neighborModel)
					if neighborModelId then
						modelIds[neighborModelId] = true
					end
				end
			end
		end
	end

	return modelIds
end

local function modelUsesConstrainedInternalSnapBack(model: Model)
	if not model or not model:IsA("Model") then
		return false
	end

	local directChildParts = {}
	local directChildPartCount = 0
	for _, part in ipairs(getDirectChildBaseParts(model)) do
		directChildParts[part] = true
		directChildPartCount += 1
	end

	if directChildPartCount < 2 then
		return false
	end

	for _, child in ipairs(model:GetChildren()) do
		if child:IsA("Constraint") and not child:IsA("WeldConstraint") then
			local attachment0 = child.Attachment0
			local attachment1 = child.Attachment1
			local part0 = attachment0 and attachment0.Parent
			local part1 = attachment1 and attachment1.Parent
			if directChildParts[part0] and directChildParts[part1] and part0 ~= part1 then
				return true
			end
		elseif child:IsA("JointInstance") then
			local part0 = child.Part0
			local part1 = child.Part1
			if directChildParts[part0] and directChildParts[part1] and part0 ~= part1 then
				return true
			end
		end
	end

	return false
end

local InternalSnapBackHelpers = {}

function InternalSnapBackHelpers.captureFromSnapshot(snapshot)
	if type(snapshot) ~= "table" or type(snapshot.ModelId) ~= "string" or snapshot.ModelId == "" then
		return nil
	end

	local liveModel = findModelById(snapshot.ModelId)
	local supportsInternalSnapBack = liveModel and modelUsesConstrainedInternalSnapBack(liveModel) or false
	if not supportsInternalSnapBack then
		local config = Database_Parts.Parts[snapshot.TemplateName]
		local template = config and config.RealTemplate
		supportsInternalSnapBack = template and template:IsA("Model") and modelUsesConstrainedInternalSnapBack(template) or false
	end

	if not supportsInternalSnapBack then
		return nil
	end

	local rootPartSnapshot = nil
	local rootWorldCFrame = nil
	local lowestOrdinal = math.huge
	local hasRuntimeUnanchoredIntent = false

	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		local partId = partSnapshot and partSnapshot.PartId
		local partCFrame = partSnapshot and deserializeCFrame(partSnapshot.CFrame)
		local ordinal = tonumber(partSnapshot and partSnapshot.Ordinal) or math.huge
		local runSessionUserAnchored = partSnapshot and partSnapshot.RunSessionUserAnchored
		if type(runSessionUserAnchored) ~= "boolean" then
			runSessionUserAnchored = partSnapshot and partSnapshot.UserAnchored
		end
		if runSessionUserAnchored == false then
			hasRuntimeUnanchoredIntent = true
		end
		if type(partId) == "string" and partId ~= "" and partCFrame and ordinal < lowestOrdinal then
			lowestOrdinal = ordinal
			rootPartSnapshot = partSnapshot
			rootWorldCFrame = partCFrame
		end
	end

	if not hasRuntimeUnanchoredIntent or not rootPartSnapshot or not rootWorldCFrame then
		return nil
	end

	local relativeByPartId = {}
	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		local partId = partSnapshot and partSnapshot.PartId
		local partCFrame = partSnapshot and deserializeCFrame(partSnapshot.CFrame)
		if type(partId) == "string" and partId ~= "" and partCFrame then
			relativeByPartId[partId] = serializeCFrame(rootWorldCFrame:ToObjectSpace(partCFrame))
		end
	end

	if next(relativeByPartId) == nil then
		return nil
	end

	return {
		RootPartId = rootPartSnapshot.PartId,
		RootWorldCFrame = serializeCFrame(rootWorldCFrame),
		RelativeByPartId = relativeByPartId,
	}
end

function InternalSnapBackHelpers.rememberSnapshot(player: Player, snapshot)
	local homeRecord = InternalSnapBackHelpers.captureFromSnapshot(snapshot)
	if not homeRecord or type(snapshot.ModelId) ~= "string" or snapshot.ModelId == "" then
		return
	end

	getRunState(player).PlacedConstrainedHomes[snapshot.ModelId] = homeRecord
end

function InternalSnapBackHelpers.getRelativeBetween(homeRecord, anchorPartId: string, targetPartId: string)
	local relativeByPartId = homeRecord and homeRecord.RelativeByPartId
	local anchorLocal = relativeByPartId and deserializeCFrame(relativeByPartId[anchorPartId])
	local targetLocal = relativeByPartId and deserializeCFrame(relativeByPartId[targetPartId])
	if not anchorLocal or not targetLocal then
		return nil
	end

	return anchorLocal:ToObjectSpace(targetLocal)
end

function InternalSnapBackHelpers.getFallbackWorldCFrame(homeRecord, partId: string)
	local rootWorldCFrame = homeRecord and deserializeCFrame(homeRecord.RootWorldCFrame)
	local relativeByPartId = homeRecord and homeRecord.RelativeByPartId
	local localCFrame = relativeByPartId and deserializeCFrame(relativeByPartId[partId])
	if not rootWorldCFrame or not localCFrame then
		return nil
	end

	return rootWorldCFrame * localCFrame
end

function InternalSnapBackHelpers.cloneHomeRecord(homeRecord)
	if type(homeRecord) ~= "table" then
		return nil
	end

	local relativeByPartId = {}
	for partId, relativeCFrame in pairs(homeRecord.RelativeByPartId or {}) do
		local deserializedRelativeCFrame = deserializeCFrame(relativeCFrame)
		if type(partId) == "string" and partId ~= "" and deserializedRelativeCFrame then
			relativeByPartId[partId] = serializeCFrame(deserializedRelativeCFrame)
		end
	end

	local rootWorldCFrame = deserializeCFrame(homeRecord.RootWorldCFrame)
	if next(relativeByPartId) == nil or not rootWorldCFrame then
		return nil
	end

	return {
		RootPartId = homeRecord.RootPartId,
		RootWorldCFrame = serializeCFrame(rootWorldCFrame),
		RelativeByPartId = relativeByPartId,
	}
end

function InternalSnapBackHelpers.rememberHomeRecord(player: Player, modelId: string, homeRecord)
	if type(modelId) ~= "string" or modelId == "" then
		return
	end

	local clonedHomeRecord = InternalSnapBackHelpers.cloneHomeRecord(homeRecord)
	if not clonedHomeRecord then
		return
	end

	getRunState(player).PlacedConstrainedHomes[modelId] = clonedHomeRecord
end

function InternalSnapBackHelpers.buildDuplicateHomeRecord(player: Player, sourceSnapshot, duplicatedSnapshot, sourceToDuplicatePartIdMap)
	if type(sourceSnapshot) ~= "table"
		or type(duplicatedSnapshot) ~= "table"
		or type(sourceToDuplicatePartIdMap) ~= "table" then
		return nil
	end

	local runState = getRunState(player)
	local sourceModelId = sourceSnapshot.ModelId
	local sourceHomeRecord = runState.PlacedConstrainedHomes[sourceModelId]

	if not sourceHomeRecord then
		local sourceRunSnapshot = sourceModelId and runState.Models[sourceModelId]
		if sourceRunSnapshot then
			sourceHomeRecord = InternalSnapBackHelpers.captureFromSnapshot(sourceRunSnapshot)
		end
	end

	if not sourceHomeRecord then
		return InternalSnapBackHelpers.captureFromSnapshot(duplicatedSnapshot)
	end

	local duplicatedRootPartId = sourceToDuplicatePartIdMap[sourceHomeRecord.RootPartId]
	if type(duplicatedRootPartId) ~= "string" or duplicatedRootPartId == "" then
		return InternalSnapBackHelpers.captureFromSnapshot(duplicatedSnapshot)
	end

	local sourceCurrentRootCFrame = nil
	for _, partSnapshot in ipairs(sourceSnapshot.Parts or {}) do
		if partSnapshot and partSnapshot.PartId == sourceHomeRecord.RootPartId then
			sourceCurrentRootCFrame = deserializeCFrame(partSnapshot.CFrame)
			break
		end
	end

	local duplicatedRootWorldCFrame = nil
	for _, partSnapshot in ipairs(duplicatedSnapshot.Parts or {}) do
		if partSnapshot and partSnapshot.PartId == duplicatedRootPartId then
			duplicatedRootWorldCFrame = deserializeCFrame(partSnapshot.CFrame)
			break
		end
	end

	local sourceHomeRootWorldCFrame = deserializeCFrame(sourceHomeRecord.RootWorldCFrame)
	if not duplicatedRootWorldCFrame or not sourceCurrentRootCFrame or not sourceHomeRootWorldCFrame then
		return InternalSnapBackHelpers.captureFromSnapshot(duplicatedSnapshot)
	end

	local sourceRotationDelta = sourceHomeRootWorldCFrame.Rotation * sourceCurrentRootCFrame.Rotation:Inverse()
	local duplicatedRootHomeCFrame = CFrame.new(duplicatedRootWorldCFrame.Position)
		* (sourceRotationDelta * duplicatedRootWorldCFrame.Rotation)

	local duplicatedRelativeByPartId = {}
	for sourcePartId, relativeCFrame in pairs(sourceHomeRecord.RelativeByPartId or {}) do
		local duplicatedPartId = sourceToDuplicatePartIdMap[sourcePartId]
		local deserializedRelativeCFrame = deserializeCFrame(relativeCFrame)
		if type(duplicatedPartId) == "string" and duplicatedPartId ~= "" and deserializedRelativeCFrame then
			duplicatedRelativeByPartId[duplicatedPartId] = serializeCFrame(deserializedRelativeCFrame)
		end
	end

	if next(duplicatedRelativeByPartId) == nil then
		return InternalSnapBackHelpers.captureFromSnapshot(duplicatedSnapshot)
	end

	return {
		RootPartId = duplicatedRootPartId,
		RootWorldCFrame = serializeCFrame(duplicatedRootHomeCFrame),
		RelativeByPartId = duplicatedRelativeByPartId,
	}
end

local function gatherWeldPairsForEntries(entries, shouldRun: boolean)
	local pairMap = {}
	local pairs = {}

	for _, entry in ipairs(entries or {}) do
		local staticPart = entry.StaticPart
		if not canPartAutoWeld(staticPart, shouldRun) then
			continue
		end

		for _, neighborPart in ipairs(findPotentialWeldNeighborsForShape(entry.CFrame, entry.Size, staticPart)) do
			if not canPartAutoWeld(neighborPart, shouldRun) then
				continue
			end

			local staticModel = staticPart.Parent
			local neighborModel = neighborPart.Parent
			if staticModel == neighborModel then
				continue
			end

			local staticPartId = getBuildPartId(staticPart)
			local neighborPartId = getBuildPartId(neighborPart)
			local canonical = staticPartId and neighborPartId and buildCanonicalWeldRecord(staticPartId, neighborPartId)
			if canonical and not pairMap[canonical.Key] then
				pairMap[canonical.Key] = true
				table.insert(pairs, {
					PartA = staticPart,
					PartB = neighborPart,
					Key = canonical.Key,
				})
			end
		end
	end

	return pairs
end

local function recreateModelFromSnapshot(snapshot)
	local config = Database_Parts.Parts[snapshot.TemplateName]
	local template = config and config.RealTemplate
	if not template or not template:IsA("Model") then
		return nil
	end

	local recreatedModel = template:Clone()
	ensurePrimaryPart(recreatedModel)
	recreatedModel:SetAttribute("BuildModelId", snapshot.ModelId)
	recreatedModel:SetAttribute("BuildTemplateName", snapshot.TemplateName)
	recreatedModel:SetAttribute("PlacedByUserId", snapshot.PlacedByUserId)

	local partsByOrdinal = {}
	for _, partSnapshot in ipairs(snapshot.Parts) do
		partsByOrdinal[partSnapshot.Ordinal] = partSnapshot
	end

	for index, part in ipairs(getDirectChildBaseParts(recreatedModel)) do
		local snapshotPart = partsByOrdinal[index]
		if snapshotPart then
			applyPartSnapshot(part, snapshotPart)
		else
			if not part:GetAttribute("BuildPartId") then
				part:SetAttribute("BuildPartId", HttpService:GenerateGUID(false))
			end
			part:SetAttribute("BuildPartOrdinal", index)
		end
	end

	BuildPropertyRegistry.applyModelPropertyValues(recreatedModel, snapshot.PropertyValues)

	recreatedModel.Parent = partsStatic

	return recreatedModel
end

local function restoreModelFromSnapshot(snapshot)
	local existingModel = findModelById(snapshot.ModelId)
	if existingModel then
		existingModel:Destroy()
	end

	return recreateModelFromSnapshot(snapshot)
end

local function cloneSnapshotForNewModel(snapshot, playerUserId: number)
	local clonedParts = {}

	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		table.insert(clonedParts, {
			PartId = HttpService:GenerateGUID(false),
			Ordinal = partSnapshot.Ordinal,
			Name = partSnapshot.Name,
			UserAnchored = partSnapshot.UserAnchored,
			RunSessionUserAnchored = partSnapshot.RunSessionUserAnchored,
			RunDeferred = partSnapshot.RunDeferred,
			PendingConfirm = true,
			CFrame = partSnapshot.CFrame,
			Size = partSnapshot.Size,
			Transparency = partSnapshot.Transparency,
			Anchored = partSnapshot.Anchored,
			CanCollide = partSnapshot.CanCollide,
			Color = partSnapshot.Color,
			Material = partSnapshot.Material,
			Reflectance = partSnapshot.Reflectance,
			CanTouch = partSnapshot.CanTouch,
			CanQuery = partSnapshot.CanQuery,
			CastShadow = partSnapshot.CastShadow,
			Massless = partSnapshot.Massless,
		})
	end

	return {
		TemplateName = snapshot.TemplateName,
		ModelId = HttpService:GenerateGUID(false),
		PlacedByUserId = playerUserId,
		Parts = clonedParts,
		PropertyValues = BuildPropertyRegistry.cloneModelPropertyValues(snapshot.PropertyValues),
		Welds = {},
	}
end

local function applyPartOverridesToSnapshot(snapshot, overrides)
	if type(snapshot) ~= "table" or type(overrides) ~= "table" then
		return
	end

	local partSnapshotsById = {}

	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		local partId = partSnapshot and partSnapshot.PartId
		if type(partId) == "string" and partId ~= "" then
			partSnapshotsById[partId] = partSnapshot
		end
	end

	for _, override in ipairs(overrides) do
		if type(override) ~= "table" then
			continue
		end

		local partSnapshot = partSnapshotsById[override.PartId]
		local overrideCFrame = deserializeCFrame(override.CFrame)
		local overrideSize = deserializeVector3(override.Size)

		if partSnapshot and overrideCFrame and overrideSize
			and overrideSize.X > 0 and overrideSize.Y > 0 and overrideSize.Z > 0 then
			partSnapshot.CFrame = serializeCFrame(overrideCFrame)
			partSnapshot.Size = serializeVector3(overrideSize)
		end

		if partSnapshot and type(override.UserAnchored) == "boolean" then
			partSnapshot.UserAnchored = override.UserAnchored
		end

		if type(override.PropertyValues) == "table" then
			snapshot.PropertyValues = snapshot.PropertyValues or {}
			for propertyId, value in pairs(BuildPropertyRegistry.normalizePropertyValueMap(override.PropertyValues)) do
				snapshot.PropertyValues[propertyId] = value
			end
		end
	end
end

local function captureModelSnapshotsByIds(modelIds)
	local snapshots = {}

	for _, modelId in ipairs(modelIds or {}) do
		local model = findModelById(modelId)
		if model then
			table.insert(snapshots, captureModelSnapshot(model))
		end
	end

	return snapshots
end

local function getSnapshotPartById(snapshot, partId)
	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		if partSnapshot and partSnapshot.PartId == partId then
			return partSnapshot
		end
	end

	return nil
end

local function arePartSnapshotsEquivalent(a, b)
	if not a or not b or a.PartId ~= b.PartId then
		return false
	end

	local aCFrame = deserializeCFrame(a.CFrame)
	local bCFrame = deserializeCFrame(b.CFrame)
	local aSize = deserializeVector3(a.Size)
	local bSize = deserializeVector3(b.Size)

	return a.Name == b.Name
		and a.UserAnchored == b.UserAnchored
		and a.RunSessionUserAnchored == b.RunSessionUserAnchored
		and a.RunDeferred == b.RunDeferred
		and aCFrame and bCFrame and areCFramesEqual(aCFrame, bCFrame)
		and aSize and bSize and areVector3Equal(aSize, bSize)
		and a.Transparency == b.Transparency
		and a.Anchored == b.Anchored
		and a.CanCollide == b.CanCollide
		and a.Color == b.Color
		and a.Material == b.Material
		and a.Reflectance == b.Reflectance
		and a.CanTouch == b.CanTouch
		and a.CanQuery == b.CanQuery
		and a.CastShadow == b.CastShadow
		and a.Massless == b.Massless
end

local function buildSnapshotWeldSet(snapshot)
	local weldSet = {}

	for _, weldRecord in ipairs(snapshot.Welds or {}) do
		local canonical = buildCanonicalWeldRecord(weldRecord.PartAId, weldRecord.PartBId)
		if canonical then
			weldSet[canonical.Key] = true
		end
	end

	return weldSet
end

local function areModelSnapshotsEquivalent(a, b)
	if not a or not b or a.ModelId ~= b.ModelId then
		return false
	end

	local partIds = {}
	for _, partSnapshot in ipairs(a.Parts or {}) do
		local partId = partSnapshot and partSnapshot.PartId
		if type(partId) == "string" and partId ~= "" then
			partIds[partId] = true
		end
	end

	for _, partSnapshot in ipairs(b.Parts or {}) do
		local partId = partSnapshot and partSnapshot.PartId
		if type(partId) == "string" and partId ~= "" then
			partIds[partId] = true
		end
	end

	for partId in pairs(partIds) do
		if not arePartSnapshotsEquivalent(getSnapshotPartById(a, partId), getSnapshotPartById(b, partId)) then
			return false
		end
	end

	if not BuildPropertyRegistry.areModelPropertyValuesEquivalent(a.PropertyValues, b.PropertyValues) then
		return false
	end

	local weldSetA = buildSnapshotWeldSet(a)
	local weldSetB = buildSnapshotWeldSet(b)

	for weldKey in pairs(weldSetA) do
		if not weldSetB[weldKey] then
			return false
		end
	end

	for weldKey in pairs(weldSetB) do
		if not weldSetA[weldKey] then
			return false
		end
	end

	return true
end

local function areSnapshotListsEquivalent(beforeSnapshots, afterSnapshots)
	local beforeById = {}
	local afterById = {}

	for _, snapshot in ipairs(beforeSnapshots or {}) do
		local modelId = snapshot and snapshot.ModelId
		if type(modelId) == "string" and modelId ~= "" then
			beforeById[modelId] = snapshot
		end
	end

	for _, snapshot in ipairs(afterSnapshots or {}) do
		local modelId = snapshot and snapshot.ModelId
		if type(modelId) == "string" and modelId ~= "" then
			afterById[modelId] = snapshot
		end
	end

	for modelId, beforeSnapshot in pairs(beforeById) do
		if not areModelSnapshotsEquivalent(beforeSnapshot, afterById[modelId]) then
			return false
		end
	end

	for modelId, afterSnapshot in pairs(afterById) do
		if not areModelSnapshotsEquivalent(beforeById[modelId], afterSnapshot) then
			return false
		end
	end

	return true
end

local function collectUniqueModelIds(modelIds)
	local uniqueIds = {}
	local orderedIds = {}

	if type(modelIds) ~= "table" then
		return orderedIds
	end

	for _, modelId in ipairs(modelIds) do
		if type(modelId) == "string" and modelId ~= "" and not uniqueIds[modelId] then
			uniqueIds[modelId] = true
			table.insert(orderedIds, modelId)
		end
	end

	return orderedIds
end

local function modelHasRuntimeUnanchoredParts(model: Model)
	for _, part in ipairs(getDirectChildBaseParts(model)) do
		if isPartRuntimeUnanchored(part, true) then
			return true
		end
	end

	return false
end

local function modelSnapshotHasRuntimeUnanchoredParts(snapshot)
	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		if PartAnchorStateHelpers.snapshotIsRuntimeUnanchored(partSnapshot) then
			return true
		end
	end

	return false
end

local function snapshotModelRunSessionUserAnchoredFromCurrentUser(model: Model)
	for _, part in ipairs(getDirectChildBaseParts(model)) do
		PartAnchorStateHelpers.setRunSessionUserAnchored(part, getPartUserAnchored(part))
	end
end

local function clearModelRunSessionUserAnchored(model: Model)
	for _, part in ipairs(getDirectChildBaseParts(model)) do
		PartAnchorStateHelpers.setRunSessionUserAnchored(part, nil)
	end
end

local function setModelRunDeferred(model: Model, shouldDefer: boolean)
	for _, part in ipairs(getDirectChildBaseParts(model)) do
		if PartAnchorStateHelpers.getRunSessionUserAnchored(part) == false then
			setPartRunDeferred(part, shouldDefer)
		else
			setPartRunDeferred(part, false)
		end
	end
end

local function clearPlayerRunDeferred(player: Player)
	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == player.UserId then
			setModelRunDeferred(model, false)
		end
	end
end

local function forceModelEditAnchored(model: Model)
	for _, part in ipairs(getDirectChildBaseParts(model)) do
		part.Anchored = true
		CollectionService:RemoveTag(part, TAG_IGNORE)
	end
end

local function clearModelAssemblyVelocities(model: Model)
	for _, part in ipairs(getDirectChildBaseParts(model)) do
		part.AssemblyLinearVelocity = Vector3.zero
		part.AssemblyAngularVelocity = Vector3.zero
	end
end

applyModelRuntimeAnchoring = function(model: Model, shouldRun: boolean)
	local ownerUserId = getModelOwnerUserId(model)
	local ownerPlayer = ownerUserId and Players:GetPlayerByUserId(ownerUserId) or nil
	local holdState = ownerUserId and StateMaps.SelectionHoldByUserId[ownerUserId] or nil

	for _, part in ipairs(getDirectChildBaseParts(model)) do
		local partId = getBuildPartId(part)
		local heldInfo = holdState
			and holdState.Parts
			and partId
			and holdState.Parts[partId]
			or nil
		local runtimeUnanchored = isPartRuntimeUnanchored(part, shouldRun)

		if type(heldInfo and heldInfo.Anchored) == "boolean" then
			part.Anchored = heldInfo.Anchored
		else
			part.Anchored = not runtimeUnanchored
		end

		if runtimeUnanchored and not part.Anchored and ownerPlayer then
			pcall(function()
				part:SetNetworkOwner(ownerPlayer)
			end)
		else
			pcall(function()
				part:SetNetworkOwnershipAuto()
			end)
		end

		CollectionService:RemoveTag(part, TAG_IGNORE)
	end
end

local function getSelectionHoldState(player: Player)
	local state = StateMaps.SelectionHoldByUserId[player.UserId]
	if type(state) ~= "table" then
		state = {
			Parts = {},
			Models = {},
		}
		StateMaps.SelectionHoldByUserId[player.UserId] = state
	end

	return state
end

local function releaseSelectionHoldForModelId(player: Player, modelId: string)
	local holdState = StateMaps.SelectionHoldByUserId[player.UserId]
	local heldInfo = holdState and holdState.Models and holdState.Models[modelId]
	if not heldInfo then
		return false
	end

	holdState.Models[modelId] = nil

	local model = findModelById(modelId)
	if model and getModelOwnerUserId(model) == player.UserId then
		clearModelAssemblyVelocities(model)
		applyModelRuntimeAnchoring(model, isPlayerRunning(player))
	end

	ConstraintHoldHelpers.releaseModelById(modelId)

	return true
end

local function releaseSelectionHoldForPartId(player: Player, partId: string)
	local holdState = StateMaps.SelectionHoldByUserId[player.UserId]
	local heldInfo = holdState and holdState.Parts and holdState.Parts[partId]
	if not heldInfo then
		return false
	end

	holdState.Parts[partId] = nil

	local staticPart, staticModel = findPartById(partId)
	if staticPart and staticModel and getModelOwnerUserId(staticModel) == player.UserId then
		local shouldRun = isPlayerRunning(player)
		local heldModelId = getBuildModelId(staticModel)
		local modelHeld = heldModelId
			and holdState
			and holdState.Models
			and holdState.Models[heldModelId]
			or nil
		staticPart.CanCollide = type(heldInfo.CanCollide) == "boolean" and heldInfo.CanCollide or true
		staticPart.Anchored = modelHeld ~= nil
			or getLogicalPartAnchored(staticPart, shouldRun)
		CollectionService:RemoveTag(staticPart, TAG_IGNORE)
	end

	return true
end

local function updateSelectionHolds(player: Player, parts)
	local holdState = getSelectionHoldState(player)
	local selectedPartIds = {}
	local selectedPartHoldStates = {}
	local selectedSystemModelIds = {}

	for _, instance in ipairs(parts or {}) do
		local staticPart, staticModel = getValidStaticPart(instance)
		local partId = staticPart and getBuildPartId(staticPart)
		if staticPart
			and staticModel
			and partId
			and getModelOwnerUserId(staticModel) == player.UserId then
			selectedPartIds[partId] = true
			selectedPartHoldStates[partId] = {
				Anchored = staticPart.Anchored,
				CanCollide = staticPart.CanCollide,
			}
		end
	end


	local selectedSystemModels = {}
	for modelId in pairs(selectedSystemModelIds) do
		if not holdState.Models[modelId] then
			holdState.Models[modelId] = true

			local model = findModelById(modelId)
			if model and getModelOwnerUserId(model) == player.UserId then
				table.insert(selectedSystemModels, model)
			end
		end
	end

	for _, model in ipairs(selectedSystemModels) do
		clearModelAssemblyVelocities(model)
	end

	for _, model in ipairs(selectedSystemModels) do
		ConstraintHoldHelpers.holdModel(model)
	end

	for _, model in ipairs(selectedSystemModels) do
		clearModelAssemblyVelocities(model)
		forceModelEditAnchored(model)
	end

	for _, instance in ipairs(parts or {}) do
		local staticPart, staticModel = getValidStaticPart(instance)
		local partId = staticPart and getBuildPartId(staticPart)
		if staticPart
			and staticModel
			and partId
			and getModelOwnerUserId(staticModel) == player.UserId then
			if holdState.Parts[partId] == nil then
				local partHoldState = selectedPartHoldStates[partId] or {}
				holdState.Parts[partId] = {
					Anchored = partHoldState.Anchored,
					CanCollide = partHoldState.CanCollide,
				}
			end

			staticPart.AssemblyLinearVelocity = Vector3.zero
			staticPart.AssemblyAngularVelocity = Vector3.zero
			staticPart.Anchored = true
			staticPart.CanCollide = false
			CollectionService:RemoveTag(staticPart, TAG_IGNORE)
		end
	end

	local releasedModelIds = {}
	for heldModelId in pairs(holdState.Models) do
		if not selectedSystemModelIds[heldModelId] then
			table.insert(releasedModelIds, heldModelId)
		end
	end

	for _, heldModelId in ipairs(releasedModelIds) do
		releaseSelectionHoldForModelId(player, heldModelId)
	end

	for heldPartId in pairs(holdState.Parts) do
		if not selectedPartIds[heldPartId] then
			releaseSelectionHoldForPartId(player, heldPartId)
		end
	end

	return selectedPartIds
end

local function clearAllSelectionHolds(player: Player)
	local holdState = StateMaps.SelectionHoldByUserId[player.UserId]
	if not holdState or type(holdState.Parts) ~= "table" then
		return
	end

	local heldPartIds = {}
	for partId in pairs(holdState.Parts) do
		table.insert(heldPartIds, partId)
	end

	local heldModelIds = {}
	for modelId in pairs(holdState.Models or {}) do
		table.insert(heldModelIds, modelId)
	end

	for _, modelId in ipairs(heldModelIds) do
		releaseSelectionHoldForModelId(player, modelId)
	end

	for _, partId in ipairs(heldPartIds) do
		releaseSelectionHoldForPartId(player, partId)
	end
end

local function clearSelectionHoldsForStopRunMode(player: Player)
	local holdState = StateMaps.SelectionHoldByUserId[player.UserId]
	if type(holdState) ~= "table" then
		return
	end

	for partId, heldInfo in pairs(holdState.Parts or {}) do
		local staticPart, staticModel = findPartById(partId)
		if staticPart and staticModel and getModelOwnerUserId(staticModel) == player.UserId then
			if type(heldInfo) == "table" and type(heldInfo.CanCollide) == "boolean" then
				staticPart.CanCollide = heldInfo.CanCollide
			end
			staticPart.Anchored = true
			CollectionService:RemoveTag(staticPart, TAG_IGNORE)
		end
	end

	for modelId in pairs(holdState.Models or {}) do
		ConstraintHoldHelpers.releaseModelById(modelId)
	end

	StateMaps.SelectionHoldByUserId[player.UserId] = nil
end

local function buildLogicalPartState(staticPart: BasePart)
	local partId = getBuildPartId(staticPart)
	local staticModel = staticPart.Parent
	local ownerUserId = staticModel and staticModel:IsA("Model") and getModelOwnerUserId(staticModel) or nil
	local shouldRun = ownerUserId ~= nil and isUserIdRunning(ownerUserId) or false
	local heldInfo = ownerUserId
		and StateMaps.SelectionHoldByUserId[ownerUserId]
		and StateMaps.SelectionHoldByUserId[ownerUserId].Parts
		and partId
		and StateMaps.SelectionHoldByUserId[ownerUserId].Parts[partId]
		or nil
	local logicalAnchored = getLogicalPartAnchored(staticPart, shouldRun)
	local logicalCanCollide = staticPart.CanCollide

	if ownerUserId and heldInfo then
		if type(heldInfo.CanCollide) == "boolean" then
			logicalCanCollide = heldInfo.CanCollide
		end
	end

	return {
		PartId = partId,
		CFrame = serializeCFrame(staticPart.CFrame),
		Size = serializeVector3(staticPart.Size),
		Transparency = staticPart.Transparency,
		Anchored = logicalAnchored,
		CanCollide = logicalCanCollide,
		Massless = staticPart.Massless,
		UserAnchored = getPartUserAnchored(staticPart),
		RunSessionUserAnchored = PartAnchorStateHelpers.getStoredRunSessionUserAnchored(staticPart),
	}
end

local function collectHistoryFreezeModelIds(player: Player, partIds)
	local modelIds = {}
	local partIdSet = {}

	for _, partId in ipairs(partIds or {}) do
		if type(partId) == "string" and partId ~= "" then
			partIdSet[partId] = true

			local _, model = findPartById(partId)
			local modelId = model and getBuildModelId(model)
			if modelId and getModelOwnerUserId(model) == player.UserId then
				modelIds[modelId] = true
			end
		end
	end

	if isPlayerRunning(player) and next(partIdSet) ~= nil then
		for modelId in pairs(RuntimeSystemHelpers.collectModelIds(player, partIdSet)) do
			modelIds[modelId] = true
		end
	end

	return modelIds
end

local function releaseHistoryFreezeLease(player: Player, expectedToken: string?)
	local lease = StateMaps.HistoryFreezeLeaseByUserId[player.UserId]
	if not lease then
		return false
	end

	if expectedToken and lease.Token ~= expectedToken then
		return false
	end

	StateMaps.HistoryFreezeLeaseByUserId[player.UserId] = nil

	local shouldRun = isPlayerRunning(player)
	for modelId in pairs(lease.ModelIds or {}) do
		local model = findModelById(modelId)
		if model and getModelOwnerUserId(model) == player.UserId then
			clearModelAssemblyVelocities(model)
			applyModelRuntimeAnchoring(model, shouldRun)
		end
	end

	return true
end

local function beginHistoryFreezeLeaseForModelIds(player: Player, modelIds)
	releaseHistoryFreezeLease(player)

	if not isPlayerRunning(player) then
		return nil
	end

	if next(modelIds) == nil then
		return nil
	end

	for modelId in pairs(modelIds) do
		local model = findModelById(modelId)
		if model and getModelOwnerUserId(model) == player.UserId then
			forceModelEditAnchored(model)
			clearModelAssemblyVelocities(model)
		end
	end

	local token = HttpService:GenerateGUID(false)
	StateMaps.HistoryFreezeLeaseByUserId[player.UserId] = {
		Token = token,
		ModelIds = modelIds,
	}

	task.delay(Tunables.HISTORY_RESELECTION_FREEZE_TIMEOUT, function()
		local lease = StateMaps.HistoryFreezeLeaseByUserId[player.UserId]
		if lease and lease.Token == token then
			releaseHistoryFreezeLease(player, token)
		end
	end)

	return token
end

restoreModelSnapshotInPlace = function(snapshot)
	local model = findModelById(snapshot.ModelId)
	if not model then
		return recreateModelFromSnapshot(snapshot)
	end

	local partsByOrdinal = {}
	for _, partSnapshot in ipairs(snapshot.Parts or {}) do
		partsByOrdinal[partSnapshot.Ordinal] = partSnapshot
	end

	for index, part in ipairs(getDirectChildBaseParts(model)) do
		local snapshotPart = partsByOrdinal[index]
		if snapshotPart then
			applyPartSnapshot(part, snapshotPart)
		end
	end

	BuildPropertyRegistry.applyModelPropertyValues(model, snapshot.PropertyValues)

	return model
end

local function rememberRunSnapshot(player: Player, snapshot)
	if type(snapshot) ~= "table" or type(snapshot.ModelId) ~= "string" or snapshot.ModelId == "" then
		return
	end

	if not modelSnapshotHasRuntimeUnanchoredParts(snapshot) then
		return
	end

	local runState = getRunState(player)
	if not runState.Models[snapshot.ModelId] then
		table.insert(runState.Order, snapshot.ModelId)
	end
	runState.Models[snapshot.ModelId] = snapshot
end

local function getRunHomeSnapshotPartMap(player: Player)
	local runState = getRunState(player)
	local snapshotPartsById = {}

	for _, modelId in ipairs(runState.Order) do
		local snapshot = runState.Models[modelId]
		for _, partSnapshot in ipairs(snapshot and snapshot.Parts or {}) do
			local partId = partSnapshot and partSnapshot.PartId
			if type(partId) == "string" and partId ~= "" then
				snapshotPartsById[partId] = partSnapshot
			end
		end
	end

	return snapshotPartsById
end

local function updateRunAttachmentOverridesFromLive(player: Player, preferredPartIds)
	if not isPlayerRunning(player) then
		return
	end

	local runState = getRunState(player)
	local homeSnapshotPartsById = getRunHomeSnapshotPartMap(player)
	local liveRecords = buildLiveRelativeAttachmentRecords(preferredPartIds)
	local liveRecordByPartId = {}

	for _, record in ipairs(liveRecords) do
		if type(record) == "table" and type(record.PartId) == "string" and record.PartId ~= "" then
			liveRecordByPartId[record.PartId] = record
		end
	end

	for partId in pairs(preferredPartIds or {}) do
		local record = liveRecordByPartId[partId]
		local hasBaseHome = homeSnapshotPartsById[partId] ~= nil
		local staticPart, staticModel = findPartById(partId)
		local staticModelId = staticModel and getBuildModelId(staticModel)
		local hasInternalHome = staticModelId ~= nil
			and runState.PlacedConstrainedHomes[staticModelId] ~= nil
		local anchorModelId = nil
		if record and type(record.AnchorPartId) == "string" and record.AnchorPartId ~= "" then
			local _, anchorModel = findPartById(record.AnchorPartId)
			anchorModelId = anchorModel and getBuildModelId(anchorModel)
		end
		local suppressInternalHome = hasInternalHome
			and staticPart ~= nil
			and staticModelId ~= nil
			and anchorModelId ~= nil
			and anchorModelId ~= staticModelId

		if suppressInternalHome then
			runState.InternalHomeSuppressedParts[partId] = true
		else
			runState.InternalHomeSuppressedParts[partId] = nil
		end

		if record and (hasBaseHome or suppressInternalHome) then
			local existing = runState.AttachmentOverrides[partId]
			local existingRelative = existing and deserializeCFrame(existing.RelativeCFrame)
			local recordRelative = deserializeCFrame(record.RelativeCFrame)
			local shouldUpdate = existing == nil
				or existing.AnchorPartId ~= record.AnchorPartId
				or not (existingRelative and recordRelative and areCFramesEqual(existingRelative, recordRelative))

			if shouldUpdate then
				runState.AttachmentOrderCounter += 1
				runState.AttachmentOverrides[partId] = {
					AnchorPartId = record.AnchorPartId,
					RelativeCFrame = record.RelativeCFrame,
					Order = runState.AttachmentOrderCounter,
				}
			end
		else
			runState.AttachmentOverrides[partId] = nil
		end
	end
end

local function clearRunAttachmentOverridesForPartIds(player: Player, partIds)
	local runState = getRunState(player)

	for partId in pairs(partIds or {}) do
		runState.AttachmentOverrides[partId] = nil
		runState.InternalHomeSuppressedParts[partId] = nil
	end

	for partId, record in pairs(runState.AttachmentOverrides) do
		if type(record) == "table" and partIds and partIds[record.AnchorPartId] then
			runState.AttachmentOverrides[partId] = nil
		end
	end
end

local function resolveRunHomeCFrame(player: Player, partId: string, homeSnapshotPartsById, visiting)
	if type(partId) ~= "string" or partId == "" then
		return nil
	end

	local runState = getRunState(player)
	local snapshotPart = homeSnapshotPartsById and homeSnapshotPartsById[partId]
	local _, staticModel = findPartById(partId)
	local staticModelId = staticModel and getBuildModelId(staticModel)
	local preferSnapshotBeforeOverride = staticModel and modelUsesConstrainedInternalSnapBack(staticModel) or false
	local internalHomeSuppressed = runState.InternalHomeSuppressedParts[partId] == true
	local internalHomeRecord = staticModel
		and runState.PlacedConstrainedHomes
		and runState.PlacedConstrainedHomes[staticModelId]
		or nil
	local attachedOverride = runState.AttachmentOverrides[partId]
	local attachedOverrideAnchorModelId = nil
	if attachedOverride and type(attachedOverride.AnchorPartId) == "string" and attachedOverride.AnchorPartId ~= "" then
		local _, anchorModel = findPartById(attachedOverride.AnchorPartId)
		attachedOverrideAnchorModelId = anchorModel and getBuildModelId(anchorModel)
	end
	local shouldPreferOverrideBeforeSnapshot = attachedOverride ~= nil
		and staticModelId ~= nil
		and attachedOverrideAnchorModelId ~= nil
		and attachedOverrideAnchorModelId ~= staticModelId

	visiting = visiting or {}
	if visiting[partId] then
		return nil
	end

	-- Constrained multi-part models keep their own internal default pose as the
	-- authoritative home. Later attachment overrides are still allowed for normal
	-- parts, but they should not overwrite something like a motor top's 0-degree
	-- rest pose relative to its own base unless that exact constrained half was
	-- the side the user intentionally attached onto another assembly.
	if preferSnapshotBeforeOverride
		and snapshotPart
		and not shouldPreferOverrideBeforeSnapshot
		and not internalHomeSuppressed then
		return deserializeCFrame(snapshotPart.CFrame)
	end

	if attachedOverride then
		visiting[partId] = true
		local anchorHomeCFrame = resolveRunHomeCFrame(player, attachedOverride.AnchorPartId, homeSnapshotPartsById, visiting)
		visiting[partId] = nil

		local relativeCFrame = deserializeCFrame(attachedOverride.RelativeCFrame)
		if anchorHomeCFrame and relativeCFrame then
			return anchorHomeCFrame * relativeCFrame
		end
	end

	if snapshotPart then
		return deserializeCFrame(snapshotPart.CFrame)
	end

	local attachedHome = runState.AttachedHomes[partId]
	if not attachedHome then
		if internalHomeSuppressed then
			return nil
		end
		return InternalSnapBackHelpers.getFallbackWorldCFrame(internalHomeRecord, partId)
	end

	visiting[partId] = true
	local anchorHomeCFrame = resolveRunHomeCFrame(player, attachedHome.AnchorPartId, homeSnapshotPartsById, visiting)
	visiting[partId] = nil

	local relativeCFrame = deserializeCFrame(attachedHome.RelativeCFrame)
	if not anchorHomeCFrame or not relativeCFrame then
		if internalHomeSuppressed then
			return nil
		end
		return InternalSnapBackHelpers.getFallbackWorldCFrame(internalHomeRecord, partId)
	end

	return anchorHomeCFrame * relativeCFrame
end

local function rebuildRunAttachedHomes(player: Player)
	local runState = getRunState(player)
	runState.AttachedHomes = {}

	if runState.Mode ~= "Running" then
		return
	end

	local homeSnapshotPartsById = getRunHomeSnapshotPartMap(player)
	local resolvedHomePartIds = {}
	for partId in pairs(homeSnapshotPartsById) do
		resolvedHomePartIds[partId] = true
	end

	local pendingParts = {}
	local pendingPartSet = {}
	local runtimeSystemAdjacency = RuntimeSystemHelpers.buildAdjacency(player.UserId)
	local placedConstrainedHomes = runState.PlacedConstrainedHomes or {}

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == player.UserId then
			for _, part in ipairs(getDirectChildBaseParts(model)) do
				local partId = getBuildPartId(part)
				if partId
					and PartAnchorStateHelpers.getRunSessionUserAnchored(part) == false
					and getPartRunDeferred(part) == false
					and not resolvedHomePartIds[partId] then
					pendingPartSet[partId] = part
					table.insert(pendingParts, part)
				end
			end
		end
	end

	local progress = true
	while progress do
		progress = false

		for index = #pendingParts, 1, -1 do
			local part = pendingParts[index]
			local partId = getBuildPartId(part)
			if not partId then
				table.remove(pendingParts, index)
				continue
			end

			local partModel = part.Parent
			local partModelId = partModel and getBuildModelId(partModel)
			local internalHomeRecord = partModelId and placedConstrainedHomes[partModelId] or nil
			local internalHomeSuppressed = runState.InternalHomeSuppressedParts[partId] == true
			local didResolveInternal = false
			local shouldWaitForInternalAnchor = false

			if internalHomeRecord and not internalHomeSuppressed and partModel and partModel:IsA("Model") then
				for _, siblingPart in ipairs(getDirectChildBaseParts(partModel)) do
					local siblingPartId = getBuildPartId(siblingPart)
					if siblingPartId and siblingPartId ~= partId then
						if resolvedHomePartIds[siblingPartId] then
							local internalRelative = InternalSnapBackHelpers.getRelativeBetween(internalHomeRecord, siblingPartId, partId)
							if internalRelative then
								runState.AttachedHomes[partId] = {
									AnchorPartId = siblingPartId,
									RelativeCFrame = serializeCFrame(internalRelative),
								}
								resolvedHomePartIds[partId] = true
								table.remove(pendingParts, index)
								progress = true
								didResolveInternal = true
								break
							end
						else
							shouldWaitForInternalAnchor = true
						end
					end
				end
			end

			if didResolveInternal then
				continue
			end

			if shouldWaitForInternalAnchor then
				continue
			end

			for _, connectedPartId in ipairs(runtimeSystemAdjacency[partId] or {}) do
				local connectedPart = connectedPartId and findPartById(connectedPartId)
				if connectedPart and resolvedHomePartIds[connectedPartId] then
					runState.AttachedHomes[partId] = {
						AnchorPartId = connectedPartId,
						RelativeCFrame = serializeCFrame(connectedPart.CFrame:ToObjectSpace(part.CFrame)),
					}
					resolvedHomePartIds[partId] = true
					table.remove(pendingParts, index)
					progress = true
					break
				end
			end
		end
	end
end

local function applyRunAttachedHomes(player: Player)
	local runState = getRunState(player)
	if type(runState.AttachedHomes) ~= "table" or next(runState.AttachedHomes) == nil then
		return
	end

	local homeSnapshotPartsById = getRunHomeSnapshotPartMap(player)

	for partId in pairs(runState.AttachedHomes) do
		local part = findPartById(partId)
		local homeCFrame = resolveRunHomeCFrame(player, partId, homeSnapshotPartsById)
		if part and homeCFrame then
			part.CFrame = homeCFrame
		end
	end
end

local function applyRunHomeAssemblies(player: Player, runtimeBlueprints)
	if type(runtimeBlueprints) ~= "table" or #runtimeBlueprints == 0 then
		return
	end

	local homeSnapshotPartsById = getRunHomeSnapshotPartMap(player)
	local visiting = {}
	local homeAnchorsByRootPartId = {}

	for _, blueprint in ipairs(runtimeBlueprints) do
		local anchorInfo = nil

		for _, partRecord in ipairs(blueprint.Parts or {}) do
			local partId = partRecord and partRecord.PartId
			if homeSnapshotPartsById[partId] then
				local homeCFrame = resolveRunHomeCFrame(player, partId, homeSnapshotPartsById, visiting)
				if homeCFrame then
					anchorInfo = {
						AnchorPartId = partId,
						WorldCFrame = serializeCFrame(homeCFrame),
					}
					break
				end
			end
		end

		if not anchorInfo then
			for _, partRecord in ipairs(blueprint.Parts or {}) do
				local partId = partRecord and partRecord.PartId
				local homeCFrame = partId and resolveRunHomeCFrame(player, partId, homeSnapshotPartsById, visiting)
				if homeCFrame then
					anchorInfo = {
						AnchorPartId = partId,
						WorldCFrame = serializeCFrame(homeCFrame),
					}
					break
				end
			end
		end

		if anchorInfo then
			homeAnchorsByRootPartId[blueprint.RootPartId] = anchorInfo
		end
	end

	applyAssemblyBlueprints(runtimeBlueprints, homeAnchorsByRootPartId)
end

local function buildRelativeAttachmentRecordMap(records)
	local recordMap = {}

	for _, record in ipairs(records or {}) do
		local partId = record and record.PartId
		local anchorPartId = record and record.AnchorPartId
		local relativeCFrame = record and deserializeCFrame(record.RelativeCFrame)
		if type(partId) == "string"
			and partId ~= ""
			and type(anchorPartId) == "string"
			and anchorPartId ~= ""
			and relativeCFrame then
			recordMap[partId] = {
				AnchorPartId = anchorPartId,
				RelativeCFrame = relativeCFrame,
			}
		end
	end

	return recordMap
end

local function areRelativeAttachmentRecordListsEquivalent(a, b)
	local aMap = buildRelativeAttachmentRecordMap(a)
	local bMap = buildRelativeAttachmentRecordMap(b)

	for partId, aRecord in pairs(aMap) do
		local bRecord = bMap[partId]
		if not bRecord
			or aRecord.AnchorPartId ~= bRecord.AnchorPartId
			or not areCFramesEqual(aRecord.RelativeCFrame, bRecord.RelativeCFrame) then
			return false
		end
	end

	for partId in pairs(bMap) do
		if not aMap[partId] then
			return false
		end
	end

	return true
end

local function syncActionChangesAttachmentTopology(action)
	if type(action) ~= "table" or action.Type ~= "SyncParts" then
		return false
	end

	return not areRelativeAttachmentRecordListsEquivalent(
		action.BeforeRelativeAttachments or {},
		action.AfterRelativeAttachments or {}
	)
end

forgetRunModels = function(player: Player, modelIds)
	local runState = getRunState(player)

	for _, modelId in ipairs(modelIds or {}) do
		runState.Models[modelId] = nil
		runState.PlacedConstrainedHomes[modelId] = nil

		for index = #runState.Order, 1, -1 do
			if runState.Order[index] == modelId then
				table.remove(runState.Order, index)
			end
		end
	end

	for partId in pairs(runState.InternalHomeSuppressedParts) do
		local _, staticModel = findPartById(partId)
		local staticModelId = staticModel and getBuildModelId(staticModel)
		if staticModelId == nil or runState.PlacedConstrainedHomes[staticModelId] == nil then
			runState.InternalHomeSuppressedParts[partId] = nil
		end
	end
end

collectRunSnapshotsForPlayer = function(player: Player)
	local snapshots = {}

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == player.UserId and modelHasRuntimeUnanchoredParts(model) then
			table.insert(snapshots, captureModelSnapshot(model))
		end
	end

	return snapshots
end

local function enterRunMode(player: Player, snapshots, shouldLog: boolean)
	local runSnapshots = snapshots or collectRunSnapshotsForPlayer(player)
	local runState = getRunState(player)

	runState.Mode = "Running"
	runState.Models = {}
	runState.Order = {}
	runState.AttachedHomes = {}
	runState.AttachmentOverrides = {}
	runState.PlacedConstrainedHomes = {}
	runState.InternalHomeSuppressedParts = {}
	runState.AttachmentOrderCounter = 0

	for _, snapshot in ipairs(runSnapshots) do
		rememberRunSnapshot(player, snapshot)
	end

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == player.UserId then
			snapshotModelRunSessionUserAnchoredFromCurrentUser(model)
			clearModelAssemblyVelocities(model)
			applyModelRuntimeAnchoring(model, true)
		end
	end

	rebuildRunAttachedHomes(player)

	if shouldLog then
		appendAction(player, {
			Type = "EnterRunMode",
			Timestamp = os.time(),
			Models = runSnapshots,
		})
	end

	pushRunMode(player, "Running")

	return runSnapshots
end

local function stopRunMode(player: Player)
	local runState = getRunState(player)
	local runtimeSnapshots = collectRunSnapshotsForPlayer(player)
	local runtimePartIds = buildPartIdsFromSnapshots(runtimeSnapshots)
	local runtimeBlueprints = buildAssemblyBlueprintsFromSnapshots(runtimeSnapshots)
	local runtimeWeldRecords = collectAutoWeldRecords(runtimePartIds)

	if next(runtimePartIds) ~= nil then
		destroyAutoWeldsTouchingPartIds(runtimePartIds)
	end

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == player.UserId then
			forceModelEditAnchored(model)
		end
	end

	-- If parts were selected when Running is exited via undo/manual toggle, their
	-- server-side selection hold can otherwise survive into the snap-back phase and
	-- bias anchoring/collision state. Clear that bookkeeping only after the whole
	-- owned build is hard-frozen so there is no live physics gap.
	clearSelectionHoldsForStopRunMode(player)

	applyRunHomeAssemblies(player, runtimeBlueprints)
	applyRunAttachedHomes(player)

	if #runtimeWeldRecords > 0 then
		restoreAutoWeldsFromRecords(runtimeWeldRecords)
	end

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == player.UserId then
			applyModelRuntimeAnchoring(model, false)
			clearModelRunSessionUserAnchored(model)
			setModelRunDeferred(model, false)
			clearModelAssemblyVelocities(model)
		end
	end

	runState.Mode = "Normal"
	runState.Models = {}
	runState.Order = {}
	runState.AttachedHomes = {}
	runState.AttachmentOverrides = {}
	runState.PlacedConstrainedHomes = {}
	runState.InternalHomeSuppressedParts = {}
	runState.AttachmentOrderCounter = 0

	pushRunMode(player, "Normal")
end

local function getHistoryState(player: Player)
	local state = StateMaps.ActionHistoryByUserId[player.UserId]
	if not state then
		state = {
			Entries = {},
			Cursor = 0,
		}
		StateMaps.ActionHistoryByUserId[player.UserId] = state
	end

	return state
end

local function canUndo(state)
	return state.Cursor > 0
end

local function canRedo(state)
	return state.Cursor < #state.Entries
end

local function buildHistoryStatePayload(player: Player)
	local state = getHistoryState(player)
	return {
		CanUndo = canUndo(state),
		CanRedo = canRedo(state),
		Cursor = state.Cursor,
		Count = #state.Entries,
	}
end

local function pushHistoryState(player: Player)
	Remotes.HistoryStateChanged:FireClient(player, buildHistoryStatePayload(player))
end

appendAction = function(player: Player, action)
	local state = getHistoryState(player)

	while #state.Entries > state.Cursor do
		table.remove(state.Entries, #state.Entries)
	end

	table.insert(state.Entries, action)
	state.Cursor = #state.Entries

	pushHistoryState(player)
end

getValidStaticPart = function(instance: Instance)
	if typeof(instance) ~= "Instance" or not instance:IsA("BasePart") then
		return nil, nil
	end

	local staticModel = instance.Parent
	if not staticModel or not staticModel:IsA("Model") or staticModel.Parent ~= partsStatic then
		return nil, nil
	end

	return instance, staticModel
end

local function getActionSnapshots(action, direction)
	if action.Type == "SyncParts" then
		return direction == "undo" and (action.BeforeModels or {}) or (action.AfterModels or {})
	end

	if action.Type == "CreateModels" or action.Type == "DeleteModels" then
		return action.Models or {}
	end

	if action.Type == "PlaceModel" then
		return {action.Model}
	end

	return {}
end

local function buildAffectedPartIdsFromSnapshots(snapshots)
	local partIds = {}
	local seenPartIds = {}

	for _, snapshot in ipairs(snapshots or {}) do
		for _, partSnapshot in ipairs(snapshot.Parts or {}) do
			local partId = partSnapshot and partSnapshot.PartId
			if type(partId) == "string" and partId ~= "" and not seenPartIds[partId] then
				seenPartIds[partId] = true
				table.insert(partIds, partId)
			end
		end
	end

	return partIds
end

local function buildAffectedPartStatesFromSnapshots(snapshots)
	local partStates = {}
	local seenPartIds = {}

	for _, snapshot in ipairs(snapshots or {}) do
		for _, partSnapshot in ipairs(snapshot.Parts or {}) do
			local partId = partSnapshot and partSnapshot.PartId
			local cframe = partSnapshot and deserializeCFrame(partSnapshot.CFrame)
			local size = partSnapshot and deserializeVector3(partSnapshot.Size)

			if type(partId) == "string"
				and partId ~= ""
				and cframe
				and size
				and not seenPartIds[partId] then
				seenPartIds[partId] = true
				table.insert(partStates, {
					PartId = partId,
					CFrame = cframe,
					Size = size,
					UserAnchored = partSnapshot.UserAnchored,
					RunSessionUserAnchored = partSnapshot.RunSessionUserAnchored,
				})
			end
		end
	end

	return partStates
end

local function buildResolvedPartStatesForEntries(entries, usePhysicalState: boolean?)
	local resolvedStates = {}
	local seenPartIds = {}

	for _, entry in ipairs(entries or {}) do
		local staticPart = entry and entry.StaticPart
		local partId = staticPart and getBuildPartId(staticPart)
		if staticPart and partId and not seenPartIds[partId] then
			seenPartIds[partId] = true
			if usePhysicalState then
				table.insert(resolvedStates, {
					PartId = partId,
					CFrame = serializeCFrame(staticPart.CFrame),
					Size = serializeVector3(staticPart.Size),
					Transparency = staticPart.Transparency,
					Anchored = staticPart.Anchored,
					CanCollide = staticPart.CanCollide,
					Massless = staticPart.Massless,
					UserAnchored = getPartUserAnchored(staticPart),
					RunSessionUserAnchored = PartAnchorStateHelpers.getStoredRunSessionUserAnchored(staticPart),
				})
			else
				table.insert(resolvedStates, buildLogicalPartState(staticPart))
			end
		end
	end

	return resolvedStates
end

local function buildResolvedModelPropertyStatesForEntries(entries)
	local resolvedStates = {}
	local seenModelIds = {}

	for _, entry in ipairs(entries or {}) do
		local staticModel = entry and entry.StaticModel
		local modelId = staticModel and getBuildModelId(staticModel)
		if staticModel and modelId and not seenModelIds[modelId] then
			seenModelIds[modelId] = true
			table.insert(resolvedStates, {
				ModelId = modelId,
				PropertyValues = BuildPropertyRegistry.captureModelPropertyValues(staticModel),
			})
		end
	end

	return resolvedStates
end

local function buildLivePartStatesFromPartIds(partIds, usePhysicalState: boolean?)
	local resolvedStates = {}
	local seenPartIds = {}

	for _, partId in ipairs(partIds or {}) do
		if type(partId) ~= "string" or partId == "" or seenPartIds[partId] then
			continue
		end

		local staticPart = findPartById(partId)
		if staticPart then
			seenPartIds[partId] = true
			if usePhysicalState then
				table.insert(resolvedStates, {
					PartId = partId,
					CFrame = serializeCFrame(staticPart.CFrame),
					Size = serializeVector3(staticPart.Size),
					Transparency = staticPart.Transparency,
					Anchored = staticPart.Anchored,
					CanCollide = staticPart.CanCollide,
					UserAnchored = getPartUserAnchored(staticPart),
					RunSessionUserAnchored = PartAnchorStateHelpers.getStoredRunSessionUserAnchored(staticPart),
				})
			else
				table.insert(resolvedStates, buildLogicalPartState(staticPart))
			end
		end
	end

	return resolvedStates
end

local function buildLiveModelPropertyStatesFromPartIds(partIds)
	local resolvedStates = {}
	local seenModelIds = {}

	for _, partId in ipairs(partIds or {}) do
		if type(partId) ~= "string" or partId == "" then
			continue
		end

		local staticPart = findPartById(partId)
		local staticModel = staticPart and staticPart.Parent
		local modelId = staticModel and getBuildModelId(staticModel)

		if staticModel
			and staticModel:IsA("Model")
			and modelId
			and not seenModelIds[modelId] then
			seenModelIds[modelId] = true
			table.insert(resolvedStates, {
				ModelId = modelId,
				PropertyValues = BuildPropertyRegistry.captureModelPropertyValues(staticModel),
			})
		end
	end

	return resolvedStates
end

local function buildAffectedModelPropertyStatesFromSnapshots(snapshots)
	local resolvedStates = {}
	local seenModelIds = {}

	for _, snapshot in ipairs(snapshots or {}) do
		local modelId = snapshot and snapshot.ModelId
		if type(modelId) == "string" and modelId ~= "" and not seenModelIds[modelId] then
			seenModelIds[modelId] = true
			table.insert(resolvedStates, {
				ModelId = modelId,
				PropertyValues = BuildPropertyRegistry.cloneModelPropertyValues(snapshot.PropertyValues),
			})
		end
	end

	return resolvedStates
end

local function buildPartIdsFromModelIdSet(modelIds)
	local partIds = {}
	local seenPartIds = {}

	for modelId in pairs(modelIds or {}) do
		local model = findModelById(modelId)
		if model and model:IsA("Model") then
			for _, part in ipairs(getDirectChildBaseParts(model)) do
				local partId = getBuildPartId(part)
				if partId and not seenPartIds[partId] then
					seenPartIds[partId] = true
					table.insert(partIds, partId)
				end
			end
		end
	end

	return partIds
end

buildPartIdSetFromArray = function(partIds)
	local partIdSet = {}

	for _, partId in ipairs(partIds or {}) do
		if type(partId) == "string" and partId ~= "" then
			partIdSet[partId] = true
		end
	end

	return partIdSet
end

local function buildSnapshotPartMap(snapshots)
	local partSnapshotsById = {}

	for _, snapshot in ipairs(snapshots or {}) do
		for _, partSnapshot in ipairs(snapshot.Parts or {}) do
			local partId = partSnapshot and partSnapshot.PartId
			if type(partId) == "string" and partId ~= "" then
				partSnapshotsById[partId] = partSnapshot
			end
		end
	end

	return partSnapshotsById
end

local function buildSnapshotWeldAdjacency(snapshots)
	local adjacency = {}

	for _, snapshot in ipairs(snapshots or {}) do
		for _, weldRecord in ipairs(snapshot.Welds or {}) do
			local canonical = buildCanonicalWeldRecord(weldRecord.PartAId, weldRecord.PartBId)
			if canonical then
				adjacency[canonical.PartAId] = adjacency[canonical.PartAId] or {}
				adjacency[canonical.PartBId] = adjacency[canonical.PartBId] or {}
				table.insert(adjacency[canonical.PartAId], canonical.PartBId)
				table.insert(adjacency[canonical.PartBId], canonical.PartAId)
			end
		end
	end

	return adjacency
end

local function buildLiveWeldAdjacency()
	local adjacency = {}

	for _, weld in ipairs(getAutoWeldConstraints()) do
		local part0Id = weld.Part0 and getBuildPartId(weld.Part0)
		local part1Id = weld.Part1 and getBuildPartId(weld.Part1)
		local canonical = part0Id and part1Id and buildCanonicalWeldRecord(part0Id, part1Id)
		if canonical then
			adjacency[canonical.PartAId] = adjacency[canonical.PartAId] or {}
			adjacency[canonical.PartBId] = adjacency[canonical.PartBId] or {}
			table.insert(adjacency[canonical.PartAId], canonical.PartBId)
			table.insert(adjacency[canonical.PartBId], canonical.PartAId)
		end
	end

	return adjacency
end

local function addAdjacencyLink(adjacency, partIdA, partIdB)
	local canonical = buildCanonicalWeldRecord(partIdA, partIdB)
	if not canonical then
		return
	end

	adjacency[canonical.PartAId] = adjacency[canonical.PartAId] or {}
	adjacency[canonical.PartBId] = adjacency[canonical.PartBId] or {}
	table.insert(adjacency[canonical.PartAId], canonical.PartBId)
	table.insert(adjacency[canonical.PartBId], canonical.PartAId)
end

local function buildSnapshotAssemblyAdjacency(snapshots)
	local adjacency = buildSnapshotWeldAdjacency(snapshots)

	for _, snapshot in ipairs(snapshots or {}) do
		local staticModel = type(snapshot) == "table"
			and type(snapshot.ModelId) == "string"
			and findModelById(snapshot.ModelId)
			or nil
		local shouldLinkModelParts = true

		if staticModel and staticModel:IsA("Model") then
			local directChildPartSet = getDirectChildBasePartSet(staticModel)

			for _, descendant in ipairs(staticModel:GetDescendants()) do
				if descendant:IsA("Constraint") and not descendant:IsA("WeldConstraint") then
					local attachment0 = descendant.Attachment0
					local attachment1 = descendant.Attachment1
					local part0 = attachment0 and attachment0.Parent
					local part1 = attachment1 and attachment1.Parent

					if part0
						and part1
						and part0 ~= part1
						and directChildPartSet[part0]
						and directChildPartSet[part1] then
						shouldLinkModelParts = false
						break
					end
				elseif descendant:IsA("JointInstance")
					and not descendant:IsA("Weld")
					and not descendant:IsA("WeldConstraint") then
					local part0 = descendant.Part0
					local part1 = descendant.Part1

					if part0
						and part1
						and part0 ~= part1
						and directChildPartSet[part0]
						and directChildPartSet[part1] then
						shouldLinkModelParts = false
						break
					end
				end
			end
		end

		if not shouldLinkModelParts then
			continue
		end

		local partIds = {}

		for _, partSnapshot in ipairs(snapshot.Parts or {}) do
			local partId = partSnapshot and partSnapshot.PartId
			if type(partId) == "string" and partId ~= "" then
				table.insert(partIds, partId)
			end
		end

		for index = 1, #partIds do
			for neighborIndex = index + 1, #partIds do
				addAdjacencyLink(adjacency, partIds[index], partIds[neighborIndex])
			end
		end
	end

	return adjacency
end

local function collectTransitivelyConnectedPartIds(partIds)
	local adjacency = buildLiveWeldAdjacency()
	local connectedPartIds = {}
	local queue = {}
	local head = 1

	for partId in pairs(partIds or {}) do
		if type(partId) == "string" and partId ~= "" and not connectedPartIds[partId] then
			connectedPartIds[partId] = true
			table.insert(queue, partId)
		end
	end

	while head <= #queue do
		local currentPartId = queue[head]
		head += 1

		for _, neighborPartId in ipairs(adjacency[currentPartId] or {}) do
			if not connectedPartIds[neighborPartId] then
				connectedPartIds[neighborPartId] = true
				table.insert(queue, neighborPartId)
			end
		end
	end

	return connectedPartIds
end

local function collectConnectedModelIdsForPartIds(partIds)
	local modelIds = {}

	for partId in pairs(collectTransitivelyConnectedPartIds(partIds)) do
		local _, model = findPartById(partId)
		local modelId = model and getBuildModelId(model)
		if modelId then
			modelIds[modelId] = true
		end
	end

	return modelIds
end

RuntimeSystemHelpers.buildAdjacency = function(ownerUserId: number)
	local adjacency = buildLiveWeldAdjacency()

	local function tryLinkRuntimeParts(instanceA, instanceB)
		local partA, modelA = getBuildPartFromInstance(instanceA)
		local partB, modelB = getBuildPartFromInstance(instanceB)
		local partAId = partA and getBuildPartId(partA)
		local partBId = partB and getBuildPartId(partB)

		if not partA
			or not partB
			or partA == partB
			or not partAId
			or not partBId
			or not modelA
			or not modelB
			or getModelOwnerUserId(modelA) ~= ownerUserId
			or getModelOwnerUserId(modelB) ~= ownerUserId
			or PartAnchorStateHelpers.getRunSessionUserAnchored(partA) ~= false
			or PartAnchorStateHelpers.getRunSessionUserAnchored(partB) ~= false then
			return
		end

		addAdjacencyLink(adjacency, partAId, partBId)
	end

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == ownerUserId then
			for _, descendant in ipairs(model:GetDescendants()) do
				if descendant:IsA("Constraint") then
					local attachment0 = descendant.Attachment0
					local attachment1 = descendant.Attachment1
					local part0 = attachment0 and attachment0.Parent
					local part1 = attachment1 and attachment1.Parent
					if part0 and part1 then
						tryLinkRuntimeParts(part0, part1)
					end
				elseif descendant:IsA("JointInstance") then
					local part0 = descendant.Part0
					local part1 = descendant.Part1
					if part0 and part1 then
						tryLinkRuntimeParts(part0, part1)
					end
				end
			end
		end
	end

	return adjacency
end

RuntimeSystemHelpers.collectConnectedPartIds = function(player: Player, partIds)
	local connectedPartIds = {}
	local adjacency = RuntimeSystemHelpers.buildAdjacency(player.UserId)
	local queue = {}
	local head = 1

	for partId in pairs(partIds or {}) do
		local staticPart, staticModel = findPartById(partId)
		if staticPart
			and staticModel
			and getModelOwnerUserId(staticModel) == player.UserId
			and PartAnchorStateHelpers.getRunSessionUserAnchored(staticPart) == false
			and not connectedPartIds[partId] then
			connectedPartIds[partId] = true
			table.insert(queue, partId)
		end
	end

	while head <= #queue do
		local currentPartId = queue[head]
		head += 1

		for _, neighborPartId in ipairs(adjacency[currentPartId] or {}) do
			if not connectedPartIds[neighborPartId] then
				local neighborPart, neighborModel = findPartById(neighborPartId)
				if neighborPart
					and neighborModel
					and getModelOwnerUserId(neighborModel) == player.UserId
					and PartAnchorStateHelpers.getRunSessionUserAnchored(neighborPart) == false then
					connectedPartIds[neighborPartId] = true
					table.insert(queue, neighborPartId)
				end
			end
		end
	end

	return connectedPartIds
end

RuntimeSystemHelpers.collectModelIds = function(player: Player, partIds)
	local modelIds = {}

	for partId in pairs(RuntimeSystemHelpers.collectConnectedPartIds(player, partIds)) do
		local _, model = findPartById(partId)
		local modelId = model and getBuildModelId(model)
		if modelId then
			modelIds[modelId] = true
		end
	end

	return modelIds
end

local function collectRuntimeConnectedPartIdsForPartIds(player: Player, partIds)
	local connectedPartIds = {}
	local queuedParts = {}
	local seenParts = {}
	local head = 1

	for partId in pairs(partIds or {}) do
		local staticPart, staticModel = findPartById(partId)
		if staticPart
			and staticModel
			and getModelOwnerUserId(staticModel) == player.UserId
			and PartAnchorStateHelpers.getRunSessionUserAnchored(staticPart) == false
			and not connectedPartIds[partId] then
			connectedPartIds[partId] = true
			table.insert(queuedParts, staticPart)
		end
	end

	while head <= #queuedParts do
		local currentPart = queuedParts[head]
		head += 1

		if seenParts[currentPart] then
			continue
		end

		seenParts[currentPart] = true

		for _, neighbor in ipairs(currentPart:GetConnectedParts(true)) do
			local neighborPart, neighborModel = getBuildPartFromInstance(neighbor)
			local neighborPartId = neighborPart and getBuildPartId(neighborPart)
			if neighborPart
				and neighborModel
				and neighborPartId
				and not connectedPartIds[neighborPartId]
				and getModelOwnerUserId(neighborModel) == player.UserId
				and PartAnchorStateHelpers.getRunSessionUserAnchored(neighborPart) == false then
				connectedPartIds[neighborPartId] = true
				table.insert(queuedParts, neighborPart)
			end
		end
	end

	return connectedPartIds
end

collectRuntimeConnectedModelIdsForPartIds = function(player: Player, partIds)
	local modelIds = {}

	for partId in pairs(collectRuntimeConnectedPartIdsForPartIds(player, partIds)) do
		local _, model = findPartById(partId)
		local modelId = model and getBuildModelId(model)
		if modelId then
			modelIds[modelId] = true
		end
	end

	return modelIds
end

local function applyRuntimeAnchoringToConnectedModels(player: Player, partIds)
	if not isPlayerRunning(player) then
		return
	end

	for modelId in pairs(RuntimeSystemHelpers.collectModelIds(player, partIds)) do
		local model = findModelById(modelId)
		if model and getModelOwnerUserId(model) == player.UserId then
			applyModelRuntimeAnchoring(model, true)
		end
	end
end

local function expandModelIdsThroughLiveAssemblies(modelIds)
	local expandedModelIds = {}
	local seedPartIds = {}

	for modelId in pairs(modelIds or {}) do
		if type(modelId) == "string" and modelId ~= "" then
			expandedModelIds[modelId] = true

			local model = findModelById(modelId)
			if model then
				for _, part in ipairs(getDirectChildBaseParts(model)) do
					local partId = getBuildPartId(part)
					if partId then
						seedPartIds[partId] = true
					end
				end
			end
		end
	end

	for connectedModelId in pairs(collectConnectedModelIdsForPartIds(seedPartIds)) do
		expandedModelIds[connectedModelId] = true
	end

	return expandedModelIds
end

local function chooseAttachmentAnchorId(partId, adjacency, preferredPartIds)
	local neighbors = adjacency and adjacency[partId]
	if type(neighbors) ~= "table" then
		return nil
	end

	for _, neighborPartId in ipairs(neighbors) do
		if not (preferredPartIds and preferredPartIds[neighborPartId]) then
			return neighborPartId
		end
	end

	return neighbors[1]
end

buildRelativeAttachmentRecordsFromSnapshots = function(snapshots, preferredPartIds)
	local records = {}
	local partSnapshotsById = buildSnapshotPartMap(snapshots)
	local adjacency = buildSnapshotWeldAdjacency(snapshots)

	for partId in pairs(preferredPartIds or {}) do
		local partSnapshot = partSnapshotsById[partId]
		if PartAnchorStateHelpers.snapshotIsRuntimeUnanchored(partSnapshot) then
			local anchorPartId = chooseAttachmentAnchorId(partId, adjacency, preferredPartIds)
			local anchorSnapshot = anchorPartId and partSnapshotsById[anchorPartId]
			local anchorCFrame = anchorSnapshot and deserializeCFrame(anchorSnapshot.CFrame)
			local partCFrame = deserializeCFrame(partSnapshot.CFrame)

			if anchorPartId and anchorCFrame and partCFrame then
				table.insert(records, {
					PartId = partId,
					AnchorPartId = anchorPartId,
					RelativeCFrame = serializeCFrame(anchorCFrame:ToObjectSpace(partCFrame)),
				})
			end
		end
	end

	return records
end

buildLiveRelativeAttachmentRecords = function(preferredPartIds)
	local records = {}
	local adjacency = buildLiveWeldAdjacency()

	for partId in pairs(preferredPartIds or {}) do
		local staticPart = findPartById(partId)
		local anchorPartId = chooseAttachmentAnchorId(partId, adjacency, preferredPartIds)
		local anchorPart = anchorPartId and findPartById(anchorPartId)

		if staticPart
			and anchorPart
			and PartAnchorStateHelpers.getRunSessionUserAnchored(staticPart) == false then
			table.insert(records, {
				PartId = partId,
				AnchorPartId = anchorPartId,
				RelativeCFrame = serializeCFrame(anchorPart.CFrame:ToObjectSpace(staticPart.CFrame)),
			})
		end
	end

	return records
end

local function applyRelativeAttachmentRecords(records)
	if type(records) ~= "table" or #records == 0 then
		return
	end

	local pending = table.clone(records)
	local pendingPartIds = {}
	for _, record in ipairs(records) do
		if type(record) == "table" and type(record.PartId) == "string" and record.PartId ~= "" then
			pendingPartIds[record.PartId] = true
		end
	end

	local progress = true
	while progress and #pending > 0 do
		progress = false

		for index = #pending, 1, -1 do
			local record = pending[index]
			local part = record and findPartById(record.PartId)
			local anchorPart = record and findPartById(record.AnchorPartId)
			local relativeCFrame = record and deserializeCFrame(record.RelativeCFrame)
			local anchorPending = record and pendingPartIds[record.AnchorPartId] == true

			if part and anchorPart and relativeCFrame and not anchorPending then
				part.CFrame = anchorPart.CFrame * relativeCFrame
				pendingPartIds[record.PartId] = nil
				table.remove(pending, index)
				progress = true
			end
		end
	end

	for _, record in ipairs(pending) do
		local part = record and findPartById(record.PartId)
		local anchorPart = record and findPartById(record.AnchorPartId)
		local relativeCFrame = record and deserializeCFrame(record.RelativeCFrame)
		if part and anchorPart and relativeCFrame then
			part.CFrame = anchorPart.CFrame * relativeCFrame
		end
	end
end

buildAssemblyBlueprintsFromSnapshots = function(snapshots)
	local blueprints = {}
	local partSnapshotsById = buildSnapshotPartMap(snapshots)
	local adjacency = buildSnapshotAssemblyAdjacency(snapshots)
	local visitedPartIds = {}
	local partIds = {}

	for partId in pairs(partSnapshotsById) do
		table.insert(partIds, partId)
	end

	table.sort(partIds)

	for _, startPartId in ipairs(partIds) do
		if visitedPartIds[startPartId] then
			continue
		end

		local componentPartIds = {}
		local queue = {startPartId}
		local head = 1
		visitedPartIds[startPartId] = true

		while head <= #queue do
			local currentPartId = queue[head]
			head += 1
			table.insert(componentPartIds, currentPartId)

			for _, neighborPartId in ipairs(adjacency[currentPartId] or {}) do
				if partSnapshotsById[neighborPartId] and not visitedPartIds[neighborPartId] then
					visitedPartIds[neighborPartId] = true
					table.insert(queue, neighborPartId)
				end
			end
		end

		table.sort(componentPartIds)

		local rootPartId = componentPartIds[1]
		local rootSnapshot = rootPartId and partSnapshotsById[rootPartId]
		local rootCFrame = rootSnapshot and deserializeCFrame(rootSnapshot.CFrame)
		if rootCFrame then
			local partRecords = {}

			for _, partId in ipairs(componentPartIds) do
				local partSnapshot = partSnapshotsById[partId]
				local partCFrame = partSnapshot and deserializeCFrame(partSnapshot.CFrame)
				if partCFrame then
					table.insert(partRecords, {
						PartId = partId,
						RelativeCFrame = serializeCFrame(rootCFrame:ToObjectSpace(partCFrame)),
					})
				end
			end

			table.insert(blueprints, {
				RootPartId = rootPartId,
				Parts = partRecords,
			})
		end
	end

	return blueprints
end

captureAssemblyBlueprintsForPartIds = function(partIds)
	local connectedModelIds = collectConnectedModelIdsForPartIds(partIds)
	local connectedModelIdList = modelIdSetToArray(connectedModelIds)
	if #connectedModelIdList == 0 then
		return {}
	end

	local assemblySnapshots = captureModelSnapshotsByIds(connectedModelIdList)
	return buildAssemblyBlueprintsFromSnapshots(assemblySnapshots)
end

local function collectBlueprintModelIds(blueprints)
	local modelIds = {}

	for _, blueprint in ipairs(blueprints or {}) do
		for _, partRecord in ipairs(blueprint.Parts or {}) do
			local _, model = findPartById(partRecord and partRecord.PartId)
			local modelId = model and getBuildModelId(model)
			if modelId then
				modelIds[modelId] = true
			end
		end
	end

	return modelIds
end

local function filterBlueprintsWithUntouchedAnchors(blueprints, touchedPartIds)
	if next(touchedPartIds or {}) == nil then
		return blueprints or {}
	end

	local filteredBlueprints = {}

	for _, blueprint in ipairs(blueprints or {}) do
		for _, partRecord in ipairs(blueprint.Parts or {}) do
			local partId = partRecord and partRecord.PartId
			if type(partId) == "string" and partId ~= "" and not touchedPartIds[partId] then
				table.insert(filteredBlueprints, blueprint)
				break
			end
		end
	end

	return filteredBlueprints
end

local function captureLiveAssemblyAnchors(blueprints, ignoredPartIds)
	local anchorsByRootPartId = {}

	for _, blueprint in ipairs(blueprints or {}) do
		local rootPartId = blueprint and blueprint.RootPartId
		if type(rootPartId) ~= "string" or rootPartId == "" then
			continue
		end

		local fallbackAnchor = nil
		for _, partRecord in ipairs(blueprint.Parts or {}) do
			local staticPart = partRecord and findPartById(partRecord.PartId)
			if staticPart then
				local anchorInfo = {
					AnchorPartId = partRecord.PartId,
					WorldCFrame = serializeCFrame(staticPart.CFrame),
				}
				if not (ignoredPartIds and ignoredPartIds[partRecord.PartId]) then
					anchorsByRootPartId[rootPartId] = anchorInfo
					break
				end

				if not fallbackAnchor then
					fallbackAnchor = anchorInfo
				end
			end
		end

		if not anchorsByRootPartId[rootPartId] and fallbackAnchor then
			anchorsByRootPartId[rootPartId] = fallbackAnchor
		end
	end

	return anchorsByRootPartId
end

applyAssemblyBlueprints = function(blueprints, anchorsByRootPartId)
	for _, blueprint in ipairs(blueprints or {}) do
		local rootPartId = blueprint and blueprint.RootPartId
		if type(rootPartId) ~= "string" or rootPartId == "" then
			continue
		end

		local relativeByPartId = {}
		for _, partRecord in ipairs(blueprint.Parts or {}) do
			local relativeCFrame = partRecord and deserializeCFrame(partRecord.RelativeCFrame)
			if partRecord and type(partRecord.PartId) == "string" and partRecord.PartId ~= "" and relativeCFrame then
				relativeByPartId[partRecord.PartId] = relativeCFrame
			end
		end

		local rootWorldCFrame = nil
		local anchorInfo = anchorsByRootPartId and anchorsByRootPartId[rootPartId]
		if anchorInfo then
			local anchorWorldCFrame = deserializeCFrame(anchorInfo.WorldCFrame)
			local anchorRelativeCFrame = relativeByPartId[anchorInfo.AnchorPartId]
			if anchorWorldCFrame and anchorRelativeCFrame then
				rootWorldCFrame = anchorWorldCFrame * anchorRelativeCFrame:Inverse()
			end
		end

		if not rootWorldCFrame then
			local rootPart = findPartById(rootPartId)
			if rootPart then
				rootWorldCFrame = rootPart.CFrame
			end
		end

		if rootWorldCFrame then
			for _, partRecord in ipairs(blueprint.Parts or {}) do
				local staticPart = partRecord and findPartById(partRecord.PartId)
				local relativeCFrame = partRecord and deserializeCFrame(partRecord.RelativeCFrame)
				if staticPart and relativeCFrame then
					staticPart.CFrame = rootWorldCFrame * relativeCFrame
				end
			end
		end
	end
end

local function listToPartIdSet(partIds)
	local partIdSet = {}

	for _, partId in ipairs(partIds or {}) do
		if type(partId) == "string" and partId ~= "" then
			partIdSet[partId] = true
		end
	end

	return partIdSet
end

local function findSnapshotByModelId(snapshots, modelId)
	if type(modelId) ~= "string" or modelId == "" then
		return nil
	end

	for _, snapshot in ipairs(snapshots or {}) do
		if snapshot and snapshot.ModelId == modelId then
			return snapshot
		end
	end

	return nil
end

local function snapshotHasExternalWeld(snapshot)
	if type(snapshot) ~= "table" then
		return false
	end

	local modelPartIds = getModelPartIds(snapshot)

	for _, weldRecord in ipairs(snapshot.Welds or {}) do
		local partAId = weldRecord and weldRecord.PartAId
		local partBId = weldRecord and weldRecord.PartBId
		local partAInside = partAId and modelPartIds[partAId] == true
		local partBInside = partBId and modelPartIds[partBId] == true

		if partAInside ~= partBInside then
			return true
		end
	end

	return false
end

local function syncTouchesModelParts(syncAction, modelSnapshot)
	local touchedPartIds = listToPartIdSet(syncAction and syncAction.TouchedPartIds)
	if next(touchedPartIds) == nil then
		return false
	end

	for partId in pairs(getModelPartIds(modelSnapshot or {})) do
		if touchedPartIds[partId] then
			return true
		end
	end

	return false
end

local function shouldMergePlacementSync(placeAction, syncAction)
	local modelId = placeAction and placeAction.Model and placeAction.Model.ModelId
	if placeAction == nil
		or syncAction == nil
		or placeAction.Type ~= "PlaceModel"
		or syncAction.Type ~= "SyncParts"
		or type(modelId) ~= "string"
		or modelId == "" then
		return false
	end

	local placedModelSnapshot = placeAction.Model
	local beforeSnapshot = findSnapshotByModelId(syncAction.BeforeModels, modelId)
	local afterSnapshot = findSnapshotByModelId(syncAction.AfterModels, modelId)

	if not syncTouchesModelParts(syncAction, placedModelSnapshot) then
		return false
	end

	if not beforeSnapshot or not afterSnapshot then
		return false
	end

	return snapshotHasExternalWeld(beforeSnapshot) == false
		and snapshotHasExternalWeld(afterSnapshot) == true
end

local function getUndoHistoryStep(state)
	local primaryAction = state and state.Entries[state.Cursor]
	if not primaryAction then
		return {}, 0
	end

	if primaryAction.Type == "SyncParts" then
		local previousAction = state.Entries[state.Cursor - 1]
		if shouldMergePlacementSync(previousAction, primaryAction) then
			return {primaryAction, previousAction}, 2
		end
	end

	return {primaryAction}, 1
end

local function getRedoHistoryStep(state)
	local primaryAction = state and state.Entries[state.Cursor + 1]
	if not primaryAction then
		return {}, 0
	end

	if primaryAction.Type == "PlaceModel" then
		local nextAction = state.Entries[state.Cursor + 2]
		if shouldMergePlacementSync(primaryAction, nextAction) then
			return {primaryAction, nextAction}, 2
		end
	end

	return {primaryAction}, 1
end

local function buildCombinedAffectedPartIds(actions, direction)
	local partIds = {}
	local seenPartIds = {}

	for _, action in ipairs(actions or {}) do
		for _, partId in ipairs(buildAffectedPartIds(action, direction)) do
			if type(partId) == "string" and partId ~= "" and not seenPartIds[partId] then
				seenPartIds[partId] = true
				table.insert(partIds, partId)
			end
		end
	end

	return partIds
end

local function buildCombinedRemovedModelIds(actions, direction)
	local modelIds = {}
	local seenModelIds = {}

	for _, action in ipairs(actions or {}) do
		for _, modelId in ipairs(buildRemovedModelIds(action, direction)) do
			if type(modelId) == "string" and modelId ~= "" and not seenModelIds[modelId] then
				seenModelIds[modelId] = true
				table.insert(modelIds, modelId)
			end
		end
	end

	return modelIds
end

local function applyHistoryAction(player: Player, action, direction)
	if action.Type == "PlaceModel" then
		if direction == "undo" then
			local model = findModelById(action.Model.ModelId)
			if not model then
				return false, "Placed model missing for undo"
			end

			clearRunAttachmentOverridesForPartIds(player, getModelPartIds(action.Model))
			forgetRunModels(player, {action.Model.ModelId})
			model:Destroy()
			if isPlayerRunning(player) then
				rebuildRunAttachedHomes(player)
			end
			return true
		end

		if direction == "redo" then
			if findModelById(action.Model.ModelId) then
				return true
			end

			local recreatedModel = recreateModelFromSnapshot(action.Model)
			if not recreatedModel then
				return false, "Failed to recreate model"
			end

			forceModelEditAnchored(recreatedModel)
			if isPlayerRunning(player) then
				InternalSnapBackHelpers.rememberSnapshot(player, action.Model)
				applyModelRuntimeAnchoring(recreatedModel, true)
				applyRuntimeAnchoringToConnectedModels(player, getModelPartIds(action.Model))
				rebuildRunAttachedHomes(player)
			end

			return true
		end

	elseif action.Type == "SyncParts" then
		local snapshots = getActionSnapshots(action, direction)
		local snapshotPartIds = buildPartIdsFromSnapshots(snapshots)
		local shouldUseConstraintSystemReplay = action.ConstraintSystemReplay == true and isPlayerRunning(player)
		local touchedPartIdSet = listToPartIdSet(action.TouchedPartIds or {})

		if shouldUseConstraintSystemReplay then
			for _, snapshot in ipairs(snapshots or {}) do
				local model = findModelById(snapshot.ModelId)
				if model and getModelOwnerUserId(model) == player.UserId then
					forceModelEditAnchored(model)
				end
			end

			restoreModelSnapshotsInPlace(snapshots)

			for _, snapshot in ipairs(snapshots or {}) do
				local model = findModelById(snapshot.ModelId)
				if model and getModelOwnerUserId(model) == player.UserId then
					forceModelEditAnchored(model)
					clearModelAssemblyVelocities(model)
					applyModelRuntimeAnchoring(model, true)
				end
			end

			applyRuntimeAnchoringToConnectedModels(player, touchedPartIdSet)
			if syncActionChangesAttachmentTopology(action) then
				updateRunAttachmentOverridesFromLive(player, touchedPartIdSet)
			end
			rebuildRunAttachedHomes(player)
			return true
		end

		local targetBlueprints = direction == "undo"
			and (action.BeforeAssemblyBlueprints or {})
			or (action.AfterAssemblyBlueprints or {})
		local replayBlueprints = targetBlueprints or {}
		if isPlayerRunning(player) then
			replayBlueprints = filterBlueprintsWithUntouchedAnchors(replayBlueprints, touchedPartIdSet)
		end
		local hasAssemblyBlueprints = #(replayBlueprints or {}) > 0
		local blueprintModelIds = hasAssemblyBlueprints
			and collectBlueprintModelIds(replayBlueprints)
			or {}
		local liveAssemblyAnchors = hasAssemblyBlueprints
			and captureLiveAssemblyAnchors(replayBlueprints, touchedPartIdSet)
			or nil

		if hasAssemblyBlueprints then
			for modelId in pairs(blueprintModelIds) do
				local model = findModelById(modelId)
				if model and getModelOwnerUserId(model) == player.UserId then
					forceModelEditAnchored(model)
				end
			end

			for _, snapshot in ipairs(snapshots or {}) do
				local model = findModelById(snapshot.ModelId)
				if model and getModelOwnerUserId(model) == player.UserId then
					forceModelEditAnchored(model)
				end
			end
		end

		restoreModelSnapshotsInPlace(snapshots)

		if hasAssemblyBlueprints then
			destroyAutoWeldsTouchingPartIds(snapshotPartIds)

			for modelId in pairs(blueprintModelIds) do
				local model = findModelById(modelId)
				if model and getModelOwnerUserId(model) == player.UserId then
					forceModelEditAnchored(model)
				end
			end

			for _, snapshot in ipairs(snapshots or {}) do
				local model = findModelById(snapshot.ModelId)
				if model and getModelOwnerUserId(model) == player.UserId then
					forceModelEditAnchored(model)
				end
			end

			applyAssemblyBlueprints(replayBlueprints, liveAssemblyAnchors)
			restoreAutoWeldsFromSnapshots(snapshots)
		end

		if isPlayerRunning(player) then
			for modelId in pairs(blueprintModelIds) do
				local model = findModelById(modelId)
				if model and getModelOwnerUserId(model) == player.UserId then
					applyModelRuntimeAnchoring(model, true)
				end
			end
		end

		for _, snapshot in ipairs(snapshots or {}) do
			local model = findModelById(snapshot.ModelId)
			if model and getModelOwnerUserId(model) == player.UserId then
				applyModelRuntimeAnchoring(model, isPlayerRunning(player))
			end
		end

		if isPlayerRunning(player) then
			applyRuntimeAnchoringToConnectedModels(player, touchedPartIdSet)
			if syncActionChangesAttachmentTopology(action) then
				updateRunAttachmentOverridesFromLive(player, touchedPartIdSet)
			end
			rebuildRunAttachedHomes(player)
		end

		return true
	elseif action.Type == "CreateModels" then
		if direction == "undo" then
			for _, modelSnapshot in ipairs(action.Models or {}) do
				clearRunAttachmentOverridesForPartIds(player, getModelPartIds(modelSnapshot))
			end
			forgetRunModels(player, buildRemovedModelIds(action, "undo"))
			for _, modelSnapshot in ipairs(action.Models or {}) do
				destroyAutoWeldsTouchingPartIds(getModelPartIds(modelSnapshot))
				local model = findModelById(modelSnapshot.ModelId)
				if model then
					model:Destroy()
				end
			end

			if isPlayerRunning(player) then
				rebuildRunAttachedHomes(player)
			end

			return true
		end

		if direction == "redo" then
			local recreatedModels = {}
			for _, modelSnapshot in ipairs(action.Models or {}) do
				local recreatedModel = restoreModelFromSnapshot(modelSnapshot)
				if not recreatedModel then
					return false, "Failed to recreate created model"
				end

				forceModelEditAnchored(recreatedModel)
				table.insert(recreatedModels, recreatedModel)
			end

			restoreAutoWeldsFromSnapshots(action.Models or {})

			if isPlayerRunning(player) then
				for _, modelSnapshot in ipairs(action.Models or {}) do
					local duplicatedHomeRecord = type(action.InternalSnapBackHomes) == "table"
						and action.InternalSnapBackHomes[modelSnapshot.ModelId]
						or nil
					if duplicatedHomeRecord then
						InternalSnapBackHelpers.rememberHomeRecord(player, modelSnapshot.ModelId, duplicatedHomeRecord)
					else
						InternalSnapBackHelpers.rememberSnapshot(player, modelSnapshot)
					end
				end
				updateRunAttachmentOverridesFromLive(player, buildPartIdsFromSnapshots(action.Models or {}))
				for _, recreatedModel in ipairs(recreatedModels) do
					applyModelRuntimeAnchoring(recreatedModel, true)
				end
				applyRuntimeAnchoringToConnectedModels(player, buildPartIdsFromSnapshots(action.Models or {}))
				rebuildRunAttachedHomes(player)
			end

			return true
		end
	elseif action.Type == "DeleteModels" then
		if direction == "undo" then
			local deletedPartIdSet = buildPartIdsFromSnapshots(action.Models or {})
			local hasAssemblyBlueprints = #(action.AssemblyBlueprints or {}) > 0
			local hasRelativeAttachments = #(action.RelativeAttachments or {}) > 0
			local liveAssemblyAnchors = (hasAssemblyBlueprints or hasRelativeAttachments)
				and captureLiveAssemblyAnchors(action.AssemblyBlueprints or {}, deletedPartIdSet)
				or nil
			local recreatedModels = {}
			for _, modelSnapshot in ipairs(action.Models or {}) do
				local recreatedModel = restoreModelFromSnapshot(modelSnapshot)
				if not recreatedModel then
					return false, "Failed to restore deleted model"
				end

				forceModelEditAnchored(recreatedModel)
				table.insert(recreatedModels, recreatedModel)
			end

			if hasAssemblyBlueprints or hasRelativeAttachments then
				for _, modelId in ipairs(action.AssemblyModelIds or {}) do
					local model = findModelById(modelId)
					if model and getModelOwnerUserId(model) == player.UserId then
						forceModelEditAnchored(model)
					end
				end

				if hasAssemblyBlueprints then
					applyAssemblyBlueprints(action.AssemblyBlueprints or {}, liveAssemblyAnchors)
				end

				if hasRelativeAttachments then
					applyRelativeAttachmentRecords(action.RelativeAttachments or {})
				end
			end

			restoreAutoWeldsFromSnapshots(action.Models or {})

			if isPlayerRunning(player) then
				updateRunAttachmentOverridesFromLive(player, deletedPartIdSet)
				for _, modelId in ipairs(action.AssemblyModelIds or {}) do
					local model = findModelById(modelId)
					if model and getModelOwnerUserId(model) == player.UserId then
						applyModelRuntimeAnchoring(model, true)
					end
				end

				for _, recreatedModel in ipairs(recreatedModels) do
					if not table.find(action.AssemblyModelIds or {}, getBuildModelId(recreatedModel)) then
						applyModelRuntimeAnchoring(recreatedModel, true)
					end
				end
				applyRuntimeAnchoringToConnectedModels(player, deletedPartIdSet)
				rebuildRunAttachedHomes(player)
			end

			return true
		end

		if direction == "redo" then
			for _, modelSnapshot in ipairs(action.Models or {}) do
				clearRunAttachmentOverridesForPartIds(player, getModelPartIds(modelSnapshot))
			end
			forgetRunModels(player, buildRemovedModelIds(action, "redo"))
			for _, modelSnapshot in ipairs(action.Models or {}) do
				destroyAutoWeldsTouchingPartIds(getModelPartIds(modelSnapshot))
				local model = findModelById(modelSnapshot.ModelId)
				if model then
					model:Destroy()
				end
			end

			if isPlayerRunning(player) then
				rebuildRunAttachedHomes(player)
			end

			return true
		end
	elseif action.Type == "EnterRunMode" then
		if direction == "undo" then
			stopRunMode(player)
			return true
		end

		if direction == "redo" then
			enterRunMode(player, action.Models or {}, false)
			return true
		end
	end

	return false, "Unknown history action"
end

buildAffectedPartIds = function(action, direction)
	if action.Type == "DeleteModels" and direction == "redo" then
		return {}
	end

	if action.Type == "PlaceModel" and direction == "undo" then
		return {}
	end

	if action.Type == "CreateModels" and direction == "undo" then
		return {}
	end

	return buildAffectedPartIdsFromSnapshots(getActionSnapshots(action, direction))
end

buildAffectedPartStates = function(action, direction)
	if action.Type == "DeleteModels" and direction == "redo" then
		return {}
	end

	if action.Type == "PlaceModel" and direction == "undo" then
		return {}
	end

	if action.Type == "CreateModels" and direction == "undo" then
		return {}
	end

	return buildAffectedPartStatesFromSnapshots(getActionSnapshots(action, direction))
end

buildRemovedModelIds = function(action, direction)
	if action.Type == "PlaceModel" and direction == "undo" and action.Model and action.Model.ModelId then
		return {action.Model.ModelId}
	end

	if action.Type == "CreateModels" and direction == "undo" then
		local modelIds = {}
		for _, modelSnapshot in ipairs(action.Models or {}) do
			if type(modelSnapshot.ModelId) == "string" and modelSnapshot.ModelId ~= "" then
				table.insert(modelIds, modelSnapshot.ModelId)
			end
		end
		return modelIds
	end

	if action.Type == "DeleteModels" and direction == "redo" then
		local modelIds = {}
		for _, modelSnapshot in ipairs(action.Models or {}) do
			if type(modelSnapshot.ModelId) == "string" and modelSnapshot.ModelId ~= "" then
				table.insert(modelIds, modelSnapshot.ModelId)
			end
		end
		return modelIds
	end

	return {}
end

Remotes.RequestPlaceModel.OnServerInvoke = function(player, partType, targetCFrame, userAnchored)
	if type(partType) ~= "string" then
		return {
			Success = false,
			Message = "Invalid partType",
		}
	end

	if not isFiniteCFrame(targetCFrame) then
		return {
			Success = false,
			Message = "Invalid placement CFrame",
		}
	end

	if type(userAnchored) ~= "boolean" then
		userAnchored = true
	end

	local config = Database_Parts.Parts[partType]
	local template = config and config.RealTemplate
	if not template or not template:IsA("Model") then
		return {
			Success = false,
			Message = "Unknown partType",
		}
	end

	local placedModel = template:Clone()
	ensurePrimaryPart(placedModel)
	assignIdentifiers(placedModel)
	placedModel:SetAttribute("BuildTemplateName", partType)
	placedModel:SetAttribute("PlacedByUserId", player.UserId)
	placedModel:PivotTo(targetCFrame)

	local shouldDeferRuntimeActivation = isPlayerRunning(player) and userAnchored == false

	for _, part in ipairs(getDirectChildBaseParts(placedModel)) do
		seedPartAnchorIntentForPlacement(part, userAnchored, isPlayerRunning(player))
		setPartRunDeferred(part, shouldDeferRuntimeActivation and userAnchored == false)
		setPartPendingConfirm(part, true)
	end

	forceModelEditAnchored(placedModel)
	placedModel.Parent = partsStatic

	if isPlayerRunning(player) and userAnchored == false then
		InternalSnapBackHelpers.rememberSnapshot(player, captureModelSnapshot(placedModel))
	end

	appendAction(player, {
		Type = "PlaceModel",
		Timestamp = os.time(),
		Model = captureModelSnapshot(placedModel),
	})

	return {
		Success = true,
		Model = placedModel,
		ModelId = placedModel:GetAttribute("BuildModelId"),
	}
end

Remotes.RequestSyncParts.OnServerInvoke = function(player, payload)
	if typeof(payload) ~= "table" then
		return {
			Success = false,
			Message = "Invalid sync payload",
		}
	end

	ConstraintHoldHelpers.releaseDeferredByUserId(player.UserId)

	local processedCount = 0
	local validatedEntries = {}
	local processedEntries = {}
	local touchedPartIds = {}
	local selectedPartIds = {}
	local affectedModelIds = {}

	for _, entry in ipairs(payload) do
		if typeof(entry) == "table" then
			local staticPart, staticModel = getValidStaticPart(entry.Part)
			local targetCFrame = entry.CFrame
			local targetSize = entry.Size
			local userAnchored = nil
			if type(entry.UserAnchored) == "boolean" then
				userAnchored = entry.UserAnchored
			end
			local propertyValues = BuildPropertyRegistry.normalizePropertyValueMap(entry.PropertyValues)
			if staticPart
				and isFiniteCFrame(targetCFrame)
				and isFiniteVector3(targetSize)
				and targetSize.X > 0
				and targetSize.Y > 0
				and targetSize.Z > 0 then
				local staticModelId = getBuildModelId(staticModel)
				local staticPartId = getBuildPartId(staticPart)
				local dirty = entry.Dirty == true
				local shouldProcess = dirty or getPartPendingConfirm(staticPart)
				local processedEntry = {
					StaticPart = staticPart,
					StaticModel = staticModel,
					CFrame = targetCFrame,
					Size = targetSize,
					UserAnchored = userAnchored,
					PropertyValues = propertyValues,
				}

				table.insert(validatedEntries, processedEntry)

				if staticPartId then
					selectedPartIds[staticPartId] = true
				end

				if shouldProcess then
					processedCount += 1

					if staticModelId then
						affectedModelIds[staticModelId] = true
					end

					if staticPartId then
						touchedPartIds[staticPartId] = true
					end

					table.insert(processedEntries, processedEntry)
				end
			end
		end
	end

	if #validatedEntries == 0 then
		return {
			Success = false,
			Message = "No valid parts to sync",
		}
	end

	if processedCount == 0 then
		return {
			Success = true,
			Count = 0,
			ResolvedPartStates = buildResolvedPartStatesForEntries(validatedEntries),
			ResolvedModelPropertyStates = buildResolvedModelPropertyStatesForEntries(validatedEntries),
		}
	end

	for modelId in pairs(collectConnectedModelIdsForPartIds(touchedPartIds)) do
		affectedModelIds[modelId] = true
	end

	for modelId in pairs(collectNeighborModelIdsFromPayloadEntries(processedEntries, isPlayerRunning(player))) do
		affectedModelIds[modelId] = true
	end

	affectedModelIds = expandModelIdsThroughLiveAssemblies(affectedModelIds)

	local affectedModelIdList = modelIdSetToArray(affectedModelIds)
	local beforeSnapshots = captureModelSnapshotsByIds(affectedModelIdList)
	local preservedSelectedWelds = collectAutoWeldRecordsWithinPartIds(selectedPartIds)

	-- Break any old welds first so moved parts are not constrained by stale attachments
	-- while their new authoritative transform is being applied.
	destroyAutoWeldsTouchingPartIds(touchedPartIds)

	for _, processedEntry in ipairs(processedEntries) do
		local staticPart = processedEntry.StaticPart
		local preservedRunSessionUserAnchored = nil
		if isPlayerRunning(player) then
			preservedRunSessionUserAnchored = PartAnchorStateHelpers.getRunSessionUserAnchored(staticPart)
		end
		if type(processedEntry.UserAnchored) == "boolean" then
			setPartUserAnchored(staticPart, processedEntry.UserAnchored)
		end
		if isPlayerRunning(player) then
			PartAnchorStateHelpers.setRunSessionUserAnchored(staticPart, preservedRunSessionUserAnchored)
		end
		BuildPropertyRegistry.applyModelPropertyValues(processedEntry.StaticModel, processedEntry.PropertyValues)
		staticPart.CFrame = processedEntry.CFrame
		staticPart.Size = processedEntry.Size
	end

	local weldPairs = gatherWeldPairsForEntries(processedEntries, isPlayerRunning(player))

	for _, weldPair in ipairs(weldPairs) do
		ensureAutoWeldBetweenParts(weldPair.PartA, weldPair.PartB)
	end

	restoreAutoWeldsFromRecords(preservedSelectedWelds)

	for _, processedEntry in ipairs(processedEntries) do
		setPartPendingConfirm(processedEntry.StaticPart, false)
	end

	for modelId in pairs(collectConnectedModelIdsForPartIds(touchedPartIds)) do
		affectedModelIds[modelId] = true
	end

	affectedModelIds = expandModelIdsThroughLiveAssemblies(affectedModelIds)

	local ownedAffectedModels = collectOwnedModelsFromIdSet(affectedModelIds, player.UserId)

	for _, model in ipairs(ownedAffectedModels) do
		if isPlayerRunning(player) then
			applyModelRuntimeAnchoring(model, true)
		else
			forceModelEditAnchored(model)
		end
	end

	local afterSnapshots = captureModelSnapshotsByIds(modelIdSetToArray(affectedModelIds))
	local didChange = not areSnapshotListsEquivalent(beforeSnapshots, afterSnapshots)
	local touchedPartIdList = {}

	for partId in pairs(touchedPartIds) do
		table.insert(touchedPartIdList, partId)
	end

	if didChange then
		appendAction(player, {
			Type = "SyncParts",
			Timestamp = os.time(),
			TouchedPartIds = touchedPartIdList,
			BeforeModels = beforeSnapshots,
			AfterModels = afterSnapshots,
		})
	end

	return {
		Success = true,
		Count = processedCount,
		ResolvedPartStates = buildResolvedPartStatesForEntries(processedEntries),
		ResolvedModelPropertyStates = buildResolvedModelPropertyStatesForEntries(processedEntries),
	}
end

Remotes.RequestDuplicateModels.OnServerInvoke = function(player, modelIds)
	local orderedModelIds = collectUniqueModelIds(modelIds)
	if #orderedModelIds == 0 then
		return {
			Success = false,
			Message = "No models to duplicate",
			State = buildHistoryStatePayload(player),
		}
	end

	local sourceSnapshots = {}

	for _, modelId in ipairs(orderedModelIds) do
		local sourceModel = findModelById(modelId)
		if sourceModel then
			local sourceSnapshot = captureModelSnapshot(sourceModel)
			table.insert(sourceSnapshots, sourceSnapshot)
		end
	end

	local duplicatedSnapshots = {}
	local partIdMap = {}
	local duplicatedSnapshotByPartId = {}
	local duplicatedParts = {}
	local duplicatedHomeRecords = {}

	for _, sourceSnapshot in ipairs(sourceSnapshots) do
		local duplicatedSnapshot = cloneSnapshotForNewModel(sourceSnapshot, player.UserId)

		for index, partSnapshot in ipairs(sourceSnapshot.Parts or {}) do
			local clonedPartSnapshot = duplicatedSnapshot.Parts[index]
			local sourcePartId = partSnapshot and partSnapshot.PartId
			local clonedPartId = clonedPartSnapshot and clonedPartSnapshot.PartId
			if type(sourcePartId) == "string" and sourcePartId ~= "" and type(clonedPartId) == "string" and clonedPartId ~= "" then
				partIdMap[sourcePartId] = clonedPartId
				duplicatedSnapshotByPartId[clonedPartId] = duplicatedSnapshot
			end
		end

		local duplicatedModel = recreateModelFromSnapshot(duplicatedSnapshot)
		if not duplicatedModel then
			for _, createdSnapshot in ipairs(duplicatedSnapshots) do
				local createdModel = findModelById(createdSnapshot.ModelId)
				if createdModel then
					createdModel:Destroy()
				end
			end

			return {
				Success = false,
				Message = "Failed to duplicate model",
				State = buildHistoryStatePayload(player),
			}
		end

		if isPlayerRunning(player) then
			setModelRunDeferred(duplicatedModel, true)
		end

		forceModelEditAnchored(duplicatedModel)
		for _, duplicatedPart in ipairs(getDirectChildBaseParts(duplicatedModel)) do
			table.insert(duplicatedParts, duplicatedPart)
		end
		duplicatedSnapshot = captureModelSnapshot(duplicatedModel)
		if isPlayerRunning(player) then
			local duplicatedHomeRecord = InternalSnapBackHelpers.buildDuplicateHomeRecord(
				player,
				sourceSnapshot,
				duplicatedSnapshot,
				partIdMap
			)
			if duplicatedHomeRecord then
				duplicatedHomeRecords[duplicatedSnapshot.ModelId] = duplicatedHomeRecord
				InternalSnapBackHelpers.rememberHomeRecord(player, duplicatedSnapshot.ModelId, duplicatedHomeRecord)
			end
		end

		table.insert(duplicatedSnapshots, duplicatedSnapshot)
	end

	local clonedWeldKeys = {}
	for _, sourceSnapshot in ipairs(sourceSnapshots) do
		for _, weldRecord in ipairs(sourceSnapshot.Welds or {}) do
			local partAId = partIdMap[weldRecord.PartAId]
			local partBId = partIdMap[weldRecord.PartBId]
			local canonical = partAId and partBId and buildCanonicalWeldRecord(partAId, partBId)

			if canonical and not clonedWeldKeys[canonical.Key] then
				clonedWeldKeys[canonical.Key] = true

				local owningSnapshot = duplicatedSnapshotByPartId[canonical.PartAId] or duplicatedSnapshotByPartId[canonical.PartBId]
				if owningSnapshot then
					owningSnapshot.Welds = owningSnapshot.Welds or {}
					table.insert(owningSnapshot.Welds, {
						PartAId = canonical.PartAId,
						PartBId = canonical.PartBId,
					})
				end
			end
		end
	end

	restoreAutoWeldsFromSnapshots(duplicatedSnapshots)

	if #duplicatedSnapshots == 0 then
		return {
			Success = false,
			Message = "No valid models to duplicate",
			State = buildHistoryStatePayload(player),
		}
	end

	-- Duplicate always flows straight into auto-selection on the client. Pre-applying
	-- the normal selection hold here removes the one-frame physical gap where the
	-- newly created static duplicates can still collide with a live runtime system.
	updateSelectionHolds(player, duplicatedParts)

	local action = {
		Type = "CreateModels",
		Source = "Duplicate",
		Timestamp = os.time(),
		Models = duplicatedSnapshots,
		InternalSnapBackHomes = duplicatedHomeRecords,
	}

	appendAction(player, action)

	return {
		Success = true,
		State = buildHistoryStatePayload(player),
		AffectedPartIds = buildAffectedPartIds(action, "redo"),
		AffectedPartStates = buildAffectedPartStates(action, "redo"),
		AffectedModelPropertyStates = buildAffectedModelPropertyStatesFromSnapshots(getActionSnapshots(action, "redo")),
		DuplicatedPartIdMap = partIdMap,
		RemovedModelIds = {},
	}
end

Remotes.RequestDeleteModels.OnServerInvoke = function(player, payload)
	if type(payload) ~= "table" then
		return {
			Success = false,
			Message = "Invalid delete payload",
			State = buildHistoryStatePayload(player),
		}
	end

	local processedModelIds = {}
	local deletedSnapshots = {}
	local deletedPartIds = {}
	local assemblySnapshots = {}
	local assemblyBlueprints = {}
	local assemblyModelIds = {}
	local sourceModelsToDelete = {}

	for _, entry in ipairs(payload) do
		if type(entry) ~= "table" then
			continue
		end

		local modelId = entry.ModelId
		if type(modelId) ~= "string" or modelId == "" or processedModelIds[modelId] then
			continue
		end

		local sourceModel = findModelById(modelId)
		if not sourceModel then
			continue
		end

		processedModelIds[modelId] = true

		local deletedSnapshot = captureModelSnapshot(sourceModel)
		for partId in pairs(getModelPartIds(deletedSnapshot)) do
			deletedPartIds[partId] = true
		end
		applyPartOverridesToSnapshot(deletedSnapshot, entry.PartOverrides)
		table.insert(sourceModelsToDelete, {
			Model = sourceModel,
			Snapshot = deletedSnapshot,
		})
		table.insert(deletedSnapshots, deletedSnapshot)
	end

	if #deletedSnapshots == 0 then
		return {
			Success = false,
			Message = "No valid models to delete",
			State = buildHistoryStatePayload(player),
		}
	end

	if isPlayerRunning(player) then
		local connectedAssemblyModelIds = collectConnectedModelIdsForPartIds(deletedPartIds)
		assemblyModelIds = modelIdSetToArray(connectedAssemblyModelIds)
		assemblySnapshots = captureModelSnapshotsByIds(assemblyModelIds)
		assemblyBlueprints = buildAssemblyBlueprintsFromSnapshots(assemblySnapshots)
	end

	local relativeAttachments = isPlayerRunning(player)
		and buildLiveRelativeAttachmentRecords(deletedPartIds)
		or {}

	for _, entry in ipairs(sourceModelsToDelete) do
		local deletedSnapshot = entry.Snapshot
		local sourceModel = entry.Model
		clearRunAttachmentOverridesForPartIds(player, getModelPartIds(deletedSnapshot))
		destroyAutoWeldsTouchingPartIds(getModelPartIds(deletedSnapshot))
		if sourceModel and sourceModel.Parent then
			sourceModel:Destroy()
		end
	end

	local action = {
		Type = "DeleteModels",
		Timestamp = os.time(),
		Models = deletedSnapshots,
		AssemblyModelIds = assemblyModelIds,
		AssemblyBlueprints = assemblyBlueprints,
		RelativeAttachments = relativeAttachments,
	}

	forgetRunModels(player, buildRemovedModelIds(action, "redo"))

	if isPlayerRunning(player) then
		rebuildRunAttachedHomes(player)
	end

	appendAction(player, action)

	return {
		Success = true,
		State = buildHistoryStatePayload(player),
		AffectedPartIds = {},
		AffectedPartStates = {},
		RemovedModelIds = buildRemovedModelIds(action, "redo"),
	}
end

Remotes.RequestSetRunMode.OnServerInvoke = function(player, mode)
	releaseHistoryFreezeLease(player)
	ConstraintHoldHelpers.releaseDeferredByUserId(player.UserId)

	if mode == "Running" then
		clearAllSelectionHolds(player)
		if isPlayerRunning(player) then
			return {
				Success = true,
				State = buildHistoryStatePayload(player),
				EditMode = "Running",
			}
		end

		clearPlayerRunDeferred(player)
		enterRunMode(player, nil, true)

		return {
			Success = true,
			State = buildHistoryStatePayload(player),
			EditMode = "Running",
		}
	end

	if mode == "Normal" then
		if not isPlayerRunning(player) then
			pushRunMode(player, "Normal")
			return {
				Success = true,
				State = buildHistoryStatePayload(player),
				EditMode = "Normal",
			}
		end

		stopRunMode(player)

		return {
			Success = true,
			State = buildHistoryStatePayload(player),
			EditMode = "Normal",
		}
	end

	return {
		Success = false,
		Message = "Invalid run mode",
		State = buildHistoryStatePayload(player),
	}
end

Remotes.RequestHistoryState.OnServerInvoke = function(player)
	return {
		Success = true,
		State = buildHistoryStatePayload(player),
		EditMode = isPlayerRunning(player) and "Running" or "Normal",
	}
end

Remotes.RequestQuiesceParts.OnServerInvoke = function(player, payload)
	local parts = payload
	local historyFreezeToken = nil

	if type(payload) == "table" and (payload.Parts ~= nil or payload.HistoryFreezeToken ~= nil) then
		parts = type(payload.Parts) == "table" and payload.Parts or {}
		if type(payload.HistoryFreezeToken) == "string" and payload.HistoryFreezeToken ~= "" then
			historyFreezeToken = payload.HistoryFreezeToken
		end
	end

	if type(parts) ~= "table" then
		return {
			Success = false,
			Message = "Invalid parts payload",
		}
	end

	local releasedHistoryFreeze = false
	if historyFreezeToken then
		releasedHistoryFreeze = releaseHistoryFreezeLease(player, historyFreezeToken)
	end

	local selectedPartIds = updateSelectionHolds(player, parts)
	local processedCount = 0
	for _ in pairs(selectedPartIds) do
		processedCount += 1
	end

	return {
		Success = true,
		Count = processedCount,
		ReleasedHistoryFreeze = releasedHistoryFreeze,
	}
end

Remotes.RequestUndo.OnServerInvoke = function(player)
	local state = getHistoryState(player)
	if not canUndo(state) then
		pushHistoryState(player)
		return {
			Success = false,
			Message = "Nothing to undo",
			State = buildHistoryStatePayload(player),
		}
	end

	local actions, stepSize = getUndoHistoryStep(state)
	for _, action in ipairs(actions) do
		local ok, message = applyHistoryAction(player, action, "undo")
		if not ok then
			pushHistoryState(player)
			return {
				Success = false,
				Message = message,
				State = buildHistoryStatePayload(player),
			}
		end
	end

	local affectedPartIds = buildCombinedAffectedPartIds(actions, "undo")
	local removedModelIds = buildCombinedRemovedModelIds(actions, "undo")
	local selectionPartIds = affectedPartIds
	local selectionPartStates = buildLivePartStatesFromPartIds(selectionPartIds)
	local historyFreezeToken = nil

	if isPlayerRunning(player) then
		local freezeModelIds = collectHistoryFreezeModelIds(player, affectedPartIds)
		if next(freezeModelIds) ~= nil then
			selectionPartIds = buildPartIdsFromModelIdSet(freezeModelIds)
			selectionPartStates = buildLivePartStatesFromPartIds(selectionPartIds)
			historyFreezeToken = beginHistoryFreezeLeaseForModelIds(player, freezeModelIds)
		end
	end

	state.Cursor -= stepSize
	pushHistoryState(player)

	return {
		Success = true,
		State = buildHistoryStatePayload(player),
		EditMode = isPlayerRunning(player) and "Running" or "Normal",
		AffectedPartIds = selectionPartIds,
		AffectedPartStates = selectionPartStates,
		AffectedModelPropertyStates = buildLiveModelPropertyStatesFromPartIds(selectionPartIds),
		RemovedModelIds = removedModelIds,
		HistoryFreezeToken = historyFreezeToken,
	}
end

Remotes.RequestRedo.OnServerInvoke = function(player)
	local state = getHistoryState(player)
	if not canRedo(state) then
		pushHistoryState(player)
		return {
			Success = false,
			Message = "Nothing to redo",
			State = buildHistoryStatePayload(player),
		}
	end

	local actions, stepSize = getRedoHistoryStep(state)
	for _, action in ipairs(actions) do
		local ok, message = applyHistoryAction(player, action, "redo")
		if not ok then
			pushHistoryState(player)
			return {
				Success = false,
				Message = message,
				State = buildHistoryStatePayload(player),
			}
		end
	end

	local affectedPartIds = buildCombinedAffectedPartIds(actions, "redo")
	local removedModelIds = buildCombinedRemovedModelIds(actions, "redo")
	local selectionPartIds = affectedPartIds
	local selectionPartStates = buildLivePartStatesFromPartIds(selectionPartIds)
	local historyFreezeToken = nil

	if isPlayerRunning(player) then
		local freezeModelIds = collectHistoryFreezeModelIds(player, affectedPartIds)
		if next(freezeModelIds) ~= nil then
			selectionPartIds = buildPartIdsFromModelIdSet(freezeModelIds)
			selectionPartStates = buildLivePartStatesFromPartIds(selectionPartIds)
			historyFreezeToken = beginHistoryFreezeLeaseForModelIds(player, freezeModelIds)
		end
	end

	state.Cursor += stepSize
	pushHistoryState(player)

	return {
		Success = true,
		State = buildHistoryStatePayload(player),
		EditMode = isPlayerRunning(player) and "Running" or "Normal",
		AffectedPartIds = selectionPartIds,
		AffectedPartStates = selectionPartStates,
		AffectedModelPropertyStates = buildLiveModelPropertyStatesFromPartIds(selectionPartIds),
		RemovedModelIds = removedModelIds,
		HistoryFreezeToken = historyFreezeToken,
	}
end

Players.PlayerAdded:Connect(function(player)
	task.defer(function()
		pushHistoryState(player)
		pushRunMode(player, "Normal")
	end)
end)

Players.PlayerRemoving:Connect(function(player)
	ConstraintHoldHelpers.releaseDeferredByUserId(player.UserId)

	for _, model in ipairs(partsStatic:GetChildren()) do
		if model:IsA("Model") and getModelOwnerUserId(model) == player.UserId then
			local modelId = getBuildModelId(model)
			if modelId then
				while ConstraintHoldHelpers.ByModelId[modelId] do
					ConstraintHoldHelpers.releaseModelById(modelId)
				end
			end
		end
	end

	StateMaps.ActionHistoryByUserId[player.UserId] = nil
	StateMaps.RunStateByUserId[player.UserId] = nil
	StateMaps.HistoryFreezeLeaseByUserId[player.UserId] = nil
	StateMaps.SelectionHoldByUserId[player.UserId] = nil
end)




