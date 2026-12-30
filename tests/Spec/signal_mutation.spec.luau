--!strict
-- Signal dispatch while listeners disconnect, connect, nest fires and yield.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local task = require("@lune/task")

local Signal = Loader.new({ task = task }):require("src/init.luau")

local function expectLog(log: { any }, expected: string, label: string)
	local parts = {}
	for i = 1, #log do
		parts[i] = tostring(log[i])
	end
	local got = table.concat(parts, " ")
	assert(got == expected, `{label}: expected [{expected}], got [{got}]`)
	table.clear(log)
end

-- A signal with `count` listeners that log their index, then run `actions[i]`.
local function numbered(count: number, actions: { [number]: (sig: any, conns: { any }) -> () }): (any, { any }, { any })
	local sig = Signal.new()
	local log: { any } = {}
	local conns: { any } = {}
	for i = 1, count do
		conns[i] = sig:Connect(function()
			log[#log + 1] = i
			local action = actions[i]
			if action then
				action(sig, conns)
			end
		end)
	end
	return sig, log, conns
end

-- 1. Disconnecting itself, upcoming and earlier listeners
do
	local sig, log = numbered(4, {
		[1] = function(_, c)
			c[2]:Disconnect()
		end,
	})
	sig:Fire()
	expectLog(log, "1 3 4", "disconnect the next listener")

	local sig2, log2 = numbered(5, {
		[2] = function(_, c)
			c[3]:Disconnect()
			c[5]:Disconnect()
		end,
	})
	sig2:Fire()
	expectLog(log2, "1 2 4", "disconnect upcoming, including the tail")

	local sig3, log3 = numbered(4, {
		[2] = function(_, c)
			c[2]:Disconnect()
			c[3]:Disconnect()
		end,
	})
	sig3:Fire()
	expectLog(log3, "1 2 4", "disconnect self and next")
	sig3:Fire()
	expectLog(log3, "1 4", "disconnected stay disconnected")

	local sig4, log4 = numbered(4, {
		[2] = function(_, c)
			c[1]:Disconnect()
			c[2]:Disconnect()
		end,
	})
	sig4:Fire()
	expectLog(log4, "1 2 3 4", "disconnect an already-run listener and self")

	-- The last surviving listener before the current one goes away too.
	local sig5, log5 = numbered(5, {
		[3] = function(_, c)
			c[1]:Disconnect()
			c[2]:Disconnect()
			c[3]:Disconnect()
		end,
		[4] = function(_, c)
			c[4]:Disconnect()
		end,
	})
	sig5:Fire()
	expectLog(log5, "1 2 3 4 5", "anchor disconnected")
	sig5:Fire()
	expectLog(log5, "5", "anchor disconnected, next fire")
end

-- 2. DisconnectAll, then connecting again, mid-dispatch
do
	local log2: { any } = {}
	local sig, log = numbered(3, {
		[1] = function(s)
			s:DisconnectAll()
			s:Connect(function()
				log2[#log2 + 1] = "new"
			end)
		end,
	})
	sig:Fire()
	expectLog(log, "1", "DisconnectAll stops the dispatch")
	expectLog(log2, "", "listener added after DisconnectAll waits")
	sig:Fire()
	expectLog(log2, "new", "listener added after DisconnectAll runs next fire")
end

-- 3. Listeners added mid-dispatch start with the next fire, from any position
for position = 1, 3 do
	local late: { any } = {}
	local added = false
	local sig, log = numbered(3, {
		[position] = function(s)
			if not added then
				added = true
				s:Connect(function()
					late[#late + 1] = "late"
				end)
			end
		end,
	})
	sig:Fire()
	expectLog(log, "1 2 3", `add from position {position}`)
	expectLog(late, "", `add from position {position}: not yet`)
	sig:Fire()
	expectLog(log, "1 2 3", `add from position {position}, second fire`)
	expectLog(late, "late", `add from position {position}: next fire`)
end

-- 4. Once and Wait re-arming themselves do not run twice in one fire
do
	local sig = Signal.new()
	local log: { any } = {}
	local function rearm()
		log[#log + 1] = "once"
		sig:Once(rearm)
	end
	sig:Once(rearm)
	sig:Connect(function()
		log[#log + 1] = "after"
	end)
	sig:Fire()
	expectLog(log, "once after", "Once reconnecting itself")
	sig:Fire()
	expectLog(log, "after once", "reconnected Once runs in its new place")

	local waitSig = Signal.new()
	local seen: { any } = {}
	local waiter = task.spawn(function()
		while true do
			local v = waitSig:Wait()
			seen[#seen + 1] = v
		end
	end)
	waitSig:Connect(function(v: number)
		seen[#seen + 1] = -v
	end)
	waitSig:Fire(1)
	waitSig:Fire(2)
	expectLog(seen, "1 -1 -2 2", "Wait re-armed in a loop")

	-- A cancelled waiter is skipped without stopping the others.
	task.cancel(waiter)
	waitSig:Fire(3)
	expectLog(seen, "-3", "cancelled waiter")
end

-- 5. Nested fires
do
	local sig = Signal.new()
	local log: { any } = {}
	local conns: { any } = {}
	conns[1] = sig:Connect(function(depth: number)
		log[#log + 1] = `1@{depth}`
		if depth == 0 then
			sig:Connect(function(d: number)
				log[#log + 1] = `new@{d}`
			end)
			sig:Fire(1)
		end
	end)
	conns[2] = sig:Connect(function(depth: number)
		log[#log + 1] = `2@{depth}`
		if depth == 1 then
			conns[3]:Disconnect()
		end
	end)
	conns[3] = sig:Connect(function(depth: number)
		log[#log + 1] = `3@{depth}`
	end)
	conns[4] = sig:Connect(function(depth: number)
		log[#log + 1] = `4@{depth}`
	end)
	sig:Fire(0)
	expectLog(log, "1@0 1@1 2@1 4@1 new@1 2@0 4@0", "nested fire")
end

-- 6. A yielding listener does not hold its Fire open: the rest of that Fire has
-- run, changes made while it is suspended apply to later fires, and resuming it
-- runs no listener again.
do
	local sig = Signal.new()
	local log: { any } = {}
	local conns: { any } = {}
	local suspended: thread? = nil
	conns[1] = sig:Connect(function()
		log[#log + 1] = 1
		if suspended == nil then
			suspended = coroutine.running()
			coroutine.yield()
			log[#log + 1] = "resumed"
		end
	end)
	for i = 2, 4 do
		conns[i] = sig:Connect(function()
			log[#log + 1] = i
		end)
	end
	sig:Fire()
	expectLog(log, "1 2 3 4", "the whole fire ran")
	conns[1]:Disconnect()
	conns[2]:Disconnect()
	sig:Connect(function()
		log[#log + 1] = 5
	end)
	sig:Fire()
	expectLog(log, "3 4 5", "another fire while suspended")
	coroutine.resume(suspended :: thread)
	expectLog(log, "resumed", "only the suspended listener continues")

	local gone, goneLog = numbered(3, {
		[1] = function()
			suspended = coroutine.running()
			coroutine.yield()
			error("resumed after DisconnectAll")
		end,
	})
	gone:Fire()
	expectLog(goneLog, "1 2 3", "the whole fire ran")
	gone:DisconnectAll()
	gone:Fire()
	expectLog(goneLog, "", "DisconnectAll while suspended")
	assert(coroutine.status(suspended :: thread) == "suspended", "still waiting")
end

-- 7. ConnectAsync listeners follow the same rules
do
	local sig = Signal.new()
	local log: { any } = {}
	local second: any
	sig:ConnectAsync(function()
		log[#log + 1] = 1
		second:Disconnect()
		sig:ConnectAsync(function()
			log[#log + 1] = "new"
		end)
	end)
	second = sig:ConnectAsync(function()
		log[#log + 1] = 2
	end)
	sig:ConnectAsync(function()
		log[#log + 1] = 3
	end)
	sig:Fire()
	expectLog(log, "1 3", "async disconnect and connect")
end

-- 8. Disconnected connections hold nothing
do
	local sig = Signal.new()
	local function noop() end
	local conns = { sig:Connect(noop), sig:Once(noop), sig:ConnectAsync(noop), sig:Connect(noop) }
	conns[1]:Disconnect()
	sig:Fire()
	sig:DisconnectAll()
	for i, conn in conns do
		assert(not conn.Connected, `connection {i} disconnected`)
		for _, key in { "_fn", "_signal", "_after", "_before" } do
			assert(rawget(conn, key) == nil, `connection {i} keeps {key}`)
		end
	end
end

-- 9. _singleFn, which Celer's batch dispatch relies on, tracks the list
do
	local sig = Signal.new()
	local function a() end
	local function b() end
	local ca = sig:Connect(a)
	assert(sig._singleFn == a, "one listener")
	local cb = sig:Connect(b)
	assert(sig._singleFn == nil, "two listeners")
	ca:Disconnect()
	assert(sig._singleFn == b, "back to one")
	cb:Disconnect()
	assert(sig._singleFn == nil, "none")
	sig:Once(a)
	assert(sig._singleFn == nil, "Once is not a fast-path listener")
	sig:Fire()
	sig:Connect(a)
	sig:DisconnectAll()
	assert(sig._singleFn == nil, "DisconnectAll")
end

-- 10. Random mutations against a snapshot model, nested fires included
do
	local seed = 20261210
	local function random(n: number): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return math.floor(seed / 65536) % n
	end

	for round = 1, 300 do
		local sig = Signal.new()
		local model: { any } = {}
		local expected: { number } = {}
		local actual: { number } = {}
		local stack: { { snapshot: { any }, index: number } } = {}
		local count = 0
		local fires = 0

		-- The next listener the model says should run in the innermost fire.
		local function predict()
			local frame = stack[#stack]
			while frame.index <= #frame.snapshot and not frame.snapshot[frame.index].connected do
				frame.index += 1
			end
			local entry = frame.snapshot[frame.index]
			frame.index += 1
			expected[#expected + 1] = if entry then entry.id else 0
		end

		local fire: () -> ()
		local function connect()
			count += 1
			local id = count
			local entry = { id = id, connected = true, conn = nil :: any }
			model[#model + 1] = entry
			entry.conn = sig:Connect(function()
				actual[#actual + 1] = id
				for _ = 1, random(3) do
					local op = random(8)
					if op <= 3 then
						local target = model[1 + random(#model)]
						target.connected = false
						target.conn:Disconnect()
					elseif op == 4 and count < 24 then
						connect()
					elseif op == 5 and fires < 6 then
						fire()
					elseif op == 6 and random(4) == 0 then
						for _, e in model do
							e.connected = false
						end
						sig:DisconnectAll()
					end
				end
				predict()
			end)
		end

		function fire()
			fires += 1
			local snapshot = {}
			for _, entry in model do
				if entry.connected then
					snapshot[#snapshot + 1] = entry
				end
			end
			stack[#stack + 1] = { snapshot = snapshot, index = 1 }
			predict()
			sig:Fire()
			stack[#stack] = nil
		end

		for _ = 1, 8 do
			connect()
		end
		fire()
		fire()

		-- Each prediction is the next listener to run, or 0 for "fire returns".
		local calls = {}
		for _, id in expected do
			if id ~= 0 then
				calls[#calls + 1] = id
			end
		end
		assert(
			table.concat(calls, ",") == table.concat(actual, ","),
			`round {round}: expected {table.concat(calls, ",")}, got {table.concat(actual, ",")}`
		)
	end
end

finished()
print("signal_mutation.spec: all signal mutation tests passed")
