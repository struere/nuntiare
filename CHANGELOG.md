# Changelog

## 0.1.0 (unreleased)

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
