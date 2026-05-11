-- Utility_GUI_Visuals: Shared styling functions for all buttons
local TweenService = game:GetService("TweenService")
local Utility_GUI_Visuals = {}

-- Styling colors
local COLORS = {
	Normal = Color3.fromRGB(255, 255, 255),
	Hover = Color3.fromRGB(200, 200, 200),  -- Light grey
	Disabled = Color3.fromRGB(190, 190, 190), -- Slightly darker than hover
	Flash = Color3.fromRGB(200, 180, 255),
	Toggled = Color3.fromRGB(200, 180, 255), -- Light purple
}

local TWEEN_INFO = TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
local activeTweens = {}
local flashTokens = {}

local function cancelActiveTween(button: TextButton)
	local tween = activeTweens[button]
	if tween then
		tween:Cancel()
		activeTweens[button] = nil
	end
end

local function getVisualColor(button: TextButton)
	if button:GetAttribute("IsFlashing") then
		return COLORS.Flash
	end

	if button:GetAttribute("IsDisabled") then
		return COLORS.Disabled
	end

	if button:GetAttribute("IsHovering") then
		return COLORS.Hover
	end

	if button:GetAttribute("IsToggled") then
		return COLORS.Toggled
	end

	return COLORS.Normal
end

local function applyVisualState(button: TextButton, instant: boolean?)
	if not button or not button.Parent then
		return
	end

	local targetColor = getVisualColor(button)

	cancelActiveTween(button)

	if instant then
		button.BackgroundColor3 = targetColor
		return
	end

	local tween = TweenService:Create(button, TWEEN_INFO, {BackgroundColor3 = targetColor})
	activeTweens[button] = tween

	tween.Completed:Connect(function()
		if activeTweens[button] == tween then
			activeTweens[button] = nil
		end
	end)

	tween:Play()
end

-- Apply hover effect to a button
function Utility_GUI_Visuals:ApplyHover(button: TextButton)
	button.AutoButtonColor = false
	button:SetAttribute("IsHovering", false)
	button:SetAttribute("IsFlashing", false)

	applyVisualState(button, true)

	button.MouseEnter:Connect(function()
		button:SetAttribute("IsHovering", true)
		applyVisualState(button)
	end)

	button.MouseLeave:Connect(function()
		button:SetAttribute("IsHovering", false)
		applyVisualState(button)
	end)

	button.Destroying:Connect(function()
		cancelActiveTween(button)
		flashTokens[button] = nil
	end)
end

-- Set toggled state (true = on, false = off)
function Utility_GUI_Visuals:SetToggled(button: TextButton, isToggled: boolean)
	button:SetAttribute("IsToggled", isToggled)
	applyVisualState(button)
end

function Utility_GUI_Visuals:SetDisabled(button: TextButton, isDisabled: boolean)
	button:SetAttribute("IsDisabled", isDisabled)
	button.Active = not isDisabled
	button.Selectable = not isDisabled
	pcall(function()
		button.Interactable = not isDisabled
	end)
	applyVisualState(button)
end

function Utility_GUI_Visuals:Flash(button: TextButton)
	local flashToken = (flashTokens[button] or 0) + 1
	flashTokens[button] = flashToken
	button:SetAttribute("IsFlashing", true)
	applyVisualState(button)

	task.delay(TWEEN_INFO.Time, function()
		if not button or not button.Parent then
			return
		end

		if flashTokens[button] ~= flashToken then
			return
		end

		button:SetAttribute("IsFlashing", false)
		applyVisualState(button)
	end)
end

-- Get toggled state
function Utility_GUI_Visuals:IsToggled(button: TextButton): boolean
	return button:GetAttribute("IsToggled") or false
end

function Utility_GUI_Visuals:GetColor(name: string): Color3
	return COLORS[name] or COLORS.Normal
end

return Utility_GUI_Visuals
