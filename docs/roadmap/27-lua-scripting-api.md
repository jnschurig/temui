# 27 · Lua scripting API

> Seed prompt for `/spec-and-dev docs/roadmap/27-lua-scripting-api.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **later**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Lua scripts that run alongside a game: watch and change its memory, inject input, draw overlays, and react to events.

## Context
- Item 10 vendored PUC Lua behind a C shim that runs `config.lua` once at startup and returns a value tree. Zig never calls the Lua API directly, and no Lua runs after startup.
- D6 / item 12: the control protocol's commands. Scripts and `ctl` should not grow two different vocabularies.
- D8: emulation is paced per frame; a script must not stall it.

## In scope
- Per-frame and event hooks (frame start/end, ROM loaded, reset, mode change).
- Reading and writing core memory (`retro_get_memory_data` / `retro_get_memory_size`).
- Input injection.
- Overlays and text drawing on top of the frame.
- Save-state calls (once 25 lands).
- A per-frame time budget, and what happens when a script exceeds it.
- Sandboxing scripts that aren't the user's own (no `os`, `io`, or `require` outside a script directory).
- How the API relates to 12's commands.

## Out of scope
- Loading Lua C modules.
- LuaJIT.

## Acceptance sketch
- A script reads a RAM address each frame and draws it in an overlay.
- A script that loops forever is stopped without freezing the game.
- An untrusted script can't touch files outside its directory.

## Depends on
- [10](./10-config.md): the vendored Lua.
- [12](./12-control-protocol-and-registry.md): the command vocabulary.

## Open questions for the cycle's interview
- The config's C shim suits one call in and a tree out. Scripting needs many Zig functions callable from Lua: call the Lua API directly from Zig (every call inside a protected call, no cleanup held across one), or use a binding such as ziglua?
- A `temui` module that scripts (and config) can query: terminal identity, version, the running ROM?
- One Lua state per script, or one shared?
