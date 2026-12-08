# 10 · Config (Lua)

> Seed prompt for `/spec-and-dev docs/roadmap/10-config.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **MVP**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Settings live in a Lua config file in the platform's standard location, read once at startup, with clear errors and command-line overrides. temui remembers the audio level and, optionally, reopens the last ROM.

## Context
- D11: platform config paths; the config format is chosen in this cycle (Lua). Values temui writes itself go in the per-user **state** directory, never in the config file.
- D1: Lua is vendored and compiled in, like miniaudio (MIT, no GPL).
- D13: logs never go to stdout; config errors print to stderr before the terminal is set up.
- D15: the leader and mode keys become configurable (06 added `--mode-key` as a stand-in).
- D7: per-terminal renderer override belongs in config.
- D4: the buildbot URL moves from `TEMUI_BUILDBOT_URL` into config; the env var stays as an override.

## In scope
- PUC Lua (newest stable), vendored behind a narrow C shim; every call protected; a wall-clock budget for the config chunk.
- `config.lua` returns a table (WezTerm style). Located per D11 (`--config` / `--no-config` override). `require` resolves next to the config. `print` and `io.write` go to the log.
- Errors refuse to start, with `file:line` or the key path; all validation errors at once; unknown keys are warnings with a suggestion.
- Keys: `roms.dir`, `roms.open_last`, `input.leader`, `input.mode_key`, `audio.volume` (`"last"` or 0–100), `audio.step`, `video.renderer` (a name or a per-terminal table), `video.present_fps`, `emulation.speed`, `status_line.icons`, `status_line.game` / `.browser` layouts, `log.level`, `cores.buildbot_url`.
- Every simple key is also a flag named by its path (`--emulation.speed 2`); flags > config > defaults.
- `temui config path | check | init`.
- Remembered state (`state.json`): the audio level and mute, and the last ROM played.
- The leader key always wins; conflicts are warned about at startup.
- Status line icons: an `auto` / `ascii` / `nerdfont` option, starting with the audio item (󰕾 / 󰖁).

## Out of scope
- SRAM, save states, resume-on-quit: [25](./25-persistence.md).
- Status line truncation from the center outward: [26](./26-status-line-truncation.md).
- A Lua scripting API, and any Lua after startup: [27](./27-lua-scripting-api.md).
- Reloading config while temui runs; a restart applies changes.
- Control mappings in config (item 11, which builds on this loader).

## Acceptance sketch
- Config is read from the standard path on each OS; an invalid config produces a clear error with the file and line (or key path), before the terminal is touched.
- Each key has a default, a valid and an invalid test; a dotted flag beats the config.
- The ROM directory appears in the browser; the audio level survives a restart.
- All six targets still cross-compile, and the binary-size increase is recorded.

## Depends on
- [05](./05-play-loop.md): the running game and core host.
- [06](./06-keyboard-input-and-modes.md): the mode key and the status line.
- [08](./08-tui-shell-and-rom-browser.md): the ROM browser and its state file.
