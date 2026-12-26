# Nuntiare

*Nuntiare*, Latin "to announce". A signal for Roblox that behaves like an
`RBXScriptSignal`:
- Every listener runs on its own thread.
- `Fire` follows the place's `SignalBehavior` the way `BindableEvent:Fire` does.
- Connecting or disconnecting during a fire follows the same rules as the
  engine's signals.

It is the signal inside [Celer](https://github.com/struere/celer) and
[Indicare](https://github.com/struere/indicare), published on its own so
other libraries can share it.

See the [25 paired workloads](docs/DESIGN.md) for both runtimes, including
connection churn and Darklua measurements.

Release: [v0.2.0](https://github.com/struere/nuntiare/releases/tag/v0.2.0) · [Docs & benchmarks](https://struere.github.io/nuntiare/)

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

Download one of these from
[GitHub Releases](https://github.com/struere/nuntiare/releases):
- `Nuntiare.rbxm`: minified, with `--!native` and the Luau types kept.
- `Nuntiare-source.rbxm`: readable source.

Put it in `ReplicatedStorage` (or anywhere both sides can require it) under the
name `Nuntiare`.

Or build from source. The tools are pinned in `rokit.toml`:

```sh
rokit install
lune run tools/verify.luau   # checks everything, then writes both models to build/
```

A library that ships Nuntiare inside itself should vendor `src/init.luau`
unmodified and check its hash, as Celer does, so that fixes are made here.

## Behaviour

- **Every listener runs on its own thread.**
  - A listener that yields holds up neither the firing thread, the other
    listeners nor later fires.
  - One that errors is warned with a traceback (`Signal listener error:`), and
    no listener is skipped.
  - Threads are pooled: a listener that returns without yielding costs no new
    coroutine.
- **`Fire` is timed like `BindableEvent:Fire`.**
  - Under `Immediate`, listeners start before `Fire` returns.
  - Under `Deferred`, they start at the next resumption point.
  - The module finds out which by firing a real `BindableEvent` once, so it is
    also right for `Default` and `AncestryDeferred`.
- **`FireImmediate` starts listeners now**, whatever the place's behaviour. Use
  it to pass on a call the engine has already delivered (from a `RemoteEvent`,
  `UserInputService` or other engine listener), so that a deferred place does
  not defer it a second time.
- **Dispatch rules**, kept across nested fires and yielding listeners:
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
| `Nuntiare.new()` | A new signal. Cast it to `Nuntiare.Signal<T...>` for typed listeners. |
| `signal:Connect(fn)` | Calls `fn` on every fire. Returns a `Connection`. |
| `signal:ConnectAsync(fn)` | The same as `Connect` (kept for code written against Celer). |
| `signal:Once(fn)` | Calls `fn` on the next fire only. |
| `signal:Wait()` | Yields until the next fire and returns its arguments. |
| `signal:Fire(...)` | Fires, timed by the place's `SignalBehavior`. |
| `signal:FireImmediate(...)` | Fires and starts every listener before returning. |
| `signal:DisconnectAll()` | Disconnects every listener. |
| `signal:Destroy()` | Alias for `DisconnectAll()` (for cleanup libraries such as Maid, Janitor, Trove, etc.). |
| `connection.Connected` | Whether the connection will still be called. |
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

## Development

The tools are pinned in `rokit.toml` (`rokit install`). The release check is
the same command CI runs:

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

Paired before/after benchmarks (pinned to performance cores on Windows) live in
`benchmarks/bench.luau`. Architecture details and measured interpreted and
`--!native` results are recorded in [docs/DESIGN.md](docs/DESIGN.md):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau <before> src/init.luau --mode interpreted --rounds 11
powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 luneblox run benchmarks/bench.luau <before> src/init.luau --mode native --rounds 11
```

## Licence

MIT. See [LICENSE](LICENSE).
