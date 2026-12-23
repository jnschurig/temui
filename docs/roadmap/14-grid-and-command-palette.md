# 14 · Grid and command palette

> Seed prompt for `/spec-and-dev docs/roadmap/14-grid-and-command-palette.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
See many instances at once in a tiled view, start and manage sessions from a menu, and run any control command from the TUI, with the same power as `temui ctl`.

## Context
- D5, D6 — instances are separate processes found through the registry; the palette sends the same protocol commands as `ctl`.
- D7 — ASCII exists to keep dense grids cheap.
- D15 — TUI-mode keys; game mode targets the focused instance.

## In scope
- `temui grid` and a grid view inside the TUI shell: tiles laid out to fit the terminal, focus moves with `h`/`j`/`k`/`l`.
- Per-tile renderer and fps choice based on tile size (e.g. ASCII when small).
- **Session manager:** Space `k` ("sessions"), over a game and in the browser, opens a list of every running session with what `temui ls` shows: name, ROM, state, speed, fps, viewers, uptime and `--frames` progress, and whether it is attached here (all in `info` and `ls --json` since 12). It can stay open as a side pane, like a browser's vertical tabs. Its keys:
  - `j`/`k`/arrows move through the list.
  - `n` starts a new session in a new pane, playable from any viewer (item 13), unlike a script's headless run; `a` attaches the selected detached session in one. Both then ask where to split the active pane: `h`/`j`/`k`/`l` for left/down/up/right, Enter for right, Esc to cancel.
  - `d` detaches the selected session and closes its pane; the session keeps running.
  - `x` kills the selected session, and closes its pane if it has one.
  - `b` balances the splits: every pane gets an equal share.
  - Pause and speed keys act on the selected session, as in the framerate menu.
- `+`/`=`, `-` and `0` change the focused instance's speed, as in `play` and in 13's viewer.
- `kill` asks before killing a session another client watches, then sends `force`.
- Command palette (e.g. `:`) with completion, sending protocol commands; every palette command has a `ctl` equivalent.
- Live updates: instances spawned or killed from outside appear or disappear without a refresh.
- Enter game mode on the focused tile.

## Out of scope
- Broadcasting input to several instances (item 22).
- Saved layouts.

## Acceptance sketch
- A 3×3 grid of test-core instances stays responsive.
- An instance spawned with `temui ctl spawn` appears in the grid and the session list within a second.
- The session list shows a `--frames N` run's progress, and drops the run when it ends.
- From the session manager alone: start two sessions in splits, detach one (its pane closes, `temui ls` still lists it), attach it again on another side, balance the splits, then kill both.
- Every palette command maps 1:1 to a `ctl` command (checked by a test).
- Entering and leaving game mode on a tile works.

## Depends on
- [08](./08-tui-shell-and-rom-browser.md) — TUI shell.
- [12](./12-control-protocol-and-registry.md) — protocol and registry.
- [13](./13-attach-detach-viewer.md) — viewer rendering and input forwarding.

## Open questions for the cycle's interview
- What does detaching do to the game that `play` or the browser runs in its own process (D5)? It can't outlive that process: refuse, or move it to a headless instance through a save state?
- Where does `n` get its ROM: the new pane opens on the ROM browser, or the ROM is picked before the split?
- The session manager's key: `k`, or `w` for windows, as in vim's Ctrl-W?
- How do splits the player arranged fit with the grid's automatic layout: one layout tree for both, or two views?
- Grid layout algorithm and the maximum useful number of tiles?
- Is the grid a separate command, a TUI screen, or both?
- Palette syntax: free text like `ctl`, or a structured picker?
