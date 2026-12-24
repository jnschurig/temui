# 27 · Lua scripting API

> Seed prompt for `/spec-and-dev docs/roadmap/27-lua-scripting-api.md`. temui is a single-binary, dependency-free, terminal-based libretro frontend written in Zig. Read [decisions.md](../decisions.md) first; this seed refers to decisions by number (D1–D15) and only summarizes the parts it needs. If a summary here disagrees with `decisions.md`, `decisions.md` wins. Tier: **later**. Roadmap: [roadmap.md](../roadmap.md).

## Goal
Lua scripts that run alongside a game: watch and change its memory, inject input, draw overlays, and react to events.

## Context
- Item 10 vendored PUC Lua behind a C shim that runs `config.lua` once at startup and returns a value tree. Zig never calls the Lua API directly, and no Lua runs after startup.
- D6 / item 12: the control protocol's commands. Scripts and `ctl` should not grow two different vocabularies.
- D8: emulation is paced per frame; a script must not stall it.

## In scope
- Per-frame and event hooks (frame start/end, ROM loaded, reset, mode change). The frame-end hook uses the point that `watch_ram` samples from ([29](./29-memory-bus-addressing.md)): `Engine.after_frame`, once after every emulated frame at any speed. It holds one hook today, so the two have to share it.
- Reading and writing memory through `src/memory/Memory.zig` ([29](./29-memory-bus-addressing.md)): every space the protocol has, `bus` and `rom` included. A read or write allocates nothing, so a script can make hundreds per frame.
- Input injection.
- Overlays and text drawing on top of the frame.
- Save-state calls (once 25 lands).
- A per-frame time budget, and what happens when a script exceeds it.
- Sandboxing scripts that aren't the user's own (no `os`, `io`, or `require` outside a script directory).
- How the API relates to 12's commands.
- What memory watchers, overlays such as an input viewer, and connectors to outside programs need besides (collected in 29):
  - reading each frame's effective buttons per port (keyboard and socket combined), not only injecting them;
  - events for a reset, a loaded state and a pause, and data that a script can store with a save state and get back when it is loaded;
  - the ROM's hash, and short on-screen messages;
  - native per-frame consumers in C or Zig beside Lua, on the same frame hook. One with its own address layout takes the core's memory map as sent (`host.memoryMap()`) and the memory ids.

## Out of scope
- Loading Lua C modules.
- LuaJIT.

## Known limit
libretro has no callback for a memory access or an executed address. Scripts can compare values each frame, but can't have breakpoints or on-write hooks.

## Acceptance sketch
- A script reads a RAM address each frame and draws it in an overlay.
- A script that loops forever is stopped without freezing the game.
- An untrusted script can't touch files outside its directory.

## Depends on
- [10](./10-config.md): the vendored Lua.
- [12](./12-control-protocol-and-registry.md): the command vocabulary.
- [29](./29-memory-bus-addressing.md): the memory module and the after-frame hook.

## Open questions for the cycle's interview
- The config's C shim suits one call in and a tree out. Scripting needs many Zig functions callable from Lua: call the Lua API directly from Zig (every call inside a protected call, no cleanup held across one), or use a binding such as ziglua?
- A `temui` module that scripts (and config) can query: terminal identity, version, the running ROM?
- One Lua state per script, or one shared?
- How does a script talk to an outside program on the same machine? C modules are excluded, so LuaSocket is too: temui provides a socket itself, or the outside program uses the control protocol.
- A mode in which temui refuses state loads, slow motion and memory writes, for tools that must rule out cheating?
