-- GizmoMenu-LocalScript: Handles Move / Scale / Rotate gizmo selection

local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local GizmoMenu = playerGui:WaitForChild("GizmoMenu")
local frameC = GizmoMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

-- Buttons
local moveButton = frameC:WaitForChild("Gizmo_Move")
local scaleButton = frameC:WaitForChild("Gizmo_Scale")
local rotateButton = frameC:WaitForChild("Gizmo_Rotate")

-- Apply hover styling
Utility_GUI_Visuals:ApplyHover(moveButton)
Utility_GUI_Visuals:ApplyHover(scaleButton)
Utility_GUI_Visuals:ApplyHover(rotateButton)

-- Helper to set active mode
local function SetMode(mode)

	-- Prevent redundant toggle
	if Manager_Central.GizmoMode == mode then
		return
	end

	Manager_Central.GizmoMode = mode

	-- Update GUI visuals
	Utility_GUI_Visuals:SetToggled(moveButton, mode == "Move")
	Utility_GUI_Visuals:SetToggled(scaleButton, mode == "Scale")
	Utility_GUI_Visuals:SetToggled(rotateButton, mode == "Rotate")

end

-- Default state on game run
SetMode("Move")

-- Button bindings
moveButton.Activated:Connect(function()
	SetMode("Move")
end)

scaleButton.Activated:Connect(function()
	SetMode("Scale")
end)

rotateButton.Activated:Connect(function()
	SetMode("Rotate")
end)

-- Keybind handling
UserInputService.InputBegan:Connect(function(input, gameProcessed)

	if gameProcessed then return end

	if input.KeyCode == Enum.KeyCode.One then
		SetMode("Move")

	elseif input.KeyCode == Enum.KeyCode.Two then
		SetMode("Scale")

	elseif input.KeyCode == Enum.KeyCode.Three then
		SetMode("Rotate")
	end

end)