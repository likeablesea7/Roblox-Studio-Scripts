-- Database_Parts: Auto-registers all parts dynamically
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Models_Parts = ReplicatedStorage:WaitForChild("Models_Parts")
local Previews_Parts = ReplicatedStorage:WaitForChild("Previews_Parts")

if RunService:IsServer() then
	local ServerStorage = game:GetService("ServerStorage")
	Models_Parts = ServerStorage:FindFirstChild("Models_Parts") or Models_Parts
end

local Database_Parts = {
	Parts = {}
}

for _, model in ipairs(Models_Parts:GetChildren()) do
	if model:IsA("Model") then
		local name = model.Name
		Database_Parts.Parts[name] = {
			RealTemplate = model,
			PreviewTemplate = Previews_Parts:FindFirstChild(name) or model,
		}
		print("[Database_Parts] Registered part:", name)
	end
end

return Database_Parts
