-- G/LMenu-LocalScript: Handles Global/Local orientation toggle
local Players = game:GetService("Players")
local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local GLMenu = playerGui:WaitForChild("G/LMenu")
local frameC = GLMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

-- Get buttons
local globalButton = frameC:WaitForChild("Orientation_Global")
local localButton = frameC:WaitForChild("Orientation_Local")

-- Set default: Global ON, Local OFF
Utility_GUI_Visuals:SetToggled(globalButton, true)
Utility_GUI_Visuals:SetToggled(localButton, false)

-- Apply hover to both
Utility_GUI_Visuals:ApplyHover(globalButton)
Utility_GUI_Visuals:ApplyHover(localButton)

-- Global button click (switch to Global)
globalButton.Activated:Connect(function()
	Utility_GUI_Visuals:SetToggled(globalButton, true)
	Utility_GUI_Visuals:SetToggled(localButton, false)

	Manager_Central.Orientation = "Global"

	-- Clear custom orientation history
	Manager_Central.LatestOrientationHistory = nil

	Manager_Central.OrientationChanged:Fire("Global")
end)

-- Local button click (switch to Local)
localButton.Activated:Connect(function()
	Utility_GUI_Visuals:SetToggled(localButton, true)
	Utility_GUI_Visuals:SetToggled(globalButton, false)
	Manager_Central.Orientation = "Local"
	Manager_Central.OrientationChanged:Fire("Local")
end)