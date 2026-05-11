-- PropertiesMenu-LocalScript: Handles property tabs and live property editing for selected active parts

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")

local player = Players.LocalPlayer
local playerGui = player:WaitForChild("PlayerGui")

local PropertiesMenu = playerGui:WaitForChild("PropertiesMenu")
local frameC = PropertiesMenu:WaitForChild("C")
local frameTabs = frameC:WaitForChild("C_Tabs")

local BuildPropertyRegistry = require(game.ReplicatedStorage.BuildPropertyRegistry)
local Manager_Central = require(game.ReplicatedStorage.Manager_Central)
local Utility_GUI_Visuals = require(game.ReplicatedStorage.Utility_GUI_Visuals)

local buttonAnchoredTrue = frameC
	:WaitForChild("C_Properties_Base")
	:WaitForChild("C_Anchored")
	:WaitForChild("Boolean_True")
local buttonAnchoredFalse = frameC
	:WaitForChild("C_Properties_Base")
	:WaitForChild("C_Anchored")
	:WaitForChild("Boolean_False")
local textBoxSpringFreeLength = frameC
	:WaitForChild("C_Properties_Spring")
	:WaitForChild("C_FreeLength")
	:WaitForChild("Value_Number")
local textBoxMotorAngularVelocity = frameC
	:WaitForChild("C_Properties_Motor")
	:WaitForChild("C_AngularVelocity")
	:WaitForChild("Value_Number")

local function getActiveClonePart(activeClone: Model)
	if not activeClone then
		return nil
	end

	if activeClone.PrimaryPart and activeClone.PrimaryPart.Parent == activeClone then
		return activeClone.PrimaryPart
	end

	for _, child in ipairs(activeClone:GetChildren()) do
		if child:IsA("BasePart") then
			return child
		end
	end

	return nil
end

local function formatNumberValue(value: number)
	if math.abs(value - math.round(value)) < 0.000001 then
		return tostring(math.round(value))
	end

	local formatted = string.format("%.4f", value)
	formatted = formatted:gsub("0+$", ""):gsub("%.$", "")
	return formatted
end

local function getPartRefreshIdentity(part: BasePart?)
	local partId = part and part:GetAttribute("BuildPartId")
	if type(partId) == "string" and partId ~= "" then
		return partId
	end

	return tostring(part or "")
end
local TabDefinitions = {}
local TabOrder = BuildPropertyRegistry.TabOrder
local PropertyDefinitions = BuildPropertyRegistry.Properties

for _, tabId in ipairs(TabOrder) do
	local tabDefinition = BuildPropertyRegistry.getTabDefinition(tabId)
	TabDefinitions[tabId] = {
		Id = tabId,
		Button = frameTabs:WaitForChild(tabDefinition.ButtonName),
		Content = frameC:WaitForChild(tabDefinition.ContentName),
		PropertyIds = tabDefinition.PropertyIds,
	}
end

local propertyControls = {
	BaseAnchored = {
		Kind = "Boolean",
		TrueButton = buttonAnchoredTrue,
		FalseButton = buttonAnchoredFalse,
	},
	SpringFreeLength = {
		Kind = "Number",
		TextBox = textBoxSpringFreeLength,
	},
	MotorAngularVelocity = {
		Kind = "Number",
		TextBox = textBoxMotorAngularVelocity,
	},
}

local rememberedSourcePartByTabId = {}
local editingTextBoxes = {}
local currentTabId = nil
local lastRefreshKey = nil

local function getLatestSelectedStaticPart()
	if Manager_Central.LatestSelectedPart
		and table.find(Manager_Central.SelectedParts, Manager_Central.LatestSelectedPart) then
		return Manager_Central.LatestSelectedPart
	end

	return Manager_Central.SelectedParts[1]
end

local function coercePropertyValue(propertyId: string, rawValue)
	return BuildPropertyRegistry.coercePropertyValue(propertyId, rawValue)
end

local function partSupportsProperty(staticPart: BasePart?, propertyId: string)
	return BuildPropertyRegistry.partSupportsProperty(staticPart, propertyId)
end

local function selectionSupportsTab(tabId: string)
	return BuildPropertyRegistry.selectionSupportsTab(Manager_Central.SelectedParts, tabId)
end

local function getStaticPartPropertyValue(staticPart: BasePart?, propertyId: string)
	return BuildPropertyRegistry.getStaticPartPropertyValue(staticPart, propertyId)
end

local function getActivePartPropertyValue(activePart: BasePart?, fallbackStaticPart: BasePart?, propertyId: string)
	return BuildPropertyRegistry.getActivePartPropertyValue(activePart, fallbackStaticPart, propertyId)
end

local function setActivePartPropertyValue(activePart: BasePart?, propertyId: string, value)
	return BuildPropertyRegistry.setActivePartPropertyValue(activePart, propertyId, value)
end

local function getTabSourceStaticPart(tabId: string)
	local latestSelectedPart = getLatestSelectedStaticPart()
	if latestSelectedPart then
		for _, propertyId in ipairs(TabDefinitions[tabId].PropertyIds or {}) do
			if partSupportsProperty(latestSelectedPart, propertyId) then
				rememberedSourcePartByTabId[tabId] = latestSelectedPart
				return latestSelectedPart
			end
		end
	end

	local rememberedPart = rememberedSourcePartByTabId[tabId]
	if rememberedPart and table.find(Manager_Central.SelectedParts, rememberedPart) then
		for _, propertyId in ipairs(TabDefinitions[tabId].PropertyIds or {}) do
			if partSupportsProperty(rememberedPart, propertyId) then
				return rememberedPart
			end
		end
	end

	for _, staticPart in ipairs(Manager_Central.SelectedParts) do
		for _, propertyId in ipairs(TabDefinitions[tabId].PropertyIds or {}) do
			if partSupportsProperty(staticPart, propertyId) then
				rememberedSourcePartByTabId[tabId] = staticPart
				return staticPart
			end
		end
	end

	rememberedSourcePartByTabId[tabId] = nil
	return nil
end

local function getPropertySourceParts(propertyId: string)
	local propertyDefinition = PropertyDefinitions[propertyId]
	local staticPart = propertyDefinition and getTabSourceStaticPart(propertyDefinition.TabId)
	if not staticPart then
		return nil, nil
	end

	local activeClone = Manager_Central.ActiveClones[staticPart]
	local activePart = activeClone and getActiveClonePart(activeClone)
	return activePart or staticPart, staticPart
end

local function applySelectedPropertyValue(propertyId: string, value)
	local coercedValue = coercePropertyValue(propertyId, value)
	if coercedValue == nil then
		return false
	end

	local didChange = false

	for _, staticPart in ipairs(Manager_Central.SelectedParts) do
		if partSupportsProperty(staticPart, propertyId) then
			local activeClone = Manager_Central.ActiveClones[staticPart]
			local activePart = activeClone and getActiveClonePart(activeClone)

			if activePart then
				local currentValue = getActivePartPropertyValue(activePart, staticPart, propertyId)
				if currentValue ~= coercedValue then
					setActivePartPropertyValue(activePart, propertyId, coercedValue)
					didChange = true
				end
			end
		end
	end

	if didChange then
		Manager_Central.PropertiesChanged:Fire(propertyId, coercedValue)
	end

	return didChange
end

local function refreshBooleanProperty(propertyId: string)
	local propertyDefinition = PropertyDefinitions[propertyId]
	local controls = propertyControls[propertyId]
	local sourcePart, fallbackPart = getPropertySourceParts(propertyId)
	local tabVisible = propertyDefinition
		and currentTabId == propertyDefinition.TabId
		and selectionSupportsTab(propertyDefinition.TabId)
	local value = getActivePartPropertyValue(sourcePart, fallbackPart, propertyId)

	Utility_GUI_Visuals:SetToggled(controls.TrueButton, tabVisible and value == true)
	Utility_GUI_Visuals:SetToggled(controls.FalseButton, tabVisible and value == false)
end

local function refreshNumberProperty(propertyId: string)
	local propertyDefinition = PropertyDefinitions[propertyId]
	local controls = propertyControls[propertyId]
	if editingTextBoxes[controls.TextBox] then
		return
	end

	local sourcePart, fallbackPart = getPropertySourceParts(propertyId)
	local tabVisible = propertyDefinition
		and currentTabId == propertyDefinition.TabId
		and selectionSupportsTab(propertyDefinition.TabId)
	local value = getActivePartPropertyValue(sourcePart, fallbackPart, propertyId)

	if tabVisible and value ~= nil then
		controls.TextBox.Text = formatNumberValue(value)
	else
		controls.TextBox.Text = ""
	end
end

local function refreshPropertyControls()
	refreshBooleanProperty("BaseAnchored")
	refreshNumberProperty("SpringFreeLength")
	refreshNumberProperty("MotorAngularVelocity")
end

local function refreshTabVisuals()
	for _, tabId in ipairs(TabOrder) do
		local tabData = TabDefinitions[tabId]
		local isVisible = selectionSupportsTab(tabId)
		local isToggled = currentTabId == tabId and isVisible

		tabData.Button.Visible = isVisible
		Utility_GUI_Visuals:SetToggled(tabData.Button, isToggled)
		tabData.Content.Visible = isToggled
	end

	refreshPropertyControls()
end

local function setCurrentTab(nextTabId: string)
	if currentTabId == nextTabId then
		currentTabId = nil
	else
		currentTabId = nextTabId
	end

	refreshTabVisuals()
end

for _, tabId in ipairs(TabOrder) do
	local tabData = TabDefinitions[tabId]
	Utility_GUI_Visuals:ApplyHover(tabData.Button)
	tabData.Button.Visible = false
	tabData.Content.Visible = false

	tabData.Button.Activated:Connect(function()
		if not tabData.Button.Visible then
			return
		end

		setCurrentTab(tabId)
	end)
end

for _, propertyId in ipairs({"BaseAnchored"}) do
	local controls = propertyControls[propertyId]
	Utility_GUI_Visuals:ApplyHover(controls.TrueButton)
	Utility_GUI_Visuals:ApplyHover(controls.FalseButton)
	Utility_GUI_Visuals:SetToggled(controls.TrueButton, false)
	Utility_GUI_Visuals:SetToggled(controls.FalseButton, false)
end

propertyControls.BaseAnchored.TrueButton.Activated:Connect(function()
	if currentTabId == "Base" and selectionSupportsTab("Base") then
		applySelectedPropertyValue("BaseAnchored", true)
		refreshPropertyControls()
	end
end)

propertyControls.BaseAnchored.FalseButton.Activated:Connect(function()
	if currentTabId == "Base" and selectionSupportsTab("Base") then
		applySelectedPropertyValue("BaseAnchored", false)
		refreshPropertyControls()
	end
end)

local function bindNumberPropertyTextBox(propertyId: string)
	local controls = propertyControls[propertyId]
	local textBox = controls.TextBox

	textBox.Text = ""

	textBox.Focused:Connect(function()
		editingTextBoxes[textBox] = true
	end)

	textBox.FocusLost:Connect(function()
		editingTextBoxes[textBox] = nil

		local rawValue = tonumber(textBox.Text)
		if rawValue == nil then
			refreshNumberProperty(propertyId)
			return
		end

		local coercedValue = coercePropertyValue(propertyId, rawValue)
		if coercedValue == nil then
			refreshNumberProperty(propertyId)
			return
		end

		applySelectedPropertyValue(propertyId, coercedValue)
		refreshNumberProperty(propertyId)
	end)
end

bindNumberPropertyTextBox("SpringFreeLength")
bindNumberPropertyTextBox("MotorAngularVelocity")

local function buildRefreshKey()
	local keyParts = {
		tostring(currentTabId),
		tostring(#Manager_Central.SelectedParts),
	}

	for _, tabId in ipairs(TabOrder) do
		local sourceStaticPart = getTabSourceStaticPart(tabId)
		table.insert(keyParts, tabId)
		table.insert(keyParts, tostring(selectionSupportsTab(tabId)))
		table.insert(keyParts, getPartRefreshIdentity(sourceStaticPart))

		for _, propertyId in ipairs(TabDefinitions[tabId].PropertyIds or {}) do
			local sourcePart, fallbackPart = getPropertySourceParts(propertyId)
			local value = getActivePartPropertyValue(sourcePart, fallbackPart, propertyId)
			table.insert(keyParts, propertyId)
			table.insert(keyParts, tostring(value))
		end
	end

	return table.concat(keyParts, "|")
end

local function refreshMenu()
	local refreshKey = buildRefreshKey()
	if lastRefreshKey == refreshKey then
		return
	end

	lastRefreshKey = refreshKey
	refreshTabVisuals()
end

Manager_Central.SelectionChanged.Event:Connect(refreshMenu)
Manager_Central.PropertiesChanged.Event:Connect(refreshMenu)
UserInputService.TextBoxFocused:Connect(refreshMenu)
UserInputService.TextBoxFocusReleased:Connect(refreshMenu)
RunService.RenderStepped:Connect(refreshMenu)

refreshMenu()
