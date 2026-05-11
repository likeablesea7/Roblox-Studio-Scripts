-- GridMenu-LocalScript: Handles grid move and rotate increments

local Players = game:GetService("Players")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local GridMenu = playerGui:WaitForChild("GridMenu")
local frameC = GridMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)

-- Textboxes
local moveBox = frameC:WaitForChild("Grid_Move")
local rotateBox = frameC:WaitForChild("Grid_Rotate")

-- Limits
local MIN_VALUE = 0.001
local MAX_VALUE = 100

-- Utility: round to 3 decimals
local function round3(value)
	return math.round(value * 1000) / 1000
end

-- Utility: validate textbox numeric input
local function validateInput(text, currentValue)

	local num = tonumber(text)

	if not num then
		return currentValue
	end

	if num < MIN_VALUE then
		num = MIN_VALUE
	elseif num > MAX_VALUE then
		num = MAX_VALUE
	end

	return round3(num)
end

-- Sync GUI with current values
local function refreshBoxes()
	moveBox.Text = string.format("%.3f", Manager_Central.Grid_Move)
	rotateBox.Text = string.format("%.3f", Manager_Central.Grid_Rotate)
end

-- Move increment handler
moveBox.FocusLost:Connect(function()

	local value = validateInput(moveBox.Text, Manager_Central.Grid_Move)

	Manager_Central.Grid_Move = value
	moveBox.Text = string.format("%.3f", value)

end)

-- Rotate increment handler
rotateBox.FocusLost:Connect(function()

	local value = validateInput(rotateBox.Text, Manager_Central.Grid_Rotate)

	Manager_Central.Grid_Rotate = value
	rotateBox.Text = string.format("%.3f", value)

end)

-- Initialize GUI with current values
refreshBoxes()