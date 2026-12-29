--!strict
-- The API Nuntiare adds over the signal Celer used internally: FireImmediate,
-- runOwned, and the messages a caller sees.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local task = require("@lune/task")

local function load(warnings: { string }?): any
	return Loader.new({
		task = task,
		warn = function(...: any)
			if warnings == nil then
				return
			end
			local parts = {}
			for i = 1, select("#", ...) do
				parts[i] = tostring(select(i, ...))
			end
			table.insert(warnings, table.concat(parts, " "))
		end,
	}):require("src/init.luau")
end

-- 1. FireImmediate starts listeners before it returns even where Fire defers,
-- in connection order, with every argument (nils included).
do
	local Signal = load()
	Signal._setFireBehavior("Deferred")
	local sig = Signal.new()
	local log: { string } = {}
	sig:Connect(function(a, b, c)
		table.insert(log, `1:{a}:{b}:{c}`)
	end)
	sig:Once(function(a)
		table.insert(log, `once:{a}`)
	end)
	sig:FireImmediate("x", nil, 3)
	assert(table.concat(log, " ") == "1:x:nil:3 once:x", `FireImmediate ran now: {table.concat(log, " ")}`)

	sig:Fire("y")
	assert(#log == 2, "Fire under Deferred waits for the resumption point")
	Gate.waitUntil(function() return #log > 2 end)
	assert(log[3] == "1:y:nil:nil" and #log == 3, `deferred Fire delivered once: {table.concat(log, " ")}`)
	Signal._setFireBehavior(nil)
end

-- 2. runOwned returns the job's result, runs it off the caller's thread, and
-- raises the job's error to the caller.
do
	local Signal = load()
	local caller = coroutine.running()
	local ranOn: thread? = nil
	local result = Signal.runOwned(function(a, b, c)
		ranOn = coroutine.running()
		return a + b + c
	end, 1, 2, 3)
	assert(result == 6, "runOwned returns the job's result")
	assert(ranOn ~= nil and ranOn ~= caller, "the job runs on the module's thread")

	local ok, err = pcall(Signal.runOwned, function()
		error("job failed", 0)
	end)
	assert(not ok and string.find(tostring(err), "job failed", 1, true), `job error reaches the caller: {err}`)
	assert(Signal.runOwned(function()
		return "still usable"
	end) == "still usable", "an error does not break the owned thread")
end

-- 3. A job that yields is refused; later jobs still run.
do
	local Signal = load()
	local ok, err = pcall(Signal.runOwned, function()
		coroutine.yield()
	end)
	assert(not ok and string.find(tostring(err), "a runOwned job yielded", 1, true), `yield refused: {err}`)
	assert(Signal.runOwned(function()
		return 1
	end) == 1, "runOwned works after a refused job")
end

-- 4. Messages name the signal, not a library built on it.
do
	local warnings: { string } = {}
	local Signal = load(warnings)
	local sig = Signal.new()
	for _, method in { "Connect", "ConnectAsync", "Once" } do
		local ok, err = pcall(function()
			(sig :: any)[method](sig, 5)
		end)
		assert(not ok and string.find(tostring(err), `Signal: {method} expected function, got number`, 1, true), `{method}: {err}`)
	end
	sig:Connect(function()
		error("listener boom")
	end)
	sig:FireImmediate()
	assert(#warnings == 1 and string.find(warnings[1], "Signal listener error:", 1, true) and string.find(warnings[1], "listener boom", 1, true), `warning: {warnings[1]}`)
end

-- 5. Destroy aliases DisconnectAll for cleanup-library interop (Maid/Janitor/Trove/etc.).
do
	local Signal = load()
	local sig = Signal.new()
	assert(sig.Destroy == sig.DisconnectAll, "Destroy aliases DisconnectAll")
	local hits = 0
	local c1 = sig:Connect(function()
		hits += 1
	end)
	local c2 = sig:Once(function()
		hits += 1
	end)
	sig:Destroy()
	sig:Destroy()
	assert(not c1.Connected and not c2.Connected, "Destroy disconnects all connections")
	sig:FireImmediate()
	assert(hits == 0, "no listeners run after Destroy")
end

-- 6. The internals Celer reads keep their names.
do
	local Signal = load()
	for _, name in { "_deliver", "_spawn", "_runOwned", "_errorHandler", "_warnFn", "_setFireBehavior" } do
		assert(type((Signal :: any)[name]) == "function", `{name} is exported`)
	end
	assert((Signal :: any)._deliver == Signal.new().FireImmediate, "_deliver is FireImmediate")
	assert((Signal :: any)._runOwned == Signal.runOwned, "_runOwned is runOwned")
end

finished()
print("public_api.spec: all public API tests passed")
