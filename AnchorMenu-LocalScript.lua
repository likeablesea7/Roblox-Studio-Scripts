-- AnchorMenu-LocalScript: Handles the placement anchor-intent toggle
local Players = game:GetService("Players")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local AnchorMenu = playerGui:WaitForChild("AnchorMenu")
local frameC = AnchorMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local anchorButton = frameC:WaitForChild("button_Anchor")

local function applyAutoAnchorState(isEnabled: boolean)
	Manager_Central.AutoAnchor = isEnabled
	Utility_GUI_Visuals:SetToggled(anchorButton, isEnabled)
	Manager_Central.AutoAnchorChanged:Fire(isEnabled)
end

Utility_GUI_Visuals:ApplyHover(anchorButton)
applyAutoAnchorState(true)

anchorButton.Activated:Connect(function()
	applyAutoAnchorState(not Manager_Central.AutoAnchor)
	Utility_GUI_Visuals:Flash(anchorButton)
end)

Manager_Central.AutoAnchorChanged.Event:Connect(function(isEnabled)
	if type(isEnabled) ~= "boolean" then
		return
	end

	if Manager_Central.AutoAnchor ~= isEnabled then
		Manager_Central.AutoAnchor = isEnabled
	end

	Utility_GUI_Visuals:SetToggled(anchorButton, isEnabled)
end)
