-- Manager_Central: Unified central state for building tools and GUI
local Utility_Tool_Visuals = require(game.ReplicatedStorage.Utility_Tool_Visuals)

local Manager_Central = {}

-- GUI State
Manager_Central.CurrentlyToggled = nil  -- Currently toggled partType (nil = none)
Manager_Central.EditMode = "Normal"
Manager_Central.AutoAnchor = true

-- Tool State
Manager_Central.SelectedParts = {}      -- Array of selected direct-child BaseParts (from Parts_Static)
Manager_Central.SelectedModels = {}     -- Derived array of source Models owning SelectedParts
Manager_Central.ActiveClones = {}       -- Static BasePart -> active wrapper Model mapping
Manager_Central.ActiveCloneLookup = {}  -- Active wrapper Model -> static BasePart mapping
Manager_Central.CurrentGhost = nil
Manager_Central.HoverDisabled = false
Manager_Central.PreviewEnabled = false
Manager_Central.SuppressLatestAutoSelect = false -- Used by history cleanup / internal preview cancellation
Manager_Central.ActiveParts = false     -- Updated on selection change
Manager_Central.HoveredModel = nil
Manager_Central.HoveredPart = nil
Manager_Central.HoldingShift = false -- Legacy name; now tracks the multi-select modifier (CTRL)
Manager_Central.LatestSelected = nil    -- Last selected source Model (persists after confirm)
Manager_Central.LatestSelectedPart = nil -- Last selected static BasePart
Manager_Central.JustPlaced = false      -- Prevent double-trigger on placement click
Manager_Central.HoveredActive = false   -- True if hovered model is in Parts_Active

-- Grid settings
Manager_Central.Grid_Move = 0.25
Manager_Central.Grid_Rotate = 15

-- Gizmo
Manager_Central.HoveredGizmo = false
Manager_Central.DraggedGizmo = nil
Manager_Central.GizmoMode = nil
Manager_Central.RuntimeGizmoMode = nil
Manager_Central.CursorDragging = false
Manager_Central.IndividualScalingHeld = false
Manager_Central.IndividualScalingActive = false
Manager_Central.AxialScalingHeld = false
Manager_Central.AxialScalingActive = false

-- Dragbox
Manager_Central.ContainedStatic = {}    -- Table of contained static BaseParts
Manager_Central.ContainedActive = {}    -- Table of contained active wrapper Models
Manager_Central.Drawing = false
Manager_Central.DragboxGui = nil
Manager_Central.DragboxFrame = nil
Manager_Central.dragStartPos = Vector2.new()

-- Orientation
Manager_Central.Orientation = "Global"
Manager_Central.RuntimeOrientation = "Global"
Manager_Central.LatestOrientationHistory = nil

-- Events
Manager_Central.SelectionChanged = Instance.new("BindableEvent")
Manager_Central.PlacementStarted = Instance.new("BindableEvent")
Manager_Central.PlacementEnded = Instance.new("BindableEvent")
Manager_Central.PreviewToggled = Instance.new("BindableEvent")
Manager_Central.OrientationChanged = Instance.new("BindableEvent")
Manager_Central.GizmoModeChanged = Instance.new("BindableEvent")
Manager_Central.EditModeChanged = Instance.new("BindableEvent")
Manager_Central.AutoAnchorChanged = Instance.new("BindableEvent")
Manager_Central.KeybindStateChanged = Instance.new("BindableEvent")
Manager_Central.PropertiesChanged = Instance.new("BindableEvent")

Manager_Central.SelectionChanged.Event:Connect(function()
	Manager_Central.ActiveParts = #Manager_Central.SelectedParts > 0
end)

return Manager_Central
