# 23 · Zipped ROMs

> Seed prompt for `/spec-and-dev docs/roadmap/23-zipped-roms.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **later** (optional). Roadmap: [roadmap.md](../roadmap.md).

## Goal
`.zip` ROMs show up in the ROM browser under the right system, and `play`, `run` and the browser launch them.

## Context
- Deferred from [08](./08-tui-shell-and-rom-browser.md), which lists only bare ROM files and picks the system by extension.
- D4 — 07 already extracts zips with `std.zip` (store and deflate) with a 256 MiB cap counted while streaming, and never uses archive paths as filesystem paths.

## In scope
- Pick the system from inside the zip: read only the central directory, and list a zip under a system when exactly one entry has a known ROM extension.
- Launch: extract that entry to a private temp directory under its base name, using 07's caps. Point the core's system and save directories at the zip's directory, not the temp directory.
- Delete the temp file when the game unloads and on exit, and sweep leftovers at startup.
- Apply the same handling to `temui play` and `temui run`.

## Out of scope
- 7z, rar and gz archives.
- Zips with more than one ROM entry, and multi-disc sets.

## Acceptance sketch
- A zip holding one `.sfc` is listed under SNES and plays.
- A zip with no ROM entry, several ROM entries, or a corrupt central directory is skipped and logged, not listed.
- No temp file outlives the game it belongs to.

## Depends on
- [08](./08-tui-shell-and-rom-browser.md) — ROM browser and scanning.

## Open questions for the cycle's interview
- Extract to a temp file, or hand the zip to cores that read zips themselves (`valid_extensions` lists `zip`)?
- Where SRAM goes for a zipped ROM once 10 has saves: beside the zip, under its stem?
