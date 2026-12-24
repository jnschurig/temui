# Item 29 — Memory by bus address

Roadmap item [29](../roadmap/29-memory-bus-addressing.md). Decision: [D6](../decisions.md). Raw data: [`29-data/`](29-data/).

## Summary

- **A 1-byte read by bus address takes 4 to 10 ns.** Hundreds of them in a frame cost a few microseconds of its 16.7 ms.
- **A 1 MiB read takes about 0.02 ms**, nearly all of it the copy. It runs on the emulation loop, and doesn't delay a frame.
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
