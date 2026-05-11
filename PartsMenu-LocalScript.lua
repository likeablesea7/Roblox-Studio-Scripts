-- PartsMenu-LocalScript: Rule-based toggle logic with CurrentlyToggled
local Players = game:GetService("Players")
local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local PartsMenu = playerGui:WaitForChild("PartsMenu")
local frameC = PartsMenu:WaitForChild("C")

local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local function getDirectChildBaseParts(model: Model)
	local parts = {}
	if not model then
		return parts
	end

	for _, child in ipairs(model:GetChildren()) do
		if child:IsA("BasePart") then
			table.insert(parts, child)
		end
	end

	return parts
end

for _, button in ipairs(frameC:GetChildren()) do
	if button:IsA("TextButton") then
		local partType = button.Name:match("^button_(.+)$")
		if not partType then
			continue
		end

		Utility_GUI_Visuals:ApplyHover(button)

		button.Activated:Connect(function()
			if Manager_Central.ActiveParts then
				return
			end

			local partType = button.Name:match("^button_(.+)$")
			if not partType then
				return
			end

			local currentlyToggled = Manager_Central.CurrentlyToggled

			if currentlyToggled and partType == currentlyToggled then
				Utility_GUI_Visuals:SetToggled(button, false)
				Manager_Central.CurrentlyToggled = nil
				print("[PartsMenu] Toggled off:", partType)

				if not Manager_Central.SuppressLatestAutoSelect and Manager_Central.LatestSelected then
					Manager_Central.SelectedParts = getDirectChildBaseParts(Manager_Central.LatestSelected)
					if #Manager_Central.SelectedParts > 0 then
						if not table.find(Manager_Central.SelectedParts, Manager_Central.LatestSelectedPart) then
							Manager_Central.LatestSelectedPart = Manager_Central.SelectedParts[1]
						end
						Manager_Central.SelectionChanged:Fire()
						print("- [Selection] Latest Model Parts Selected")
					end
				end

				Manager_Central.SuppressLatestAutoSelect = false
			elseif currentlyToggled == nil then
				Utility_GUI_Visuals:SetToggled(button, true)
				Manager_Central.CurrentlyToggled = partType
				print("[PartsMenu] Toggled:", partType)
			else
				for _, other in ipairs(frameC:GetChildren()) do
					if other:IsA("TextButton") then
						Utility_GUI_Visuals:SetToggled(other, false)
					end
				end
				Utility_GUI_Visuals:SetToggled(button, true)
				Manager_Central.CurrentlyToggled = partType
				print("[PartsMenu] Swapped to:", partType)
			end
		end)
	end
end

Manager_Central.PreviewToggled.Event:Connect(function(partType)
	if partType == nil then
		for _, button in ipairs(frameC:GetChildren()) do
			if button:IsA("TextButton") then
				Utility_GUI_Visuals:SetToggled(button, false)
			end
		end
		Manager_Central.CurrentlyToggled = nil
	end
end)
