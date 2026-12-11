--!native
--!optimize 2
-- Nuntiare: a linked-list Signal whose listeners each run on their own thread,
-- as an RBXScriptSignal's do. https://gitlab.com/adiont/iterum/nuntiare (MIT)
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
local hasDebugTraceback = type(debug) == "table" and type(debug.traceback) == "function"
local warnFn: (...any) -> () = if type(warn) == "function" then warn else print

local function errorHandler(err: any): string
	if hasDebugTraceback then
		return debug.traceback(tostring(err), 2)
	end
	return tostring(err)
end

-- One idle worker is kept. A worker returns itself here only after its
-- callback finishes, so one suspended inside a callback never takes another
-- call; a worker that finishes while another is idle is dropped. An idle
-- worker holds no callback or arguments: it waits in the `coroutine.yield()`
-- below. A callback can still keep its thread and `task.cancel` it after
-- returning, killing the idle worker, so reuse checks it is still suspended.
local freeThread: thread? = nil

local function runPooled(fn: (...any) -> (), ...: any)
	local selfThread = coroutine.running()
	local ok, err = xpcall(fn, errorHandler, ...)
	if not ok then
		warnFn("Signal listener error:\n" .. tostring(err))
	end
	freeThread = selfThread
end

local function pooledWorker()
	while true do
		runPooled(coroutine.yield())
	end
end

-- This module's own thread, created by its chunk. Roblox ties a coroutine,
-- and the connections, timers and coroutines made on it, to the script whose
-- thread created it. Once that script is destroyed, its connections stop
-- firing although they still read as Connected, and its timers never run
-- (observed in Studio). The listener workers are made here, and so is anything
-- a library makes through `runOwned` (a frame connection, a timer), so the
-- script that happened to call first does not take them down with it. Jobs
-- must not yield.
local DONE = {}
local owner = coroutine.create(function()
	local job, a, b, c = coroutine.yield()
	while true do
		local ok, result = pcall(job, a, b, c)
		job, a, b, c = coroutine.yield(DONE, ok, result)
	end
end)
coroutine.resume(owner)

-- Runs `job(a, b, c)` on this module's own thread and returns its one result.
local function runOwned(job: (any, any, any) -> any, a: any?, b: any?, c: any?): any
	if coroutine.status(owner) ~= "suspended" then
		-- Already on it (a job that runs another), or it is gone: run here.
		return job(a, b, c)
	end
	local resumed, marker, ok, result = coroutine.resume(owner, job, a, b, c)
	if not resumed then
		-- The thread was closed from outside before the job started.
		return job(a, b, c)
	elseif marker ~= DONE then
		-- The job yielded (a bug): stop using the thread rather than hand the
		-- next job to the suspended one.
		coroutine.close(owner)
		error("Signal: a runOwned job yielded", 2)
	end
	if not ok then
		error(result, 2)
	end
	return result
end

local function createWorker(): thread
	return coroutine.create(pooledWorker)
end

local function newWorker(): thread
	local thread: thread = runOwned(createWorker)
	coroutine.resume(thread)
	return thread
end

-- Starts `fn(...)` now, on its own thread. Returns once it finishes or yields.
-- Only this module's own workers are entered with coroutine.resume (cheaper than
-- task.spawn); the worker catches the callback's errors itself, so a failed
-- resume means the worker was broken from outside and is reported.
local function spawnListener(fn: (...any) -> (), ...: any)
	local thread = freeThread
	freeThread = nil
	if thread == nil or coroutine.status(thread) ~= "suspended" then
		thread = newWorker()
	end
	local ok, err = coroutine.resume(thread :: thread, fn, ...)
	if not ok then
		warnFn("Signal listener error:\n" .. tostring(err))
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

local function updateSingleFn(sig: any)
	local head = sig._head
	if head ~= nil and head._next == nil and head._mode <= 1 and head.Connected then
		sig._singleFn = head._fn
	else
		sig._singleFn = nil
	end
end

function Connection:Disconnect()
	local sig = self._signal
	if sig == nil then
		return
	end
	if self._mode >= 2 and self._reservedBy == nil then
		sig._unclaimed -= 1
	end
	self.Connected = false
	self._fn = nil
	local prev = self._prev
	local nextNode = self._next
	if prev ~= nil then
		prev._next = nextNode
	elseif sig._head == self then
		sig._head = nextNode
	end
	if nextNode ~= nil then
		nextNode._prev = prev
	elseif sig._tail == self then
		sig._tail = prev
	end
	self._prev = nil
	self._next = nil
	self._signal = nil
	updateSingleFn(sig)
end

local function appendNode(self: any, fn: any, mode: number): any
	-- Ascending along the list, so a Fire can tell where its listeners end.
	local seq = self._seq + 1
	self._seq = seq
	if mode >= 2 then
		self._unclaimed += 1
	end
	local node = setmetatable({
		_seq = seq,
		_signal = self,
		_fn = fn,
		_mode = mode,
		_prev = self._tail,
		_next = nil,
		Connected = true,
	}, Connection)
	local tail = self._tail
	if tail ~= nil then
		tail._next = node
	else
		self._head = node
	end
	self._tail = node
	updateSingleFn(self)
	return node
end

function Signal.new()
	return setmetatable({
		_head = nil,
		_tail = nil,
		_singleFn = nil,
		_seq = 0,
		_unclaimed = 0,
	}, Signal)
end

-- Modes: 0 Connect, 1 ConnectAsync (the same delivery, kept as an alias),
-- 2 Once, 3 Wait.
function Signal:Connect(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Signal: Connect expected function, got {typeof(fn)}`)
	end
	return appendNode(self, fn, 0)
end

function Signal:ConnectAsync(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Signal: ConnectAsync expected function, got {typeof(fn)}`)
	end
	return appendNode(self, fn, 1)
end

function Signal:Once(fn: (...any) -> ())
	if type(fn) ~= "function" then
		error(`Signal: Once expected function, got {typeof(fn)}`)
	end
	return appendNode(self, fn, 2)
end

function Signal:Wait()
	local running = coroutine.running()
	appendNode(self, running, 3)
	return coroutine.yield()
end

-- Starts the listeners up to sequence `last`, in connection order.
local function walk(self: any, last: number, reservation: number?, ...: any)
	local node = self._head
	-- The latest node seen that was still connected afterwards: where to resume
	-- from when the current one has disconnected and so has no `_next`.
	local anchor = nil
	while node ~= nil do
		local seq = node._seq
		if seq > last then
			break
		end
		local mode = node._mode
		local fn = node._fn
		if mode <= 1 then
			spawnListener(fn, ...)
		elseif node._reservedBy == nil or node._reservedBy == reservation then
			node:Disconnect()
			if mode == 2 then
				spawnListener(fn, ...)
			elseif coroutine.status(fn) == "suspended" then
				taskSpawn(fn, ...)
			end
		end

		if node._signal ~= nil then
			anchor = node
			node = node._next
		else
			node = if anchor ~= nil and anchor._signal ~= nil then anchor._next else self._head
			while node ~= nil and node._seq <= seq do
				node = node._next
			end
		end
	end
end

-- Starts the listeners now, whatever the place's signal behaviour: for a call
-- the engine has already delivered (and deferred, if the place defers).
function Signal:FireImmediate(...: any)
	walk(self, self._seq, nil, ...)
end

-- Native deferred Once becomes visibly disconnected as soon as Fire returns.
-- Explicit Disconnect can still cancel the queued call. A new one-shot raises
-- _seq, so the cutoff that first claims it is a unique reservation.
local function reserveOneShots(self: any, last: number): number?
	if self._unclaimed == 0 then
		return nil
	end
	local node = self._head
	while node ~= nil do
		if node._mode >= 2 and node._reservedBy == nil then
			node._reservedBy = last
			node.Connected = false
		end
		node = node._next
	end
	self._unclaimed = 0
	return last
end

-- Standalone fire, timed like BindableEvent:Fire under the place's signal
-- behaviour. The listeners are those connected now; one disconnected before a
-- deferred delivery is skipped.
function Signal:Fire(...: any)
	local deferred = deferredFire
	if deferred == nil then
		deferred = detectDeferred()
		deferredFire = deferred
	end
	if deferred then
		if self._head ~= nil then
			local last = self._seq
			local reservation = reserveOneShots(self, last)
			local defer = taskDefer :: (any, ...any) -> any
			defer(walk, self, last, reservation, ...)
		end
	else
		walk(self, self._seq, nil, ...)
	end
end

function Signal:DisconnectAll()
	local node = self._head
	while node ~= nil do
		local nextNode = node._next
		node.Connected = false
		node._fn = nil
		node._prev = nil
		node._next = nil
		node._signal = nil
		node = nextNode
	end
	self._head = nil
	self._tail = nil
	self._singleFn = nil
	self._unclaimed = 0
end

-- Test hook: force how `Fire` delivers ("Immediate" or "Deferred"), or pass
-- nil to detect it again on the next Fire. FireImmediate is unaffected.
function Signal._setFireBehavior(behavior: string?)
	if behavior == nil then
		deferredFire = nil
	elseif behavior == "Immediate" then
		deferredFire = false
	elseif behavior == "Deferred" then
		if taskDefer == nil then
			error("Signal: Deferred fire needs task.defer")
		end
		deferredFire = true
	else
		error(`Signal: unknown fire behavior {tostring(behavior)}`)
	end
end

Signal.runOwned = runOwned

-- For libraries built on this module; not part of the stable API.
Signal._deliver = Signal.FireImmediate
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
