# 13 · Attach / detach viewer

> Seed prompt for `/spec-and-dev docs/roadmap/13-attach-detach-viewer.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Watch and control a running instance from any terminal, then detach and leave it running.

## Context
- D5 — `temui attach` connects as a viewer; detaching never kills the instance.
- D6 — the viewer uses the same protocol as `ctl` ([protocol.md](../protocol.md)). Item 12 built the transport: `attach {fps}` sends `frame` events that point into the shared-memory frame file, and an `exit` event with its reason; `src/control/client.zig` and `frame_shm.Reader` are the client side.
- D8 — each viewer sets its own presentation rate; speed control.
- D10 — only one process plays audio; `--audio` moves audio to the attaching viewer.

## In scope
- `temui attach <instance> [--fps N] [--audio]`.
- Receive frames (shared memory when local) and render them with item 04's renderers.
- Forward keyboard input from the viewer to a `play` or browser instance, and to a **playable** `run` instance: one started as playable, as the session list (item 14) and the Rex plugin (item 30) do. **Any other `run` instance is watch-only:** a viewer never forwards input to it (scripts still drive it with `set_input`). An instance is playable or not from its start, and says so in its metadata and `info`, so every viewer treats it alike.
- Speed and pause controls from the viewer: `+`/`=`, `-` and `0` change the focused instance's speed, as they do in `play` (like a focused buffer in nvim).
- The viewer closes on the instance's `exit` event, so a pane opened for a run ends with it.
- `kill` from the viewer asks before killing a session another client watches (`info.viewers`, `you_attached`), then sends `force`.
- Audio handoff: stream audio samples to the attached viewer, or move device playback; only one audible process.
- Detach with the leader key; the instance keeps running.
- Before a process enters a second session with `contain_stdio`: a teardown, outside the signal path, that closes the private duplicates (`out_fd`, `saved_err`) and resets `stdio_read`. `signal_safe.uncontain` in `src/term/session.zig` leaves them open, which is harmless for the one session `play` enters.

## Out of scope
- The session list (item 14). Showing several instances at once, or opening a viewer for each new headless run (item 30): a viewer shows one instance (D5).
- Viewers on other machines (local only).

## Acceptance sketch
- Attach to a `run --detach` instance, watch, detach, reattach: the game state persists. Keys pressed in the viewer never reach it.
- Attach to a playable instance, play, detach, reattach, and play on.
- A viewer of a `--frames N` run closes when the run ends.
- Two viewers attached at once with different fps settings both work.
- `--audio` plays sound in the viewer, and only there.
- Killing the viewer leaves the instance running.

## Depends on
- [09](./09-audio.md) — audio.
- [12](./12-control-protocol-and-registry.md) — protocol and registry.

## Open questions for the cycle's interview
- How is an instance made playable: a `run` flag that items 14 and 30 pass (and scripts can too), and its name?
- Audio handoff: stream samples over the socket, or does the instance open the device itself?
- When two viewers send input, who wins?
- What happens when a viewer is slower than its requested fps (drop to newest frame)?
