-- DeleteMenu-LocalScript: Handles delete button state, click, and shortcut
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local DeleteMenu = playerGui:WaitForChild("DeleteMenu")
local frameC = DeleteMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Tool_Selecting = require(game.ReplicatedStorage.Tool_Selecting)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local deleteButton = frameC:WaitForChild("button_Delete")

local operationInFlight = false
local canDelete = nil

local function hasActiveClones()
	return next(Manager_Central.ActiveClones) ~= nil
end

local function refreshButtonState()
	local nextCanDelete = hasActiveClones() and not operationInFlight
	if nextCanDelete == canDelete then
		return
	end

	canDelete = nextCanDelete
	Utility_GUI_Visuals:SetDisabled(deleteButton, not canDelete)
end

local function runDelete()
	if not canDelete or UserInputService:GetFocusedTextBox() then
		return false
	end

	operationInFlight = true
	refreshButtonState()

	local success = Tool_Selecting.DeleteActiveSelection() == true

	operationInFlight = false
	refreshButtonState()

	if success then
		Utility_GUI_Visuals:Flash(deleteButton)
	end

	return success
end

Utility_GUI_Visuals:ApplyHover(deleteButton)
refreshButtonState()

deleteButton.Activated:Connect(runDelete)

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

	if input.KeyCode == Enum.KeyCode.Delete or input.KeyCode == Enum.KeyCode.Backspace then
		runDelete()
	end
end)
