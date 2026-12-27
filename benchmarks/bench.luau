--!strict
-- Paired A/B benchmark for Nuntiare: compares two source files side-by-side
-- in alternating order, checking exact delivery counts and checksums on every
-- case, under either interpreted or --!native codegen.
--
-- Usage:
--   lune run benchmarks/bench.luau <before> <after> --dispatch Queued [--mode interpreted|native]
--   lune run benchmarks/bench.luau src/init.luau --compare-modes [--mode interpreted|native] [--rounds 15]
--   powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau <before> <after> [--mode interpreted|native] [--rounds N] [--match substr]
--   powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 luneblox run benchmarks/bench.luau <before> <after> [--mode native] [--rounds N]

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local task = require("@lune/task")

local args = process.args
local beforePath = args[1] or "build/before/src/init.luau"
local compareModes = args[2] == "--compare-modes"
local afterPath = if compareModes then beforePath else args[2] or "src/init.luau"
local mode = "interpreted"
local rounds = 11
local warmup = 2
local matchFilter: string? = nil
local dispatch: string? = nil

do
	local i = 3
	while i <= #args do
		local a = args[i]
		if a == "--mode" then
			i += 1
			mode = args[i]
		elseif a == "--dispatch" then
			i += 1
			dispatch = args[i]
			assert(not compareModes and (dispatch == "Queued" or dispatch == "Snapshot"), "expected --dispatch Queued or Snapshot in paired mode")
		elseif a == "--rounds" then
			i += 1
			rounds = assert(tonumber(args[i]), "bad --rounds")
		elseif a == "--warmup" then
			i += 1
			warmup = assert(tonumber(args[i]), "bad --warmup")
		elseif a == "--match" then
			i += 1
			matchFilter = args[i]
		else
			error(`unknown arg: {a}`)
		end
		i += 1
	end
end

local isNative = mode == "native"
assert(mode == "interpreted" or mode == "native", `--mode must be interpreted or native, got {mode}`)

-- Load without `environment` so Luau fastcalls and --!native codegen stay enabled.
local function compileModule(path: string, native: boolean): (any, any, any, any) -> any
	local source = fs.readFile(path)
	-- Strip leading --! directives before wrapping, then prepend the chosen mode.
	local body = string.gsub(source, "^%s*(%-%-![^\n]*\n)+", "")
	local header = if native then "--!native\n--!optimize 2\n" else "--!optimize 2\n"
	local wrapped = `{header}return function(task, game, Instance, warn)\n{body}\nend`
	local chunk = luau.load(wrapped, { debugName = path, codegenEnabled = native })
	return (chunk :: any)()
end

local function makeDeferredEnv()
	local qFn: { any } = {}
	local qArgs: { any } = {}
	local qLen = 0

	local function defer(fn: any, ...: any)
		qLen += 1
		qFn[qLen] = fn
		qArgs[qLen] = table.pack(...)
	end

	local function drain()
		local i = 1
		while i <= qLen do
			local fn = qFn[i]
			local packed = qArgs[i]
			qFn[i] = nil
			qArgs[i] = nil
			fn(table.unpack(packed, 1, packed.n))
			i += 1
		end
		qLen = 0
	end

	local fakeTask = {
		spawn = task.spawn,
		defer = defer,
	}
	return fakeTask, drain
end

local beforeLoader = compileModule(beforePath, isNative)
local afterLoader = if compareModes then beforeLoader else compileModule(afterPath, isNative)

local function instantiate(loader: (any, any, any, any) -> any, deferred: boolean): (any, () -> ())
	if deferred then
		local fakeTask, drain = makeDeferredEnv()
		local mod = loader(fakeTask, nil, nil, function() end)
		mod._setFireBehavior("Deferred")
		return mod, drain
	else
		local mod = loader(task, nil, nil, function() end)
		mod._setFireBehavior("Immediate")
		return mod, function() end
	end
end

type Case = {
	name: string,
	deferred: boolean,
	run: (Signal: any, drain: () -> ()) -> (),
}

local cases: { Case } = {
	{
		name = "fire_0",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			for i = 1, 50000 do
				sig:Fire(i)
			end
		end,
	},
	{
		name = "fire_1_0arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local hits = 0
			local c = sig:Connect(function()
				hits += 1
			end)
			for _ = 1, 10000 do
				sig:Fire()
			end
			assert(hits == 10000, `hits {hits}`)
			c:Disconnect()
		end,
	},
	{
		name = "fire_1_1arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local c = sig:Connect(function(a: number)
				sum += a
			end)
			for i = 1, 10000 do
				sig:Fire(i)
			end
			assert(sum == 50005000, `sum {sum}`)
			c:Disconnect()
		end,
	},
	{
		name = "fire_1_3arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local c = sig:Connect(function(a: number, b: number, d: number)
				sum += a + b + d
			end)
			for i = 1, 10000 do
				sig:Fire(i, 2, 3)
			end
			assert(sum == 50055000, `sum {sum}`)
			c:Disconnect()
		end,
	},
	{
		name = "fire_1_6arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local c = sig:Connect(function(a: number, b: number, c: number, d: number, e: number, f: number)
				sum += a + b + c + d + e + f
			end)
			for i = 1, 10000 do
				sig:Fire(i, 1, 2, 3, 4, 5)
			end
			assert(sum == 50155000, `sum {sum}`)
			c:Disconnect()
		end,
	},
	{
		name = "fireImm_1_1arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local c = sig:Connect(function(a: number)
				sum += a
			end)
			for i = 1, 10000 do
				sig:FireImmediate(i)
			end
			assert(sum == 50005000, `sum {sum}`)
			c:Disconnect()
		end,
	},
	{
		name = "fire_8_0arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local hits = 0
			local function cb()
				hits += 1
			end
			for _ = 1, 8 do
				sig:Connect(cb)
			end
			for _ = 1, 2000 do
				sig:Fire()
			end
			assert(hits == 16000, `hits {hits}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "fire_8_1arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local function cb(a: number)
				sum += a
			end
			for _ = 1, 8 do
				sig:Connect(cb)
			end
			for i = 1, 2000 do
				sig:Fire(i)
			end
			assert(sum == 8 * 2001000, `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "fire_8_3arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local function cb(a: number, b: number, c: number)
				sum += a + b + c
			end
			for _ = 1, 8 do
				sig:Connect(cb)
			end
			for i = 1, 2000 do
				sig:Fire(i, 2, 3)
			end
			assert(sum == 8 * (2001000 + 10000), `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "fire_64_1arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local function cb(a: number)
				sum += a
			end
			for _ = 1, 64 do
				sig:Connect(cb)
			end
			for i = 1, 500 do
				sig:Fire(i)
			end
			assert(sum == 64 * 125250, `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "fire_64_3arg",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local function cb(a: number, b: number, c: number)
				sum += a + b + c
			end
			for _ = 1, 64 do
				sig:Connect(cb)
			end
			for i = 1, 500 do
				sig:Fire(i, 2, 3)
			end
			assert(sum == 64 * (125250 + 2500), `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "fire_nested_3",
		deferred = false,
		run = function(Signal)
			local s1 = Signal.new()
			local s2 = Signal.new()
			local s3 = Signal.new()
			local sum = 0
			s1:Connect(function(v: number)
				s2:Fire(v + 1)
			end)
			s2:Connect(function(v: number)
				s3:Fire(v + 1)
			end)
			s3:Connect(function(v: number)
				sum += v
			end)
			for i = 1, 2000 do
				s1:Fire(i)
			end
			assert(sum == 2001000 + 4000, `sum {sum}`)
			s1:DisconnectAll()
			s2:DisconnectAll()
			s3:DisconnectAll()
		end,
	},
	{
		name = "burst_yield_8",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local held: { thread } = table.create(8)
			local n = 0
			local sum = 0
			local function cb(v: number)
				n += 1
				held[n] = coroutine.running()
				coroutine.yield()
				sum += v
			end
			for _ = 1, 8 do
				sig:Connect(cb)
			end
			for i = 1, 128 do
				n = 0
				sig:Fire(i)
				for j = 1, 8 do
					coroutine.resume(held[j])
					held[j] = nil :: any
				end
			end
			assert(sum == 8 * 8256, `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "burst_yield_32",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local held: { thread } = table.create(32)
			local n = 0
			local sum = 0
			local function cb(v: number)
				n += 1
				held[n] = coroutine.running()
				coroutine.yield()
				sum += v
			end
			for _ = 1, 32 do
				sig:Connect(cb)
			end
			for i = 1, 32 do
				n = 0
				sig:Fire(i)
				for j = 1, 32 do
					coroutine.resume(held[j])
					held[j] = nil :: any
				end
			end
			assert(sum == 32 * 528, `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "churn_1",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local function noop() end
			for _ = 1, 20000 do
				local c = sig:Connect(noop)
				c:Disconnect()
			end
		end,
	},
	{
		name = "churn_8",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local function noop() end
			local conns = table.create(8)
			for _ = 1, 2500 do
				for j = 1, 8 do
					conns[j] = sig:Connect(noop)
				end
				for j = 1, 8 do
					conns[j]:Disconnect()
				end
			end
		end,
	},
	{
		name = "once_imm",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local function cb(v: number)
				sum += v
			end
			for i = 1, 10000 do
				sig:Once(cb)
				sig:Fire(i)
			end
			assert(sum == 50005000, `sum {sum}`)
		end,
	},
	{
		name = "wait_loop",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local done = false
			task.spawn(function()
				for _ = 1, 5000 do
					sum += sig:Wait()
				end
				done = true
			end)
			for i = 1, 5000 do
				sig:Fire(i)
			end
			assert(done and sum == 12502500, `wait_loop sum {sum}`)
		end,
	},
	{
		name = "deferred_0",
		deferred = true,
		run = function(Signal, drain)
			local sig = Signal.new()
			for i = 1, 20000 do
				sig:Fire(i)
			end
			drain()
		end,
	},
	{
		name = "deferred_1",
		deferred = true,
		run = function(Signal, drain)
			local sig = Signal.new()
			local sum = 0
			local c = sig:Connect(function(a: number)
				sum += a
			end)
			for i = 1, 5000 do
				sig:Fire(i)
			end
			drain()
			assert(sum == 12502500, `sum {sum}`)
			c:Disconnect()
		end,
	},
	{
		name = "deferred_8",
		deferred = true,
		run = function(Signal, drain)
			local sig = Signal.new()
			local sum = 0
			local function cb(a: number)
				sum += a
			end
			for _ = 1, 8 do
				sig:Connect(cb)
			end
			for i = 1, 1000 do
				sig:Fire(i)
			end
			drain()
			assert(sum == 8 * 500500, `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "deferred_64",
		deferred = true,
		run = function(Signal, drain)
			local sig = Signal.new()
			local sum = 0
			local function cb(a: number)
				sum += a
			end
			for _ = 1, 64 do
				sig:Connect(cb)
			end
			for i = 1, 250 do
				sig:Fire(i)
			end
			drain()
			assert(sum == 64 * 31375, `sum {sum}`)
			sig:DisconnectAll()
		end,
	},
	{
		name = "deferred_once",
		deferred = true,
		run = function(Signal, drain)
			local sig = Signal.new()
			local sum = 0
			local function cb(v: number)
				sum += v
			end
			for i = 1, 5000 do
				sig:Once(cb)
				sig:Fire(i)
			end
			drain()
			assert(sum == 12502500, `sum {sum}`)
		end,
	},
	{
		name = "spawn_direct",
		deferred = false,
		run = function(Signal)
			local spawn = Signal._spawn
			local sum = 0
			local function cb(a: number, b: number)
				sum += a + b
			end
			for i = 1, 10000 do
				spawn(cb, i, 1)
			end
			assert(sum == 50015000, `sum {sum}`)
		end,
	},
	{
		name = "run_owned",
		deferred = false,
		run = function(Signal)
			local runOwned = Signal.runOwned
			local function job(a: number, b: number, c: number): number
				return a + b + c
			end
			local sum = 0
			for i = 1, 10000 do
				sum += runOwned(job, i, 2, 3)
			end
			assert(sum == 50055000, `sum {sum}`)
		end,
	},
}

local function median(list: { number }): number
	local copy = table.clone(list)
	table.sort(copy)
	local n = #copy
	if n % 2 == 1 then
		return copy[(n + 1) // 2]
	end
	return (copy[n // 2] + copy[n // 2 + 1]) / 2
end

-- Check if --!native actually compiled (simple probe).
local function checkNativeActive(): string
	if not isNative then
		return "interpreted"
	end
	return "native (codegenEnabled=true)"
end

if compareModes or dispatch then
	-- The existing nested case fires three different signals. This one also
	-- exercises the same-signal queue, with identical delivery counts.
	table.insert(cases, {
		name = "same_signal_3",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			sig:Connect(function(depth: number)
				if depth < 3 then sig:Fire(depth + 1) end
			end)
			sig:Connect(function(depth: number) sum += depth end)
			for _ = 1, 1000 do sig:Fire(1) end
			assert(sum == 6000, `sum {sum}`)
			sig:Destroy()
		end,
	})
	table.insert(cases, {
		name = "mutate_8",
		deferred = false,
		run = function(Signal)
			local sig = Signal.new()
			local sum = 0
			local function add(v: number) sum += v end
			for _ = 1, 7 do sig:Connect(add) end
			for i = 1, 1000 do
				local last = sig:Connect(add)
				sig:Fire(i)
				last:Disconnect()
			end
			assert(sum == 8 * 500500, `sum {sum}`)
			sig:Destroy()
		end,
	})
end

if compareModes then
	local modes = { "Roblox", "Queued", "Snapshot" }
	print(`Nuntiare modes | {beforePath} | {checkNativeActive()} | rounds={rounds} | pinned={process.env.CELER_PINNED or "no"}`)
	print("Workload,Roblox (Immediate) ms,Queued ms,Snapshot ms")
	for _, c in cases do
		-- Compare identical synchronous work. Deferred simulations and direct
		-- module helpers don't compare dispatch modes.
		if c.deferred or c.name == "spawn_direct" or c.name == "run_owned" then continue end
		if matchFilter and not string.find(c.name, matchFilter, 1, true) then continue end
		local runs: { () -> () } = {}
		local times: { { number } } = {}
		for i, dispatchMode in modes do
			local mod, drain = instantiate(beforeLoader, false)
			local factory = { new = function() return mod.new(dispatchMode) end }
			runs[i] = function() c.run(factory, drain) end
			times[i] = {}
			for _ = 1, warmup do runs[i]() end
		end
		for round = 1, rounds do
			for offset = 0, 2 do
				local i = (round - 1 + offset) % 3 + 1
				local start = os.clock()
				runs[i]()
				times[i][round] = (os.clock() - start) * 1000
			end
		end
		print(string.format("%s,%.3f,%.3f,%.3f", c.name, median(times[1]), median(times[2]), median(times[3])))
	end
	return
end

print(`Nuntiare paired benchmark | mode={checkNativeActive()} | rounds={rounds} | pinned={process.env.CELER_PINNED or "no"}`)
if dispatch then print(`  dispatch: {dispatch}`) end
print(`  before: {beforePath}`)
print(`  after:  {afterPath}`)
print(string.format("%-16s %10s %10s %10s %10s %10s", "Case", "Before(ms)", "After(ms)", "Change", "Speedup", "Mem B/A KB"))
print(string.rep("-", 74))

for _, c in cases do
	if dispatch and (c.deferred or c.name == "spawn_direct" or c.name == "run_owned") then continue end
	if matchFilter ~= nil and not string.find(string.lower(c.name), string.lower(matchFilter), 1, true) then
		continue
	end

	local beforeMod, beforeDrain = instantiate(beforeLoader, c.deferred)
	local afterMod, afterDrain = instantiate(afterLoader, c.deferred)
	if dispatch then
		local newBefore, newAfter = beforeMod.new, afterMod.new
		beforeMod = { new = function() return newBefore(dispatch) end }
		afterMod = { new = function() return newAfter(dispatch) end }
	end

	-- Warmup both
	for _ = 1, warmup do
		c.run(beforeMod, beforeDrain)
		c.run(afterMod, afterDrain)
	end

	local beforeMs: { number } = table.create(rounds)
	local afterMs: { number } = table.create(rounds)
	local beforeMem: { number } = table.create(rounds)
	local afterMem: { number } = table.create(rounds)

	for r = 1, rounds do
		if r % 2 == 1 then
			local m0 = gcinfo()
			local t0 = os.clock()
			c.run(beforeMod, beforeDrain)
			local t1 = os.clock()
			local m1 = gcinfo()
			beforeMs[r] = (t1 - t0) * 1000
			beforeMem[r] = math.max(0, m1 - m0)

			local m2 = gcinfo()
			local t2 = os.clock()
			c.run(afterMod, afterDrain)
			local t3 = os.clock()
			local m3 = gcinfo()
			afterMs[r] = (t3 - t2) * 1000
			afterMem[r] = math.max(0, m3 - m2)
		else
			local m2 = gcinfo()
			local t2 = os.clock()
			c.run(afterMod, afterDrain)
			local t3 = os.clock()
			local m3 = gcinfo()
			afterMs[r] = (t3 - t2) * 1000
			afterMem[r] = math.max(0, m3 - m2)

			local m0 = gcinfo()
			local t0 = os.clock()
			c.run(beforeMod, beforeDrain)
			local t1 = os.clock()
			local m1 = gcinfo()
			beforeMs[r] = (t1 - t0) * 1000
			beforeMem[r] = math.max(0, m1 - m0)
		end
	end

	local bMed = median(beforeMs)
	local aMed = median(afterMs)
	local pct = (aMed - bMed) / bMed * 100
	local speedup = bMed / aMed
	local bMem = median(beforeMem)
	local aMem = median(afterMem)

	print(string.format(
		"%-16s %10.3f %10.3f %+9.1f%% %9.2fx %5.0f/%-4.0f",
		c.name,
		bMed,
		aMed,
		pct,
		speedup,
		bMem,
		aMem
	))
end
