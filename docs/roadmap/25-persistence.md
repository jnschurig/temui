# 25 · Persistence

> Seed prompt for `/spec-and-dev docs/roadmap/25-persistence.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **MVP**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Game saves survive restarts, save states work, and quitting a game doesn't lose your place.

## Context
- D11: SRAM autosave; numbered save-state slots; per-user state and data directories; atomic writes (temp file + rename), as 07's cores and 08's browser state already do.
- Item 10 added the Lua config and `state.json`. Save settings (autosave interval, save directory) become config keys there.
- D15: 06's quit confirmations (Space `q` Enter, double Ctrl-C) exist because quitting loses progress.

## In scope
- SRAM load on start and autosave (on an interval and on exit), written atomically.
- Save-state slots: save, load, select slot; files named per ROM and slot.
- The save directories (per platform), and the config keys that change them.
- Resume-on-quit: quitting writes a resume state that the next launch of the same ROM loads; with it, the quit prompts can be relaxed.

## Out of scope
- Cloud sync.
- Rewind (project-wide out of scope).

## Acceptance sketch
- Killing the process mid-game loses at most one autosave interval of SRAM; the save file is never left corrupted.
- States save and load in every slot, and survive a restart.
- Quitting and relaunching a ROM resumes where it left off.

## Depends on
- [10](./10-config.md): config keys and the state directory.

## Open questions for the cycle's interview
- Autosave interval, and whether to keep a backup of the previous SRAM file.
- Save-state format: raw `retro_serialize` output plus a header (core name, version, ROM hash)? Thumbnails?
- Should save files live next to ROMs as an option?
- Should quitting write a resume save state that the next `play` of the same ROM loads? If so, 06's quit confirmations could be relaxed.
- Config is read only at startup (10). Once resume-on-quit makes a restart lossless, add a "restart to apply config" action in the leader menu?
