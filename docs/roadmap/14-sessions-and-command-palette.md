# 14 · Session list and command palette

> Seed prompt for `/spec-and-dev docs/roadmap/14-sessions-and-command-palette.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Manage every running session from a menu, switch between them in one pane, and run any control command from the TUI, with the same power as `temui ctl`. Works in every terminal.

## Context
- D5 — instances are separate processes found through the registry. **temui shows one instance per terminal pane;** splits, tiling and layout belong to the terminal or multiplexer. The Rex plugin (item 30) builds on that; elsewhere, run `temui attach` in the terminal's own splits.
- D6 — the palette sends the same protocol commands as `ctl`.
- D15 — TUI-mode keys; game mode targets the instance on screen.

## In scope
- **Session list:** Space `k` ("sessions"), over a game and in the browser, opens a list of every running session with what `temui ls` shows: name, ROM, state, speed, fps, viewers, uptime and `--frames` progress, and whether it is attached here (all in `info` and `ls --json` since 12). Its keys:
  - `j`/`k`/arrows move through the list.
  - Enter attaches the selected session in this pane, in place of the one shown.
  - `n` starts a new playable session (item 13) and shows it in this pane.
  - `d` detaches the session shown here; it keeps running.
  - `x` kills the selected session. It asks first when another client watches it, then sends `force`.
  - Pause and speed keys act on the selected session, as in the framerate menu.
- Command palette (e.g. `:`) with completion, sending protocol commands; every palette command has a `ctl` equivalent.
- Live updates: instances spawned or killed from outside appear or disappear without a refresh.

## Out of scope
- Splits, a grid, tiles and layouts inside temui (D5).
- The Rex plugin (item 30).
- Broadcasting input to several instances (item 22).

## Acceptance sketch
- An instance spawned with `temui ctl spawn` appears in the session list within a second.
- The session list shows a `--frames N` run's progress, and drops the run when it ends.
- From the session list alone: start two sessions, switch between them, detach one (`temui ls` still lists it), attach it again, then kill both.
- Every palette command maps 1:1 to a `ctl` command (checked by a test).

## Depends on
- [08](./08-tui-shell-and-rom-browser.md) — TUI shell.
- [12](./12-control-protocol-and-registry.md) — protocol and registry.
- [13](./13-attach-detach-viewer.md) — viewer rendering and input forwarding.

## Open questions for the cycle's interview
- What does switching away or detaching do to the game that `play` or the browser runs in its own process (D5)? It can't outlive that process: refuse, or move it to a headless instance through a save state?
- Where does `n` get its ROM: from the ROM browser, or a prompt?
- What does the pane show after a detach: the ROM browser, or the session list?
- Palette syntax: free text like `ctl`, or a structured picker?
