-- UndoMenu-LocalScript: Handles undo/redo button state and shortcuts
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local UndoMenu = playerGui:WaitForChild("UndoMenu")
local frameC = UndoMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Tool_Selecting = require(game.ReplicatedStorage.Tool_Selecting)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local remotesFolder = game.ReplicatedStorage:WaitForChild("Remotes_Building")
local RequestHistoryState = remotesFolder:WaitForChild("RequestHistoryState")
local RequestUndo = remotesFolder:WaitForChild("RequestUndo")
local RequestRedo = remotesFolder:WaitForChild("RequestRedo")
local HistoryStateChanged = remotesFolder:WaitForChild("HistoryStateChanged")

local undoButton = frameC:WaitForChild("button_Undo")
local redoButton = frameC:WaitForChild("button_Redo")

local serverCanUndo = false
local serverCanRedo = false
local canUndo = nil
local canRedo = nil
local ctrlHeld = UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
	or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
local zHeld = false
local xHeld = false

local function refreshButtonState()
	local nextCanUndo = serverCanUndo or Tool_Selecting.HasPendingActiveChanges()
	local nextCanRedo = serverCanRedo or Tool_Selecting.HasPendingActiveRedoChanges()

	if nextCanUndo ~= canUndo then
		canUndo = nextCanUndo
		Utility_GUI_Visuals:SetDisabled(undoButton, not canUndo)
	end

	if nextCanRedo ~= canRedo then
		canRedo = nextCanRedo
		Utility_GUI_Visuals:SetDisabled(redoButton, not canRedo)
	end
end

local function applyHistoryState(state)
	if type(state) ~= "table" then
		return
	end

	serverCanUndo = state.CanUndo == true
	serverCanRedo = state.CanRedo == true
	refreshButtonState()
end

local function clearPreviewIfNeeded()
	if Manager_Central.CurrentlyToggled ~= nil or Manager_Central.CurrentGhost then
		Tool_Selecting.CancelPreviewWithoutLatestReselect()
	end
end


local function prepareRedo()
	clearPreviewIfNeeded()

	if Manager_Central.ActiveParts or next(Manager_Central.ActiveClones) ~= nil then
		Tool_Selecting.ClearActiveSelectionWithoutConfirm()
	end

	return true
end

local function runHistoryAction(remote: RemoteFunction, button: TextButton, actionName: string)
	local ok, response = pcall(function()
		return remote:InvokeServer()
	end)

	if not ok then
		warn(string.format("[UndoMenu] %s request failed: %s", actionName, tostring(response)))
		return false
	end

	if response and response.State then
		applyHistoryState(response.State)
	end

	if not response or response.Success ~= true then
		warn(string.format(
			"[UndoMenu] %s rejected: %s",
			actionName,
			tostring(response and response.Message or "No response")
		))
		return false
	end

	Tool_Selecting.SelectStaticPartsByIds(
		response.AffectedPartIds or {},
		response.AffectedPartStates or {},
		response.RemovedModelIds or {},
		{
			HistoryFreezeToken = response.HistoryFreezeToken,
			AffectedModelPropertyStates = response.AffectedModelPropertyStates,
		}
	)
	Utility_GUI_Visuals:Flash(button)
	refreshButtonState()
	return true
end

local function runUndo()
	if not canUndo and not Tool_Selecting.HasPendingActiveChanges() then
		return
	end

	clearPreviewIfNeeded()
	if Tool_Selecting.TryUndoActiveChanges() then
		Utility_GUI_Visuals:Flash(undoButton)
		refreshButtonState()
		return
	end

	if Manager_Central.ActiveParts or next(Manager_Central.ActiveClones) ~= nil then
		Tool_Selecting.ClearActiveSelectionWithoutConfirm()
	end

	runHistoryAction(RequestUndo, undoButton, "Undo")
end

local function runRedo()
	if not canRedo then
		return
	end

	clearPreviewIfNeeded()
	if Tool_Selecting.TryRedoActiveChanges() then
		Utility_GUI_Visuals:Flash(redoButton)
		refreshButtonState()
		return
	end

	if not prepareRedo() then
		return
	end

	runHistoryAction(RequestRedo, redoButton, "Redo")
end

Utility_GUI_Visuals:ApplyHover(undoButton)
Utility_GUI_Visuals:ApplyHover(redoButton)
refreshButtonState()

undoButton.Activated:Connect(runUndo)
redoButton.Activated:Connect(runRedo)

HistoryStateChanged.OnClientEvent:Connect(function(state)
	applyHistoryState(state)
end)

Manager_Central.SelectionChanged.Event:Connect(function()
	refreshButtonState()
end)

task.spawn(function()
	while true do
		task.wait(0.05)

		if Manager_Central.ActiveParts or next(Manager_Central.ActiveClones) ~= nil then
			refreshButtonState()
		end
	end
end)

task.defer(function()
	local ok, response = pcall(function()
		return RequestHistoryState:InvokeServer()
	end)

	if not ok then
		warn("[UndoMenu] Failed to fetch initial history state:", response)
		return
	end

	if response and response.Success and response.State then
		applyHistoryState(response.State)
	end
end)

UserInputService.InputBegan:Connect(function(input)
	if input.UserInputType ~= Enum.UserInputType.Keyboard then
		return
	end

	if input.KeyCode == Enum.KeyCode.LeftControl or input.KeyCode == Enum.KeyCode.RightControl then
		ctrlHeld = true
		return
	end

	local isUndoKey = input.KeyCode == Enum.KeyCode.Z
	local isRedoKey = input.KeyCode == Enum.KeyCode.X
	if not isUndoKey and not isRedoKey then
		return
	end

	if (isUndoKey and zHeld) or (isRedoKey and xHeld) then
		return
	end

	if isUndoKey then
		zHeld = true
	else
		xHeld = true
	end

	local modifierControlDown = false
	pcall(function()
		modifierControlDown = input:IsModifierKeyDown(Enum.ModifierKey.Ctrl)
	end)

	local controlDown = modifierControlDown
		or ctrlHeld
		or UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)

	if UserInputService:GetFocusedTextBox() or not controlDown then
		return
	end

	if isRedoKey then
		runRedo()
	else
		runUndo()
	end
end)

UserInputService.InputEnded:Connect(function(input)
	if input.UserInputType ~= Enum.UserInputType.Keyboard then
		return
	end

	if input.KeyCode == Enum.KeyCode.LeftControl or input.KeyCode == Enum.KeyCode.RightControl then
		ctrlHeld = false
	elseif input.KeyCode == Enum.KeyCode.Z then
		zHeld = false
	elseif input.KeyCode == Enum.KeyCode.X then
		xHeld = false
	end
end)
