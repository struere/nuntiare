--!strict
-- Exhaustive edge-case, retention, self-healing, flat-array handoff,
-- deferred/immediate interleaving, and randomized differential fuzz tests.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local roblox = require("@lune/roblox")
local task = require("@lune/task")
local expectLog = Gate.expectLog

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

local function deferredPlace(warnings: { string }?): (any, () -> ())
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
	local Signal = Loader.new({
		game = roblox.Instance.new("DataModel"),
		Instance = {
			new = function()
				local listeners: { any } = {}
				local probe: any = { Event = {} }
				function probe.Event:Connect(fn: any)
					local conn: any = { fn = fn, Connected = true }
					function conn.Disconnect() conn.Connected = false end
					table.insert(listeners, conn)
					return conn
				end
				function probe:Fire(...: any)
					defer(function(...)
						for _, c in listeners do
							if c.Connected then c.fn(...) end
						end
					end, ...)
				end
				function probe:Destroy() end
				return probe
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

-- 1. runOwned: self-healing after yield or external cancel, nested runOwned, and zero retention.
do
	local Signal = load()
	local caller = coroutine.running()

	local firstOwner: thread? = nil
	Signal.runOwned(function()
		firstOwner = coroutine.running()
	end)
	assert(firstOwner ~= nil and firstOwner ~= caller, "runs on owned thread")

	-- Yielding job is refused AND replaces owner with a fresh module-owned thread.
	local ok, err = pcall(Signal.runOwned, function()
		coroutine.yield()
	end)
	assert(not ok and string.find(tostring(err), "a runOwned job yielded", 1, true), "yield refused")

	local secondOwner: thread? = nil
	Signal.runOwned(function()
		secondOwner = coroutine.running()
	end)
	assert(secondOwner ~= nil and secondOwner ~= caller and secondOwner ~= firstOwner, "owner self-healed after yield")

	-- External cancellation of the idle owner thread self-heals on next call.
	task.cancel(secondOwner :: thread)
	local thirdOwner: thread? = nil
	local sum = Signal.runOwned(function(a: number, b: number, c: number)
		thirdOwner = coroutine.running()
		return a + b + c
	end, 10, 20, 30)
	assert(sum == 60, "result after cancel self-heal")
	assert(thirdOwner ~= nil and thirdOwner ~= caller and thirdOwner ~= secondOwner, "owner self-healed after cancel")

	-- Nested runOwned (both success and error) keeps owner healthy.
	local nestedThread: thread? = nil
	local nestedVal = Signal.runOwned(function(x: number)
		return Signal.runOwned(function(y: number)
			nestedThread = coroutine.running()
			return x + y
		end, 5)
	end, 7)
	assert(nestedVal == 12 and nestedThread == thirdOwner, "nested runOwned stays on owner")

	local nOk, nErr = pcall(Signal.runOwned, function()
		Signal.runOwned(function()
			error("nested fail", 0)
		end)
	end)
	assert(not nOk and string.find(tostring(nErr), "nested fail", 1, true), "nested error propagated")
	assert(Signal.runOwned(function() return coroutine.running() end) == thirdOwner, "owner intact after nested error")

	-- A job can synchronously resume an unrelated caller while the owner is busy.
	-- That caller still needs module ownership and the no-yield guarantee.
	local function checkOwnedWait()
		local sig = Signal.new()
		local ok, err = pcall(Signal.runOwned, function() sig:Wait() end)
		assert(not ok and string.find(tostring(err), "runOwned job yielded", 1, true), "owned Wait refused")
		assert(not sig._head, "owned Wait left a waiter behind")
	end
	checkOwnedWait()
	local other = coroutine.create(function()
		local callerThread = coroutine.running()
		local inner = Signal.runOwned(function()
			return Signal.runOwned(coroutine.running)
		end)
		assert(inner ~= callerThread and inner ~= thirdOwner, "reentrant job needs its own owner")
		checkOwnedWait()
		local results = table.pack(Signal.runOwned(function(a, b, c) return a + b + c, "extra" end, 1, 2, 3))
		assert(results.n == 1 and results[1] == 6, "reentrant job returns only the first result")
		local ok, err = pcall(Signal.runOwned, function() coroutine.yield() end)
		assert(not ok and string.find(tostring(err), "runOwned job yielded", 1, true), "reentrant yield refused")
		local marker = {}
		local success, message = pcall(Signal.runOwned, function() error(marker, 0) end)
		assert(not success and message == marker, "reentrant error object preserved")
	end)
	local value = Signal.runOwned(function()
		assert(coroutine.resume(other))
		assert(coroutine.status(other) == "dead", "reentrant caller completed")
		return 42
	end)
	assert(value == 42 and Signal.runOwned(coroutine.running) == thirdOwner, "outer result and owner preserved")

	-- Direct nesting shares the owner. Yielding it invalidates the whole job,
	-- even if the outer callback wrapped the nested call in pcall.
	local outerOk, outerErr = pcall(Signal.runOwned, function()
		pcall(Signal.runOwned, coroutine.yield)
	end)
	assert(not outerOk and string.find(tostring(outerErr), "runOwned job yielded", 1, true), "owner yield refused")
	assert(Signal.runOwned(coroutine.running) ~= thirdOwner, "owner replaced after nested yield")

	-- Zero retention: argument, closure upvalue, and return value are all collected while owner idles.
	local weak = setmetatable({}, { __mode = "v" }) :: any
	local function callOwned()
		local marker, arg, ret = {}, {}, {}
		weak[1], weak[2], weak[3] = marker, arg, ret
		local out = Signal.runOwned(function(x)
			local _ = marker
			assert(x == arg)
			return ret
		end, arg)
		assert(out == ret)
	end
	callOwned()
	assert(Gate.collected(weak), "runOwned retains no job, argument or result while idle")
end

-- 2. Cancelling ALL pooled worker threads (freeThread + overflow pool) recovers cleanly.
do
	local warnings: { string } = {}
	local Signal = load(warnings)
	local sigs = {}
	local captured: { thread } = {}
	for i = 1, 9 do
		sigs[i] = Signal.new()
	end
	for i = 1, 8 do
		sigs[i]:Connect(function()
			table.insert(captured, coroutine.running())
			sigs[i + 1]:Fire()
		end)
	end
	sigs[9]:Connect(function()
		table.insert(captured, coroutine.running())
	end)
	sigs[1]:Fire()
	assert(#captured == 9, "9 nested depth workers captured")
	for _, t in captured do
		task.cancel(t)
	end
	table.clear(captured)
	sigs[1]:Fire()
	assert(#captured == 9, "recovered after cancelling every pooled worker")
	assert(#warnings == 0, `unexpected warnings: {table.concat(warnings, "; ")}`)
end

-- 3. Flat-array multi-listener arity preservation (0, 1, 2, 3, 4, 6 args with interior & trailing nils).
do
	local Signal = load()
	local function describe(...: any): string
		local parts = {}
		for i = 1, select("#", ...) do
			parts[i] = tostring((select(i, ...)))
		end
		return `{select("#", ...)}[{table.concat(parts, ",")}]`
	end
	local cases: { any } = {
		table.pack(),
		table.pack(nil),
		table.pack(1),
		table.pack(1, nil),
		table.pack(nil, 2),
		table.pack(1, 2, nil),
		table.pack(nil, nil, 3),
		table.pack(1, nil, 3, nil),
		table.pack(1, 2, 3, 4, 5, nil),
	}
	local sig = Signal.new()
	local seen: { string } = {}
	for _ = 1, 6 do
		sig:Connect(function(...: any)
			table.insert(seen, describe(...))
		end)
	end
	for idx, args in cases do
		table.clear(seen)
		local expected = describe(table.unpack(args, 1, args.n))
		-- Fire twice to exercise both flat build and cached flat path.
		sig:Fire(table.unpack(args, 1, args.n))
		sig:Fire(table.unpack(args, 1, args.n))
		assert(#seen == 12, `case {idx}: expected 12 calls, got {#seen}`)
		for j = 1, 12 do
			assert(seen[j] == expected, `case {idx} call {j}: expected {expected}, got {seen[j]}`)
		end
	end
end

-- 4. Flat-array mid-fire mutation + nested fire rebuilding _flat + yield/error handoffs.
do
	local warnings: { string } = {}
	local Signal = load(warnings)

	-- 4a. Listener 1 disconnects Listener 2, triggers nested Fire (which rebuilds _flat!), then returns.
	do
		local sig = Signal.new()
		local log: { any } = {}
		local conns: { any } = {}
		local nestedDone = false
		conns[1] = sig:Connect(function(tag: string)
			log[#log + 1] = `1:{tag}`
			if not nestedDone then
				nestedDone = true
				conns[2]:Disconnect()
				sig:Fire("in")
			end
		end)
		conns[2] = sig:Connect(function(tag: string)
			log[#log + 1] = `2:{tag}`
		end)
		conns[3] = sig:Connect(function(tag: string)
			log[#log + 1] = `3:{tag}`
		end)
		conns[4] = sig:Connect(function(tag: string)
			log[#log + 1] = `4:{tag}`
		end)
		-- Prime _flat first with a warm fire? Can't without running listener 1; prime with nestedDone=true first.
		nestedDone = true
		sig:Fire("warm")
		table.clear(log)
		nestedDone = false
		sig:Fire("out")
		expectLog(log, "1:out 1:in 3:in 4:in 3:out 4:out", "flat mutation + nested rebuild")
	end

	-- 4b. Listener 1 calls DisconnectAll, adds 4 brand-new listeners, triggers nested Fire (rebuilds _flat!).
	do
		local sig = Signal.new()
		local log: { any } = {}
		local active = false
		sig:Connect(function(tag: string)
			log[#log + 1] = `old1:{tag}`
			if active then
				active = false
				sig:DisconnectAll()
				for k = 1, 4 do
					sig:Connect(function(t: string)
						log[#log + 1] = `new{k}:{t}`
					end)
				end
				sig:Fire("in")
			end
		end)
		sig:Connect(function(tag: string)
			log[#log + 1] = `old2:{tag}`
		end)
		sig:Fire("warm")
		table.clear(log)
		active = true
		sig:Fire("out")
		expectLog(log, "old1:out new1:in new2:in new3:in new4:in", "DisconnectAll + rebuild in nested fire")
	end

	-- 4c. Mixed yield + error + adaptive burst (>= 2 yields) + mid-burst mutation.
	do
		table.clear(warnings)
		local sig = Signal.new()
		local gate = Gate.new()
		local log: { any } = {}
		local conns: { any } = {}
		local mutated = false
		for i = 1, 6 do
			conns[i] = sig:Connect(function(tag: string)
				log[#log + 1] = `s{i}:{tag}`
				if i == 1 or i == 2 or i == 4 then
					if i == 4 and not mutated then
						mutated = true
						conns[5]:Disconnect()
						sig:Connect(function(t: string)
							log[#log + 1] = `late:{t}`
						end)
					end
					gate.hold()
					log[#log + 1] = `e{i}:{tag}`
				elseif i == 3 then
					error("mid-flat boom")
				end
			end)
		end
		sig:Fire("a")
		expectLog(log, "s1:a s2:a s3:a s4:a s6:a", "adaptive burst + error + mid-burst mutation")
		assert(#warnings == 1 and string.find(warnings[1], "mid-flat boom", 1, true), "mid-flat error warned")
		gate.releaseAll()
		expectLog(log, "e1:a e2:a e4:a", "all yielded burst listeners resumed")
	end
end

-- 5. GC retention while a sibling listener in a cached flat-array fire is STILL suspended.
do
	local Signal = load()
	local sig = Signal.new()
	local gate = Gate.new()
	local holdNow = false
	local weak = setmetatable({}, { __mode = "v" }) :: any

	local function setup()
		sig:Connect(function()
			if holdNow then
				gate.hold()
			end
		end)
		local marker = {}
		weak[1] = marker
		local conn2 = sig:Connect(function()
			local _ = marker
		end)
		-- Warm fire builds `_flat`.
		sig:Fire()
		-- Now suspend listener 1 on the cached flat-array path.
		holdNow = true
		sig:Fire()
		assert(#gate.held == 1, "listener 1 suspended")
		-- Disconnect listener 2 while listener 1 is STILL suspended.
		conn2:Disconnect()
	end
	setup()
	assert(Gate.collected(weak), "disconnected sibling callback must be GC'd even while listener 1 is suspended")
	gate.releaseAll()
end

-- A held worker must not keep a dropped signal alive through its list cursor.
do
	local Signal = load()
	local gate = Gate.new()
	local weak = setmetatable({}, { __mode = "v" }) :: any
	local function setup()
		local sig = Signal.new()
		local marker = {}
		weak[1], weak[2] = sig, marker
		sig:Connect(gate.hold)
		sig:Connect(function() return marker end)
		weak[3] = sig:Once(gate.hold) -- force the linked-list path
		sig:FireImmediate()
	end
	setup()
	assert(#gate.held == 2, "both list listeners suspended")
	assert(Gate.collected(weak), "suspended list listener retained the signal or a sibling")
	gate.releaseAll()
end

-- A failed Wait must not leave a registration that can resume a later yield.
do
	local Signal = load()
	local sig = Signal.new()
	local resumed = false
	local caller = coroutine.create(function()
		local ok = pcall(string.gsub, "x", ".", function()
			return sig:Wait()
		end)
		assert(not ok, "Wait inside gsub must fail")
		coroutine.yield()
		resumed = true
	end)
	assert(coroutine.resume(caller))
	sig:FireImmediate()
	assert(not resumed, "failed Wait resumed an unrelated yield")
	assert(coroutine.resume(caller) and resumed, "caller can still be resumed normally")
end

-- Without task.spawn, coroutine.resume returns waiter errors to the dispatcher.
do
	local warnings = {}
	local Signal = Loader.new({
		task = false,
		warn = function(message: string) table.insert(warnings, message) end,
	}):require("src/init.luau")
	local sig = Signal.new()
	local function arm()
		local waiter = coroutine.create(function()
			sig:Wait()
			error("waiter boom")
		end)
		assert(coroutine.resume(waiter))
	end
	arm()
	sig:FireImmediate()
	arm()
	local hits = 0
	sig:Connect(function() hits += 1 end)
	sig:FireImmediate()
	assert(hits == 1 and #warnings == 2, "waiter errors must be reported once and not interrupt delivery")
	for _, message in warnings do
		assert(string.find(message, "waiter boom", 1, true), "missing waiter error")
	end
end

-- 6. Deferred + Immediate interleaving, Wait node recycling safety, and deferred Once queue stress.
do
	local Signal, resume = deferredPlace()

	-- 6a. FireImmediate does not steal a Once reserved by a pending deferred Fire,
	-- while a Once connected AFTER deferred Fire IS served by FireImmediate.
	do
		local sig = Signal.new()
		local log: { string } = {}
		sig:Once(function(v: string)
			log[#log + 1] = `o1:{v}`
		end)
		sig:Fire("def")
		sig:Once(function(v: string)
			log[#log + 1] = `o2:{v}`
		end)
		sig:FireImmediate("imm")
		expectLog(log, "o2:imm", "FireImmediate skips reserved Once, runs fresh Once")
		resume()
		expectLog(log, "o1:def", "deferred Fire delivers reserved Once")
	end

	-- 6b. DisconnectAll before deferred Wait delivery + new Wait must not alias the cancelled node.
	do
		local sig = Signal.new()
		local log: { string } = {}
		task.spawn(function()
			log[#log + 1] = `w1:{sig:Wait()}`
		end)
		sig:Fire("first")
		sig:DisconnectAll()
		task.spawn(function()
			log[#log + 1] = `w2:{sig:Wait()}`
		end)
		resume()
		expectLog(log, "", "cancelled deferred Wait must not wake new Waiter")
		sig:Fire("second")
		resume()
		expectLog(log, "w2:second", "new Waiter wakes on second fire")
	end

	-- A recycled waiter must forget its reservation even across signals.
	do
		local a, b = Signal.new(), Signal.new()
		local log: { string } = {}
		local function waitFor(sig: any)
			task.spawn(function()
				local value = sig:Wait()
				table.insert(log, value)
			end)
		end
		waitFor(a)
		a:Fire("deferred")
		a:FireImmediate("reserved")
		resume()
		waitFor(b)
		b:FireImmediate("immediate")
		a:Connect(function(v: string) table.insert(log, "listener-" .. v) end)
		waitFor(a)
		a:Fire("mixed")
		a:Fire("later")
		resume()
		expectLog(log, "deferred immediate listener-mixed mixed listener-later", "recycled Wait across delivery modes")
	end

	-- 6c. Large deferred Once queue with selective disconnects before drain.
	do
		local sig = Signal.new()
		local sum = 0
		local expected = 0
		local conns: { any } = {}
		for i = 1, 200 do
			conns[i] = sig:Once(function(v: number)
				sum += v
			end)
			sig:Fire(i)
			if i % 5 == 0 then
				conns[i]:Disconnect()
			else
				expected += i
			end
		end
		-- Extra fires with no unclaimed Once must be no-ops.
		sig:Fire(99999)
		sig:Fire(88888)
		resume()
		assert(sum == expected, `deferred Once stress: expected {expected}, got {sum}`)
	end

	-- 6d. Disconnecting _firstUnclaimed when mixed with Connect listeners.
	do
		local sig = Signal.new()
		local log: { string } = {}
		sig:Connect(function(v: string) log[#log + 1] = `c1:{v}` end)
		local o1 = sig:Once(function(v: string) log[#log + 1] = `o1:{v}` end)
		local c2 = sig:Connect(function(v: string) log[#log + 1] = `c2:{v}` end)
		sig:Once(function(v: string) log[#log + 1] = `o2:{v}` end)
		o1:Disconnect()
		c2:Disconnect()
		sig:Fire("x")
		sig:Fire("y")
		resume()
		expectLog(log, "c1:x o2:x c1:y", "disconnecting _firstUnclaimed preserves remaining Once")
	end
end

-- 7. Randomized differential fuzzing with Connect, Once, Disconnect, DisconnectAll,
-- nested Fire, Yield, and Error against an exact snapshot reference model.
do
	local warnings: { string } = {}
	local Signal = load(warnings)
	local seed = 20261225
	local function rand(n: number): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return math.floor(seed / 65536) % n
	end

	for round = 1, 200 do
		table.clear(warnings)
		local sig = Signal.new()
		local gate = Gate.new()
		local model: { { id: number, once: boolean, connected: boolean, conn: any } } = {}
		local expected: { number } = {}
		local actual: { number } = {}
		local expectedErrors = 0
		local count = 0
		local fires = 0

		local fire: () -> ()
		local stack: { { snapshot: { any }, index: number } } = {}
		local function stepModel()
			local frame = stack[#stack]
			while frame.index <= #frame.snapshot do
				local entry = frame.snapshot[frame.index]
				frame.index += 1
				if entry.connected then
					if entry.once then
						entry.connected = false
					end
					table.insert(expected, entry.id)
					return
				end
			end
		end

		local function addTracked(isOnce: boolean)
			count += 1
			local id = count
			local entry = { id = id, once = isOnce, connected = true, conn = nil :: any }
			table.insert(model, entry)
			local function cb()
				table.insert(actual, id)
				local action = rand(10)
				if action <= 2 and #model > 0 then
					local target = model[1 + rand(#model)]
					target.connected = false
					target.conn:Disconnect()
				elseif action == 3 and count < 24 then
					addTracked(rand(3) == 0)
				elseif action == 4 and fires < 5 then
					fire()
				elseif action == 5 and rand(4) == 0 then
					for _, e in model do
						e.connected = false
					end
					sig:DisconnectAll()
				end
				-- Predict next listener BEFORE yielding or erroring!
				stepModel()
				local outcome = rand(10)
				if outcome == 0 then
					gate.hold()
				elseif outcome == 1 then
					expectedErrors += 1
					error(`fuzz err {id}`)
				end
			end
			entry.conn = if isOnce then sig:Once(cb) else sig:Connect(cb)
		end

		function fire()
			fires += 1
			local snapshot = {}
			for _, e in model do
				if e.connected then
					table.insert(snapshot, e)
				end
			end
			table.insert(stack, { snapshot = snapshot, index = 1 })
			stepModel()
			sig:Fire()
			table.remove(stack)
		end

		for _ = 1, 6 do
			addTracked(rand(4) == 0)
		end
		fire()
		fire()
		gate.releaseAll()
		assert(
			table.concat(expected, ",") == table.concat(actual, ","),
			`fuzz round {round}: expected [{table.concat(expected, ",")}], got [{table.concat(actual, ",")}]`
		)
		assert(
			#warnings == expectedErrors,
			`fuzz round {round}: expected {expectedErrors} warnings, got {#warnings}`
		)
	end
end

finished()
print("signal_edge_cases.spec: all edge-case, retention and fuzz tests passed")
