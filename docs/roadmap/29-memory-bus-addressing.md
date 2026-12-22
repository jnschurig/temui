# 29 · Memory by bus address

> Seed prompt for `/spec-and-dev docs/roadmap/29-memory-bus-addressing.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Scripts and agents read and write a game's memory by the console's own CPU bus addresses, as its documentation and RAM maps write them, not only by libretro memory region and offset.

## Context
- D6: the control protocol. Item 12 serves `memory`, `read_ram` and `write_ram` over the libretro memory ids (`save_ram`, `rtc`, `system_ram`, `video_ram`) by offset; this item adds a `bus` space to the same commands. Within protocol v1, changes are additive only: a new space, new `memory` fields, new error codes.
- Split out of 12's requirements (2026-12-21) to keep that cycle a reasonable size.

## In scope
- **`bus` space:** the console's CPU bus addresses (SNES `$7E0000`, NES `$0000`, GB `$C000`). Resolved through the core's `SET_MEMORY_MAPS` descriptors when it provides them (honouring `start`, `select`, `disconnect`, `len`, `offset` and the `CONST` flag, as RetroArch does). When a core provides none, a built-in per-system layout over the memory ids for SNES, NES, GB and GBC (the approach rcheevos takes).
- `memory` lists `bus`'s ranges (start, length, read-only) and whether it comes from the core's maps or a fallback layout.
- Errors: any unmapped byte → `unmapped`; a `CONST` region → `read_only`; beyond a region → `out_of_range`. A system without a fallback layout (`other`) and no maps has no `bus` space (`unsupported`).
- The test core gains a `SET_MEMORY_MAPS` map that exercises mirroring (`select`/`disconnect`), an offset and a `CONST` region.

## Out of scope
- rcheevos's flattened RetroAchievements address space, achievements themselves, GBA, search/watch/freeze commands, Lua access (27).

## Acceptance sketch
- Unit tests check address translation against the test core's map, including unmapped and read-only addresses.
- The fallback layouts are unit-tested against fixture memory ids.
- Manually verified with real cores and recorded: snes9x (SNES WRAM at `$7E0000`), fceumm (NES `$0000`), gambatte (GB `$C000`) read the same bytes by `bus` as by `system_ram`.

## Constraints
- No GPL code. If rcheevos code is used for address translation, only its MIT-licensed parts, vendored with its license.

## Depends on
- [12](./12-control-protocol-and-registry.md) — the protocol and its memory commands.

## Open questions for the cycle's interview
- Vendor rcheevos's MIT memory-map code, or write the translation from the libretro docs?
- Which bus ranges does each fallback layout cover (I/O registers, cartridge ROM)?
