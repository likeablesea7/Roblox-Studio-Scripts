-- RunMenu-LocalScript: Handles Normal/Running edit-mode transitions
local CollectionService = game:GetService("CollectionService")
local Players = game:GetService("Players")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local RunMenu = playerGui:WaitForChild("RunMenu")
local frameC = RunMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Tool_Selecting = require(game.ReplicatedStorage.Tool_Selecting)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local remotesFolder = game.ReplicatedStorage:WaitForChild("Remotes_Building")
local RequestHistoryState = remotesFolder:WaitForChild("RequestHistoryState")
local RequestSetRunMode = remotesFolder:WaitForChild("RequestSetRunMode")
local RunModeChanged = remotesFolder:WaitForChild("RunModeChanged")

local runButton = frameC:WaitForChild("button_Run")

local TAG_IGNORE = "BuildingToolIgnore"
local operationInFlight = false
local localRunIgnoredParts = {}

local function isOwnedBuildModel(model: Instance)
	return model
		and model:IsA("Model")
		and model.Parent == workspace.Parts_Static
		and model:GetAttribute("PlacedByUserId") == player.UserId
end

local function isRunningIgnoredPart(part: Instance)
	return part
		and part:IsA("BasePart")
		and part:GetAttribute("BuildRunSessionUserAnchored") == false
		and part:GetAttribute("BuildRunDeferred") ~= true
end

local function clearLocalRunIgnoreTags()
	for part in pairs(localRunIgnoredParts) do
		localRunIgnoredParts[part] = nil
		if part and part.Parent ~= nil then
			CollectionService:RemoveTag(part, TAG_IGNORE)
		end
	end
end

local function applyLocalRunIgnoreTags()
	clearLocalRunIgnoreTags()

	Manager_Central.LatestSelected = nil
	Manager_Central.LatestSelectedPart = nil
	Manager_Central.LatestOrientationHistory = nil

	for _, model in ipairs(workspace.Parts_Static:GetChildren()) do
		if isOwnedBuildModel(model) then
			for _, child in ipairs(model:GetChildren()) do
				if isRunningIgnoredPart(child) then
					localRunIgnoredParts[child] = true
					CollectionService:AddTag(child, TAG_IGNORE)
				end
			end
		end
	end

	Manager_Central.SelectionChanged:Fire("Running ignored parts refreshed")
end

local function applyLocalRunMode(mode: string)
	if mode == "Running" then
		if Manager_Central.ActiveParts or next(Manager_Central.ActiveClones) ~= nil then
			Tool_Selecting.ClearActiveSelectionWithoutConfirm()
		end
		applyLocalRunIgnoreTags()
		task.defer(applyLocalRunIgnoreTags)
		task.delay(0.15, applyLocalRunIgnoreTags)
	else
		clearLocalRunIgnoreTags()
	end
end

local function applyEditMode(mode: string)
	local resolvedMode = mode == "Running" and "Running" or "Normal"
	local changed = Manager_Central.EditMode ~= resolvedMode

	Manager_Central.EditMode = resolvedMode
	runButton.Text = resolvedMode == "Running" and "Stop" or "Run"
	Utility_GUI_Visuals:SetToggled(runButton, resolvedMode == "Running")

	if changed then
		applyLocalRunMode(resolvedMode)
		Manager_Central.EditModeChanged:Fire(resolvedMode)
	end
end

local function refreshButtonState()
	Utility_GUI_Visuals:SetDisabled(runButton, operationInFlight)
end

local function clearPreviewIfNeeded()
	if Manager_Central.CurrentlyToggled ~= nil or Manager_Central.CurrentGhost then
		Tool_Selecting.CancelPreviewWithoutLatestReselect()
	end
end

local function prepareRunStart()
	clearPreviewIfNeeded()

	if Manager_Central.ActiveParts or next(Manager_Central.ActiveClones) ~= nil then
		Tool_Selecting.ClearActiveSelectionWithoutConfirm()
	end
end

local function prepareRunStop()
	clearPreviewIfNeeded()

	if Manager_Central.ActiveParts or next(Manager_Central.ActiveClones) ~= nil then
		Tool_Selecting.ClearActiveSelectionWithoutConfirm()
	end
end

local function requestRunMode(mode: string)
	operationInFlight = true
	refreshButtonState()

	local ok, response = pcall(function()
		return RequestSetRunMode:InvokeServer(mode)
	end)

	operationInFlight = false
	refreshButtonState()

	if not ok then
		warn("[RunMenu] Run mode request failed:", response)
		return false
	end

	if response and response.EditMode then
		applyEditMode(response.EditMode)
	end

	if not response or response.Success ~= true then
		warn("[RunMenu] Run mode rejected:", response and response.Message or "No response")
		return false
	end

	Utility_GUI_Visuals:Flash(runButton)
	return true
end

Utility_GUI_Visuals:ApplyHover(runButton)
applyEditMode("Normal")
refreshButtonState()

runButton.Activated:Connect(function()
	if operationInFlight then
		return
	end

	if Manager_Central.EditMode == "Running" then
		prepareRunStop()
		requestRunMode("Normal")
	else
		prepareRunStart()
		requestRunMode("Running")
	end
end)

RunModeChanged.OnClientEvent:Connect(function(mode)
	applyEditMode(mode)
end)

task.defer(function()
	local ok, response = pcall(function()
		return RequestHistoryState:InvokeServer()
	end)

	if not ok then
		warn("[RunMenu] Failed to fetch initial mode state:", response)
		return
	end

	if response and response.Success and response.EditMode then
		applyEditMode(response.EditMode)
	end
end)