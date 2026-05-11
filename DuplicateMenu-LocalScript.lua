-- DuplicateMenu-LocalScript: Handles duplicate button state, click, and shortcut
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local DuplicateMenu = playerGui:WaitForChild("DuplicateMenu")
local frameC = DuplicateMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Tool_Selecting = require(game.ReplicatedStorage.Tool_Selecting)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local duplicateButton = frameC:WaitForChild("button_Duplicate")

local operationInFlight = false
local canDuplicate = nil

local function hasActiveClones()
	return next(Manager_Central.ActiveClones) ~= nil
end

local function refreshButtonState()
	local nextCanDuplicate = hasActiveClones() and not operationInFlight
	if nextCanDuplicate == canDuplicate then
		return
	end

	canDuplicate = nextCanDuplicate
	Utility_GUI_Visuals:SetDisabled(duplicateButton, not canDuplicate)
end

local function runDuplicate()
	if not canDuplicate or UserInputService:GetFocusedTextBox() then
		return false
	end

	operationInFlight = true
	refreshButtonState()

	local success = Tool_Selecting.DuplicateActiveSelection() == true

	operationInFlight = false
	refreshButtonState()

	if success then
		Utility_GUI_Visuals:Flash(duplicateButton)
	end

	return success
end

Utility_GUI_Visuals:ApplyHover(duplicateButton)
refreshButtonState()

duplicateButton.Activated:Connect(runDuplicate)

Manager_Central.SelectionChanged.Event:Connect(function()
	refreshButtonState()
end)

UserInputService.InputBegan:Connect(function(input, gameProcessed)
	if gameProcessed or UserInputService:GetFocusedTextBox() then
		return
	end

	if input.UserInputType ~= Enum.UserInputType.Keyboard then
		return
	end

	if input.KeyCode ~= Enum.KeyCode.C then
		return
	end

	local controlHeld = UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)

	if controlHeld then
		runDuplicate()
	end
end)
