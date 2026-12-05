# 10 · Persistence and config

> Seed prompt for `/spec-and-dev docs/roadmap/10-persistence-and-config.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **MVP**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Game saves survive restarts, save states work, and settings live in a config file in the platform's standard location.

## Context
- D11 — SRAM autosave; numbered save-state slots; platform config paths; the config format is chosen in this cycle.
- D15 — the mode key is configurable (06 added `--mode-key` as a stand-in).
- D7 — per-terminal renderer override belongs in config.

## In scope
- SRAM load on start and autosave (on an interval and on exit), written atomically (temp file + rename).
- Save-state slots: save, load, select slot; files named per ROM and slot.
- Platform paths: XDG on Linux, Application Support on macOS, AppData on Windows; for config, saves, and states.
- Choose the config format and write the loader with validation and clear error messages.
- Config keys: ROM directories, the mode key (06's `--mode-key`), renderer override, default speed and presentation fps, log level, and the status line's segment layout (06 builds it from component lists for this).
- Status line icons: an option for Nerd Font glyphs in place of 09's ASCII text. The first use is the audio item: `vol 80%` / `mute 80%` (the number struck through) become 󰕾 `80%` / 󰖁 `80%`, using Material Design `volume-high` U+F057E and `volume-off` U+F0581 (check the code points against the Nerd Fonts cheat sheet). No terminal reports its font, so an `auto` value can only go by the terminal's identity (XTVERSION, then `TERM_PROGRAM`). Ghostty, Rex (Ghostty's renderer, which ships `SymbolsNerdFont-Regular.ttf`), kitty 0.36+ and WezTerm bundle the Nerd Font symbols, so the glyphs show there whatever the user's font. Elsewhere they show as tofu unless the font is a Nerd Font, so ASCII stays the default there. Whether `auto` is the default is a question for this cycle.
- Audio volume and mute (09 keeps them for the process only).
- Status line truncation, cut from the center outward. Today the center is cut first, then the right segment from its end, then the left, so the outermost text (fps and speed) goes early. Instead the center (the game's name) should be cut first. Then the left and right segments lose text from their inner edges, so the outermost text, at each end of the line, goes last.
- The leader key becomes configurable, and it always wins. No other action, and no game binding (item 11), can take it. If the configured leader is also bound to something else, temui warns at startup and names the conflicting bindings. Until this item, keys are hard-coded and can't conflict: Space is the leader in both modes and is reserved from game bindings.

## Out of scope
- Control mappings in config (item 11, which builds on this loader).
- Cloud sync.
- Rewind (project-wide out of scope).

## Acceptance sketch
- Killing the process mid-game loses at most one autosave interval of SRAM; the save file is never left corrupted.
- States save and load in every slot, and survive a restart.
- Config is read from the standard path on each OS; an invalid config produces a clear error with the file and line.
- ROM directories from config appear in the browser.

## Depends on
- [05](./05-play-loop.md) — the running game and core host.
- [06](./06-keyboard-input-and-modes.md) — the mode key and the status line.
- [08](./08-tui-shell-and-rom-browser.md) — the ROM browser that reads ROM directories.

## Open questions for the cycle's interview
- Config format: ZON, TOML (needs a parser), or JSON? Trade-offs: comments, std support, user familiarity.
- Autosave interval, and whether to keep a backup of the previous SRAM file.
- Save-state format: raw `retro_serialize` output plus a header (core name, version, ROM hash)? Thumbnails?
- Should save files live next to ROMs as an option?
- Should quitting write a resume save state that the next `play` of the same ROM loads? If so, 06's quit confirmations (Space `q` Enter, double Ctrl-C) could be relaxed.
