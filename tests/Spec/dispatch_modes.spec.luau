--!strict
local Loader = require("../Harness/Loader")
local Gate = require("../Harness/Gate")
local task = require("@lune/task")
local finished = Gate.watchdog()
local expectLog = Gate.expectLog
local warnings: { string } = {}
local Signal = Loader.new({
	task = task,
	warn = function(message: string) table.insert(warnings, message) end,
}):require("src/init.luau")

assert(not pcall(Signal.new, "Queue"), "reject misspelled modes")
assert(not pcall(Signal.new, false), "reject non-string modes")
Signal._setFireBehavior("Deferred")
do
	local log = {}
	for _, mode in { "Roblox", "Queued", "Snapshot" } do
		local sig = Signal.new(mode)
		sig:Connect(function() table.insert(log, mode) end)
		sig:Fire()
	end
	expectLog(log, "Queued Snapshot", "only Roblox follows the place")
	Gate.waitUntil(function() return #log > 0 end)
	expectLog(log, "Roblox", "explicit default defers")
end
Signal._setFireBehavior("Immediate")

for _, mode in { "Roblox", "Queued", "Snapshot" } do
	local sig = Signal.new(mode)
	local log = {}
	local second
	sig:Connect(function(id: number)
		table.insert(log, `a{id}`)
		if id == 1 then
			sig:Fire(2)
			second:Disconnect()
			sig:Connect(function(i: number) table.insert(log, `c{i}`) end)
		end
	end)
	second = sig:Connect(function(id: number) table.insert(log, `b{id}`) end)
	sig:Fire(0) -- prime the immutable cache
	expectLog(log, "a0 b0", mode)
	sig:Fire(1)
	local expected = if mode == "Roblox" then "a1 a2 b2" elseif mode == "Queued" then "a1 a2 c2" else "a1 b1 a2 b2"
	expectLog(log, expected, mode .. " mutation and reentrancy")
	assert(not second.Connected)
	sig:Fire(3)
	expectLog(log, "a3 c3", mode .. " next fire")
end

for _, mode in { "Queued", "Snapshot" } do
	local snapshot = mode == "Snapshot"
	local log = {}
	local sig, other = Signal.new(mode), Signal.new(mode)
	-- Same-signal FireImmediate obeys FIFO too. Other signals run immediately.
	other:Connect(function()
		table.insert(log, "other")
		sig:FireImmediate(2, nil, "x", nil)
	end)
	sig:Connect(function(...)
		local id = ...
		table.insert(log, `a{id}/{select("#", ...)}`)
		if id == 1 then
			other:Fire()
			sig:Fire(3)
		elseif id == 2 then
			assert(select(3, ...) == "x")
			sig:Fire(4)
		end
	end)
	sig:Connect(function(id) table.insert(log, `b{id}`) end)
	sig:FireImmediate(1)
	expectLog(log, "a1/1 other b1 a2/4 b2 a3/1 b3 a4/1 b4", mode .. " FIFO and arity")

	-- Cross-signal enqueues accumulate before the outer listener returns.
	-- Exercise empty entries, single nils and packed arguments across buffer reuse.
	do
		local queue = Signal.new(mode)
		local source = Signal.new(mode)
		local marker = {}
		local seen = {}
		source:Connect(function()
			queue:Fire()
			queue:Fire(nil)
			queue:Fire(false)
			queue:Fire(marker)
			queue:Fire(nil, marker, nil)
			queue:Fire("tail")
		end)
		queue:Connect(function(...)
			if (...) == "start" then
				source:Fire()
			else
				table.insert(seen, table.pack(...))
			end
		end)
		for _ = 1, 3 do
			queue:Fire("start")
			assert(#seen == 6 and seen[1].n == 0 and seen[2].n == 1 and seen[2][1] == nil)
			assert(seen[3][1] == false and seen[4][1] == marker)
			assert(seen[5].n == 3 and seen[5][1] == nil and seen[5][2] == marker and seen[5][3] == nil)
			assert(seen[6][1] == "tail")
			table.clear(seen)
		end
	end

	-- An externally closed hot worker must be replaced before invoking the
	-- next callback. The replacement still has to support nested delivery.
	do
		local worker: thread? = nil
		local hot = Signal.new(mode)
		hot:Connect(function(n)
			worker = coroutine.running()
			if n == 1 then
				hot:Fire(2)
				table.insert(log, "return")
			elseif n == 2 then
				table.insert(log, "nested")
			end
		end)
		hot:Fire(0)
		task.cancel(worker :: thread)
		hot:Fire(1)
		expectLog(log, if snapshot then "nested return" else "return nested", mode .. " cancelled worker replacement")
	end

	-- A direct nested Snapshot call observes its delivery before returning.
	-- A second nested call from the resumed listener must obey the same rule.
	sig:DisconnectAll()
	sig:Once(function()
		table.insert(log, "start")
		sig:Connect(function(v) table.insert(log, v) end)
		sig:Fire("one")
		table.insert(log, "between")
		sig:FireImmediate("two")
		table.insert(log, "end")
	end)
	sig:Fire()
	expectLog(log, if snapshot then "start one between two end" else "start between end one two", mode .. " nested return")

	sig:DisconnectAll()
	local burst = Gate.new()
	sig:Connect(burst.hold)
	sig:Connect(burst.hold)
	sig:Once(function()
		sig:Fire("nested")
		table.insert(log, "return")
	end)
	sig:Connect(function(tag) table.insert(log, tag) end)
	sig:Fire("outer")
	expectLog(log, if snapshot then "outer nested return" else "return outer nested", mode .. " burst handoff")
	assert(#burst.held == 4)
	burst.releaseAll()

	sig:DisconnectAll()
	local gate = Gate.new()
	local once
	sig:Connect(function()
		table.insert(log, "first")
		sig:DisconnectAll()
		sig:Once(function(tag) table.insert(log, tag) end)
		sig:Fire("next")
		gate.hold()
		table.insert(log, "resumed")
	end)
	once = sig:Once(function()
		assert(not once.Connected)
		table.insert(log, "once")
		error("expected listener failure")
	end)
	local waiter = task.spawn(function()
		local first, _, third = sig:Wait()
		table.insert(log, first .. third)
	end)
	sig:Connect(function() table.insert(log, "last") end)
	sig:Fire("w", nil, "ait")
	expectLog(log, if snapshot then "first once wait last next" else "first next", mode .. " DisconnectAll")
	assert(not once.Connected and #warnings == (if snapshot then 1 else 0))
	table.clear(warnings)
	if not snapshot then task.cancel(waiter) end
	gate.releaseAll()
	expectLog(log, "resumed", mode .. " yielded worker does not replay siblings")

	-- A waiter that re-arms and a Once added during delivery see the next fire.
	sig:Destroy()
	task.spawn(function()
		local a = sig:Wait()
		table.insert(log, a)
		local b = sig:Wait()
		table.insert(log, b)
	end)
	sig:Once(function()
		sig:Once(function() table.insert(log, "new") end)
		sig:Fire("second")
	end)
	sig:Fire("first")
	expectLog(log, "first second new", mode .. " one-shots")

	-- Neither an active worker nor a drained queue should retain old callbacks.
	local weak = setmetatable({}, { __mode = "v" }) :: any
	local function setup()
		local marker, payload = {}, {}
		weak[1], weak[2] = marker, payload
		sig:Connect(gate.hold)
		sig:Connect(function(tag)
			if tag == "start" then sig:Fire(payload) end
			return marker
		end)
		sig:Fire("start")
		sig:Destroy()
	end
	setup()
	-- The second held invocation legitimately has payload as its argument.
	gate.release(2)
	assert(Gate.collected(weak), mode .. " retained disconnected sibling or queued payload")
	gate.release(1)

	local single = Gate.new()
	local function holdSingle()
		local dropped = Signal.new(mode)
		weak[1] = dropped
		dropped:Connect(single.hold)
		dropped:Fire()
	end
	holdSingle()
	assert(Gate.collected(weak), mode .. " held single listener retained signal")
	single.releaseAll()

	local count = 0
	sig:Connect(function()
		count += 1
		if count < 11000 then sig:Fire() end
	end)
	local ok, err = pcall(sig.Fire, sig)
	assert(not ok and count == 10001 and string.find(tostring(err), "nested fires", 1, true), mode .. " bounded drain")
	sig:Destroy()
	sig:Once(function() table.insert(log, "healthy") end)
	sig:Fire()
	expectLog(log, "healthy", mode .. " recovery after overflow")
	assert(#warnings == 0, table.concat(warnings, "\n"))
end

-- Cross-signal Queued <-> Snapshot nesting with self-reentrancy on both sides,
-- plus nested overflow recovery without wedging the outer signal.
do
	local log = {}
	local qSig = Signal.new("Queued")
	local sSig = Signal.new("Snapshot")
	qSig:Connect(function(v)
		table.insert(log, `q1:{v}`)
		if v == 1 then
			sSig:Fire(10)
			qSig:Fire(2)
		end
	end)
	qSig:Connect(function(v)
		table.insert(log, `q2:{v}`)
	end)
	sSig:Connect(function(v)
		table.insert(log, `s1:{v}`)
		if v == 10 then
			qSig:Fire(3)
			sSig:Fire(20)
			table.insert(log, "s1:after")
		end
	end)
	sSig:Connect(function(v)
		table.insert(log, `s2:{v}`)
	end)
	qSig:Fire(1)
	expectLog(log, "q1:1 s1:10 s2:10 s1:20 s2:20 s1:after q2:1 q1:3 q2:3 q1:2 q2:2", "mixed Queued/Snapshot nesting")

	-- Nested overflow inside an outer ordered fire must warn once and leave
	-- both signals reusable.
	local outer = Signal.new("Snapshot")
	local inner = Signal.new("Queued")
	local innerCount = 0
	inner:Connect(function()
		innerCount += 1
		if innerCount < 11000 then inner:Fire() end
	end)
	outer:Connect(function(v)
		table.insert(log, `o1:{v}`)
		if v == 1 then inner:Fire() end
	end)
	outer:Connect(function(v)
		table.insert(log, `o2:{v}`)
	end)
	outer:Fire(1)
	expectLog(log, "o1:1 o2:1", "outer completes after inner overflow")
	assert(innerCount == 10001 and #warnings == 1 and string.find(warnings[1], "nested fires", 1, true), "inner overflow warned")
	table.clear(warnings)
	inner:Destroy()
	inner:Once(function() table.insert(log, "inner-ok") end)
	inner:Fire()
	outer:Fire(2)
	expectLog(log, "inner-ok o1:2 o2:2", "both signals healthy after nested overflow")

	-- Yielding before a trailing Wait target in a 2-listener Snapshot signal.
	local trailing = Signal.new("Snapshot")
	local holdGate = Gate.new()
	trailing:Connect(function(tag)
		table.insert(log, `lead:{tag}`)
		holdGate.hold()
	end)
	task.spawn(function()
		local tag = trailing:Wait()
		table.insert(log, `wait:{tag}`)
	end)
	trailing:Fire("go")
	expectLog(log, "lead:go wait:go", "trailing Wait after yield")
	holdGate.releaseAll()

	-- Non-yieldable C-call boundary inside a Snapshot listener enqueues cleanly.
	local cbound = Signal.new("Snapshot")
	cbound:Connect(function(n)
		table.insert(log, `c:{n}`)
		if n == 1 then
			string.gsub("a", "a", function()
				cbound:Fire(2)
				return "a"
			end)
			table.insert(log, "c:post")
		end
	end)
	cbound:Fire(1)
	expectLog(log, "c:1 c:post c:2", "Snapshot non-yieldable C boundary enqueues without error")
	assert(#warnings == 0, table.concat(warnings, "\n"))
end

finished()
print("dispatch_modes.spec: all dispatch modes passed")
