# 08 · TUI shell and ROM browser

> Seed prompt for `/spec-and-dev docs/roadmap/08-tui-shell-and-rom-browser.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **MVP**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Running `temui` with no arguments opens a TUI that browses the user's ROMs and launches them, with vim-style navigation.

## Context
- D15 — TUI mode keys (`h`/`j`/`k`/`l`, `?`, `/`, Enter, arrows); `temui` with no arguments opens the ROM browser. Done in 08: D15 now records the browser's keys, `e`, Space `r` and pause-on-return.
- D4 — launching a ROM uses the system→core map and installs the core if missing, after asking.
- D11 — the browser's one piece of state, the last launch directory.

## In scope
- The TUI shell framework (screen layout, key dispatch, redraw) that later items extend (grid, palette, remapping).
- A directory browser (revised in the cycle; there are no configured ROM directories): one directory at a time, its subdirectories then its ROM files, each ROM with its system by extension. It starts in the directory a ROM was last launched from, else the working directory, and reads directories on a thread so a slow mount never freezes it.
- `/` incremental search; `:` path prompt with Tab completion; `?` help overlay generated from the binding tables.
- Launching a ROM: resolve the system and core, install the core after a confirmation if needed, enter game mode. `e` returns to the browser with the game paused and loaded; launching another ROM asks first.
- Space `r` reset, in the browser's games and in `play`.
- Status line showing the current mode (`BROWSE`, `SEARCH`, `PATH`, `GAME`, `TUI`).

## Out of scope
- Config file, configured ROM directories, recents and favorites (item 10).
- Recursive scanning and system tabs.
- Zipped ROMs (item 23).
- Multi-instance grid and command palette (item 14).
- Box art and metadata scraping (project-wide out of scope).

## Acceptance sketch
- `temui` lists the start directory's subdirectories and ROMs; `j`/`k` and arrows move; `l`/`h` go in and out; Enter launches.
- `/` filters as you type; Enter keeps the filter, Esc clears it.
- `?` shows the help overlay.
- From a game, `e` returns to the browser with the game paused and the ROM selected.

## Depends on
- [05](./05-play-loop.md) — play loop.
- [06](./06-keyboard-input-and-modes.md) — modes and the leader key.
- [07](./07-core-acquisition.md) — core lookup and install.

## Resolved in the cycle's interview
- Returning to the browser pauses the game and keeps it loaded (one game per process, D5); launching another ROM asks, then unloads it.
- System detection is by extension only. Zipped ROMs are deferred to [23](./23-zipped-roms.md).
- Recents and favorites are left to 10; only the last launch directory is remembered.
- The TUI framework is built in-house on the existing session, decoder, boxes and status line (D1).
