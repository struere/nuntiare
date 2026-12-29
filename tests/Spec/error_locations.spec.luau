--!strict
-- Caller attribution matters in optimized code, including dynamically selected Fire methods.

local Loader = require("../Harness/Loader")
local task = require("@lune/task")
local roblox = require("@lune/roblox")
local Signal = Loader.new({ warn = function() end }):require("src/init.luau")
local expectedLine: number

local function expectError(message: string, invoke: () -> (), wrappedMessage: boolean?)
	local ok, err = pcall(invoke)
	local line, actual = string.match(tostring(err), "error_locations%.spec:(%d+): (.*)")
	assert(not ok and tonumber(line) == expectedLine, tostring(err))
	assert(actual == message or (wrappedMessage and string.find(actual :: string, message, 1, true) ~= nil), tostring(err))
end

expectError('Signal: expected "Roblox", "Queued" or "Snapshot"', function()
	expectedLine = debug.info(1, "l") + 1
	Signal.new("invalid")
end)

for _, mode in { "Roblox", "Queued", "Snapshot" } do
	local sig = Signal.new(mode)
	expectError("Signal: Connect expected function, got number", function()
		expectedLine = debug.info(1, "l") + 1
		sig:Connect(0)
	end)
	expectError("Signal: ConnectAsync expected function, got boolean", function()
		expectedLine = debug.info(1, "l") + 1
		sig:ConnectAsync(false)
	end)
	expectError("Signal: Once expected function, got nil", function()
		expectedLine = debug.info(1, "l") + 1
		sig:Once(nil)
	end)
	expectError("Signal: Wait requires a yieldable thread", function()
		string.gsub("a", ".", function()
			expectedLine = debug.info(1, "l") + 1
			sig:Wait()
			return "a"
		end)
	end)
	expectError("Signal: a runOwned job yielded", function()
		expectedLine = debug.info(1, "l") + 1
		Signal.runOwned(function() sig:Wait() end)
	end, true)
	if mode ~= "Roblox" then
		local conn = sig:Connect(function() sig:Fire() end)
		expectError("Signal: exceeded 10000 nested fires", function()
			expectedLine = debug.info(1, "l") + 1
			sig:Fire()
		end)
		conn:Disconnect()
	end
end

expectError("Signal: a runOwned job yielded", function()
	expectedLine = debug.info(1, "l") + 1
	Signal.runOwned(coroutine.yield)
end)
expectError("owned failure", function()
	expectedLine = debug.info(1, "l") + 1
	Signal.runOwned(function() error("owned failure", 0) end)
end)
expectError("Signal: Deferred fire needs task.defer", function()
	expectedLine = debug.info(1, "l") + 1
	Signal._setFireBehavior("Deferred")
end)
expectError("Signal: unknown fire behavior invalid", function()
	expectedLine = debug.info(1, "l") + 1
	Signal._setFireBehavior("invalid")
end)

local function checkDeferred(sig: any)
	expectError("queue unavailable", function()
		expectedLine = debug.info(1, "l") + 1
		sig:Fire("payload")
	end, true)
end

local Deferred = Loader.new({
	game = roblox.Instance.new("DataModel"),
	Instance = {
		new = function()
			return {
				Event = { Connect = function() return { Disconnect = function() end } end },
				Fire = function() end,
				Destroy = function() end,
			}
		end,
	},
	task = {
		spawn = task.spawn,
		defer = function() error("queue unavailable", 0) end,
	},
}):require("src/init.luau")
local signal = Deferred.new()
signal:Connect(function() end)
checkDeferred(signal)
signal:Destroy()
local once = signal:Once(function() end)
checkDeferred(signal)
assert(once.Connected, "failed enqueue consumed a single Once")
signal:Connect(function() end)
checkDeferred(signal)
assert(once.Connected, "failed enqueue consumed a mixed Once")
once:Disconnect()
signal:Connect(function() end)
checkDeferred(signal)

print("Nuntiare caller locations passed")
