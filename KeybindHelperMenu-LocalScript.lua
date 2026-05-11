-- KeybindHelperMenu-LocalScript: Shows context-sensitive build keybind hints

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local KeybindHelperMenu = playerGui:WaitForChild("KeybindHelperMenu")
local frameC = KeybindHelperMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local keybindIndividualScaling = frameC:WaitForChild("Keybind_IndividualScaling")
local keybindAxialScaling = frameC:WaitForChild("Keybind_AxialScaling")
local keybindMultiSelect = frameC:WaitForChild("Keybind_MultiSelect")
local lastHoverDisabled = Manager_Central.HoverDisabled
local lastSelectedCount = #Manager_Central.SelectedParts
local lastRuntimeGizmoMode = Manager_Central.RuntimeGizmoMode

local function isControlKey(code: Enum.KeyCode)
	return code == Enum.KeyCode.LeftControl or code == Enum.KeyCode.RightControl
end

local function isAltKey(code: Enum.KeyCode)
	return code == Enum.KeyCode.LeftAlt or code == Enum.KeyCode.RightAlt
end

local function setIndividualScalingHeld(isHeld: boolean)
	if Manager_Central.IndividualScalingHeld == isHeld then
		return
	end

	Manager_Central.IndividualScalingHeld = isHeld
	Manager_Central.KeybindStateChanged:Fire("IndividualScalingHeld", isHeld)
end

local function setAxialScalingHeld(isHeld: boolean)
	if Manager_Central.AxialScalingHeld == isHeld then
		return
	end

	Manager_Central.AxialScalingHeld = isHeld
	Manager_Central.KeybindStateChanged:Fire("AxialScalingHeld", isHeld)
end

local function isControlHeld()
	return Manager_Central.IndividualScalingHeld
		or UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
		or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
end

local function refreshLabels()
	local individualAvailable =
		#Manager_Central.SelectedParts > 1
		and Manager_Central.RuntimeGizmoMode == "Scale"
	local axialAvailable =
		#Manager_Central.SelectedParts >= 1
		and Manager_Central.RuntimeGizmoMode == "Scale"
	local multiSelectAvailable =
		#Manager_Central.SelectedParts ~= 0
		and Manager_Central.HoverDisabled == false

	keybindIndividualScaling.Visible = individualAvailable
	keybindAxialScaling.Visible = axialAvailable
	keybindMultiSelect.Visible = multiSelectAvailable

	if individualAvailable and Manager_Central.IndividualScalingHeld then
		keybindIndividualScaling.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Toggled")
	else
		keybindIndividualScaling.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Normal")
	end

	if axialAvailable and Manager_Central.AxialScalingHeld then
		keybindAxialScaling.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Toggled")
	else
		keybindAxialScaling.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Normal")
	end

	if multiSelectAvailable and isControlHeld() then
		keybindMultiSelect.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Toggled")
	else
		keybindMultiSelect.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Normal")
	end
end

keybindIndividualScaling.Visible = false
keybindIndividualScaling.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Normal")
keybindAxialScaling.Visible = false
keybindAxialScaling.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Normal")
keybindMultiSelect.Visible = false
keybindMultiSelect.BackgroundColor3 = Utility_GUI_Visuals:GetColor("Normal")

Manager_Central.SelectionChanged.Event:Connect(refreshLabels)
Manager_Central.GizmoModeChanged.Event:Connect(refreshLabels)
Manager_Central.KeybindStateChanged.Event:Connect(refreshLabels)

UserInputService.InputBegan:Connect(function(input, gameProcessed)
	if gameProcessed then
		return
	end

	if isControlKey(input.KeyCode) then
		setIndividualScalingHeld(true)
	elseif isAltKey(input.KeyCode) then
		setAxialScalingHeld(true)
	end
end)

UserInputService.InputEnded:Connect(function(input)
	if isControlKey(input.KeyCode) then
		setIndividualScalingHeld(
			UserInputService:IsKeyDown(Enum.KeyCode.LeftControl)
			or UserInputService:IsKeyDown(Enum.KeyCode.RightControl)
		)
	elseif isAltKey(input.KeyCode) then
		setAxialScalingHeld(
			UserInputService:IsKeyDown(Enum.KeyCode.LeftAlt)
			or UserInputService:IsKeyDown(Enum.KeyCode.RightAlt)
		)
	end
end)

UserInputService.WindowFocusReleased:Connect(function()
	setIndividualScalingHeld(false)
	setAxialScalingHeld(false)
end)

RunService.RenderStepped:Connect(function()
	if lastHoverDisabled ~= Manager_Central.HoverDisabled
		or lastSelectedCount ~= #Manager_Central.SelectedParts
		or lastRuntimeGizmoMode ~= Manager_Central.RuntimeGizmoMode then
		lastHoverDisabled = Manager_Central.HoverDisabled
		lastSelectedCount = #Manager_Central.SelectedParts
		lastRuntimeGizmoMode = Manager_Central.RuntimeGizmoMode
		refreshLabels()
	end
end)

refreshLabels()
