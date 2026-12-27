--!strict
-- Each marked line must be reported by the type checker.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Nuntiare = require(ReplicatedStorage.Nuntiare)

local Changed = Nuntiare.new() :: Nuntiare.Signal<string, number>

local function wrong()
	Nuntiare.new("Queue") -- error: unknown dispatch mode
	Changed:Fire("health", "full") -- error: argument type
	Changed:FireImmediate(1, 2) -- error: argument type
	Changed:Connect(function(_name: number, _value: number) end) -- error: listener type
	local value: string, other: string = Changed:Wait() -- error: result type
	local connected: number = Changed:Connect(print).Connected -- error: Connected is a boolean
	Changed:Connect("not a function") -- error: callback must be a function
	Changed:Disconnect() -- error: signals have no Disconnect
	print(value, other, connected)
end

return wrong
