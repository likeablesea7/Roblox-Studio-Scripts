-- Utility_Tool_Visuals: All visual styling and helper functions
local TweenService = game:GetService("TweenService")

local CollectionService = game:GetService("CollectionService")
local TAG_IGNORE = "BuildingToolIgnore"

local Utility_Tool_Visuals = {}

local SELECTED_OUTLINE_NAME = "SelectedOutline"
local HOVER_OUTLINE_NAME = "HoverOutline"
local HOVER_FILL_NAME = "HoverFill"
local MIN_OUTLINE_THICKNESS = 0.005
local MAX_OUTLINE_THICKNESS = 0.027
local MAX_OUTLINE_DISTANCE = 15

-- Styling constants
Utility_Tool_Visuals.Colors = {
	HoverOutline   = Color3.fromRGB(47, 255, 0),     -- Bright green
	HoverFill      = Color3.fromRGB(0, 145, 255),    -- Blue
	SelectedOutline= Color3.fromRGB(47, 255, 0),     -- Same green
	BoundingBox    = Color3.fromRGB(5, 138, 255),    -- Blue
	GhostHighlight = Color3.fromRGB(0, 120, 255),    -- Brighter blue for ghost
}

Utility_Tool_Visuals.TweenInfo = TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)

Utility_Tool_Visuals.Colors.GhostColor = Color3.fromRGB(100, 200, 255)  -- Light blue for preview

local function getInstanceWorldPosition(instance: Instance?)
	if not instance then
		return nil
	end

	if instance:IsA("Model") then
		return instance:GetPivot().Position
	end

	if instance:IsA("BasePart") then
		return instance.Position
	end

	return nil
end

local function hasActiveSelection(container: Instance?)
	if not container then
		return false
	end

	for _, child in ipairs(container:GetChildren()) do
		if child:IsA("Model") then
			return true
		end
	end

	return false
end

local function getOutlineReferencePosition(hoveredModel: Model?)
	local partsActive = workspace:FindFirstChild("Parts_Active")
	local boundingBox = partsActive and partsActive:FindFirstChild("BoundingBox")

	if boundingBox and hasActiveSelection(boundingBox) then
		return getInstanceWorldPosition(boundingBox)
	end

	return getInstanceWorldPosition(hoveredModel) or getInstanceWorldPosition(boundingBox)
end

local function getDynamicOutlineThickness(hoveredModel: Model?)
	local camera = workspace.CurrentCamera
	if not camera then
		return MAX_OUTLINE_THICKNESS
	end

	local referencePosition = getOutlineReferencePosition(hoveredModel)
	if not referencePosition then
		return MAX_OUTLINE_THICKNESS
	end

	local distance = math.clamp((camera.CFrame.Position - referencePosition).Magnitude, 0, MAX_OUTLINE_DISTANCE)
	local alpha = distance / MAX_OUTLINE_DISTANCE

	return MIN_OUTLINE_THICKNESS + (MAX_OUTLINE_THICKNESS - MIN_OUTLINE_THICKNESS) * alpha
end

local function ensureSelectionBox(parent: Instance, name: string, color: Color3, adornee: Instance, thickness: number)
	local selectionBox = parent:FindFirstChild(name)
	if not selectionBox or not selectionBox:IsA("SelectionBox") then
		if selectionBox then
			selectionBox:Destroy()
		end

		selectionBox = Instance.new("SelectionBox")
		selectionBox.Name = name
		selectionBox.Parent = parent
	end

	selectionBox.Color3 = color
	selectionBox.LineThickness = thickness
	selectionBox.Transparency = 0
	selectionBox.Adornee = adornee

	return selectionBox
end

-- Dynamic visuals: Permanent selected outline on active, temporary hover on hovered
function Utility_Tool_Visuals:UpdateDynamicVisuals(hoveredModel: Model?, hoveredPart: BasePart?)
	local SELECTED_OUTLINE_NAME = "SelectedOutline"
	local HOVER_OUTLINE_NAME = "HoverOutline"
	local HOVER_FILL_NAME = "HoverFill"
	local outlineThickness = getDynamicOutlineThickness(hoveredModel)
	local partsActive = workspace:FindFirstChild("Parts_Active")
	local boundingBox = partsActive and partsActive:FindFirstChild("BoundingBox")

	-- Permanent selected outline on all active models
	if boundingBox then
		for _, activeModel in ipairs(boundingBox:GetChildren()) do
			if activeModel:IsA("Model") then
				ensureSelectionBox(
					activeModel,
					SELECTED_OUTLINE_NAME,
					self.Colors.SelectedOutline,
					activeModel,
					outlineThickness
				)
			end
		end
	end

	-- Hover visuals on current hovered (if any)
	if hoveredModel then
		ensureSelectionBox(
			hoveredModel,
			HOVER_OUTLINE_NAME,
			self.Colors.HoverOutline,
			hoveredModel,
			outlineThickness
		)

		if hoveredPart then
			local hoverFill = hoveredPart:FindFirstChild(HOVER_FILL_NAME)

			if not hoverFill then
				hoverFill = Instance.new("Highlight")
				hoverFill.Name = HOVER_FILL_NAME
				hoverFill.FillColor = self.Colors.HoverFill
				hoverFill.FillTransparency = 0.8
				hoverFill.OutlineTransparency = 1
				hoverFill.Adornee = hoveredPart
				hoverFill.Parent = hoveredPart
			end
		end
	end
end

-- Cleanup previous hover visuals (called with old hovered)
function Utility_Tool_Visuals:CleanupPreviousHover(oldHoveredModel: Model?)
	if not oldHoveredModel then return end

	local hoverOutline = oldHoveredModel:FindFirstChild("HoverOutline")
	if hoverOutline then hoverOutline:Destroy() end

	for _, descendant in ipairs(oldHoveredModel:GetDescendants()) do
		if descendant:IsA("BasePart") then
			local hoverFill = descendant:FindFirstChild("HoverFill")
			if hoverFill then
				hoverFill:Destroy()
			end
		end
	end
end

-- Ghost preview: Only set color (custom transparency/anchor per model)
function Utility_Tool_Visuals:ApplyGhostStyle(model: Model)
	if not model then return end

	for _, descendant in ipairs(model:GetDescendants()) do
		if descendant:IsA("BasePart") or descendant:IsA("MeshPart") then
			descendant.Color = self.Colors.GhostColor
		end
	end
end

-- Create Dragbox GUI (grey transparent, no border)
function Utility_Tool_Visuals:CreateDragboxGui()
	local gui = Instance.new("ScreenGui")
	gui.ResetOnSpawn = false

	local frame = Instance.new("Frame")
	frame.BackgroundColor3 = Color3.fromRGB(75, 75, 75)  -- Grey
	frame.BackgroundTransparency = 0.70
	frame.BorderSizePixel = 0
	frame.Parent = gui

	return gui, frame
end

return Utility_Tool_Visuals
