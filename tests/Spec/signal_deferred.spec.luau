--!strict
-- Standalone Fire timed like BindableEvent:Fire. The signal module is loaded
-- with a fake BindableEvent that delivers either at once or at a resumption
-- point this spec controls, and only Fire/Connect behavior is observed.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local roblox = require("@lune/roblox")
local task = require("@lune/task")
local expectLog = Gate.expectLog

local function describe(...: any): string
	local parts = {}
	for i = 1, select("#", ...) do
		parts[i] = tostring((select(i, ...)))
	end
	return `{select("#", ...)}[{table.concat(parts, ",")}]`
end

-- A signal in a place with the given BindableEvent timing. `resume()` runs the
-- deferred queue, including anything queued while it runs.
local function place(deferred: boolean, warnings: { string }?): (any, () -> ())
	local queue: { { fn: any, args: any } } = {}
	local function defer(fn: any, ...: any)
		table.insert(queue, { fn = fn, args = table.pack(...) })
	end
	local function resume()
		local i = 1
		while i <= #queue do
			local item = queue[i]
			task.spawn(item.fn, table.unpack(item.args, 1, item.args.n))
			i += 1
		end
		table.clear(queue)
	end

	local function newBindable(): any
		local listeners: { any } = {}
		local probe: any = { Event = {} }
		function probe.Event:Connect(fn: any)
			local conn: any = { fn = fn, Connected = true }
			function conn.Disconnect()
				conn.Connected = false
			end
			table.insert(listeners, conn)
			return conn
		end
		local function deliver(...: any)
			for _, conn in listeners do
				if conn.Connected then
					conn.fn(...)
				end
			end
		end
		function probe:Fire(...: any)
			if deferred then
				defer(deliver, ...)
			else
				deliver(...)
			end
		end
		function probe:Destroy() end
		return probe
	end

	local Signal = Loader.new({
		game = roblox.Instance.new("DataModel"),
		Instance = {
			new = function(className: string): any
				assert(className == "BindableEvent", `unexpected probe class {className}`)
				return newBindable()
			end,
		},
		task = { spawn = task.spawn, defer = defer },
		warn = function(...: any)
			if warnings then
				table.insert(warnings, table.concat({ ... }, " "))
			end
		end,
	}):require("src/init.luau")
	return Signal, resume
end

-- 1. Immediate: listeners have started when Fire returns.
do
	local Signal, resume = place(false)
	local sig = Signal.new()
	local log: { any } = {}
	sig:Connect(function(n: number)
		log[#log + 1] = n
	end)
	sig:Fire(1)
	expectLog(log, "1", "immediate delivery")
	resume()
	expectLog(log, "", "nothing left to deliver")
end

-- 2. Deferred: nothing runs inside Fire; at the resumption point listeners run in
-- connection order for each queued fire, with their argument counts, and a
-- yielding one holds up nothing.
do
	local Signal, resume = place(true)
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	sig:Connect(function(...: any)
		log[#log + 1] = `a{describe(...)}`
		gate.hold()
		log[#log + 1] = `A{describe(...)}`
	end)
	sig:ConnectAsync(function(...: any)
		log[#log + 1] = `b{describe(...)}`
	end)
	sig:Fire()
	sig:Fire(nil, 2, nil)
	expectLog(log, "", "Fire only queues")
	resume()
	expectLog(log, "a0[] b0[] a3[nil,2,nil] b3[nil,2,nil]", "delivery in order")
	gate.releaseAll()
	expectLog(log, "A0[] A3[nil,2,nil]", "each resumes with its own arguments")
end

-- 3. Disconnecting before delivery drops the queued call.
do
	local Signal, resume = place(true)
	local sig = Signal.new()
	local log: { any } = {}
	local first = sig:Connect(function()
		log[#log + 1] = "first"
	end)
	local once = sig:Once(function()
		log[#log + 1] = "once"
	end)
	sig:Connect(function()
		log[#log + 1] = "kept"
	end)
	sig:Fire()
	assert(not once.Connected, "deferred Once disconnects as soon as Fire queues its call")
	first:Disconnect()
	once:Disconnect()
	resume()
	expectLog(log, "kept", "explicit disconnect before delivery")
	sig:Fire()
	sig:DisconnectAll()
	resume()
	expectLog(log, "", "DisconnectAll before delivery")
end

-- 4. Once serves exactly one of several queued fires and is disconnected inside
-- its callback, even when it fires again.
do
	local Signal, resume = place(true)
	local sig = Signal.new()
	local log: { any } = {}
	local conn: any
	conn = sig:Once(function(n: number)
		log[#log + 1] = `{n}:{conn.Connected}`
		sig:Fire(3)
	end)
	sig:Fire(1)
	assert(not conn.Connected, "Once reports disconnected before deferred delivery")
	local later = sig:Once(function(n: number) log[#log + 1] = `late:{n}` end)
	sig:Fire(2)
	assert(not later.Connected, "a later Once belongs to the second queued fire")
	resume()
	expectLog(log, "1:false late:2", "each one-shot receives its first eligible queued fire")
	assert(not conn.Connected, "disconnected")
end

-- 4b. A queued Once reads as disconnected once Fire returns, yet Disconnect and
-- DisconnectAll still cancel it; each Once takes the first fire after it.
do
	local Signal, resume = place(true)
	local sig = Signal.new()
	local log: { any } = {}
	local a = sig:Once(function(n: number)
		log[#log + 1] = `a{n}`
	end)
	sig:Fire(1)
	assert(not a.Connected, "claimed by the queued fire")
	local b = sig:Once(function(n: number)
		log[#log + 1] = `b{n}`
	end)
	assert(b.Connected, "not yet claimed")
	sig:Fire(2)
	assert(not b.Connected, "claimed by the second fire")
	sig:Fire(3)
	resume()
	expectLog(log, "a1 b2", "one fire each")

	local cut = sig:Once(function()
		log[#log + 1] = "cut"
	end)
	sig:Fire()
	cut:Disconnect()
	cut:Disconnect()
	resume()
	expectLog(log, "", "Disconnect cancels a claimed Once")

	sig:Once(function()
		log[#log + 1] = "all"
	end)
	sig:Fire()
	sig:DisconnectAll()
	resume()
	expectLog(log, "", "DisconnectAll cancels a claimed Once")
end

-- 5. A listener connected after Fire does not receive that fire, and a nested
-- fire is itself deferred.
do
	local Signal, resume = place(true)
	local sig = Signal.new()
	local log: { any } = {}
	local depth = 0
	sig:Connect(function(n: number)
		log[#log + 1] = `a{n}`
		if depth == 0 then
			depth = 1
			sig:Fire(2)
			log[#log + 1] = "queued"
		end
	end)
	sig:Fire(1)
	sig:Connect(function(n: number)
		log[#log + 1] = `late{n}`
	end)
	resume()
	expectLog(log, "a1 queued a2 late2", "membership is fixed at Fire")
end

-- 6. Wait takes the first queued fire.
do
	local Signal, resume = place(true)
	local sig = Signal.new()
	local log: { any } = {}
	task.spawn(function()
		local value = sig:Wait()
		log[#log + 1] = value
	end)
	sig:Fire("one")
	sig:Fire("two")
	expectLog(log, "", "waiter not resumed inside Fire")
	resume()
	expectLog(log, "one", "resumed once")
end

-- 7. Errors are warned at delivery and stop nothing, and a delivered or dropped
-- payload is released.
do
	local warnings: { string } = {}
	local Signal, resume = place(true, warnings)
	local sig = Signal.new()
	local ran = 0
	local conn = sig:Connect(function()
		error("deferred boom")
	end)
	sig:Connect(function()
		ran += 1
	end)
	local function fire(): any
		local payload = {}
		sig:Fire(payload)
		return setmetatable({ payload }, { __mode = "v" }) :: any
	end
	local delivered = fire()
	resume()
	assert(ran == 1 and #warnings == 1 and string.find(warnings[1], "deferred boom", 1, true), "error isolated")
	assert(Gate.collected(delivered), "delivered payload still referenced")
	local dropped = fire()
	sig:DisconnectAll()
	resume()
	assert(ran == 1 and Gate.collected(dropped), "dropped payload still referenced")
	assert(not conn.Connected, "disconnected")
end

-- 8. Destroying the firing script drops work queued on its thread. Exercise
-- all four deferred paths and close the idle scheduler between calls.
do
	local caller = coroutine.running()
	local scheduler: thread? = nil
	local queue = {}
	local function defer(fn: any, ...: any)
		scheduler = coroutine.running()
		if scheduler ~= caller then
			table.insert(queue, { fn = fn, args = table.pack(...) })
		end
	end
	local Signal = Loader.new({ task = { spawn = task.spawn, defer = defer } }):require("src/init.luau")
	Signal._setFireBehavior("Deferred")
	local log: { string } = {}
	local function record(...: any)
		table.insert(log, describe(...))
	end
	local function queueFire(sig: any, ...: any)
		sig:Fire(...)
		assert(scheduler and scheduler ~= caller, "delivery queued on the firing script")
		assert(coroutine.close(scheduler :: thread))
		scheduler = nil
	end
	local single, once, wait, mixed = Signal.new(), Signal.new(), Signal.new(), Signal.new()
	single:Connect(record)
	once:Once(record)
	task.spawn(function() record(wait:Wait()) end)
	mixed:Connect(record)
	mixed:Once(record)
	task.spawn(function() record(mixed:Wait()) end)
	queueFire(single)
	queueFire(once, 1)
	queueFire(wait, 2, nil)
	queueFire(mixed, 3, nil, 4, nil)
	assert(#queue == 4 and #log == 0, "one deferred item per fire")
	for _, item in queue do
		task.spawn(item.fn, table.unpack(item.args, 1, item.args.n))
	end
	expectLog(log, "0[] 1[1] 2[2,nil] 4[3,nil,4,nil] 4[3,nil,4,nil] 4[3,nil,4,nil]", "surviving deliveries")
	assert(not once._head and not wait._head and mixed._singleFn == record, "no stranded reservations")
end

-- Failed scheduling leaves both single and mixed one-shots available for retry.
do
	local refuse = true
	local function defer(fn: any, ...: any)
		if refuse then error("queue unavailable") end
		task.defer(fn, ...)
	end
	local Signal = Loader.new({ task = { spawn = task.spawn, defer = defer } }):require("src/init.luau")
	Signal._setFireBehavior("Deferred")
	local single, mixed = Signal.new(), Signal.new()
	local log: { string } = {}
	local function record(value: string) table.insert(log, value) end
	local first = single:Once(record)
	local second = mixed:Once(record)
	task.spawn(function() record(mixed:Wait()) end)
	assert(not pcall(single.Fire, single, "lost"))
	assert(not pcall(mixed.Fire, mixed, "lost"))
	assert(first.Connected and second.Connected, "scheduling failure consumed a one-shot")
	refuse = false
	single:Fire("single")
	mixed:Fire("mixed")
	Gate.waitUntil(function() return #log > 2 end)
	expectLog(log, "single mixed mixed", "scheduler recovers after failure")
end

finished()
print("signal_deferred.spec: all deferred delivery tests passed")
