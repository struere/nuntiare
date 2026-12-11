--!strict
-- The standalone signal as a Roblox signal: every Connect and Once callback may
-- yield or error without holding up Fire, the other listeners or later fires;
-- argument counts survive; and nothing finished, disconnected or cancelled is
-- kept alive or reused while it is still running.

local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local finished = Gate.watchdog()
local task = require("@lune/task")

local warnings: { string } = {}
local Signal = Loader.new({
	task = task,
	warn = function(...: any)
		local parts = {}
		for i = 1, select("#", ...) do
			parts[i] = tostring(select(i, ...))
		end
		warnings[#warnings + 1] = table.concat(parts, " ")
	end,
}):require("src/init.luau")
local expectLog = Gate.expectLog

-- 1. A yielding Connect callback: Fire returns, later listeners and later fires
-- run, each invocation keeps its own arguments, and they resume in any order.
do
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	sig:Connect(function(n: number, tag: string)
		log[#log + 1] = `a{n}{tag}`
		gate.hold()
		log[#log + 1] = `A{n}{tag}`
	end)
	sig:Connect(function(n: number, tag: string)
		log[#log + 1] = `b{n}{tag}`
	end)
	local firing = coroutine.running()
	sig:Fire(1, "x")
	log[#log + 1] = "returned"
	assert(coroutine.running() == firing, "Fire returns on the firing thread")
	expectLog(log, "a1x b1x returned", "first fire")
	sig:Fire(2, "y")
	expectLog(log, "a2y b2y", "second fire while the first is suspended")
	assert(gate.held[1] ~= gate.held[2], "a suspended invocation keeps its thread to itself")
	assert(gate.held[1] ~= firing and gate.held[2] ~= firing, "callbacks do not run on the firing thread")
	gate.release(2)
	gate.release(1)
	expectLog(log, "A2y A1x", "resumed out of order with their own arguments")
end

-- 2. Callbacks start in connection order, yielding ones included.
do
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	for i = 1, 8 do
		sig:Connect(function()
			log[#log + 1] = i
			if i % 2 == 1 then
				gate.hold()
				log[#log + 1] = -i
			end
		end)
	end
	sig:Fire()
	expectLog(log, "1 2 3 4 5 6 7 8", "start order")
	gate.releaseAll()
	expectLog(log, "-1 -3 -5 -7", "release order")
end

-- 3. Once yields the same way, is already disconnected inside its callback, and
-- does not run again however soon the signal fires.
do
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	local conn: any
	conn = sig:Once(function(n: number)
		log[#log + 1] = `once{n}:{conn.Connected}`
		sig:Fire(n + 1)
		conn:Disconnect()
		gate.hold()
		log[#log + 1] = `done{n}`
	end)
	sig:Connect(function(n: number)
		log[#log + 1] = `c{n}`
	end)
	assert(conn.Connected, "connected before firing")
	sig:Fire(1)
	expectLog(log, "once1:false c2 c1", "re-fired inside the Once callback")
	assert(not conn.Connected, "disconnected after firing")
	sig:Fire(3)
	expectLog(log, "c3", "later fire while Once is suspended")
	conn:Disconnect()
	gate.releaseAll()
	expectLog(log, "done1", "Once resumes once")
end

-- 4. Argument counts: none, and interior and trailing nils.
do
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
		table.pack(1, nil),
		table.pack(nil, 2),
		table.pack(nil, nil, 3, nil, nil),
		table.pack(false, nil, "z", nil),
		table.pack(1, 2, 3, 4, 5, 6, 7, 8, 9, nil),
	}
	for index, args in cases do
		local expected = describe(table.unpack(args, 1, args.n))
		for _, method in { "Connect", "Once", "ConnectAsync" } do
			local sig = Signal.new()
			local seen: { string } = {}
			local function record(...: any)
				seen[#seen + 1] = describe(...)
			end
			sig[method](sig, record)
			sig[method](sig, record)
			sig:Fire(table.unpack(args, 1, args.n))
			assert(
				#seen == 2 and seen[1] == expected and seen[2] == expected,
				`{method} case {index}: expected {expected}, got {table.concat(seen, " ")}`
			)
		end
		local sig = Signal.new()
		local got: { string } = {}
		for i = 1, 3 do
			task.spawn(function()
				got[i] = describe(sig:Wait())
			end)
		end
		sig:Fire(table.unpack(args, 1, args.n))
		for i = 1, 3 do
			assert(got[i] == expected, `Wait case {index}, waiter {i}: expected {expected}, got {tostring(got[i])}`)
		end
	end
end

-- 5. Several waiters resume in the order they waited; one that yields or waits
-- again holds up neither the rest nor the next fire.
do
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	task.spawn(function()
		-- Waited first: `log[#log + 1] =` would fix the index before yielding.
		local value = sig:Wait()
		log[#log + 1] = `w1:{value}`
		gate.hold()
		log[#log + 1] = "w1-resumed"
	end)
	task.spawn(function()
		for _ = 1, 2 do
			local value = sig:Wait()
			log[#log + 1] = `w2:{value}`
		end
	end)
	sig:Connect(function(n: number)
		log[#log + 1] = `c:{n}`
	end)
	sig:Fire(1)
	expectLog(log, "w1:1 w2:1 c:1", "waiters and listeners in order")
	sig:Fire(2)
	expectLog(log, "c:2 w2:2", "re-armed waiter runs from its new place")
	gate.releaseAll()
	expectLog(log, "w1-resumed", "the first waiter resumes")
end

-- 6. Errors before and after a yield warn once each, and stay with the
-- invocation that raised them.
for _, method in { "Connect", "Once", "ConnectAsync" } do
	table.clear(warnings)
	local once = method == "Once"
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	sig[method](sig, function()
		error(`{method} before`)
	end)
	sig[method](sig, function()
		log[#log + 1] = "held"
		gate.hold()
		error(`{method} after`)
	end)
	sig:Connect(function()
		log[#log + 1] = "ok"
	end)
	sig:Fire()
	expectLog(log, "held ok", `{method}: errors do not stop the fire`)
	assert(#warnings == 1 and string.find(warnings[1], `{method} before`, 1, true), `{method}: warned before the yield`)
	-- release() fails the spec if the error reaches the resumer.
	gate.release(1)
	assert(#warnings == 2 and string.find(warnings[2], `{method} after`, 1, true), `{method}: warned after the yield`)
	sig:Fire()
	expectLog(log, if once then "ok" else "held ok", `{method}: the next fire works`)
	if not once then
		gate.release(2)
		assert(#warnings == 4, `{method}: both errors warn again, got {#warnings}`)
	end
end

-- 7. A cancelled callback never resumes and its thread serves nothing else.
for _, method in { "Connect", "Once", "ConnectAsync" } do
	local once = method == "Once"
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	local function listener(n: number)
		log[#log + 1] = `s{n}`
		gate.hold()
		log[#log + 1] = `e{n}`
	end
	sig[method](sig, listener)
	sig:Fire(1)
	local cancelled = gate.held[1]
	task.cancel(cancelled)
	assert(coroutine.status(cancelled) == "dead", `{method}: cancelled`)
	if once then
		sig:Once(listener)
	end
	sig:Fire(2)
	sig:Connect(function(n: number)
		log[#log + 1] = `other{n}`
	end)
	if once then
		sig:Once(listener)
	end
	sig:Fire(3)
	assert(gate.held[2] ~= cancelled and gate.held[3] ~= cancelled, `{method}: fresh threads`)
	gate.release(3)
	gate.release(2)
	expectLog(
		log,
		if once then "s1 s2 other3 s3 e3 e2" else "s1 s2 s3 other3 e3 e2",
		`{method}: after a cancel`
	)
end

-- 8. Suspended invocations never share a thread, over repeated bursts.
do
	local sig = Signal.new()
	local gate = Gate.new()
	local finished: { [number]: number } = {}
	sig:Connect(function(n: number)
		gate.hold()
		finished[n] = (finished[n] or 0) + 1
	end)
	local n = 0
	for burst = 1, 3 do
		for _ = 1, 40 do
			n += 1
			sig:Fire(n)
		end
		local seen: { [thread]: boolean } = {}
		for _, thread in gate.held do
			assert(not seen[thread], `burst {burst}: a suspended thread was reused`)
			seen[thread] = true
		end
		assert(#gate.held == 40, `burst {burst}: all 40 started`)
		gate.releaseAll()
	end
	for i = 1, n do
		assert(finished[i] == 1, `invocation {i} finished {tostring(finished[i])} times`)
	end
end

-- 9. Mutation made before a yield applies to the same fire; DisconnectAll and
-- nested fires from a yielding callback behave as without one.
do
	local sig = Signal.new()
	local gate = Gate.new()
	local log: { any } = {}
	local conns: { any } = {}
	local first = true
	conns[1] = sig:Connect(function(n: number)
		log[#log + 1] = `1@{n}`
		if first then
			first = false
			conns[2]:Disconnect()
			sig:Connect(function(m: number)
				log[#log + 1] = `new@{m}`
			end)
			sig:Fire(n + 1)
			conns[1]:Disconnect()
			assert(not conns[1].Connected, "disconnected itself")
			gate.hold()
			conns[1]:Disconnect()
			log[#log + 1] = "resumed"
		end
	end)
	conns[2] = sig:Connect(function()
		log[#log + 1] = 2
	end)
	conns[3] = sig:Connect(function(n: number)
		log[#log + 1] = `3@{n}`
	end)
	sig:Fire(0)
	expectLog(log, "1@0 1@1 3@1 new@1 3@0", "mutation then nested fire, then yield")
	gate.releaseAll()
	expectLog(log, "resumed", "resuming runs no listener again")

	local gone = Signal.new()
	gone:Connect(function()
		log[#log + 1] = "a"
		gone:DisconnectAll()
		gate.hold()
		log[#log + 1] = "resumed"
	end)
	gone:Connect(function()
		log[#log + 1] = "b"
	end)
	gone:Fire()
	gone:Fire()
	expectLog(log, "a", "DisconnectAll before a yield stops the fire")
	gate.releaseAll()
	expectLog(log, "resumed", "the suspended callback still finishes")
end

-- 10. Retention. Each case builds its values inside `setup`, so only the signal
-- machinery could keep them alive; `keep` holds what a caller would retain.
local function released(label: string, setup: (keep: { any }) -> { any })
	local keep: { any } = {}
	local weak = setmetatable({}, { __mode = "v" }) :: any
	local values = setup(keep)
	for i, value in values do
		weak[i] = value
	end
	table.clear(values)
	assert(Gate.collected(weak), `{label}: still referenced`)
	assert(#keep > 0, `{label}: nothing retained`)
end

-- A callback with an upvalue of its own, so the probe cannot be shared.
local function callback(): (any, () -> ())
	local marker = {}
	return marker, function()
		local _ = marker
	end
end

for _, method in { "Connect", "Once", "ConnectAsync" } do
	released(`{method}: a disconnected callback`, function(keep)
		local sig = Signal.new()
		local marker, fn = callback()
		local conn = sig[method](sig, fn)
		sig:Fire()
		conn:Disconnect()
		table.insert(keep, sig)
		table.insert(keep, conn)
		return { marker }
	end)

	released(`{method}: a payload after its callback returned`, function(keep)
		local sig = Signal.new()
		local payload, extra = {}, {}
		local conn = sig[method](sig, function() end)
		sig:Fire(payload, nil, extra)
		table.insert(keep, sig)
		table.insert(keep, conn)
		return { payload, extra }
	end)

	released(`{method}: payloads and callbacks after a yielding burst`, function(keep)
		local sig = Signal.new()
		local gate = Gate.new()
		local marker = {}
		local function fn(_payload: any)
			local _ = marker
			gate.hold()
		end
		local payloads = {}
		for i = 1, 16 do
			sig[method](sig, fn)
			payloads[i] = {}
			sig:Fire(payloads[i])
		end
		gate.releaseAll()
		sig:DisconnectAll()
		table.insert(keep, sig)
		return { marker, payloads[1], payloads[2], payloads[16] }
	end)

	released(`{method}: a payload whose callback errored after a yield`, function(keep)
		local sig = Signal.new()
		local gate = Gate.new()
		local payload = {}
		sig[method](sig, function(_payload: any)
			gate.hold()
			error("retention boom")
		end)
		sig:Fire(payload)
		gate.releaseAll()
		table.insert(keep, sig)
		return { payload }
	end)

	released(`{method}: a cancelled callback`, function(keep)
		local sig = Signal.new()
		local gate = Gate.new()
		local marker, payload = {}, {}
		local conn = sig[method](sig, function(_payload: any)
			local _ = marker
			gate.hold()
		end)
		sig:Fire(payload)
		task.cancel(gate.held[1])
		table.clear(gate.held)
		conn:Disconnect()
		table.insert(keep, sig)
		table.insert(keep, conn)
		return { marker, payload }
	end)
end

released("Wait: a delivered payload", function(keep)
	local sig = Signal.new()
	local payload = {}
	task.spawn(function()
		sig:Wait()
	end)
	sig:Fire(payload)
	table.insert(keep, sig)
	return { payload }
end)

finished()
print("signal_yield.spec: all yielding, arity, cancellation and retention tests passed")
