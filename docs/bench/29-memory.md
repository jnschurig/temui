# Item 29 — Memory by bus address

Roadmap item [29](../roadmap/29-memory-bus-addressing.md). Decision: [D6](../decisions.md). Raw data: [`29-data/`](29-data/).

## Summary

- **A 1-byte read by bus address takes 4 to 10 ns.** Hundreds of them in a frame cost a few microseconds of its 16.7 ms.
- **A 1 MiB read takes about 0.02 ms**, nearly all of it the copy. It runs on the emulation loop, and doesn't delay a frame.
- **A watcher of 16 small reads at 60 fps costs its instance 0.02 % of a CPU core**; the target is at most 1 %.
- **A watcher of an unthrottled run gets every frame**, over 10,000 a second, for about 1 % of the frame rate on the test core.
- **`bus` and `system_ram` are the same bytes** with snes9x, fceumm and gambatte, for reads and writes.

## What a read costs

| | |
|---|---|
| Machine | Apple M2 Max (8 performance and 4 efficiency cores), macOS 27.3 |
| Build | `zig build bench` (ReleaseFast), branch `29-memory-bus-addressing` |
| Date | 2026-12-24 |

`temui-bench memory` times the translation and the copy, without the protocol, JSON or base64. A round repeats one read for at least 50 ms; 1-byte reads go to 1024 random addresses. Median of 5 rounds:

| Map | Regions | Large read | Time | 1-byte read |
|---|--:|--:|--:|--:|
| One plain region | 1 | 1 MiB | 22.0 µs | 4.1 ns |
| sameboy's map for a GBC game, the recorded one with the most regions on the bus | 11 | 56 KiB | 1.6 µs | 10.4 ns |
| The SNES fallback layout, built again for each read | 2 | 128 KiB | 1.4 µs | 7.4 ns |
| A `disconnect` of the lowest bit, so that no two bytes are neighbours | 1 | 1 MiB | 5756 µs | 5.1 ns |

- nestopia sends more descriptors (20), but 11 of them are named PPU memory, which isn't on the bus.
- The Game Boy's bus has no 1 MiB to read, nor does the SNES layout, hence the shorter reads.
- The 1 MiB copy of the first row took 14.8 µs in another run, in which it wasn't measured first. Differences of that size say nothing about translation.
- The last row is the worst a map can do: a 1 MiB read then takes a third of a 60 fps frame. No core we probed sends anything like it.

**Reproduce:** `zig build bench-memory` (a few seconds). It reports and never fails on a number (D14).

## What a watcher costs

Same machine, build and date. `temui-bench control` runs headless instances of the test core, as described for [item 12](12-control.md#method). The watcher asks for 16 places of 2 bytes in `system_ram` after every frame, and reads and parses every event.

**At 60 fps:** the CPU time of one instance over 2 s without a watcher and 2 s with one, in turn, for 5 rounds.

| | CPU, in % of one core |
|---|--:|
| No watcher | 0.624 |
| One watcher | 0.645 |
| Difference: median (min to max) | 0.024 (0.012 to 0.027) |

**Unthrottled:** 20,000 frames per run, 5 rounds, cost per frame against no server in %, median (min to max).

| Case | Frames/s | Events/s | Time | Cycles | Instructions |
|---|--:|--:|--:|--:|--:|
| No server, again | 10329 | – | 0.17 (−0.72 to 0.65) | 0.14 (−0.76 to 0.62) | 0.00 (−0.01 to 0.01) |
| Server, no clients | 10294 | – | 0.45 (−0.15 to 12.29) | 0.18 (−0.26 to 0.61) | 0.02 (0.01 to 0.02) |
| One watcher | 10215 | 10200 | 1.25 (0.12 to 15.17) | 1.14 (0.09 to 2.70) | 0.50 (0.48 to 0.53) |

- No event was dropped, of 604 at 60 fps and 100,000 unthrottled.
- One round was disturbed: every case with a server, watched or not, took 12 to 15 % longer in it. The medians and the instruction counts aren't affected.
- A test core frame takes about 0.1 ms, far less than a real core's, so with a real core the share is smaller.

**Reproduce:** `zig build bench-control -- --duration 2` (about a minute and a half; leave the machine alone meanwhile).

## Real cores

Checked by hand on 2026-12-24, macOS arm64, over the control socket, with all instances running at once. The ROMs are minimal generated images, not games.

Each piece was compared after 60 frames as the core had left it, then after writing random bytes through `system_ram` and reading `bus`, then the other way round, then after one more frame.

| Core | Map | Bus addresses | Same as `system_ram` | `rom` equals the file |
|---|---|---|---|---|
| snes9x | fallback | `$7E0000`–`$7FFFFF`, and the mirrors at `$000000` and `$800000` (8 KiB each) | yes | yes |
| fceumm | core | `$0000`–`$07FF` | yes | yes, header included |
| gambatte, GB | core | `$C000`–`$DFFF` | yes | yes |
| gambatte, GBC | core | `$C000`–`$DFFF`, and banks 2–7 at `$10000`–`$15FFF` | yes | yes |

fceumm opens the ROM itself, so its `rom` is temui's own copy.
