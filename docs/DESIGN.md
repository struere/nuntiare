# Nuntiare Design & Performance Findings

Nuntiare is a Roblox-compatible Luau signal library (`src/init.luau`) built to serve
as the event backbone for [Celer](https://github.com/struere/celer),
[Indicare](https://github.com/struere/indicare), and downstream libraries.

Every optimization below preserves strict `RBXScriptSignal` / `BindableEvent`
semantics: independent yielding per listener, error isolation with tracebacks
before and after yields, exact argument counts (including interior and trailing
`nil`s), snapshot dispatch order across mid-fire mutations and nested fires,
`SignalBehavior`-matched `Fire`, module-owned thread lifetime, and zero
reference retention for disconnected callbacks, payloads, or idle `runOwned`
jobs.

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
  `_tail = false`, `_firstUnclaimed = false`, `_flat = false`, and `_prev`/`_next`
  on connected nodes, plus `_reservedBy = false` on one-shots). Reads hit the
  inline-cached table slot directly with zero `__index` fallback.
- `_singleFn` remains `nil` when unset to preserve Celer's batch-dispatch contract.
- `Connection:Disconnect()` and `DisconnectAll()` still clear `_fn`, `_signal`,
  `_prev`, and `_next` to `nil` so disconnected connections retain nothing.
- Measured impact on 200k empty native fires: 8-key `nil` layout `9.38 ms` →
  8-key `false` layout `5.65 ms` → **7-key `false` layout `3.53 ms`** (2.66×).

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

### 4. Method-Patched `Signal.Fire`, Single-Node Fast Paths, and O(1) Deferred One-Shots
- `Signal.Fire` starts as `fireDetect`, observes a `BindableEvent` once, and
  self-patches `Signal.Fire` to `fireImmediate` or `fireDeferred` (updated by
  `_setFireBehavior`), removing per-call behaviour checks.
- Single-node fast paths (`not head._next`) bypass batch dispatch and `walk`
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
  referenced by a pending deferred delivery).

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

## What We Tried That Failed (Do Not Repeat)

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
