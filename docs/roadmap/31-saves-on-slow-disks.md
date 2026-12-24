# 31 · Saves on slow disks

> Seed prompt for `/spec-and-dev docs/roadmap/31-saves-on-slow-disks.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Closing the terminal, SIGTERM or Ctrl-C on a headless run doesn't lose a save because the disk is slow, and a core that is stuck still can't keep temui from ending.

## Context
- D11: on SIGTERM and SIGHUP the handler arms `alarm(1)`. The loop then writes `resume.state`, then SRAM, and ends by the signal. If that takes over 1 s, the alarm ends the process at once. The limit is there for a stuck core, but it also cuts off a save that is only slow. On Windows the console handler waits up to 1 s in the same way.
- Every file is written atomically (temp file, fsync, rename), so a cut-off save leaves the earlier file, not a broken one. What is lost is the resume state and the SRAM changes since the last autosave (every 10 s by default, D11), or all of them if autosave is off.
- SRAM is written last, so it is the first to be lost, although it is the player's real save.
- Space `q` has no such limit and isn't affected.
- `registry.zig`: publishing an entry fsyncs `<id>.json` while it holds the registry's lock, and the others wait at most 2 s for that lock (`RegistryBusy`). The entry means nothing once its process has ended, so it doesn't need the fsync.

## Observed (2026-12-24, during 29)
- In the Linux VM, with fsyncs of about 0.5 s instead of 10 ms, 5 of 20 stress runs failed. `main` failed in the same way with a disk and CPU kept busy on purpose; with a quiet disk neither did.
- The tests that failed:
  - `a signal that comes while a run saves at its end doesn't cut the saving short`
  - `SIGINT and SIGTERM end a run gracefully: saved, unregistered, and the status names the signal`
  - `play: SIGTERM writes the resume state and SRAM, prints the summary, then ends by the signal`
  - `play: the terminal going away (SIGHUP) still writes the resume state and SRAM`
  - `claims at once from many threads`
- To reproduce: run these in a loop beside a few `dd if=/dev/zero of=load bs=1M count=256 conv=fsync` loops and some busy loops.

## In scope
- Tell a slow save from a stuck core: once the core's part is done and only file writes remain, allow them more time, with an upper limit.
- Write SRAM before the resume state on these exits, or show why the order has to stay.
- No fsync for registry entries, or at least none under the lock.
- A second signal still ends temui at once.
- Tests that slow the writes down on purpose, so they don't depend on the machine's disk (D14).
- The README's sentence on SIGTERM and SIGHUP, and D11.

## Out of scope
- Dropping the fsync for saves: it is what keeps a crash or power loss from leaving a broken file.
- Saving after SIGKILL or a power loss.

## Acceptance sketch
- With every fsync slowed to 1 s, SIGTERM, SIGHUP and a headless Ctrl-C leave both the SRAM file and `resume.state` complete.
- With a core that hangs, temui still ends about 1 s after the signal.
- With fsyncs slowed in the same way, many instances started at once all register.
- `scripts/stress-tests.sh` passes in the Linux VM while the disk is kept busy.

## Depends on
- [25](./25-persistence.md): saves and the graceful exit.
- [12](./12-control-protocol-and-registry.md): the registry and headless saves.

## Open questions for the cycle's interview
- How long may a save take before temui gives up? Service managers and an OS shutting down send SIGKILL after a delay of their own, and Windows ends a process some seconds after its console closes.
- After SIGTERM with the terminal still open, should temui say that it is still saving?
- Is SRAM first safe with the rule that the resume state and SRAM are loaded together (D11)?
