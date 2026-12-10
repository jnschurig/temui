# 28 · First-run config offer

> Seed prompt for `/spec-and-dev docs/roadmap/28-first-run-config-offer.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **next**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
A user who starts temui without a config is offered, once, to create one, so the settings are easy to discover.

## Context
- D11: `config.lua` is the user's and temui never writes it on its own; `temui config init` writes a commented template (10) and, since 11, a `controls.lua` template beside it. A missing config means built-in defaults.
- D11: `state.json` is what temui remembers by itself. It is disposable, so a lost "already offered" flag only means asking once more.
- D15: bare `temui` opens the ROM browser; `play` and `run` are for direct and scripted use.

## In scope
- In bare `temui` only, when no config file exists at the default path (and neither `--config` nor `--no-config` is given), a box in the browser offers to run `config init`: Enter creates the files and names their paths, any other key declines.
- Remember that the offer was made (accepted or declined) in `state.json`, so it shows once.
- Never in `play`, `run` or `core`, and never when stdin or stdout isn't a terminal.

## Out of scope
- Editing the config from the TUI.
- Migrating or upgrading an existing config.

## Acceptance sketch
- A first start with no config shows the offer; declining it and restarting doesn't show it again.
- Accepting writes the same files as `temui config init`, and the next start reads them.
- `play` and `run` never show it.

## Depends on
- [10](./10-config.md): config loader and `config init`.
- [11](./11-game-control-mapping.md): the `controls.lua` template `config init` writes.
