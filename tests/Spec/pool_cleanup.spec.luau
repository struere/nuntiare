--!strict
-- Keep each module's pools alive across weak-value collection.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local task = require("@lune/task")
local finished = Gate.watchdog()

local warnings = 0
local Signal = Loader.new({
	warn = function()
		warnings += 1
	end,
}):require("src/init.luau")

local function exerciseWorkers(weak: { any }, mode: string)
	local signal = Signal.new(mode)
	local gate = Gate.new()
	local payload, marker = {}, {}
	weak[1], weak[2] = payload, marker
	local function listener(...: any)
		gate.hold()
		assert(select("#", ...) == 5)
		assert(select(1, ...) == payload and select(5, ...) == nil)
		assert(marker ~= payload)
		error("worker failure", 0)
	end
	signal:Connect(listener)
	for _ = 1, 9 do
		signal:Fire(payload, nil, 23, nil, nil)
	end
	assert(#gate.held == 9, "exercise both the hot slot and overflow worker pool")
	signal:Destroy()
	gate.releaseAll()
end

for _, mode in { "Roblox", "Queued", "Snapshot" } do
	local weak = setmetatable({}, { __mode = "v" })
	exerciseWorkers(weak, mode)
	assert(Gate.collected(weak), mode .. " idle workers kept a failed listener or its arguments")
end
assert(warnings == 27, "every suspended worker error must be isolated")

local function exerciseWaiter(weak: { any }, mode: string, disconnect: boolean)
	local signal = Signal.new(mode)
	local marker = {}
	weak[1], weak[2] = signal, marker
	local thread = coroutine.create(function()
		signal:Wait()
		return marker
	end)
	assert(coroutine.resume(thread))
	if disconnect then
		signal:Destroy()
		assert(coroutine.status(thread) == "suspended")
	else
		signal:Fire()
		assert(coroutine.status(thread) == "dead")
	end
end

for _, mode in { "Roblox", "Queued", "Snapshot" } do
	for _, disconnect in { false, true } do
		local weak = setmetatable({}, { __mode = "v" })
		exerciseWaiter(weak, mode, disconnect)
		assert(Gate.collected(weak), mode .. " recycled Wait node kept a thread or signal")
	end
end

local function exerciseSnapshotState(weak: { any })
	local signal = Signal.new("Snapshot")
	local marker = {}
	weak[1] = marker
	local calls = 0
	signal:Connect(function()
		assert(marker == weak[1])
		calls += 1
	end)
	signal:Connect(function()
		calls += 1
	end)
	signal:Fire()
	assert(calls == 2, "Snapshot batch finished on its worker")
	signal:Destroy()
end

do
	local weak = setmetatable({}, { __mode = "v" })
	exerciseSnapshotState(weak)
	assert(Gate.collected(weak), "recycled Snapshot state kept a completed callback array")
end

local function exerciseOwnedFailure(weak: { any })
	local payload, problem = {}, {}
	weak[1], weak[2] = payload, problem
	local ok, err = pcall(Signal.runOwned, function(arg)
		assert(arg == payload)
		error(problem, 0)
	end, payload)
	assert(not ok and err == problem, "preserve the error object from the owner")
end

do
	local weak = setmetatable({}, { __mode = "v" })
	exerciseOwnedFailure(weak)
	assert(Gate.collected(weak), "idle owner kept a failed job's payload or error")
end

local function exerciseOrderedQueue(weak: { any }, mode: string, overflow: boolean)
	local signal = Signal.new(mode)
	local first, second = {}, {}
	weak[1], weak[2] = first, second
	local calls = 0
	signal:Connect(function(kind, payload, ...)
		calls += 1
		if kind == "start" then
			-- Snapshot callbacks queue without suspending inside a C-call boundary.
			string.gsub("a", ".", function()
				signal:Fire("packed", first, nil, 7, nil)
				signal:Fire(second)
				if overflow then
					for _ = 1, 10000 do signal:Fire(second) end
				end
				return "a"
			end)
		elseif kind == "packed" then
			assert(payload == first and select("#", ...) == 3 and select(2, ...) == 7)
		else
			assert(kind == second and payload == nil)
		end
	end)
	local ok, err = pcall(signal.Fire, signal, "start")
	if overflow then
		assert(not ok and calls == 1 and string.find(tostring(err), "nested fires", 1, true), tostring(err))
	else
		assert(ok and calls == 3, tostring(err))
	end
	signal:Destroy()
end

for _, mode in { "Queued", "Snapshot" } do
	for _, overflow in { false, true } do
		local weak = setmetatable({}, { __mode = "v" })
		exerciseOrderedQueue(weak, mode, overflow)
		assert(Gate.collected(weak), mode .. " queue kept a packed argument or single payload")
	end
end

do
	local reject = true
	local Deferred = Loader.new({
		task = {
			spawn = task.spawn,
			defer = function(fn, ...)
				if reject then error("enqueue failed", 0) end
				task.defer(fn, ...)
			end,
		},
	}):require("src/init.luau")
	Deferred._setFireBehavior("Deferred")

	local sig = Deferred.new()
	local weak = setmetatable({}, { __mode = "v" })
	local received = 0
	sig:Connect(function(value)
		assert(value == weak[2])
		received += 1
	end)
	local function fail()
		local payload = {}
		weak[1] = payload
		assert(not pcall(sig.Fire, sig, payload))
	end
	fail()
	assert(Gate.collected(weak), "failed scheduler kept an argument before recovery")
	reject = false
	local function enqueue()
		local payload = {}
		weak[2] = payload
		sig:Fire(payload)
	end
	enqueue()
	Gate.waitUntil(function() return received > 0 end)
	assert(received == 1, "the scheduler did not recover and deliver exactly once")
	assert(Gate.collected(weak), "idle scheduler kept an argument after delivery")
	sig:Destroy()
end

assert(warnings == 27, "queue delivery raised an unexpected listener error")

finished()
print("Nuntiare pool cleanup passed")
