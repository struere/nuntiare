--!strict
-- Must type-check with no errors.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Nuntiare = require(ReplicatedStorage.Nuntiare)

local Changed = Nuntiare.new() :: Nuntiare.Signal<string, number>
local Pinged = Nuntiare.new() :: Nuntiare.Signal<()>
local mode: Nuntiare.DispatchMode = "Queued"
local Queued = Nuntiare.new(mode) :: Nuntiare.Signal<number>
local Snapshot = Nuntiare.new("Snapshot") :: Nuntiare.Signal<string>
Queued:Fire(1)
Snapshot:Fire("first")
Nuntiare.new("Roblox"):Fire()

local connection: Nuntiare.Connection = Changed:Connect(function(name: string, value: number)
	print(name, value)
end)
Changed:ConnectAsync(function(_name, _value) end)
Changed:Once(function(name: string, _value: number)
	print(name)
end)
Changed:Fire("health", 100)
Changed:FireImmediate("health", 90)
Pinged:Fire()

task.spawn(function()
	local name: string, value: number = Changed:Wait()
	print(name, value)
end)

local connected: boolean = connection.Connected
print(connected)
connection:Disconnect()
Changed:DisconnectAll()
Changed:Destroy()

local owned = Nuntiare.runOwned(function(a, b)
	return a + b
end, 1, 2)
print(owned)
-- A job may return nothing, as one that only connects listeners does.
Nuntiare.runOwned(function()
	Changed:Connect(print)
end)

return Changed
