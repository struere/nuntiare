# Changelog

All notable changes to Nuntiare are documented here.

## 0.3.2 - 29 December 2026

- Renamed two private connection fields so that `Disconnect` no longer shares a hash slot with a
  pair of fields. Connecting and disconnecting is 1.10 to 1.16 times as fast in native code and
  up to 1.02 times interpreted (Apple M1, Lune 0.11.2, median of 3 processes).

## 0.3.1 - 29 December 2026

- Report listener validation and deferred enqueue errors at the public call site.
- Release pending arguments immediately when deferred enqueue fails. One-shot
  listeners remain available for retry.
- Verify caller locations and worker, waiter, Snapshot state, and queue reference
  cleanup on source and minified builds in both interpreted and native Lune.
- Speed up the specs: the watchdog no longer holds each finished spec open for
  five seconds under Lune 0.10.4.
- Measured and rejected: creating the deferred scheduler thread on first use
  (saves only microseconds once per `require`, a tie in native code).

## 0.3.0 - 26 December 2026

- Add typed `Roblox`, `Queued` and `Snapshot` dispatch modes. Existing
  `Nuntiare.new()` calls retain Roblox timing and cancellation. Both new
  modes drain nested fires in order, and Snapshot preserves current membership.
- Optimize `Queued` and `Snapshot` dispatch: keep the 7-field `DUPTABLE` layout
  across all modes, eliminate per-fire `pcall` overhead, use pure-array
  recycled queues with inline 0/1-arg payloads, add fixed-arity Snapshot
  runners (`runCallbacks0`–`N`) and bounded state pooling, and pre-size
  Snapshot caches with `table.create`.
- Add a rotating three-mode benchmark and regression tests for mutation,
  nested delivery, waits, worker retention and runaway queues.
- Keep deferred calls alive when the firing script is destroyed. Reserve
  `Once` and `Wait` only after scheduling succeeds, so a failed enqueue can be retried.
- Report waiter errors when running without Roblox's `task.spawn`.
- Release linked-list cursors when a listener suspends so dropped signals,
  sibling callbacks and spent one-shot connections can be collected.
- Reject invalid `Wait()` calls before registration and avoid redundant writes
  when reusing a private waiter.
- Keep `runOwned` jobs on module-owned threads when a busy job synchronously
  resumes another caller. Nested calls return only the first result.
- Skip redundant single-listener cache writes on disconnect. Refreshed all 25 paired workloads and checked minified delivery.

## 0.2.0 - 25 December 2026

- **API:**
  - Added `Signal:Destroy()` as an alias for `DisconnectAll()` so `Nuntiare.Signal`
    works out of the box with cleanup libraries (Maid, Janitor, Trove, etc.).
- **Performance (all 25 benchmarked workloads faster in both interpreted and `--!native`):**
  - Shared-thread batch dispatch with lazy contiguous flat-array caching and
    fixed-arity runners (`0`/`1`/`2`/`3`/`N` args) for multi-listener signals
    (3.7–8.7× faster interpreted, 5.4–21.4× faster `--!native` at 8–64 listeners),
    with adaptive direct-spawn fallback during yielding bursts.
  - Seven-field `false`-sentinel table layout on `Signal` and connected
    `Connection` nodes to avoid Luau `__index` metatable fallthrough and hash
    collisions (2.7–3.3× faster empty fires, 1.5–2.2× faster single-listener churn).
  - Bounded idle worker pool (1 hot slot + 7 overflow slots), eliminating per-call
    `coroutine.running()` and `coroutine.status()` checks (2.4–2.7× faster nested
    fires, 2.1–2.2× faster yielding bursts, 1.06–1.07× faster `_spawn`).
  - Self-patching `Signal.Fire` and dedicated single-node Immediate/Deferred fast
    paths (1.1–1.25× faster 1-listener fires, 1.5–1.6× faster `Once`, 1.66×
    faster `Wait` with private node pooling).
  - Fixed O(N²) `reserveOneShots` scaling under Deferred `Once` queues via
    `_firstUnclaimed` tracking (66.9× faster interpreted, 18.8× faster `--!native`
    at 5,000 queued `Once`+`Fire` pairs).
- **Reliability & memory safety:**
  - Fixed `runOwned` retaining its last job, arguments, and return value on the
    idle owner coroutine stack.
  - Made `runOwned` self-healing via a module-owned `threadFactory` coroutine:
    a yielding job or external cancellation of the owner thread now replaces it
    with a fresh module-owned thread instead of permanently falling back to
    caller threads.
- **Verification & benchmarks:**
  - Added `tests/Spec/signal_edge_cases.spec.luau` covering `runOwned` retention
    and self-healing, full worker-pool cancellation recovery, flat-array arity
    and mid-fire mutation/yield/error handoffs, sibling GC collection while
    suspended, Deferred/Immediate interleaving, and 200-round differential
    fuzzing.
  - Added pinned paired benchmark suite (`benchmarks/bench.luau`,
    `benchmarks/pinned.ps1`) and design notes (`docs/DESIGN.md`).

## 0.1.0 - 10 December 2026

First release, extracted from Celer's working tree on 2026-12-10 (on top of
Celer `52ecaab`).

- `Nuntiare.new`, `Connect`, `ConnectAsync`, `Once`, `Wait`, `Fire`,
  `DisconnectAll` and `Connection.Connected`/`Disconnect`, with Celer's
  dispatch rules, pooled listener threads and `SignalBehavior`-timed `Fire`.
- `FireImmediate` (Celer's internal `_deliver`) and `Nuntiare.runOwned` (its
  `_runOwned`) are public.
- `Nuntiare.Signal<T...>` and `Nuntiare.Connection` types.
- Messages say `Signal` instead of `Celer` (`Signal listener error:`,
  `Signal: Connect expected function, got ...`).
- Specs: Celer's signal, deferred, yield and mutation specs (the case that runs
  through Celer's network stays in Celer), and a spec for the public additions.
