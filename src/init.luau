--!native
--!optimize 2
-- Nuntiare: a Signal whose listeners each run on their own thread,
-- as an RBXScriptSignal's do. https://github.com/struere/nuntiare (MIT)
--
-- Delivery:
--   * Every `Connect`, `ConnectAsync` and `Once` callback starts on a pooled
--     coroutine. If it yields, the firing thread, the other listeners and later
--     calls carry on; an error is warned with a traceback and skips nothing.
--   * `Fire` follows the place's signal behaviour, as a BindableEvent's Fire
--     does: listeners start at once under Immediate, or at the next resumption
--     point under Deferred (one deferred walk per Fire).
--   * `FireImmediate` starts listeners at once whatever the behaviour. Use it
--     when the engine has already deferred the call being passed on (a
--     RemoteEvent or UserInputService listener re-firing), so it is not
--     deferred a second time.
--
-- Dispatch rules, which hold across nested fires and yielding listeners:
--   * A Fire runs, in connection order, the listeners connected when it started.
--     One connected during it (reconnects and Once/Wait included) first runs in a
--     Fire that starts afterwards.
--   * A listener disconnected before its turn (or, when deferred, before
--     delivery) is skipped by every pending Fire.
--   * A `Once` or `Wait` listener is disconnected before its callback starts, so
--     it serves exactly one Fire.
--   * A disconnected connection holds no callback, signal or neighbour.

local Signal = {}
Signal.__index = Signal

local Connection = {}
Connection.__index = Connection

local hasTask = type(task) == "table" and type(task.spawn) == "function"
local taskSpawn: (any, ...any) -> any = if hasTask then task.spawn else coroutine.resume :: any
local taskDefer: ((any, ...any) -> any)? = if hasTask and type(task.defer) == "function" then task.defer else nil
local taskDeferCall: (any, ...any) -> any = taskDefer :: any
local hasDebugTraceback = type(debug) == "table" and type(debug.traceback) == "function"
local warnFn: (...any) -> () = if type(warn) == "function" then warn else print

local function errorHandler(err: any): string
	if hasDebugTraceback then
		return debug.traceback(tostring(err), 2)
	end
	return tostring(err)
end

-- A small bounded pool of idle workers is kept: one hot slot (`freeThread`)
-- plus up to MAX_IDLE_POOL overflow slots for nested fires and recurring
-- yielding bursts. A worker returns itself only after its callback finishes,
-- so one suspended inside a callback never takes another call. An idle worker
-- holds no callback or arguments: `runPooled` has returned and its frame is
-- gone before `coroutine.yield()` suspends. If a callback kept its thread and
-- cancelled it after returning, `coroutine.resume` fails before setting
-- `workerEntered`, and a fresh worker runs the callback.
local MAX_IDLE_POOL = 7
local freeThread: thread? = nil
local idlePool: { thread } = table.create(MAX_IDLE_POOL)
local idleCount = 0
local workerEntered = false

local function runPooled(fn: (...any) -> (), ...: any)
	workerEntered = true
	local ok, err = xpcall(fn, errorHandler, ...)
	if not ok then
		warnFn("Signal listener error:\n" .. tostring(err))
	end
end

local function pooledWorker()
	local selfThread = coroutine.running()
	while true do
		runPooled(coroutine.yield())
		if freeThread == nil then
			freeThread = selfThread
		elseif idleCount < MAX_IDLE_POOL then
			idleCount += 1
			idlePool[idleCount] = selfThread
		end
	end
end

-- This module's own threads, created by its chunk. Roblox ties a coroutine,
-- and the connections, timers and coroutines made on it, to the script whose
-- thread created it. Once that script is destroyed, its connections stop
-- firing although they still read as Connected, and its timers never run
-- (observed in Studio). `threadFactory` never runs user code and only creates
-- coroutines on the module's behalf, so workers and self-healed `owner`
-- threads always remain module-owned with zero stack retention.
local createdThread: thread? = nil
local threadFactory = coroutine.create(function()
	local fn: any = coroutine.yield()
	while true do
		createdThread = coroutine.create(fn)
		fn = nil
		fn = coroutine.yield()
	end
end)
coroutine.resume(threadFactory)

local function createOwnedThread(fn: (...any) -> ...any): thread
	local ok = coroutine.resume(threadFactory, fn)
	local t = createdThread
	createdThread = nil
	if ok and t ~= nil then
		return t
	end
	return coroutine.create(fn)
end

local ownedDone = false
local ownedOk = false
local ownedResult: any = nil
local inOwner = false

local function execOwned(job: any, a: any, b: any, c: any)
	ownedOk, ownedResult = pcall(job, a, b, c)
	ownedDone = true
end

local function ownerLoop()
	while true do
		execOwned(coroutine.yield())
	end
end

local owner: thread = createOwnedThread(ownerLoop)
coroutine.resume(owner)

local function resetOwner()
	owner = createOwnedThread(ownerLoop)
	coroutine.resume(owner)
end

-- Runs `job(a, b, c)` on this module's own thread and returns its first result.
-- Jobs must not yield; a yielding or externally-closed owner self-heals via
-- `threadFactory`, and no job arguments or results are retained while idle.
local function runOwned(job: (any, any, any) -> any, a: any?, b: any?, c: any?): any
	if inOwner then
		return job(a, b, c)
	end
	inOwner = true
	ownedDone = false
	local resumed = coroutine.resume(owner, job, a, b, c)
	if not resumed then
		-- The owner thread was closed from outside before the job started:
		-- recreate a module-owned thread and retry once.
		resetOwner()
		ownedDone = false
		resumed = coroutine.resume(owner, job, a, b, c)
		if not resumed then
			inOwner = false
			return job(a, b, c)
		end
	end
	inOwner = false
	if not ownedDone then
		-- The job yielded (a bug): discard the suspended owner and replace it
		-- with a fresh module-owned thread so future jobs keep module ownership.
		local bad = owner
		resetOwner()
		coroutine.close(bad)
		error("Signal: a runOwned job yielded", 2)
	end
	local ok = ownedOk
	local result = ownedResult
	ownedResult = nil
	if not ok then
		error(result, 2)
	end
	return result
end

local function newWorker(): thread
	local thread = createOwnedThread(pooledWorker)
	coroutine.resume(thread)
	return thread
end

-- Starts `fn(...)` now, on its own thread. Returns once it finishes or yields.
-- Only this module's own workers are entered with coroutine.resume (cheaper than
-- task.spawn); the worker catches the callback's errors itself, so a failed
-- resume before entry means the idle worker was cancelled from outside.
local function spawnListener(fn: (...any) -> (), ...: any)
	local thread = freeThread
	if thread ~= nil then
		freeThread = nil
	elseif idleCount > 0 then
		thread = idlePool[idleCount]
		idlePool[idleCount] = nil :: any
		idleCount -= 1
	else
		thread = newWorker()
	end
	workerEntered = false
	local ok, err = coroutine.resume(thread :: thread, fn, ...)
	if not ok then
		if not workerEntered then
			thread = newWorker()
			ok, err = coroutine.resume(thread :: thread, fn, ...)
		end
		if not ok then
			warnFn("Signal listener error:\n" .. tostring(err))
		end
	end
end

-- How a standalone Fire delivers: nil until detected, then true when
-- BindableEvent listeners are deferred in this place.
local deferredFire: boolean? = nil

-- Observes a real BindableEvent: whether a listener ran before Fire returned.
-- Works for Immediate, Deferred, Default and AncestryDeferred (which defers
-- only ancestry events) without reading the place setting. Anything outside
-- Roblox, or a probe that fails, counts as Immediate.
local function detectDeferred(): boolean
	if taskDefer == nil or typeof(game) ~= "Instance" then
		return false
	end
	local ok, deferred = pcall(function()
		local probe = Instance.new("BindableEvent")
		local ran = false
		local conn = probe.Event:Connect(function()
			ran = true
		end)
		probe:Fire()
		-- Disconnecting first drops a deferred delivery still pending.
		conn:Disconnect()
		probe:Destroy()
		return not ran
	end)
	return ok and deferred == true
end

-- Private recycled node for `Wait()`, which never exposes its node to callers.
local freeWaitNode: any = nil

local function recycleWaitNode(node: any)
	if freeWaitNode == nil then
		node._reservedBy = false
		freeWaitNode = node
	end
end

local function unlinkNode(sig: any, node: any)
	node.Connected = false
	node._fn = nil
	node._signal = nil
	local prev = node._prev
	local nextNode = node._next
	node._prev = nil
	node._next = nil
	if prev then
		prev._next = nextNode
	elseif sig._head == node then
		sig._head = nextNode
	end
	if nextNode then
		nextNode._prev = prev
	elseif sig._tail == node then
		sig._tail = prev
	end
	if node._mode ~= 0 then
		local remaining = sig._oneShots - 1
		sig._oneShots = remaining
		if remaining == 0 then
			sig._firstUnclaimed = false
		elseif sig._firstUnclaimed == node then
			sig._firstUnclaimed = nextNode
		end
	elseif sig._firstUnclaimed == node then
		sig._firstUnclaimed = nextNode
	end
	if sig._flat then
		sig._flat = false
	end
	local head = sig._head
	if head and not head._next and head._mode == 0 and head.Connected then
		sig._singleFn = head._fn
	else
		sig._singleFn = nil
	end
end

function Connection:Disconnect()
	local sig = self._signal
	if not sig then
		return
	end
	self.Connected = false
	self._fn = nil
	self._signal = nil
	local prev = self._prev
	local nextNode = self._next
	self._prev = nil
	self._next = nil
	if not prev and not nextNode then
		if sig._head == self then
			sig._head = false
			sig._tail = false
			sig._singleFn = nil
			if sig._flat then
				sig._flat = false
			end
			if self._mode ~= 0 then
				sig._oneShots = 0
				sig._firstUnclaimed = false
			end
		end
		return
	end
	if prev then
		prev._next = nextNode
	elseif sig._head == self then
		sig._head = nextNode
	end
	if nextNode then
		nextNode._prev = prev
	elseif sig._tail == self then
		sig._tail = prev
	end
	if self._mode ~= 0 then
		local remaining = sig._oneShots - 1
		sig._oneShots = remaining
		if remaining == 0 then
			sig._firstUnclaimed = false
		elseif sig._firstUnclaimed == self then
			sig._firstUnclaimed = nextNode
		end
	elseif sig._firstUnclaimed == self then
		sig._firstUnclaimed = nextNode
	end
	if sig._flat then
		sig._flat = false
	end
	-- Removing from a multi-node list can only change _singleFn at 2 -> 1.
	if sig._head == sig._tail and sig._oneShots == 0 then
		sig._singleFn = sig._head._fn
	end
end

-- Kept to 7 fields (7/8 load factor in an 8-slot Luau hash table) and uses
-- `false` instead of `nil` for private absent references so reads hit the table
-- slot directly without falling through to `Signal.__index`. `_singleFn` stays
-- `nil` when unset for Celer's batch-dispatch contract.
function Signal.new()
	return setmetatable({
		_head = false,
		_tail = false,
		_singleFn = nil,
		_seq = 0,
		_oneShots = 0,
		_firstUnclaimed = false,
		_flat = false,
	}, Signal)
end

-- Modes: 0 Connect / ConnectAsync (identical delivery), 2 Once, 3 Wait.
-- Connected nodes use `false` for absent `_prev`/`_next` (and `_reservedBy` on
-- one-shots) to avoid `Connection.__index` fallthrough; disconnecting clears
-- `_fn`, `_signal`, `_prev` and `_next` to `nil` so nothing is retained.
function Signal:Connect(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Signal: Connect expected function, got {typeof(fn)}`)
	end
	local seq = self._seq + 1
	self._seq = seq
	local tail = self._tail
	local node = setmetatable({
		_seq = seq,
		_signal = self,
		_fn = fn,
		_mode = 0,
		_prev = tail,
		_next = false,
		Connected = true,
	}, Connection)
	if tail then
		tail._next = node
		self._singleFn = nil
		if self._flat then
			self._flat = false
		end
	else
		self._head = node
		self._singleFn = fn
	end
	self._tail = node
	return node
end

function Signal:ConnectAsync(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Signal: ConnectAsync expected function, got {typeof(fn)}`)
	end
	local seq = self._seq + 1
	self._seq = seq
	local tail = self._tail
	local node = setmetatable({
		_seq = seq,
		_signal = self,
		_fn = fn,
		_mode = 0,
		_prev = tail,
		_next = false,
		Connected = true,
	}, Connection)
	if tail then
		tail._next = node
		self._singleFn = nil
		if self._flat then
			self._flat = false
		end
	else
		self._head = node
		self._singleFn = fn
	end
	self._tail = node
	return node
end

function Signal:Once(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Signal: Once expected function, got {typeof(fn)}`)
	end
	local seq = self._seq + 1
	self._seq = seq
	self._oneShots += 1
	local tail = self._tail
	local node = setmetatable({
		_seq = seq,
		_signal = self,
		_fn = fn,
		_mode = 2,
		_prev = tail,
		_next = false,
		_reservedBy = false,
		Connected = true,
	}, Connection)
	if tail then
		tail._next = node
		self._singleFn = nil
		if self._flat then
			self._flat = false
		end
	else
		self._head = node
	end
	self._tail = node
	if not self._firstUnclaimed then
		self._firstUnclaimed = node
	end
	return node
end

function Signal:Wait()
	local running = coroutine.running()
	local seq = self._seq + 1
	self._seq = seq
	self._oneShots += 1
	local tail = self._tail
	local node = freeWaitNode
	if node ~= nil then
		freeWaitNode = nil
		node._seq = seq
		node._signal = self
		node._fn = running
		node._prev = tail
		node._next = false
		node._reservedBy = false
		node.Connected = true
	else
		node = {
			_seq = seq,
			_signal = self,
			_fn = running,
			_mode = 3,
			_prev = tail,
			_next = false,
			_reservedBy = false,
			Connected = true,
		}
	end
	if tail then
		tail._next = node
		self._singleFn = nil
		if self._flat then
			self._flat = false
		end
	else
		self._head = node
	end
	self._tail = node
	if not self._firstUnclaimed then
		self._firstUnclaimed = node
	end
	return coroutine.yield()
end

-- Pooled state tables for shared-thread batch dispatch (each <= 7 fields so
-- Luau allocates an 8-slot hash table; 0 allocations when no listener yields).
local freeFlatState: any = nil
local freeListState: any = nil

-- Packs `flat[1..n] = fn` and `flat[n+1..2n] = node` into one pure array.
-- Identity of `self._flat` also acts as the mutation version token: any Connect,
-- Once, Wait, Disconnect or DisconnectAll resets `self._flat = false`.
local function buildFlat(self: any): ({ any }, number)
	local count = 0
	local node: any = self._head
	while node do
		count += 1
		node = node._next
	end
	local flat = table.create(count * 2)
	local i = 0
	node = self._head
	while node do
		i += 1
		flat[i] = node._fn
		flat[count + i] = node
		node = node._next
	end
	self._flat = flat
	return flat, count
end

-- Shared-thread flat-array runners: run all synchronous listeners on a single
-- worker coroutine under a single xpcall. Loading `st.flat` into `fn` and
-- overwriting `fn` before calling ensures zero references to sibling callbacks
-- remain on the worker's stack if a listener suspends.
local function runFlat0(st: any)
	local n = st.n
	for i = st.idx, n do
		st.idx = i
		local fn: any = st.flat
		fn = fn[i]
		fn()
		if st.handedOff then
			return
		end
		if st.sig._flat ~= st.flat then
			st.mutated = true
			return
		end
	end
	st.done = true
end

local function runFlat1(st: any, a: any)
	local n = st.n
	for i = st.idx, n do
		st.idx = i
		local fn: any = st.flat
		fn = fn[i]
		fn(a)
		if st.handedOff then
			return
		end
		if st.sig._flat ~= st.flat then
			st.mutated = true
			return
		end
	end
	st.done = true
end

local function runFlat2(st: any, a: any, b: any)
	local n = st.n
	for i = st.idx, n do
		st.idx = i
		local fn: any = st.flat
		fn = fn[i]
		fn(a, b)
		if st.handedOff then
			return
		end
		if st.sig._flat ~= st.flat then
			st.mutated = true
			return
		end
	end
	st.done = true
end

local function runFlat3(st: any, a: any, b: any, c: any)
	local n = st.n
	for i = st.idx, n do
		st.idx = i
		local fn: any = st.flat
		fn = fn[i]
		fn(a, b, c)
		if st.handedOff then
			return
		end
		if st.sig._flat ~= st.flat then
			st.mutated = true
			return
		end
	end
	st.done = true
end

local function runFlatN(st: any, ...: any)
	local n = st.n
	for i = st.idx, n do
		st.idx = i
		local fn: any = st.flat
		fn = fn[i]
		fn(...)
		if st.handedOff then
			return
		end
		if st.sig._flat ~= st.flat then
			st.mutated = true
			return
		end
	end
	st.done = true
end

-- General linked-list shared-thread runner (handles Once, Wait, mid-fire
-- mutations, nested fires, yields and errors).
local function runList(st: any, ...: any)
	local last = st.last
	local reservation = st.reservation
	while true do
		local node = st.node
		if not node then
			st.done = true
			return
		end
		local seq = node._seq
		if seq > last then
			st.done = true
			return
		end
		local mode = node._mode
		local fn = node._fn
		local unlinked = false
		if mode == 0 then
			fn(...)
			if st.handedOff then
				return
			end
		elseif not node._reservedBy or node._reservedBy == reservation then
			unlinked = true
			local wasUnreserved = not node._reservedBy
			unlinkNode(st.sig, node)
			if mode == 2 then
				fn(...)
				if st.handedOff then
					return
				end
			else
				if coroutine.status(fn) == "suspended" then
					taskSpawn(fn, ...)
					if st.handedOff then
						if wasUnreserved then
							recycleWaitNode(node)
						end
						return
					end
				end
				if wasUnreserved then
					recycleWaitNode(node)
				end
			end
		end

		if not unlinked and node._signal ~= nil then
			st.anchor = node
			st.node = node._next
		else
			local anchor = st.anchor
			local nextNode = if anchor and anchor._signal ~= nil then anchor._next else st.sig._head
			while nextNode and nextNode._seq <= seq do
				nextNode = nextNode._next
			end
			st.node = nextNode
		end
	end
end

local function dispatchListFrom(self: any, node: any, anchor: any, last: number, reservation: number?, ...: any)
	while node and node._seq <= last do
		local st = freeListState
		if st ~= nil then
			freeListState = nil
			st.sig = self
			st.node = node
			st.anchor = anchor
			st.last = last
			st.reservation = reservation
			st.done = false
			st.handedOff = false
		else
			st = {
				sig = self,
				node = node,
				anchor = anchor,
				last = last,
				reservation = reservation,
				done = false,
				handedOff = false,
			}
		end
		spawnListener(runList, st, ...)
		if st.done then
			st.sig = nil
			st.node = nil
			st.anchor = nil
			freeListState = st
			return
		end
		local curNode = st.node
		anchor = st.anchor
		st.handedOff = true
		st.sig = nil
		st.node = nil
		st.anchor = nil
		local seq = curNode._seq
		if curNode._signal ~= nil then
			anchor = curNode
			node = curNode._next
		else
			node = if anchor and anchor._signal ~= nil then anchor._next else self._head
			while node and node._seq <= seq do
				node = node._next
			end
		end
	end
end

local function handoffFlatToList(self: any, flat: { any }, n: number, stoppedAt: number, last: number, ...: any)
	local curNode = flat[n + stoppedAt]
	local seq = curNode._seq
	local anchor: any = false
	local nextNode: any
	if curNode._signal ~= nil then
		anchor = curNode
		nextNode = curNode._next
	else
		if stoppedAt > 1 then
			local prevNode = flat[n + stoppedAt - 1]
			if prevNode._signal ~= nil then
				anchor = prevNode
			end
		end
		nextNode = if anchor then anchor._next else self._head
		while nextNode and nextNode._seq <= seq do
			nextNode = nextNode._next
		end
	end
	dispatchListFrom(self, nextNode, anchor, last, nil, ...)
end

local function dispatchFlat(self: any, last: number, ...: any)
	local flat = self._flat
	local n: number
	if flat then
		n = #flat // 2
	else
		flat, n = buildFlat(self)
	end
	local idx = 1
	local argc = select("#", ...)
	local runner: any = if argc == 0
		then runFlat0
		elseif argc == 1 then runFlat1
		elseif argc == 2 then runFlat2
		elseif argc == 3 then runFlat3
		else runFlatN

	local yields = 0
	while idx <= n do
		local st = freeFlatState
		if st ~= nil then
			freeFlatState = nil
			st.sig = self
			st.flat = flat
			st.idx = idx
			st.n = n
			st.done = false
			st.handedOff = false
			st.mutated = false
		else
			st = {
				sig = self,
				flat = flat,
				idx = idx,
				n = n,
				done = false,
				handedOff = false,
				mutated = false,
			}
		end
		spawnListener(runner, st, ...)
		if st.done then
			st.sig = nil
			st.flat = nil
			freeFlatState = st
			return
		end
		local stoppedAt = st.idx
		if st.mutated then
			st.sig = nil
			st.flat = nil
			freeFlatState = st
			handoffFlatToList(self, flat, n, stoppedAt, last, ...)
			return
		end
		-- Yielded or errored: detach `st` so a suspended worker retains nothing.
		st.handedOff = true
		st.sig = nil
		st.flat = nil
		if self._flat ~= flat then
			handoffFlatToList(self, flat, n, stoppedAt, last, ...)
			return
		end
		idx = stoppedAt + 1
		yields += 1
		-- On a yielding burst (>= 2 yields in one fire), dispatch remaining
		-- listeners directly via spawnListener to avoid allocating per-yield
		-- batch state tables.
		if yields >= 2 and idx <= n then
			for j = idx, n do
				spawnListener(flat[j], ...)
				if self._flat ~= flat then
					handoffFlatToList(self, flat, n, j, last, ...)
					return
				end
			end
			return
		end
	end
end

-- Starts the listeners now, whatever the place's signal behaviour: for a call
-- the engine has already delivered (and deferred, if the place defers).
local function fireImmediate(self: any, ...: any)
	local head = self._head
	if not head then
		return
	end
	if not head._next then
		local mode = head._mode
		if mode == 0 then
			spawnListener(head._fn, ...)
		elseif not head._reservedBy then
			local target = head._fn
			head.Connected = false
			head._fn = nil
			head._signal = nil
			head._prev = nil
			head._next = nil
			self._head = false
			self._tail = false
			self._oneShots = 0
			self._firstUnclaimed = false
			if mode == 2 then
				spawnListener(target, ...)
			else
				if coroutine.status(target) == "suspended" then
					taskSpawn(target, ...)
				end
				recycleWaitNode(head)
			end
		end
		return
	end
	if self._oneShots == 0 then
		dispatchFlat(self, self._seq, ...)
	else
		dispatchListFrom(self, head, false, self._seq, nil, ...)
	end
end

-- Native deferred Once becomes visibly disconnected as soon as Fire returns.
-- Explicit Disconnect can still cancel the queued call. A new one-shot raises
-- _seq, so the cutoff that first claims it is a unique reservation. Starting
-- from `_firstUnclaimed` keeps repeated deferred Once+Fire O(1) amortized.
local function reserveOneShots(self: any, last: number): number?
	local node = self._firstUnclaimed
	if not node then
		return nil
	end
	local claimed = false
	while node do
		if node._mode >= 2 and not node._reservedBy then
			node._reservedBy = last
			node.Connected = false
			claimed = true
		end
		node = node._next
	end
	self._firstUnclaimed = false
	return if claimed then last else nil
end

local function deliverSingle(node: any, ...: any)
	if node._signal ~= nil then
		spawnListener(node._fn, ...)
	end
end

local function deliverSingleOnce(node: any, ...: any)
	local sig = node._signal
	if sig ~= nil then
		local fn = node._fn
		unlinkNode(sig, node)
		spawnListener(fn, ...)
	end
end

local function deliverSingleWait(node: any, ...: any)
	local sig = node._signal
	if sig ~= nil then
		local thread = node._fn
		unlinkNode(sig, node)
		if coroutine.status(thread) == "suspended" then
			taskSpawn(thread, ...)
		end
		recycleWaitNode(node)
	end
end

local function deliverWalk(self: any, last: number, reservation: number?, ...: any)
	local head = self._head
	if not head then
		return
	end
	local seq = head._seq
	if seq > last then
		return
	end
	local nextNode = head._next
	if not nextNode or nextNode._seq > last then
		-- Exactly one eligible node for this fire (common in deferred Once queues).
		local mode = head._mode
		if mode == 0 then
			spawnListener(head._fn, ...)
		elseif not head._reservedBy or head._reservedBy == reservation then
			local target = head._fn
			unlinkNode(self, head)
			if mode == 2 then
				spawnListener(target, ...)
			else
				if coroutine.status(target) == "suspended" then
					taskSpawn(target, ...)
				end
				recycleWaitNode(head)
			end
		end
		return
	end
	if self._oneShots == 0 and self._seq == last then
		dispatchFlat(self, last, ...)
		return
	end
	dispatchListFrom(self, head, false, last, reservation, ...)
end

-- Standalone deferred fire, timed like BindableEvent:Fire under Deferred.
local function fireDeferred(self: any, ...: any)
	local head = self._head
	if not head then
		return
	end
	if not head._next then
		local mode = head._mode
		if mode == 0 then
			taskDeferCall(deliverSingle, head, ...)
		elseif not head._reservedBy then
			head._reservedBy = self._seq
			head.Connected = false
			self._firstUnclaimed = false
			if mode == 2 then
				taskDeferCall(deliverSingleOnce, head, ...)
			else
				taskDeferCall(deliverSingleWait, head, ...)
			end
		end
		return
	end
	local last = self._seq
	local reservation: number? = nil
	if self._oneShots > 0 then
		reservation = reserveOneShots(self, last)
	end
	taskDeferCall(deliverWalk, self, last, reservation, ...)
end

-- Detects the place's signal behaviour on first Fire and self-patches
-- `Signal.Fire` so subsequent calls pay no behaviour check.
local function fireDetect(self: any, ...: any)
	local deferred = deferredFire
	if deferred == nil then
		deferred = detectDeferred()
		deferredFire = deferred
		Signal.Fire = if deferred then fireDeferred else fireImmediate
	end
	if deferred then
		fireDeferred(self, ...)
	else
		fireImmediate(self, ...)
	end
end

Signal.Fire = fireDetect
Signal.FireImmediate = fireImmediate

function Signal:DisconnectAll()
	local node = self._head
	if not node then
		return
	end
	while node do
		local nextNode = node._next
		node.Connected = false
		node._fn = nil
		node._prev = nil
		node._next = nil
		node._signal = nil
		if node._mode == 3 and not node._reservedBy and freeWaitNode == nil then
			freeWaitNode = node
		end
		node = nextNode
	end
	self._head = false
	self._tail = false
	self._singleFn = nil
	self._oneShots = 0
	self._firstUnclaimed = false
	self._flat = false
end

Signal.Destroy = Signal.DisconnectAll

-- Test hook: force how `Fire` delivers ("Immediate" or "Deferred"), or pass
-- nil to detect it again on the next Fire. FireImmediate is unaffected.
function Signal._setFireBehavior(behavior: string?)
	if behavior == nil then
		deferredFire = nil
		Signal.Fire = fireDetect
	elseif behavior == "Immediate" then
		deferredFire = false
		Signal.Fire = fireImmediate
	elseif behavior == "Deferred" then
		if taskDefer == nil then
			error("Signal: Deferred fire needs task.defer")
		end
		deferredFire = true
		Signal.Fire = fireDeferred
	else
		error(`Signal: unknown fire behavior {tostring(behavior)}`)
	end
end

Signal.runOwned = runOwned

-- For libraries built on this module; not part of the stable API.
Signal._deliver = fireImmediate
Signal._spawn = spawnListener
Signal._runOwned = runOwned
Signal._errorHandler = errorHandler
Signal._warnFn = warnFn

export type Connection = {
	Connected: boolean,
	Disconnect: (self: Connection) -> (),
}

export type Signal<T...> = {
	Connect: (self: Signal<T...>, callback: (T...) -> ()) -> Connection,
	ConnectAsync: (self: Signal<T...>, callback: (T...) -> ()) -> Connection,
	Once: (self: Signal<T...>, callback: (T...) -> ()) -> Connection,
	Wait: (self: Signal<T...>) -> T...,
	Fire: (self: Signal<T...>, T...) -> (),
	FireImmediate: (self: Signal<T...>, T...) -> (),
	DisconnectAll: (self: Signal<T...>) -> (),
	Destroy: (self: Signal<T...>) -> (),
}

export type Nuntiare = {
	new: <T...>() -> Signal<T...>,
	runOwned: (job: (any, any, any) -> ...any, a: any?, b: any?, c: any?) -> any,
	_deliver: (self: any, ...any) -> (),
	_spawn: (fn: (...any) -> (), ...any) -> (),
	_runOwned: (job: (any, any, any) -> ...any, a: any?, b: any?, c: any?) -> any,
	_errorHandler: (err: any) -> string,
	_warnFn: (...any) -> (),
	_setFireBehavior: (behavior: string?) -> (),
}

return (Signal :: any) :: Nuntiare
