# Nuntiare

*Nuntiare*, Latin "to announce". A signal for Roblox that behaves like an
`RBXScriptSignal`: every listener runs on its own thread, `Fire` follows the
place's `SignalBehavior` the way `BindableEvent:Fire` does, and connecting or
disconnecting during a fire has the same rules as the engine's signals. It is
the signal inside [Celer](https://gitlab.com/adiont/iterum/celer), published on
its own so other libraries can share it.

```lua
local Nuntiare = require(ReplicatedStorage.Nuntiare)

local Changed = Nuntiare.new() :: Nuntiare.Signal<string, number>
local connection = Changed:Connect(function(name, value)
	print(name, value)
end)
Changed:Fire("health", 100)
connection:Disconnect()
```

## Behaviour

- **Every listener runs on its own thread.** A listener that yields holds up
  neither the firing thread, the other listeners nor later fires. One that
  errors is warned with a traceback (`Signal listener error:`) and skips
  nothing. Threads are pooled: a listener that returns without yielding costs no
  new coroutine.
- **`Fire` is timed like `BindableEvent:Fire`.** Under `Immediate` listeners
  start before `Fire` returns; under `Deferred` they start at the next
  resumption point. The module finds out which by firing a real
  `BindableEvent` once, so it is right for `Default` and `AncestryDeferred` too.
- **`FireImmediate` starts listeners now** whatever the place's behaviour. Use
  it when passing on a call the engine has already delivered (from a
  `RemoteEvent`, `UserInputService` or other engine listener), so a deferred
  place does not defer it a second time.
- **Dispatch rules**, kept across nested fires and yielding listeners:
  - A fire runs, in connection order, the listeners connected when it started.
    One connected during it first runs in a later fire.
  - A listener disconnected before its turn (or, when deferred, before
    delivery) is skipped.
  - A `Once` or `Wait` listener is disconnected before its callback starts, so
    it serves exactly one fire. Under `Deferred` it reads as disconnected as
    soon as `Fire` returns, as an engine `Once` does.
  - A disconnected connection holds no callback, signal or neighbour.
- **Threads that outlive the script that started them.** Roblox ties a
  coroutine, and the connections and timers made on it, to the script whose
  thread created it; when that script is destroyed they stop. Listener workers
  are created on a thread this module owns, and `runOwned` lets a library make
  its own long-lived connections and timers there too.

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
| `connection.Connected` | Whether the connection will still be called. |
| `connection:Disconnect()` | Disconnects; calling it again does nothing. |
| `Nuntiare.runOwned(job, a, b, c)` | Runs `job(a, b, c)` on the module's own thread and returns its first result (a job may return nothing), so connections and timers it makes are not tied to the caller's script. `job` must not yield. |

Members starting with `_` are for libraries built on Nuntiare (Celer reads
them) and may change in any release.

## Using it

Copy `build/Nuntiare.rbxm` from a release build (or `src/`) into your project.
A library that ships Nuntiare inside itself should vendor `src/init.luau`
unmodified and check its hash, as Celer does, so fixes are made here.

## Development

The tools are pinned in `rokit.toml` (`rokit install`). The release check, the
same command CI runs:

```sh
lune run tools/verify.luau
```

It runs the tool and source specs, type-checks `tests/Types/valid.luau` and
`invalid.luau` with luau-lsp, minifies with Darklua, builds both models with
Argon, checks them module by module against the source and runs every spec
again against the minified source.

## Licence

MIT. See [LICENSE](LICENSE).
