# Nuntiare Design & Performance Findings

Nuntiare is a Roblox-compatible Luau signal library (`src/init.luau`) built to serve
as the event backbone for [Celer](https://github.com/struere/celer),
[Indicare](https://github.com/struere/indicare), and downstream libraries.

The default Roblox mode follows the place's `SignalBehavior`. Queued and
Snapshot opt into ordered delivery. All three support independent yielding,
error isolation and exact argument counts, including trailing nils.

## Dispatch modes

The constructor selects a method table once and constructs the same 7-field
`DUPTABLE` for all three modes. Active ordered dispatch state and Snapshot's
active listener reference live in module locals (`firingSig`/`firingQueue`
for the outermost signal, `firingMap` for deeper cross-signal nesting), so
neither `Queued` nor `Snapshot` adds fields to the signal table or pays a
`pcall` wrapper per `Fire`. Pure-array queues (with slot 1 tracking the tail
and `0` marking overflow) are allocated lazily on reentry, store 0- and 1-arg
payloads inline without `table.pack`, clear each consumed entry, and recycle
small buffers. A limit of 10,000 nested fires per outer call bounds even a
loop that only ever has one queued event.

Queued walks the current connections and immediately honours disconnections.
Snapshot caches a pre-sized immutable array of callbacks (`table.create`)
until the next mutation, uses fixed-arity runners (`runCallbacks0`–`N`) for
function-only deliveries, dispatches a sole trailing listener directly without
a batch state, and recycles detached batch states through a small bounded pool
when suspended workers exit. When one-shots are present it captures them and
removes their nodes before calling any listeners; their targets still run in
the current delivery. Suspending a direct Snapshot listener at a nested fire
allows the dispatcher to start its siblings, deliver that queued event and
then resume the caller. This keeps the Luau call stack bounded. Other signals
have separate queues.

### Studio server measurements

Run `benchmarks/studio-modes.luau` as a Script beside the Nuntiare ModuleScript
in a server playtest. Each cell is the median milliseconds for 1,000 outer
`FireImmediate` calls, with two warmups and 15 measured rounds in rotating
order. The nested case uses two listeners and three deliveries per outer call.
Every sample checks the result. Lower values are faster.

| Build | Workload | Roblox | Queued | Snapshot |
| --- | --- | ---: | ---: | ---: |
| Darklua | 1 listener | 0.162 | 0.172 | 0.182 |
| Darklua | 8 listeners | 0.621 | 0.628 | 0.561 |
| Darklua | 64 listeners | 2.895 | 2.892 | 2.548 |
| Darklua | Same signal, 3 deliveries | 1.353 | 1.333 | 2.097 |

In Studio verification against the [DevForum community grader](https://devforum.roblox.com/t/signal-certifications-classes-guide/4263792)
criteria (Scheduler, Speed vs `BindableEvent`, Connected, Snapshot/ReentranceSafety,
Synchronous, and Order), Snapshot passes all six (Class 3) and Queued passes
Scheduler, Speed, and Connected (Class 2). Roblox earns Class 0 on a deferred
Baseplate because the grader's Connect test disconnects before deferred delivery
and its Wait safety timeout can run before delivery. Those grades depend on the
grader and place settings.

### Local mode comparison

Use the `--compare-modes` commands in the README. These medians are milliseconds
per workload, with 15 rotating rounds after two warmups on affinity `0x5555`.
Roblox runs in Immediate mode. The suite excludes simulated deferral and
module-level helpers. Workload sizes vary, so compare across each row.
`same_signal_3` fires recursively, `fire_nested_3` uses three separate signals,
and `mutate_8` replaces the eighth listener between deliveries.

| Workload | Interpreted Roblox | Queued | Snapshot | Native Roblox | Queued | Snapshot |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `fire_0` | 1.553 | 1.997 | 1.917 | 0.893 | 0.946 | 0.932 |
| `fire_1_0arg` | 7.809 | 8.014 | 8.216 | 7.411 | 7.353 | 7.641 |
| `fire_1_1arg` | 8.421 | 8.768 | 9.032 | 7.940 | 7.818 | 7.860 |
| `fire_1_3arg` | 8.594 | 9.111 | 9.391 | 8.422 | 8.343 | 8.475 |
| `fire_1_6arg` | 9.475 | 9.903 | 10.112 | 9.666 | 9.639 | 9.563 |
| `fireImm_1_1arg` | 8.033 | 8.372 | 8.771 | 7.694 | 7.896 | 7.785 |
| `fire_8_0arg` | 3.462 | 3.584 | 3.296 | 2.219 | 2.297 | 2.114 |
| `fire_8_1arg` | 3.763 | 3.803 | 3.557 | 2.298 | 2.363 | 2.097 |
| `fire_8_3arg` | 3.878 | 3.924 | 3.781 | 2.445 | 2.486 | 2.207 |
| `fire_64_1arg` | 2.817 | 2.840 | 2.319 | 1.158 | 1.212 | 0.965 |
| `fire_64_3arg` | 3.055 | 3.085 | 2.647 | 1.232 | 1.229 | 0.984 |
| `fire_nested_3` | 6.020 | 6.608 | 6.766 | 5.251 | 5.559 | 5.607 |
| `burst_yield_8` | 1.464 | 1.467 | 1.440 | 1.370 | 1.356 | 1.300 |
| `burst_yield_32` | 2.382 | 2.300 | 2.302 | 2.440 | 2.419 | 2.324 |
| `churn_1` | 7.878 | 8.123 | 7.882 | 2.765 | 2.915 | 2.836 |
| `churn_8` | 9.599 | 9.592 | 9.415 | 3.053 | 3.209 | 3.096 |
| `once_imm` | 12.805 | 12.744 | 13.035 | 9.326 | 9.398 | 9.434 |
| `wait_loop` | 4.027 | 4.098 | 4.143 | 2.506 | 2.451 | 2.407 |
| `same_signal_3` | 4.967 | 5.042 | 8.241 | 3.641 | 3.299 | 6.256 |
| `mutate_8` | 3.121 | 3.192 | 2.914 | 1.763 | 1.702 | 1.545 |

## Architecture & Key Techniques

### 1. Seven-Field `false`-Sentinel Table Layout (Zero `__index` Fallthrough)
In Luau, reading a table key whose value is `nil` on a table with a metatable
(`__index = Signal` or `__index = Connection`) cannot short-circuit on the
table slot: the VM must fall through to the metatable to confirm `__index` does
not define the key. Furthermore, an 8-key table literal in an 8-slot Luau hash
table runs at 100% load factor where key collisions displace hot fields like
`_head` out of their main slot.

- `Signal` is kept to **7 fields** (7/8 load factor in an 8-slot `DUPTABLE`):
  `_head`, `_tail`, `_singleFn`, `_seq`, `_oneShots`, `_firstUnclaimed`, `_flat`.
- Private absent-reference fields use `false` instead of `nil` (`_head = false`,
  `_tail = false`, `_firstUnclaimed = false`, `_flat = false`, and `_before`/`_after`
  on connected nodes, plus `_reservedBy = false` on one-shots). Reads hit the
  inline-cached table slot directly with zero `__index` fallback.
- `_singleFn` remains `nil` when unset to preserve Celer's batch-dispatch contract.
- `Connection:Disconnect()` and `DisconnectAll()` still clear `_fn`, `_signal`,
  `_before`, and `_after` to `nil` so disconnected connections retain nothing.
- Measured impact on 200k empty native fires: 8-key `nil` layout `9.38 ms` →
  8-key `false` layout `5.65 ms` → **7-key `false` layout `3.53 ms`** (2.66×).

- `_before` and `_after` are named so that `Disconnect` does not [share a hash slot](https://github.com/struere/discere/blob/main/docs/FINDINGS.md#keep-method-names-out-of-a-crowded-hash-slot)
  with two fields.

### 2. Shared-Thread Multi-Listener Batch Dispatch + Cached Contiguous Array
Dispatching `N` synchronous listeners by spawning `N` separate `coroutine.resume`
+ `xpcall` boundaries scales poorly (`dispatch64` spent 25+ ms for 500 fires).

- For signals with `>= 2` listeners and zero active one-shots (`_oneShots == 0`),
  Nuntiare lazily packs `{ fn1..fnN, node1..nodeN }` into a single pure array
  (`_flat`, 0 hash slots) for contiguous L1-cache iteration.
- `_flat` identity doubles as the mutation version token: any `Connect`,
  `ConnectAsync`, `Once`, `Wait`, `Disconnect`, or `DisconnectAll` resets
  `_flat = false`. Even if a nested fire rebuilds `_flat` after a mutation, the
  new table identity differs from the outer fire's `flat`.
- Fixed-arity runners (`runFlat0`, `runFlat1`, `runFlat2`, `runFlat3`, `runFlatN`)
  selected once per `Fire` via `select("#", ...)` eliminate per-listener
  `GETVARARGS` while preserving exact argument counts including trailing `nil`s.
- All synchronous listeners run on **one** worker coroutine under **one** `xpcall`.
  - **Zero retention while suspended**: inside `runFlat*`, loading
    `local fn = st.flat; fn = fn[i]; fn(...)` overwrites the temporary register
    holding `flat` before calling `fn`. On yield or error, the caller sets
    `st.handedOff = true` and clears `st.sig = nil; st.flat = nil`, so a
    disconnected sibling callback is collectible even while an earlier listener
    remains suspended indefinitely.
  - **Seamless handoff**: if a listener yields, errors, or mutates the signal,
    the caller immediately advances from `st.idx + 1` or hands off to the
    linked-list runner (`dispatchListFrom`) at `flat[n + stoppedAt]`.
  - **Adaptive yielding-burst fallback**: if a single fire observes `>= 2`
    yields/errors, remaining listeners switch to direct `spawnListener(flat[j], ...)`
    to avoid allocating per-yield batch state tables during bursts (`burst_yield_8`,
    `burst_yield_32`).
- Signals containing `Once`/`Wait` nodes use the same shared-thread architecture
  through `runList` + pooled `freeListState` (7 fields, 8-slot hash table).
  Before a regular callback runs, the worker drops its local node reference.
  A synchronous return reloads the cursor from the dispatch state. On a yield,
  the dispatcher clears that state so the suspended worker cannot keep the
  entire list alive through the current connection.

### 3. Bounded Idle Worker Pool, `threadFactory`, and Zero-Retention `runOwned`
- **Bounded worker pool**: one hot slot (`freeThread`) plus up to `MAX_IDLE_POOL = 7`
  overflow slots (8 idle workers max, ~4–8 KB ceiling). Eliminates repeated
  coroutine creation/GC during nested fires (`fire_nested_3`: 2.53–2.59×) and
  recurring yielding bursts (`burst_yield_8`: 2.05–2.13×).
- **No per-call `coroutine.running()` or `coroutine.status()`**: each worker
  captures `selfThread = coroutine.running()` once on creation. `spawnListener`
  resumes directly without calling `coroutine.status()`; if an idle worker was
  cancelled externally, `coroutine.resume` fails before `workerEntered = true`
  and a fresh worker executes the callback.
- **Module-owned `threadFactory` & self-healing `runOwned`**:
  - `threadFactory` is created at module load time and never executes user code,
    so it cannot yield or error and always creates module-owned coroutines.
  - `runOwned` executes jobs inside `execOwned(job, a, b, c)` whose frame is
    popped before `ownerLoop` hits `coroutine.yield()`, and clears `ownedResult`
    before returning — fixing a retention leak in `v0.1.0` where `owner` retained
    the previous job, arguments, and return value while idle.
  - If a buggy `runOwned` job yields or an idle `owner` is cancelled from
    outside, `resetOwner()` replaces `owner` with a fresh module-owned coroutine
    from `threadFactory` instead of permanently falling back to caller threads.
  - A nested call on the owner runs inline. If the job resumes a different
    coroutine that calls `runOwned`, a temporary module-owned thread runs that
    job and keeps its result separate from the busy owner's result.

### 4. Method-Patched `Signal.Fire`, Single-Node Fast Paths, and O(1) Deferred One-Shots
- `Signal.Fire` starts as `fireDetect`, observes a `BindableEvent` once, and
  self-patches `Signal.Fire` to `fireImmediate` or `fireDeferred` (updated by
  `_setFireBehavior`), removing per-call behaviour checks.
- A module-owned coroutine calls `task.defer` once per nonempty delivery.
  This preserves queue order even when other tasks are scheduled between
  fires. Destroying the firing script cannot cancel the pending delivery.
  The scheduler accepts the original arguments through `coroutine.yield()`
  and holds no payload while idle. A failed enqueue leaves one-shots available
  for retry, and the next fire replaces a dead scheduler.
- Single-node fast paths (`not head._after`) bypass batch dispatch and `walk`
  completely for `Connect`, `Once`, and `Wait` in both Immediate and Deferred
  modes. Under Deferred, single-node fires defer `deliverSingle`/`deliverSingleOnce`/
  `deliverSingleWait` with 1 fixed argument instead of 3.
- **O(1) deferred `reserveOneShots`**: `v0.1.0` walked from `_head` on every
  deferred `Fire` with unclaimed one-shots, causing O(N²) behavior when queuing
  `Once` + `Fire` pairs (`deferred_once`: 616 ms for 5,000 cycles). Tracking
  `_firstUnclaimed` turns `reserveOneShots` into O(1) amortized (616 ms → 9.9 ms,
  **62.1× faster**).
- **Private `Wait()` node pooling**: `Wait()` never exposes its node to user
  code, so unreserved `Wait` nodes are allocated without `setmetatable` and
  recycled into `freeWaitNode` strictly after `taskSpawn` returns (never while
  referenced by a pending deferred delivery). A sole immediate waiter already
  has no neighbours or reservation. Clearing its thread and signal references
  suffices before reuse. Invalid waits fail before they can register a thread.

## Benchmark Results (vs `v0.1.0`)

Measured with `benchmarks/bench.luau` pinned to performance cores via
`benchmarks/pinned.ps1` (`0x5555`), alternating A/B order, median of 11 rounds,
without `luau.load` environment sandboxing so fastcalls and `--!native` codegen
are active. Every workload verifies exact delivery counts and checksums.

| Workload | Interp v0.1.0 (ms) | Interp New (ms) | Interp Speedup | Native v0.1.0 (ms) | Native New (ms) | Native Speedup |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `fire_0` (50k empty fires) | 5.244 | 1.665 | **3.15×** | 2.699 | 1.081 | **2.50×** |
| `fire_1_0arg` (10k × 1) | 9.718 | 8.337 | **1.17×** | 9.427 | 8.465 | **1.11×** |
| `fire_1_1arg` (10k × 1) | 11.566 | 10.067 | **1.15×** | 8.590 | 7.587 | **1.13×** |
| `fire_1_3arg` (10k × 1) | 10.962 | 8.815 | **1.24×** | 10.819 | 9.943 | **1.09×** |
| `fire_1_6arg` (10k × 1) | 11.969 | 9.826 | **1.22×** | 11.082 | 10.177 | **1.09×** |
| `fireImm_1_1arg` (10k × 1) | 9.675 | 8.239 | **1.17×** | 9.192 | 8.044 | **1.14×** |
| `fire_8_0arg` (2k × 8) | 13.333 | 3.552 | **3.75×** | 12.654 | 2.700 | **4.69×** |
| `fire_8_1arg` (2k × 8) | 14.823 | 3.876 | **3.82×** | 13.455 | 2.942 | **4.57×** |
| `fire_8_3arg` (2k × 8) | 15.512 | 4.235 | **3.66×** | 14.230 | 2.979 | **4.78×** |
| `fire_64_1arg` (500 × 64) | 27.408 | 3.198 | **8.57×** | 26.837 | 1.472 | **18.23×** |
| `fire_64_3arg` (500 × 64) | 30.047 | 3.492 | **8.60×** | 26.823 | 1.382 | **19.41×** |
| `fire_nested_3` (2k × depth 3) | 15.701 | 6.209 | **2.53×** | 17.683 | 6.826 | **2.59×** |
| `burst_yield_8` (128 × 8 yields) | 2.691 | 1.315 | **2.05×** | 3.250 | 1.529 | **2.13×** |
| `burst_yield_32` (32 × 32 yields) | 2.803 | 2.085 | **1.34×** | 3.335 | 2.559 | **1.30×** |
| `churn_1` (20k Connect+Disconnect) | 11.422 | 7.489 | **1.53×** | 8.344 | 3.463 | **2.41×** |
| `churn_8` (2.5k × 8 pairs) | 10.641 | 8.527 | **1.25×** | 6.001 | 3.892 | **1.54×** |
| `once_imm` (10k Once+Fire) | 17.509 | 12.368 | **1.42×** | 16.931 | 10.754 | **1.57×** |
| `wait_loop` (5k Wait+Fire) | 7.078 | 4.471 | **1.58×** | 5.260 | 3.159 | **1.67×** |
| `deferred_0` (20k empty) | 1.162 | 0.642 | **1.81×** | 0.764 | 0.454 | **1.68×** |
| `deferred_1` (5k × 1) | 6.067 | 5.063 | **1.20×** | 5.801 | 5.472 | **1.06×** |
| `deferred_8` (1k × 8) | 7.387 | 2.281 | **3.24×** | 7.492 | 1.743 | **4.30×** |
| `deferred_64` (250 × 64) | 14.301 | 1.758 | **8.13×** | 14.664 | 0.804 | **18.25×** |
| `deferred_once` (5k Once+Fire) | 615.793 | 9.923 | **62.06×** | 104.718 | 6.161 | **17.00×** |
| `spawn_direct` (10k `_spawn`) | 8.074 | 7.716 | **1.05×** | 7.894 | 7.377 | **1.07×** |
| `run_owned` (10k `runOwned`) | 10.400 | 8.159 | **1.27×** | 9.112 | 7.776 | **1.17×** |

On 2026-12-26 (Lune 0.10.4, Luneblox 0.10.13), disconnecting from a
multi-node list only needs to restore `_singleFn` when one ordinary listener
remains. Against v0.2.0, `churn_8` went from 8.868 to 8.375 ms interpreted
and 3.297 to 3.156 ms native. The worker and owner paths are unchanged.

Across 25 paired Darklua comparisons the median absolute difference was
1.1% interpreted and 2.9% native. Individual rows varied more. With file order
reversed the largest initial slowdowns (7.2% on interpreted `once_imm`,
8.4% on native `fireImm_1_1arg`) fell below 0.5%.

### Wait and ownership checks against `0a1be31`

Before the deferred scheduling change, the yieldability check and waiter
reuse changes reduced the median time for
5,000 `Wait` + `Fire` cycles from 4.444 to 4.058 ms interpreted and
2.734 to 2.584 ms native (21 paired rounds, affinity `0x5555`). Reversing
file order for 61 rounds still favoured the change in both runtimes. Timings
varied across runs. These measurements apply to `wait_loop` only.

In a Studio server playtest, a Script connected three listeners to one
`BindableEvent`. It connected one directly, one through `runOwned`, and one
through a caller-created coroutine resumed inside another `runOwned` job.
All three received the first fire. After destroying the Script, only the
ordinary `runOwned` connection received the second fire on the baseline.
Both `runOwned` connections received it on the updated source and Darklua
builds. The direct connection stopped in all three runs.

### Deferred delivery after script destruction

Two server Scripts shared the same ModuleScript in Studio. One registered
single `Connect`, `Once` and `Wait` listeners plus a mixed signal containing
all three. The other fired each signal in Deferred mode and immediately
destroyed itself. On `0a1be31` no callback ran and four one-shots remained
reserved. The updated source and Darklua builds delivered all six calls,
preserved the four arguments including trailing nil, and left no reservations.

The extra coroutine handoff costs time. In Studio, 31 paired rounds of
1,000 deferred fires with one listener took a median 1.299 ms on the baseline
and 1.472 ms with the fix. Reversing module order gave 1.309 and 1.411 ms.
These times include delivery through the last queued callback. With eight
listeners, the same two runs went from 2.442 to 2.690 ms and 1.963 to 2.105 ms.

The local benchmark uses a simulated deferred queue. Its 15-round
`deferred_1` medians for 5,000 fires rose from 5.388 to 9.407 ms interpreted
and 5.554 to 10.451 ms native. In the same run, `wait_loop` fell from 4.714
to 4.446 ms interpreted and 3.079 to 2.939 ms native.

## Native and lifecycle verification

The gate checks caller locations with `--!optimize 2`. Deferred dispatch
reports enqueue failures at `Fire`, including the first call that detects a
deferred place. A failed scheduler coroutine is closed to clear the arguments
on its error stack before the error reaches the firing code. The next fire
creates a replacement and can still deliver any unclaimed one-shots.

Weak-value tests keep the module alive while collecting payloads and callbacks
after worker errors, deferred delivery or enqueue failure, waiter recycling,
Snapshot batch completion, and ordered queue drain or overflow.

Paired timings against the previous source (three pinned processes per mode)
showed ties in both modes on the fire, deferred, connect/disconnect and startup
cases.

## What We Tried That Failed (Do Not Repeat)

- **Creating the deferred scheduler on first use**: saves only microseconds
  once per `require` (a tie in native code), and moves thread creation into a
  caller's `Fire`, where Roblox script ownership cannot be checked from Lune.
- **A wrapper function around `fireDeferred` to raise its errors in one
  place**: the extra frame made a fire with no listeners about twice as slow.
- **`xpcall(coroutine.yield())` to eliminate `runPooled`**: passing
  `coroutine.yield()` directly as a `MULTRET` argument into `xpcall` with
  `coroutine.resume(thread, fn, errorHandler, ...)` was **34% slower** in
  interpreted Luau (`53.8 ms` vs `40.1 ms` per 50k calls) and **7% slower** in
  `--!native` (`38.9 ms` vs `36.2 ms`). Keeping the thin `runPooled(coroutine.yield())`
  wrapper is significantly faster.
- **11-field `Signal` (`_gen`, `_connectCount`, `_flatNodes`) and 8-field `_connectCount`**:
  expanding `Signal` past 7 keys either spilled into a 16-slot hash table or
  pushed the 8-slot hash table to 100% load factor with `_head` collisions,
  regressing `deferred_0` by +36–52% and `churn_8` by +18–62%. Using `_flat`
  identity as the mutation token, packing `[fns, nodes]` into one array, and
  using `false` sentinels on a 7-field `Signal` turned every regression into a
  1.46×–2.68× speedup.
- **Inlining `spawnListener` into `fireImmediate`'s 1-listener branch**: measured
  within 0–1.5% noise of calling `spawnListener(head._fn, ...)` while bloating
  `fireImmediate`'s frame. Not kept.
- **Vararg `runOwned(job, ...)`**: ~10% slower in `--!native` (`39.8 ms` vs
  `36.1 ms` per 50k calls) due to `PREPVARARGS`/`GETVARARGS`. Kept fixed
  `(job, a, b, c)` matching the public signature.
- **Global deferred queue coalescing across signals**: merging multiple `Fire`
  calls into one `task.defer` would violate FIFO interleaving with external
  `task.defer` and `BindableEvent:Fire` calls. Rejected to preserve exact
  `BindableEvent` parity.
- **Zero-priming `pooledWorker(fn, ...)`**: Luau keeps a function's `...`
  varargs alive on its stack frame for the lifetime of that call, which would
  retain the first invocation's arguments forever while the worker idled.
  Rejected to preserve zero retention.
