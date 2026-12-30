# Nuntiare

*Nuntiare*, Latin "to announce". A signal for Roblox with three dispatch
modes. The default follows `RBXScriptSignal` behaviour.
- Each listener can yield or error independently.
- `Fire` follows the place's `SignalBehavior` the way `BindableEvent:Fire` does.
- Connecting or disconnecting during a fire follows the same rules as the
  engine's signals.

Part of [Struere](https://github.com/struere). It is the signal inside
[Celer](https://github.com/struere/celer) and
[Indicare](https://github.com/struere/indicare), published on its own so
other libraries can share it.

See the [mode comparison and paired workloads](docs/DESIGN.md) for both runtimes.

Release: [v0.3.1](https://github.com/struere/nuntiare/releases/tag/v0.3.1) · [Documentation & benchmarks](https://struere.github.io/nuntiare/)

```lua
local Nuntiare = require(ReplicatedStorage.Nuntiare)

local Changed = Nuntiare.new() :: Nuntiare.Signal<string, number>
local connection = Changed:Connect(function(name, value)
	print(name, value)
end)
Changed:Fire("health", 100)
connection:Disconnect()
```

## Why Nuntiare

- **It keeps the engine's timing.** A `BindableEvent` does too, but it costs an
  Instance and copies its arguments: tables arrive as copies, without their
  metatables. Signal modules such as GoodSignal pass arguments as they are, but
  start listeners as soon as `Fire` is called, even in a place set to
  `Deferred`. Code then behaves differently depending on whether a signal is
  the engine's or a module's. Nuntiare passes arguments as they are and keeps
  the engine's timing. `FireImmediate` is there for when you need the other.
- **Listeners keep running after the script that started them is destroyed.**
  A library's connections and timers can outlive the script that first
  required it (see `runOwned`).
- **A listener that yields or errors affects nothing else.** It doesn't delay
  other listeners or later fires, and it doesn't stop the fire.
- **It is fully typed.** `Nuntiare.Signal<T...>` checks what you fire and what
  your listeners take.

## Install

Download `Nuntiare.rbxm` from [the latest release](https://github.com/struere/nuntiare/releases/latest),
or build it yourself with the tools pinned in `rokit.toml`:

```sh
rokit install
lune run tools/verify.luau   # checks everything, then writes both models to build/
```

This produces:
- `build/Nuntiare.rbxm`: minified, with `--!native` and the Luau types kept.
- `build/Nuntiare-source.rbxm`: readable source.

Put it in `ReplicatedStorage` (or anywhere both sides can require it) under the
name `Nuntiare`.

A library that ships Nuntiare inside itself should vendor `src/init.luau`
unmodified and check its hash, as Celer does, so that fixes are made here.

## Behaviour

### Choosing a dispatch mode

The optional `Nuntiare.DispatchMode` argument is set at construction (added in v0.3.0).

```lua
local input = Nuntiare.new()           -- Same as Nuntiare.new("Roblox")
local updates = Nuntiare.new("Queued") -- Nested fires run in request order
local changes = Nuntiare.new("Snapshot") -- Current listeners finish their turn
```

| Mode | When delivery starts | If A disconnects B before B's turn | If A fires the same signal again |
| --- | --- | --- | --- |
| `Roblox` | Follows the place | Skip B | Recurse immediately or defer with the place |
| `Queued` | Immediately | Skip B | Queue the arguments and return to A |
| `Snapshot` | Immediately | Still call B for this delivery | Pause A, start the remaining listeners, deliver the queued event, then resume A |

Both ordered modes drain their own queue before the outer call returns.
With listeners A and B, if A fires event 2 while handling event 1, listener
starts are **A1, B1, A2, B2**. Immediate Roblox delivery gives A1, A2, B2, B1.
Other signals remain independent. `FireImmediate` honours the same queue.

- Each queued event uses the listeners present when its delivery begins.
  Arguments retain their references and exact count, including trailing nils.
- Snapshot fixes callback membership, including `Once` and `Wait`, at the
  start of each delivery. `DisconnectAll` and `Destroy` affect subsequent
  deliveries. A disconnected callback can still run in the current snapshot.
  Payloads and game state are shared, so this guarantees no rollback or isolation
  of changes made inside callbacks.
- Only a directly running, yieldable Snapshot listener pauses for a nested
  call. Calls from other threads, including resumed waiters, enqueue and
  return. A listener that yields independently can finish later.
- Each ordered signal accepts up to 10,000 nested fires per outer call.
  Overflow drops pending work, raises an error to the outer caller, and
  leaves the signal reusable.

### Listener delivery

- **Listeners run independently.**
  - A listener that yields holds up neither the firing thread, the other
    listeners nor later fires.
  - One that errors is warned with a traceback (`Signal listener error:`), and
    no listener is skipped.
  - Synchronous listeners can share a pooled worker. When a listener yields,
    the remaining listeners continue on another worker. A suspended worker
    stays with its listener until it finishes or is cancelled.
- **In Roblox mode, `Fire` is timed like `BindableEvent:Fire`.**
  - Under `Immediate`, listeners start before `Fire` returns.
  - Under `Deferred`, they start at the next resumption point.
    Queued calls survive destruction of the firing script. Disconnecting a
    listener before delivery still cancels its call.
  - The module finds out which by firing a real `BindableEvent` once, so it is
    also right for `Default` and `AncestryDeferred`.
- **In Roblox mode, `FireImmediate` starts listeners now**, whatever the place's behaviour. Use
  it to pass on a call the engine has already delivered (from a `RemoteEvent`,
  `UserInputService` or other engine listener), so that a deferred place does
  not defer it a second time.
- **Roblox mode dispatch rules**
  - A fire runs, in connection order, the listeners that were connected when it
    started. One connected during it first runs on a later fire.
  - A listener disconnected before its turn (or, when deferred, before
    delivery) is skipped.
  - A `Once` or `Wait` listener is disconnected before its callback starts, so
    it serves exactly one fire. Under `Deferred` it reads as disconnected as
    soon as `Fire` returns, as an engine `Once` does.
  - A disconnected connection holds no callback, signal or neighbour.
- **Threads that outlive the script that started them.** Roblox ties a
  coroutine, and the connections and timers made on it, to the script whose
  thread created it. When that script is destroyed, they stop. Nuntiare creates
  its listener threads on a thread the module owns. `runOwned` lets a library
  make its own long-lived connections and timers there too.

## API

| Member | Meaning |
| --- | --- |
| `Nuntiare.new(mode?)` | Choose `"Roblox"` (default), `"Queued"` or `"Snapshot"`. Cast to `Nuntiare.Signal<T...>` for typed listeners. |
| `signal:Connect(fn)` | Calls `fn` on every fire. Returns a `Connection`. |
| `signal:ConnectAsync(fn)` | The same as `Connect` (kept for code written against Celer). |
| `signal:Once(fn)` | Calls `fn` on the next fire only. |
| `signal:Wait()` | Yields until the next fire and returns its arguments. Calls from a non-yieldable context or a `runOwned` job fail before registering a waiter. |
| `signal:Fire(...)` | Delivers according to the selected mode. |
| `signal:FireImmediate(...)` | Bypasses the place's deferral in Roblox mode. Equivalent to `Fire` in Queued and Snapshot. |
| `signal:DisconnectAll()` | Disconnects every listener. |
| `signal:Destroy()` | Alias for `DisconnectAll()` (for cleanup libraries such as Maid, Janitor, Trove, etc.). |
| `connection.Connected` | Whether the connection can receive new fires. |
| `connection:Disconnect()` | Disconnects; calling it again does nothing. |
| `Nuntiare.runOwned(job, a, b, c)` | Runs `job(a, b, c)` on the module's own thread and returns its first result (a job may return nothing), so the connections and timers it makes are not tied to the caller's script. `job` must not yield. |

Members starting with `_` are for libraries built on Nuntiare (Celer reads
them) and may change in any release.

## Examples

Pass on an engine event without deferring it twice:

```lua
local Received = Nuntiare.new() :: Nuntiare.Signal<Player, string>

remote.OnServerEvent:Connect(function(player, message)
	-- The engine has already timed this call; Fire would defer it again in a
	-- deferred place.
	Received:FireImmediate(player, message)
end)
```

Make a library's connections independent of whichever script required it
first:

```lua
Nuntiare.runOwned(function()
	RunService.Heartbeat:Connect(step)
	Players.PlayerRemoving:Connect(forget)
end)
```

Directly nested `runOwned` calls share a thread. A yield inside a nested job
aborts the entire enclosing job, even if the inner call is wrapped in `pcall`.
Use `runOwned` only for work that returns without yielding.

## Documentation

- [Behaviour](#behaviour) and [API](#api) above — every mode, delivery rule and member.
- [docs/DESIGN.md](docs/DESIGN.md) — dispatch modes, data layout, benchmarks and rejected ideas.
- [CHANGELOG.md](CHANGELOG.md) — release history.

## Development

The tools are pinned in `rokit.toml` (`rokit install`). Run the same release
gate CI runs:

```sh
lune run tools/verify.luau
```

It does the following:
- Runs the tool and source specs.
- Type-checks `tests/Types/valid.luau` and `invalid.luau` with luau-lsp.
- Minifies with Darklua and builds both models with Argon.
- Checks the models module by module against the source.
- Runs every spec again against the minified source.

### Benchmarks

Compare the three dispatch modes on identical synchronous workloads. The
runner sets Roblox delivery to Immediate and rotates the order of the modes.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau src/init.luau --compare-modes --mode interpreted --rounds 15
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 luneblox run benchmarks/bench.luau src/init.luau --compare-modes --mode native --rounds 15
```

Paired before/after benchmarks (pinned to performance cores on Windows) live in
`benchmarks/bench.luau`. Architecture details and measured interpreted and
`--!native` results are recorded in [docs/DESIGN.md](docs/DESIGN.md):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau <before> src/init.luau --mode interpreted --rounds 11
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 luneblox run benchmarks/bench.luau <before> src/init.luau --mode native --rounds 11
```

### Documentation site

Built with Astro Starlight from the Markdown docs in this repository:

```sh
cd tools/site
npm ci
npm run dev      # live preview
npm run build    # sync docs, build, check links
```

## Licence

MIT. See [LICENSE](LICENSE).
